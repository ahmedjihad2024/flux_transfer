// Regression tests for failure modes found while reviewing the engine:
// disk-full, pause/start races, network outages, stalls, unsafe names, …
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flux_transfer/flux_transfer.dart';
import 'package:flux_transfer/src/utils/crc32.dart';
import 'package:flux_transfer/src/utils/safe_file_name.dart';

import 'fakes.dart';

/// Throws like a full disk once more than [limit] bytes were written.
class _FullDiskWriter implements DownloadFileWriter {
  _FullDiskWriter(this.limit);
  static int written = 0;
  final int limit;
  final RandomAccessFileWriter _inner = RandomAccessFileWriter();
  @override
  Future<int?> lengthOf(String p) => _inner.lengthOf(p);
  @override
  Future<void> open(String p, {required bool append}) =>
      _inner.open(p, append: append);
  @override
  Future<void> openAt(String p, int pos) => _inner.openAt(p, pos);
  @override
  Future<void> allocate(String p, int l) => _inner.allocate(p, l);
  @override
  void write(List<int> chunk) {
    written += chunk.length;
    if (written > limit) {
      throw const FileSystemException('No space left on device', '',
          OSError('No space left on device', 28));
    }
    _inner.write(chunk);
  }

  @override
  Stream<List<int>> read(String p, int s, int e) => _inner.read(p, s, e);
  @override
  Future<void> close() => _inner.close();
  @override
  Future<void> delete(String p) => _inner.delete(p);
}

class _OpenDelayClient extends DownloadClient {
  _OpenDelayClient(this.inner, this.delay);
  final DownloadClient inner;
  final Duration delay;
  int opens = 0;
  @override
  Future<DownloadConnection> open(DownloadRequest r,
      {required int startByte}) async {
    opens++;
    await Future<void>.delayed(delay);
    return inner.open(r, startByte: startByte);
  }
}

class _ScriptedClient extends DownloadClient {
  _ScriptedClient(this.build);
  final DownloadConnection Function(int startByte, int call) build;
  int calls = 0;
  @override
  Future<DownloadConnection> open(DownloadRequest r,
          {required int startByte}) async =>
      build(startByte, calls++);
}

/// Wraps a client so every open connection can be cut at once.
class _FlakyClient extends DownloadClient {
  _FlakyClient(this.inner);
  final DownloadClient inner;
  bool offline = false;
  final List<StreamController<List<int>>> _active = [];
  @override
  Future<DownloadConnection> open(DownloadRequest r,
      {required int startByte}) async {
    if (offline) throw const SocketException('Network is unreachable');
    final c = await inner.open(r, startByte: startByte);
    final ctrl = StreamController<List<int>>();
    _active.add(ctrl);
    late StreamSubscription<List<int>> sub;
    ctrl.onListen = () {
      sub = c.byteStream.listen(ctrl.add, onError: ctrl.addError, onDone: () {
        _active.remove(ctrl);
        ctrl.close();
      });
    };
    ctrl.onPause = () => sub.pause();
    ctrl.onResume = () => sub.resume();
    ctrl.onCancel = () async {
      _active.remove(ctrl);
      await sub.cancel();
    };
    return DownloadConnection(
        byteStream: ctrl.stream,
        contentLength: c.contentLength,
        supportsResume: c.supportsResume,
        suggestedFileName: c.suggestedFileName,
        fileExtension: c.fileExtension,
        onClose: c.close);
  }

  void dropAll() {
    offline = true;
    for (final c in List.of(_active)) {
      c.addError(const SocketException('Connection reset by peer'));
    }
  }
}

class _FlagChecker extends ConnectivityChecker {
  const _FlagChecker(this.client);
  final _FlakyClient client;
  @override
  Future<bool> hasConnection() async => !client.offline;
}

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('nice_downloader_hard');
  });
  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  Uint8List data(int n, [int seed = 0]) =>
      Uint8List.fromList(List.generate(n, (i) => (i * 31 + seed) % 251));

  bool same(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  DownloadManager managerWith(
    DownloadClient client, {
    SegmentPlanner? planner,
    RetryPolicy retry = const NoRetryPolicy(),
    ConnectivityChecker? connectivity,
    bool wait = false,
    DownloadFileWriter Function()? writer,
    DownloadRepository? repo,
    Duration? stall,
  }) =>
      DownloadManager(
        config: DownloadConfig(
          client: client,
          repository: repo ?? InMemoryDownloadRepository(),
          connectivityChecker:
              connectivity ?? const AlwaysOnlineConnectivityChecker(),
          retryPolicy: retry,
          segmentPlanner: planner ?? const DefaultSegmentPlanner(),
          fileWriterFactory: writer ?? defaultFileWriterFactory,
          progressInterval: const Duration(milliseconds: 20),
          connectionStagger: const Duration(milliseconds: 5),
          waitForConnection: wait,
          stallTimeout: stall,
        ),
      );

  Future<DownloadProgress> finished(DownloadTask t,
      [Duration within = const Duration(seconds: 20)]) async {
    if (t.status.isFinished) return t.progress;
    return t.progressStream
        .firstWhere((p) => p.status.isFinished)
        .timeout(within);
  }

  group('disk full', () {
    test('single stream fails with FileWriteException instead of "completing"',
        () async {
      _FullDiskWriter.written = 0;
      final manager = managerWith(
        FakeDownloadClient(data(1024 * 1024), chunkSize: 16384),
        planner: const NoSegmentationPlanner(),
        writer: () => _FullDiskWriter(300 * 1024),
      );
      final task = await manager.createDownload(
          url: 'http://x/a.bin', directory: tempDir.path);
      unawaited(task.start());
      final result = await finished(task);
      expect(result.status, DownloadStatus.failed);
      expect(result.error, isA<FileWriteException>());
      await manager.dispose();
    });

    test('segmented download fails with FileWriteException, not retried',
        () async {
      _FullDiskWriter.written = 0;
      final client = FakeDownloadClient(data(20 * 1024 * 1024), chunkSize: 65536);
      final manager = managerWith(
        client,
        retry: const ExponentialBackoffRetryPolicy(
            baseDelay: Duration(milliseconds: 5)),
        writer: () => _FullDiskWriter(5 * 1024 * 1024),
      );
      final task = await manager.createDownload(
          url: 'http://x/b.bin', directory: tempDir.path);
      unawaited(task.start());
      final result = await finished(task);
      expect(result.status, DownloadStatus.failed);
      expect(result.error, isA<FileWriteException>());
      await manager.dispose();
    });
  });

  group('pause / start races', () {
    test('pause() then start() while connecting does not corrupt (single)',
        () async {
      final content = data(1024 * 1024);
      final client = _OpenDelayClient(
          FakeDownloadClient(content,
              chunkSize: 16384, chunkDelay: const Duration(milliseconds: 2)),
          const Duration(milliseconds: 250));
      final manager = managerWith(client);
      final task = await manager.createDownload(
          url: 'http://x/c.bin', directory: tempDir.path, fileName: 'c');
      unawaited(task.start());
      await Future<void>.delayed(const Duration(milliseconds: 60));
      await task.pause();
      unawaited(task.start());
      final result = await finished(task);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(result.status, DownloadStatus.completed);
      expect(same(await File(task.filePath!).readAsBytes(), content), isTrue);
      expect(result.downloadedBytes, content.length);
      await manager.dispose();
    });

    test('pause() then start() while connecting does not corrupt (segmented)',
        () async {
      final content = data(8 * 1024 * 1024);
      final client = _OpenDelayClient(
          FakeDownloadClient(content, chunkSize: 65536),
          const Duration(milliseconds: 200));
      final manager = managerWith(client);
      final task = await manager.createDownload(
          url: 'http://x/d.bin', directory: tempDir.path, fileName: 'd');
      unawaited(task.start());
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await task.pause();
      unawaited(task.start());
      final result = await finished(task);
      expect(result.status, DownloadStatus.completed);
      expect(same(await File(task.filePath!).readAsBytes(), content), isTrue);
      await manager.dispose();
    });
  });

  group('cancel', () {
    test('cancelAll and cancel() keep a completed download and its file',
        () async {
      final manager = managerWith(FakeDownloadClient(data(5000), chunkSize: 1000));
      final task = await manager.createDownload(
          url: 'http://x/e.bin', directory: tempDir.path, fileName: 'e');
      unawaited(task.start());
      await finished(task);
      await manager.cancelAll();
      await task.cancel();
      expect(task.status, DownloadStatus.completed);
      expect(File(task.filePath!).existsSync(), isTrue);

      await task.cancel(deleteFile: true); // explicit delete still works
      expect(task.status, DownloadStatus.canceled);
      expect(File(task.filePath!).existsSync(), isFalse);
      await manager.dispose();
    });
  });

  group('file names from the network', () {
    for (final evil in [
      '../escaped.txt',
      '..\\escaped.txt',
      '/etc/escaped.txt',
      'a/../../escaped.txt',
      '..',
      '',
    ]) {
      test('"$evil" cannot leave the download directory', () async {
        final sub = Directory('${tempDir.path}/downloads')..createSync();
        final manager = managerWith(FakeDownloadClient(data(2000),
            chunkSize: 1000, suggestedFileName: evil, fileExtension: null));
        final task = await manager.createDownload(
            url: 'http://x/safe-name.bin', directory: sub.path);
        unawaited(task.start());
        await finished(task);
        expect(task.status, DownloadStatus.completed);
        expect(File(task.filePath!).parent.path, sub.path);
        expect(File('${tempDir.path}/escaped.txt').existsSync(), isFalse);
        await manager.dispose();
      });
    }

    test('a URL segment with an encoded slash stays inside too', () async {
      final sub = Directory('${tempDir.path}/downloads')..createSync();
      final manager = managerWith(FakeDownloadClient(data(2000),
          chunkSize: 1000, suggestedFileName: null, fileExtension: null));
      final task = await manager.createDownload(
          url: 'http://x/..%2F..%2Fescaped.txt', directory: sub.path);
      unawaited(task.start());
      await finished(task);
      expect(File(task.filePath!).parent.path, sub.path);
      await manager.dispose();
    });

    test('safeFileName', () {
      expect(safeFileName('movie.mp4'), 'movie.mp4');
      expect(safeFileName('../../x.sh'), 'x.sh');
      expect(safeFileName('C:\\Windows\\evil.exe'), 'evil.exe');
      expect(safeFileName('a<b>c.txt'), 'a_b_c.txt');
      expect(safeFileName('..'), isNull);
      expect(safeFileName(null), isNull);
      expect(safeFileName('name. '), 'name');
      expect(safeFileName('${'x' * 300}.zip')!.length, lessThan(190));
      expect(safeFileName('${'x' * 300}.zip'), endsWith('.zip'));
    });
  });

  group('same URL, different destination', () {
    test('a second download of a URL into another folder really downloads',
        () async {
      final a = Directory('${tempDir.path}/A')..createSync();
      final b = Directory('${tempDir.path}/B')..createSync();
      final content = data(3000);
      final manager = managerWith(FakeDownloadClient(content, chunkSize: 1000),
          repo: InMemoryDownloadRepository());
      final t1 = await manager.createDownload(
          url: 'http://x/same.bin', directory: a.path, fileName: 'same');
      unawaited(t1.start());
      await finished(t1);
      final t2 = await manager.createDownload(
          url: 'http://x/same.bin', directory: b.path, fileName: 'same');
      unawaited(t2.start());
      await finished(t2);
      expect(File(t2.filePath!).parent.path, b.path);
      expect(same(await File(t2.filePath!).readAsBytes(), content), isTrue);
      expect(same(await File(t1.filePath!).readAsBytes(), content), isTrue);
      await manager.dispose();
    });
  });

  group('transport oddities', () {
    test('unknown Content-Length: completed reports its real size', () async {
      final content = data(50000);
      final manager = managerWith(_ScriptedClient((start, _) => DownloadConnection(
            byteStream: Stream<List<int>>.fromIterable(
                [content.sublist(0, 25000), content.sublist(25000)]),
            contentLength: 0,
            supportsResume: false,
          )));
      final task = await manager.createDownload(
          url: 'http://x/chunked.bin', directory: tempDir.path, fileName: 'k');
      unawaited(task.start());
      final result = await finished(task);
      expect(result.status, DownloadStatus.completed);
      expect(result.totalBytes, 50000);
      expect(result.percent, 100.0);
      await manager.dispose();
    });

    test('a stream that ends early is a dropped connection: retried, resumed',
        () async {
      final content = data(1000);
      final client = _ScriptedClient((start, call) {
        final end = call == 0 ? 400 : 1000; // first connection dies at 400
        return DownloadConnection(
          byteStream: Stream<List<int>>.fromIterable([content.sublist(start, end)]),
          contentLength: 1000 - start,
          supportsResume: true,
        );
      });
      final manager = managerWith(client,
          retry: const ExponentialBackoffRetryPolicy(
              baseDelay: Duration(milliseconds: 5)));
      final task = await manager.createDownload(
          url: 'http://x/short.bin', directory: tempDir.path, fileName: 'short');
      unawaited(task.start());
      final result = await finished(task);
      expect(result.status, DownloadStatus.completed);
      expect(same(await File(task.filePath!).readAsBytes(), content), isTrue);
      expect(client.calls, 2);
      await manager.dispose();
    });

    test('an early end with no retries fails instead of reporting success',
        () async {
      final content = data(1000);
      final manager = managerWith(_ScriptedClient((start, _) => DownloadConnection(
            byteStream: Stream<List<int>>.fromIterable([content.sublist(0, 400)]),
            contentLength: 1000,
            supportsResume: false,
          )));
      final task = await manager.createDownload(
          url: 'http://x/short2.bin', directory: tempDir.path, fileName: 's2');
      unawaited(task.start());
      final result = await finished(task);
      expect(result.status, DownloadStatus.failed);
      expect(result.error, isA<ConnectionLostException>());
      await manager.dispose();
    });

    test('a silent stall fails with StalledConnectionException', () async {
      final ctrl = StreamController<List<int>>();
      final manager = managerWith(
        _ScriptedClient((start, _) {
          ctrl.add(List.filled(1000, 1));
          return DownloadConnection(
              byteStream: ctrl.stream, contentLength: 100000, supportsResume: true);
        }),
        planner: const NoSegmentationPlanner(),
        stall: const Duration(milliseconds: 250),
      );
      final task = await manager.createDownload(
          url: 'http://x/stall.bin', directory: tempDir.path, fileName: 'st');
      unawaited(task.start());
      final result = await finished(task);
      expect(result.status, DownloadStatus.failed);
      expect(result.error, isA<StalledConnectionException>());
      await manager.dispose();
      await ctrl.close();
    });

    test('a stalled connection is retried and the download resumes', () async {
      final content = data(1000);
      final stuck = StreamController<List<int>>();
      final client = _ScriptedClient((start, call) {
        if (call == 0) {
          stuck.add(content.sublist(0, 300));
          return DownloadConnection(
              byteStream: stuck.stream, contentLength: 1000, supportsResume: true);
        }
        return DownloadConnection(
            byteStream: Stream<List<int>>.fromIterable([content.sublist(start)]),
            contentLength: 1000 - start,
            supportsResume: true);
      });
      final manager = managerWith(client,
          planner: const NoSegmentationPlanner(),
          retry: const ExponentialBackoffRetryPolicy(
              baseDelay: Duration(milliseconds: 5)),
          stall: const Duration(milliseconds: 250));
      final task = await manager.createDownload(
          url: 'http://x/stall2.bin', directory: tempDir.path, fileName: 'st2');
      unawaited(task.start());
      final result = await finished(task);
      expect(result.status, DownloadStatus.completed);
      expect(same(await File(task.filePath!).readAsBytes(), content), isTrue);
      await manager.dispose();
      await stuck.close();
    });
  });

  group('network outage', () {
    test('a segmented download waits out an outage longer than its retries',
        () async {
      final content = data(8 * 1024 * 1024);
      final flaky = _FlakyClient(FakeDownloadClient(content,
          chunkSize: 32768, chunkDelay: const Duration(milliseconds: 20)));
      final manager = managerWith(
        flaky,
        retry: const ExponentialBackoffRetryPolicy(
            maxRetries: 1, baseDelay: Duration(milliseconds: 20)),
        connectivity: _FlagChecker(flaky),
        wait: true,
      );
      final task = await manager.createDownload(
          url: 'http://x/out.bin', directory: tempDir.path, fileName: 'out');
      unawaited(task.start());
      await Future<void>.delayed(const Duration(milliseconds: 400));
      flaky.dropAll();
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      flaky.offline = false;
      final result = await finished(task, const Duration(seconds: 40));
      expect(result.status, DownloadStatus.completed);
      expect(same(await File(task.filePath!).readAsBytes(), content), isTrue);
      await manager.dispose();
    });
  });

  group('crc32', () {
    int bitwise(List<int> bytes) {
      var c = 0xFFFFFFFF;
      for (final b in bytes) {
        c ^= b;
        for (var k = 0; k < 8; k++) {
          c = (c & 1) == 1 ? 0xEDB88320 ^ (c >>> 1) : c >>> 1;
        }
      }
      return c ^ 0xFFFFFFFF;
    }

    test('matches a reference implementation for any split, any list type',
        () {
      expect(crc32Update(0, '123456789'.codeUnits), 0xCBF43926);
      final rnd = Uint8List.fromList(List.generate(5000, (i) => (i * 7919) & 0xFF));
      for (var cut = 0; cut < 5000; cut += 137) {
        final whole = bitwise(rnd);
        expect(crc32Update(crc32Update(0, rnd.sublist(0, cut)), rnd.sublist(cut)),
            whole);
        // plain List<int> takes the slow path — same answer
        expect(crc32Update(crc32Update(0, rnd.sublist(0, cut).toList()),
            rnd.sublist(cut).toList()), whole);
      }
    });
  });
}
