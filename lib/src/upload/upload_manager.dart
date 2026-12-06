import '../network/connectivity_checker.dart';
import '../network/retry_policy.dart';
import 'hive_upload_repository.dart';
import 'upload_client.dart';
import 'upload_protocol.dart';
import 'upload_record.dart';
import 'upload_repository.dart';
import 'upload_request.dart';
import 'upload_task.dart';
import 'tus_upload_protocol.dart';

/// Configuration shared by all uploads of one [UploadManager].
class UploadConfig {
  const UploadConfig({
    this.client = const HttpUploadClient(),
    this.connectivityChecker = const DnsConnectivityChecker(),
    this.retryPolicy = const ExponentialBackoffRetryPolicy(),
    this.repository,
    this.speedLimit,
    this.waitForConnection = false,
    this.progressInterval = const Duration(milliseconds: 100),
  });

  /// Transport. Default: `package:http`.
  final UploadClient client;

  /// How connectivity is probed. Default: a DNS lookup.
  final ConnectivityChecker connectivityChecker;

  /// When and how failed attempts are retried (default: 3 retries,
  /// exponential backoff). Client errors like 400 / 403 / 413 are never
  /// retried.
  final RetryPolicy retryPolicy;

  /// Where resumable-upload state is persisted. `null` selects
  /// [HiveUploadRepository].
  final UploadRepository? repository;

  /// Default upload speed cap in bytes/second (`null` = unlimited).
  final int? speedLimit;

  /// Wait for connectivity instead of failing while offline.
  final bool waitForConnection;

  /// Minimum time between progress events.
  final Duration progressInterval;
}

/// Entry point for uploads — the counterpart of `DownloadManager`.
///
/// ```dart
/// final uploads = UploadManager();
/// final task = await uploads.createUpload(
///   url: 'https://api.example.com/files',
///   filePath: photo.path,
///   headers: {'Authorization': 'Bearer $token'},
/// );
/// task.progressStream.listen((p) => print('${p.percent}%'));
/// await task.start();
/// ```
class UploadManager {
  UploadManager({UploadConfig config = const UploadConfig()})
      : _config = config,
        _repository = config.repository ?? HiveUploadRepository();

  final UploadConfig _config;
  final UploadRepository _repository;
  final List<UploadTask> _tasks = [];

  /// The tasks created by this manager (read-only view).
  List<UploadTask> get tasks => List.unmodifiable(_tasks);

  /// Returns the managed task with this [id] (or storage key), or `null`.
  UploadTask? taskById(Object id) {
    for (final task in _tasks) {
      if (task.id == id) return task;
    }
    return null;
  }

  /// Creates an [UploadTask]; it is *not* started unless [startImmediately]
  /// is set. Throws [ArgumentError] when [id] is already used by a managed
  /// task.
  ///
  /// [protocol] decides how the file travels — [MultipartUploadProtocol]
  /// (default), [RawUploadProtocol] or the resumable [TusUploadProtocol].
  Future<UploadTask> createUpload({
    required String url,
    required String filePath,
    Object? id,
    String? fileName,
    String? contentType,
    Map<String, String> headers = const {},
    UploadProtocol protocol = const MultipartUploadProtocol(),
    int? speedLimit,
    bool startImmediately = false,
  }) async {
    final task = _createTask(
      UploadRequest(
        url: url,
        filePath: filePath,
        id: id,
        fileName: fileName,
        contentType: contentType,
        headers: headers,
        protocol: protocol,
      ),
      speedLimit: speedLimit,
    );
    if (startImmediately) await task.start();
    return task;
  }

  UploadTask _createTask(UploadRequest request, {int? speedLimit}) {
    final key = request.id ?? request.key;
    if (taskById(key) != null) {
      throw ArgumentError.value(
          key, 'id', 'An upload with this id is already managed.');
    }
    final task = UploadTask(
      request: request,
      client: _config.client,
      repository: _repository,
      connectivityChecker: _config.connectivityChecker,
      retryPolicy: _config.retryPolicy,
      speedLimit: speedLimit ?? _config.speedLimit,
      waitForConnection: _config.waitForConnection,
      progressInterval: _config.progressInterval,
    );
    _tasks.add(task);
    return task;
  }

  /// Unfinished resumable uploads saved by earlier sessions.
  Future<List<UploadRecord>> persistedUploads() => _repository.findAll();

  /// Recreates one paused task per saved resumable upload (nothing is sent).
  ///
  /// Headers and protocol settings are never persisted (tokens must not sit
  /// on disk), so pass [rebuild] to supply them — it receives the saved
  /// record and returns the full request. The default rebuilds a plain
  /// [TusUploadProtocol] upload without headers.
  Future<List<UploadTask>> restorePersistedUploads({
    UploadRequest Function(UploadRecord record)? rebuild,
  }) async {
    final restored = <UploadTask>[];
    for (final record in await _repository.findAll()) {
      if (taskById(record.id ?? record.key) != null) continue;
      final request = rebuild?.call(record) ??
          UploadRequest(
            url: record.url,
            filePath: record.filePath,
            id: record.id,
            protocol: const TusUploadProtocol(),
          );
      final task = _createTask(request);
      await task.restoreState();
      restored.add(task);
    }
    return restored;
  }

  /// Starts (or resumes) every task that can start.
  Future<void> startAll() => Future.wait(_tasks.map((t) => t.start()));

  /// Pauses every active task.
  Future<void> pauseAll() => Future.wait(_tasks.map((t) => t.pause()));

  /// Cancels every unfinished task (finished uploads are left alone).
  Future<void> cancelAll() => Future.wait(_tasks.map((t) => t.cancel()));

  /// Removes [task] from this manager and disposes it.
  Future<bool> remove(UploadTask task) async {
    final removed = _tasks.remove(task);
    if (removed) await task.dispose();
    return removed;
  }

  /// Disposes every task and clears the manager.
  Future<void> dispose() async {
    await Future.wait(_tasks.map((t) => t.dispose()));
    _tasks.clear();
  }
}
