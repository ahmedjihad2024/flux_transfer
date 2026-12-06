import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../core/exceptions.dart';
import '../engine/bandwidth_throttle.dart';
import '../engine/speed_tracker.dart';
import '../network/connectivity_checker.dart';
import '../network/retry_policy.dart';
import 'upload_client.dart';
import 'upload_progress.dart';
import 'upload_record.dart';
import 'upload_repository.dart';
import 'upload_request.dart';
import 'upload_session.dart';
import 'upload_status.dart';

/// A single upload with progress, pause / resume / cancel.
///
/// Created via [UploadManager.createUpload]. State machine:
/// ```
/// idle ──start──▶ connecting ◀──▶ uploading ──▶ completed
///                     │               │
///                     │             pause ──▶ paused ──start──▶ connecting
///                     │               │
///                     └── failed ◀────┴──▶ canceled
/// ```
/// Calls that are invalid in the current state are safe no-ops.
///
/// Unlike downloads, [start] returns when the upload *stops* (completed,
/// failed, paused or canceled), so `await task.start()` is enough to wait for
/// the result.
class UploadTask {
  UploadTask({
    required UploadRequest request,
    required UploadClient client,
    required UploadRepository repository,
    required ConnectivityChecker connectivityChecker,
    required RetryPolicy retryPolicy,
    int? speedLimit,
    this.waitForConnection = false,
    this.progressInterval = const Duration(milliseconds: 100),
  })  : _request = request,
        _client = client,
        _repository = repository,
        _connectivity = connectivityChecker,
        _retryPolicy = retryPolicy,
        _throttle = BandwidthThrottle(bytesPerSecond: speedLimit);

  /// When `true`, an offline task waits for connectivity instead of failing.
  final bool waitForConnection;

  /// Minimum time between two progress events while uploading.
  final Duration progressInterval;

  final UploadRequest _request;
  final UploadClient _client;
  final UploadRepository _repository;
  final ConnectivityChecker _connectivity;
  final RetryPolicy _retryPolicy;
  final BandwidthThrottle _throttle;

  final StreamController<UploadProgress> _controller =
      StreamController<UploadProgress>.broadcast();
  final Stopwatch _emitWatch = Stopwatch();
  final SpeedTracker _speed = SpeedTracker();
  final List<Completer<void>> _sleepers = [];

  UploadProgress _progress = const UploadProgress.initial();
  _TaskSession? _session;
  UploadRecord? _record;
  DateTime? _createdAt;
  int _generation = 0;
  int _sent = 0;
  int _total = 0;
  int _modifiedMs = 0;
  bool _madeProgress = false;
  bool _disposed = false;

  /// [UploadRequest.id] when given, otherwise the request's storage key.
  Object get id => _request.id ?? _request.key;

  UploadRequest get request => _request;

  /// The latest snapshot (also available to late subscribers).
  UploadProgress get progress => _progress;

  UploadStatus get status => _progress.status;

  /// Broadcast stream of snapshots. Subscribe before [start].
  Stream<UploadProgress> get progressStream => _controller.stream;

  /// Whether pausing keeps the bytes already uploaded. When `false`,
  /// [pause] followed by [start] begins again from zero (the server only
  /// understands one-shot uploads) — a good moment for the UI to say so.
  bool get canResume => _request.protocol.supportsResume;

  /// Upload speed cap in bytes/second; `null` means unlimited. Can be
  /// changed while the upload is running.
  int? get speedLimit => _throttle.bytesPerSecond;
  set speedLimit(int? bytesPerSecond) =>
      _throttle.bytesPerSecond = bytesPerSecond;

  /// Starts — or resumes — the upload. Completes when the upload stops.
  Future<void> start() async {
    _ensureNotDisposed();
    if (!status.canStart) return;
    final gen = ++_generation;
    _emit(_progress.copyWith(
        status: UploadStatus.connecting, error: null, response: null));
    try {
      await _runLoop(gen);
    } on Object catch (error, stackTrace) {
      if (_current(gen)) await _fail(error, stackTrace);
    }
  }

  /// Alias for [start]; reads naturally after a [pause].
  Future<void> resume() => start();

  /// Loads persisted state without touching the network, so a UI can show
  /// resumable uploads right after an app restart. Only for protocols with
  /// [canResume]; stays [UploadStatus.idle] when nothing valid was saved.
  Future<void> restoreState() async {
    _ensureNotDisposed();
    if (status != UploadStatus.idle || !canResume) return;
    final stat = await File(_request.filePath).stat();
    if (stat.type == FileSystemEntityType.notFound) return;
    _total = stat.size;
    _modifiedMs = stat.modified.millisecondsSinceEpoch;
    final record = await _loadValidRecord();
    if (record == null) return;
    _record = record;
    _createdAt = record.createdAt;
    _sent = record.offset.clamp(0, _total);
    _emit(_progress.copyWith(
        status: UploadStatus.paused, sentBytes: _sent, totalBytes: _total));
  }

  /// Stops the upload. With a resumable protocol a later [start] continues
  /// from the server's byte count; otherwise it starts over ([canResume]).
  Future<void> pause() async {
    _ensureNotDisposed();
    if (!status.isActive) return;
    _generation++; // invalidates the running attempt, even mid-connect
    _wakeSleepers();
    _speed.stop();
    _emit(_progress.copyWith(status: UploadStatus.paused, bytesPerSecond: null));
    await _session?.abort();
  }

  /// Cancels the upload and forgets its saved state; a resumable protocol
  /// also asks the server to drop the partial file (best effort). A
  /// completed upload cannot be canceled.
  Future<void> cancel() async {
    _ensureNotDisposed();
    if (status == UploadStatus.canceled || status == UploadStatus.completed) {
      return;
    }
    _generation++;
    _wakeSleepers();
    _speed.stop();
    await _session?.abort();
    final record =
        _record ?? await _safe<UploadRecord?>(() => _repository.find(_request.key));
    if (record != null) {
      await _request.protocol.discard(_client, _request, record);
    }
    await _deleteRecord();
    _sent = 0;
    _emit(_progress.copyWith(
        status: UploadStatus.canceled, sentBytes: 0, bytesPerSecond: null));
  }

  /// Releases all resources. The task must not be used afterwards.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _generation++;
    _wakeSleepers();
    _speed.stop();
    await _session?.abort();
    await _controller.close();
  }

  // ─────────────────────────── internals ───────────────────────────

  /// Whether the attempt started as generation [gen] is still the live one.
  /// Every pause / cancel / start bumps the generation, so a stale attempt
  /// (e.g. paused and restarted while still connecting) can never touch the
  /// task again.
  bool _current(int gen) =>
      !_disposed && _generation == gen && status.isActive;

  Future<void> _runLoop(int gen) async {
    final protocol = _request.protocol;
    var attempt = 0;
    while (_current(gen)) {
      _madeProgress = false;
      try {
        if (!await _ensureOnline(gen)) return;
        await _prepareFile();
        if (!_current(gen)) return;

        final session = _session = _TaskSession(this, gen);
        final response = await protocol.run(session);
        if (!_current(gen)) return;
        await _complete(response);
        return;
      } on UploadStoppedException {
        return; // paused / canceled while a request was in flight
      } on Object catch (error, stackTrace) {
        if (!_current(gen)) return;
        if (_madeProgress) attempt = 0; // progress resets the retry budget
        attempt++;
        final delay =
            _isRetryable(error) ? _retryPolicy.delayBeforeRetry(attempt, error) : null;
        if (delay == null) {
          await _fail(error, stackTrace);
          return;
        }
        _speed.stop();
        _emit(_progress.copyWith(
            status: UploadStatus.connecting, bytesPerSecond: null));
        await _sleep(delay);
      }
    }
  }

  /// Client errors (except timeouts / rate limits) and local file problems
  /// would fail again — don't burn the retry budget on them.
  bool _isRetryable(Object error) {
    if (error is UploadSourceException ||
        error is FileSystemException ||
        error is NoConnectionException) {
      return false; // offline: fail at once, or wait via waitForConnection
    }
    if (error is ServerException) {
      final code = error.statusCode;
      return code >= 500 || code == 408 || code == 423 || code == 425 || code == 429;
    }
    return true;
  }

  Future<bool> _ensureOnline(int gen) async {
    if (await _connectivity.hasConnection()) return _current(gen);
    if (!waitForConnection) throw const NoConnectionException();
    while (_current(gen) && !await _connectivity.hasConnection()) {
      await _sleep(const Duration(seconds: 2));
    }
    return _current(gen);
  }

  Future<void> _prepareFile() async {
    final stat = await File(_request.filePath).stat();
    if (stat.type == FileSystemEntityType.notFound) {
      throw UploadSourceException('File not found: ${_request.filePath}');
    }
    _total = stat.size;
    _modifiedMs = stat.modified.millisecondsSinceEpoch;
    _record = _request.protocol.supportsResume ? await _loadValidRecord() : null;
    if (_progress.totalBytes != _total) {
      _emit(_progress.copyWith(totalBytes: _total));
    }
  }

  /// The saved record, unless the file (or endpoint) changed since — then it
  /// is discarded, so a modified file is never glued onto stale server data.
  Future<UploadRecord?> _loadValidRecord() async {
    final record = await _safe<UploadRecord?>(() => _repository.find(_request.key));
    if (record == null) return null;
    if (record.totalBytes != _total ||
        record.fileModifiedMs != _modifiedMs ||
        record.url != _request.url) {
      // The file changed since: drop the stale server-side upload too.
      unawaited(_request.protocol.discard(_client, _request, record));
      await _deleteRecord();
      return null;
    }
    return record;
  }

  Future<void> _saveState(String? remoteUrl, int offset) async {
    _createdAt ??= DateTime.now();
    final record = (_record ??
            UploadRecord(
              key: _request.key,
              url: _request.url,
              filePath: _request.filePath,
              totalBytes: _total,
              fileModifiedMs: _modifiedMs,
              createdAt: _createdAt!,
              id: _request.id,
            ))
        .copyWith(remoteUrl: remoteUrl, offset: offset);
    _record = record;
    await _safe(() => _repository.put(record));
  }

  Future<void> _deleteRecord() async {
    _record = null;
    await _safe(() => _repository.delete(_request.key));
  }

  /// Storage trouble must never fail an upload — resume just degrades.
  Future<T?> _safe<T>(Future<T> Function() action) async {
    try {
      return await action();
    } on Object {
      return null;
    }
  }

  void _setSent(int absolute) {
    _sent = absolute;
    if (status.isActive) {
      _emit(_progress.copyWith(sentBytes: _sent, totalBytes: _total));
    }
  }

  void _onSent(int bytes) {
    _sent += bytes;
    _madeProgress = true;
    if (status == UploadStatus.connecting) {
      _speed.start();
      _emitWatch
        ..reset()
        ..start();
      _speed.addBytes(bytes);
      _emit(_progress.copyWith(
          status: UploadStatus.uploading,
          sentBytes: _sent,
          totalBytes: _total));
      return;
    }
    final speedUpdated = _speed.addBytes(bytes);
    if (speedUpdated || _emitWatch.elapsed >= progressInterval) {
      _emitWatch
        ..reset()
        ..start();
      _emit(_progress.copyWith(
        sentBytes: _sent,
        bytesPerSecond: _speed.bytesPerSecond,
      ));
    }
  }

  Future<void> _complete(UploadResponse response) async {
    _speed.stop();
    await _deleteRecord();
    _sent = _total;
    _emit(_progress.copyWith(
      status: UploadStatus.completed,
      sentBytes: _total,
      totalBytes: _total,
      bytesPerSecond: null,
      response: response,
    ));
  }

  Future<void> _fail(Object error, StackTrace stackTrace) async {
    _speed.stop();
    _emit(_progress.copyWith(
        status: UploadStatus.failed, bytesPerSecond: null, error: error));
  }

  /// A delay that pause / cancel / dispose cut short.
  Future<void> _sleep(Duration duration) {
    final completer = Completer<void>();
    final timer = Timer(duration, () {
      if (!completer.isCompleted) completer.complete();
    });
    _sleepers.add(completer);
    return completer.future.whenComplete(() {
      timer.cancel();
      _sleepers.remove(completer);
    });
  }

  void _wakeSleepers() {
    for (final sleeper in List.of(_sleepers)) {
      if (!sleeper.isCompleted) sleeper.complete();
    }
  }

  void _emit(UploadProgress progress) {
    _progress = progress;
    if (!_controller.isClosed) _controller.add(progress);
  }

  void _ensureNotDisposed() {
    if (_disposed) throw const DisposedTaskException();
  }
}

/// What protocols see of a running attempt.
class _TaskSession implements UploadSession {
  _TaskSession(this._task, this._generation);

  final UploadTask _task;
  final int _generation;
  UploadCall? _call;

  @override
  UploadRequest get request => _task._request;

  @override
  String get fileName =>
      _task._request.fileName ?? p.basename(_task._request.filePath);

  @override
  int get fileLength => _task._total;

  @override
  bool get isStopped => !_task._current(_generation);

  @override
  UploadRecord? get savedState => _task._record;

  @override
  UploadClient get client => _task._client;

  @override
  Future<void> saveState({String? remoteUrl, required int offset}) =>
      _task._saveState(remoteUrl, offset);

  @override
  void setSent(int bytes) => _task._setSent(bytes);

  @override
  Stream<List<int>> fileStream(int start, int end) async* {
    await for (final chunk in File(_task._request.filePath).openRead(start, end)) {
      if (isStopped) return;
      yield chunk;
      // Counted once the HTTP layer took the chunk (back-pressure applies).
      _task._onSent(chunk.length);
      final delay = _task._throttle.consume(chunk.length);
      if (delay != null) await _task._sleep(delay);
    }
  }

  @override
  Future<UploadResponse> send(UploadHttpRequest request) async {
    if (isStopped) throw const UploadStoppedException();
    final call = _call = _task._client.send(request);
    try {
      return await call.response;
    } on Object {
      if (isStopped) throw const UploadStoppedException();
      rethrow;
    } finally {
      if (identical(_call, call)) _call = null;
    }
  }

  Future<void> abort() async => _call?.abort();
}
