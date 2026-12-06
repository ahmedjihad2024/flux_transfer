import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flux_transfer/flux_transfer.dart';

import 'upload_test_server.dart';

/// Delays every request by [delay] — widens the "connecting" window so races
/// between pause() and start() can be provoked deterministically.
class DelayedUploadClient extends UploadClient {
  DelayedUploadClient(this.inner, this.delay);
  final UploadClient inner;
  final Duration delay;
  int realSends = 0;

  @override
  UploadCall send(UploadHttpRequest request) => _DelayedCall(this, request);
}

class _DelayedCall implements UploadCall {
  _DelayedCall(this._owner, this._request) {
    response = _go();
  }
  final DelayedUploadClient _owner;
  final UploadHttpRequest _request;
  UploadCall? _real;
  bool _aborted = false;

  @override
  late final Future<UploadResponse> response;

  Future<UploadResponse> _go() async {
    await Future<void>.delayed(_owner.delay);
    if (_aborted) throw const UploadAbortedException();
    _owner.realSends++;
    _real = _owner.inner.send(_request);
    return _real!.response;
  }

  @override
  Future<void> abort() async {
    _aborted = true;
    await _real?.abort();
  }
}

void main() {
  late Directory tempDir;
  late UploadTestServer server;
  late InMemoryUploadRepository repository;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('nice_uploader_test');
    server = await UploadTestServer.start();
    repository = InMemoryUploadRepository();
  });

  tearDown(() async {
    await server.close();
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  Uint8List bytes(int n, [int seed = 0]) =>
      Uint8List.fromList(List.generate(n, (i) => (i * 31 + seed) % 251));

  File fileWith(List<int> content, [String name = 'photo.bin']) {
    final f = File('${tempDir.path}/$name');
    f.writeAsBytesSync(content);
    return f;
  }

  UploadManager managerWith({
    UploadClient client = const HttpUploadClient(),
    RetryPolicy retry = const ExponentialBackoffRetryPolicy(
        baseDelay: Duration(milliseconds: 10)),
    UploadRepository? repo,
  }) =>
      UploadManager(
        config: UploadConfig(
          client: client,
          repository: repo ?? repository,
          connectivityChecker: const AlwaysOnlineConnectivityChecker(),
          retryPolicy: retry,
          progressInterval: Duration.zero,
        ),
      );

  Future<UploadProgress> untilFinished(UploadTask t) async {
    if (t.status.isFinished) return t.progress;
    return t.progressStream
        .firstWhere((p) => p.status.isFinished)
        .timeout(const Duration(seconds: 20));
  }

  Future<void> untilPercent(UploadTask t, double percent) async {
    if (t.progress.percent >= percent) return;
    await t.progressStream
        .firstWhere((p) => p.percent >= percent)
        .timeout(const Duration(seconds: 15));
  }

  bool sameBytes(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  int indexOfSub(List<int> haystack, List<int> needle) {
    outer:
    for (var i = 0; i <= haystack.length - needle.length; i++) {
      for (var j = 0; j < needle.length; j++) {
        if (haystack[i + j] != needle[j]) continue outer;
      }
      return i;
    }
    return -1;
  }

  group('multipart', () {
    test('uploads a file with fields, exact Content-Length and progress',
        () async {
      final content = bytes(300 * 1024);
      final file = fileWith(content, 'avatar.png');
      final manager = managerWith();
      final task = await manager.createUpload(
        url: '${server.base}/multipart',
        filePath: file.path,
        contentType: 'image/png',
        headers: {'X-Api-Key': 'secret'},
        protocol: const MultipartUploadProtocol(
            fileFieldName: 'avatar', fields: {'userId': '42'}),
      );
      final events = <UploadProgress>[];
      task.progressStream.listen(events.add);

      await task.start();

      expect(task.status, UploadStatus.completed);
      expect(task.progress.percent, 100.0);
      expect(task.progress.sentBytes, content.length);
      expect(task.progress.response!.statusCode, 200);
      expect(task.progress.response!.body, contains('"ok":true'));

      final sent = server.simpleUploads.single;
      expect(sent.method, 'POST');
      expect(sent.headers['x-api-key'], 'secret');
      expect(sent.headers['content-type'], contains('multipart/form-data; boundary='));
      expect(int.parse(sent.headers['content-length']!), sent.body.length);
      expect(sent.headers['transfer-encoding'], isNull);
      final text = latin1.decode(sent.body);
      expect(text, contains('name="userId"'));
      expect(text, contains('name="avatar"; filename="avatar.png"'));
      expect(text, contains('Content-Type: image/png'));
      final at = indexOfSub(sent.body, content);
      expect(at, greaterThan(0));
      expect(sameBytes(sent.body.sublist(at, at + content.length), content), isTrue);

      // progress never goes backwards and ends at 100 %
      var last = -1;
      for (final e in events) {
        expect(e.sentBytes >= last, isTrue);
        last = e.sentBytes;
      }
      expect(events.first.status, UploadStatus.connecting);
      expect(events.any((e) => e.status == UploadStatus.uploading), isTrue);
      await manager.dispose();
    });

    test('an empty file uploads fine', () async {
      final file = fileWith(<int>[], 'empty.txt');
      final manager = managerWith();
      final task = await manager.createUpload(
          url: '${server.base}/multipart', filePath: file.path);
      await task.start();
      expect(task.status, UploadStatus.completed);
      expect(server.simpleUploads, hasLength(1));
      await manager.dispose();
    });

    test('speedLimit really slows the upload down', () async {
      final file = fileWith(bytes(400 * 1024));
      final manager = managerWith();
      final task = await manager.createUpload(
        url: '${server.base}/multipart',
        filePath: file.path,
        speedLimit: 200 * 1024, // 1 s burst, then 200 KB/s
      );
      final watch = Stopwatch()..start();
      await task.start();
      expect(task.status, UploadStatus.completed);
      expect(watch.elapsedMilliseconds, greaterThan(800));
      await manager.dispose();
    });

    test('pause then resume restarts from zero (canResume is false) and completes',
        () async {
      final content = bytes(600 * 1024);
      final file = fileWith(content);
      final manager = managerWith();
      final task = await manager.createUpload(
        url: '${server.base}/multipart',
        filePath: file.path,
        speedLimit: 300 * 1024,
      );
      expect(task.canResume, isFalse);
      final firstRun = task.start();
      await untilPercent(task, 40);
      await task.pause();
      await firstRun;
      expect(task.status, UploadStatus.paused);
      expect(server.simpleUploads, isEmpty);

      task.speedLimit = null;
      await task.resume();
      expect(task.status, UploadStatus.completed);
      expect(server.simpleUploads, hasLength(1));
      final body = server.simpleUploads.single.body;
      final at = indexOfSub(body, content);
      expect(at, greaterThan(0));
      await manager.dispose();
    });
  });

  group('raw', () {
    test('PUTs the bytes as the body', () async {
      final content = bytes(50 * 1024);
      final file = fileWith(content);
      final manager = managerWith();
      final task = await manager.createUpload(
        url: '${server.base}/raw',
        filePath: file.path,
        contentType: 'image/jpeg',
        headers: {'Authorization': 'Bearer t'},
        protocol: const RawUploadProtocol(),
      );
      await task.start();
      expect(task.status, UploadStatus.completed);
      final sent = server.simpleUploads.single;
      expect(sent.method, 'PUT');
      expect(sent.headers['content-type'], 'image/jpeg');
      expect(sent.headers['authorization'], 'Bearer t');
      expect(sameBytes(sent.body, content), isTrue);
      await manager.dispose();
    });
  });

  group('tus (resumable)', () {
    UploadManager tusManager({UploadClient client = const HttpUploadClient()}) =>
        managerWith(client: client);
    const tus = TusUploadProtocol(chunkSize: 128 * 1024);

    test('uploads in chunks with metadata', () async {
      final content = bytes(400 * 1024);
      final file = fileWith(content, 'movie.mp4');
      final manager = tusManager();
      final task = await manager.createUpload(
        url: '${server.base}/tus',
        filePath: file.path,
        contentType: 'video/mp4',
        protocol: tus,
      );
      expect(task.canResume, isTrue);
      await task.start();

      expect(task.status, UploadStatus.completed);
      expect(task.progress.percent, 100.0);
      final resource = server.resources.values.single;
      expect(sameBytes(resource.data, content), isTrue);
      expect(server.requests.where((r) => r.method == 'PATCH'), hasLength(4));
      expect(resource.metadata,
          contains('filename ${base64.encode(utf8.encode('movie.mp4'))}'));
      expect(resource.metadata,
          contains('filetype ${base64.encode(utf8.encode('video/mp4'))}'));
      expect(await repository.findAll(), isEmpty);
      await manager.dispose();
    });

    test('pause continues from the byte the server has — nothing is re-sent',
        () async {
      final content = bytes(1024 * 1024);
      final file = fileWith(content);
      final manager = tusManager();
      final task = await manager.createUpload(
        url: '${server.base}/tus',
        filePath: file.path,
        protocol: tus,
        speedLimit: 500 * 1024,
      );
      final firstRun = task.start();
      await untilPercent(task, 55);
      await task.pause();
      await firstRun;
      expect(task.status, UploadStatus.paused);
      final partial = server.resources.values.single.offset;
      expect(partial, greaterThan(0));
      expect(partial, lessThan(content.length));

      task.speedLimit = null;
      await task.resume();

      expect(task.status, UploadStatus.completed);
      expect(server.resources, hasLength(1)); // same upload resource
      expect(sameBytes(server.resources.values.single.data, content), isTrue);
      expect(server.patchBytesReceived, content.length); // no duplicate bytes
      await manager.dispose();
    });

    test('cancel deletes the server-side upload and the saved state', () async {
      final file = fileWith(bytes(1024 * 1024));
      final manager = tusManager();
      final task = await manager.createUpload(
        url: '${server.base}/tus',
        filePath: file.path,
        protocol: tus,
        speedLimit: 500 * 1024,
      );
      final run = task.start();
      await untilPercent(task, 40);
      await task.cancel();
      await run;
      expect(task.status, UploadStatus.canceled);
      expect(task.progress.sentBytes, 0);
      expect(server.deleted, 1);
      expect(server.resources, isEmpty);
      expect(await repository.findAll(), isEmpty);
      await manager.dispose();
    });

    test('a dropped connection is retried and continues from the server offset',
        () async {
      final content = bytes(600 * 1024);
      final file = fileWith(content);
      server.dropAfterBytes = 150 * 1024;
      final manager = tusManager();
      final task = await manager.createUpload(
        url: '${server.base}/tus',
        filePath: file.path,
        protocol: const TusUploadProtocol(chunkSize: 256 * 1024),
      );
      await task.start();
      expect(server.dropped, isTrue);
      expect(task.status, UploadStatus.completed);
      expect(server.resources, hasLength(1));
      expect(sameBytes(server.resources.values.single.data, content), isTrue);
      await manager.dispose();
    });

    test('survives an app restart: restorePersistedUploads + start', () async {
      final content = bytes(1024 * 1024);
      final file = fileWith(content);
      final first = tusManager();
      final task = await first.createUpload(
        url: '${server.base}/tus',
        filePath: file.path,
        id: 'video-1',
        protocol: tus,
        speedLimit: 500 * 1024,
      );
      final run = task.start();
      await untilPercent(task, 55);
      await task.pause();
      await run;
      await first.dispose(); // "app killed"

      final second = tusManager();
      final restored = await second.restorePersistedUploads(
        rebuild: (r) => UploadRequest(
            url: r.url, filePath: r.filePath, id: r.id, protocol: tus),
      );
      expect(restored, hasLength(1));
      final again = restored.single;
      expect(again.id, 'video-1');
      expect(again.status, UploadStatus.paused);
      expect(again.progress.sentBytes, greaterThan(0));
      expect(second.taskById('video-1'), same(again));

      await again.start();
      expect(again.status, UploadStatus.completed);
      expect(server.resources, hasLength(1));
      expect(sameBytes(server.resources.values.single.data, content), isTrue);
      await second.dispose();
    });

    test('a file that changed while paused is uploaded fresh, not glued on',
        () async {
      final oldContent = bytes(1024 * 1024, 0);
      final newContent = bytes(1024 * 1024, 99);
      final file = fileWith(oldContent);
      final manager = tusManager();
      final task = await manager.createUpload(
        url: '${server.base}/tus',
        filePath: file.path,
        protocol: tus,
        speedLimit: 500 * 1024,
      );
      final run = task.start();
      await untilPercent(task, 55);
      await task.pause();
      await run;

      file.writeAsBytesSync(newContent);
      file.setLastModifiedSync(DateTime.now().add(const Duration(minutes: 5)));
      task.speedLimit = null;
      await task.resume();

      expect(task.status, UploadStatus.completed);
      expect(server.deleted, 1); // the stale partial upload was dropped
      expect(server.resources, hasLength(1));
      expect(sameBytes(server.resources.values.single.data, newContent), isTrue);
      await manager.dispose();
    });

    test('an empty file completes via the create request alone', () async {
      final file = fileWith(<int>[], 'empty.bin');
      final manager = tusManager();
      final task = await manager.createUpload(
          url: '${server.base}/tus', filePath: file.path, protocol: tus);
      await task.start();
      expect(task.status, UploadStatus.completed);
      expect(server.resources.values.single.data, isEmpty);
      await manager.dispose();
    });
  });

  group('robustness', () {
    for (final protocol in <UploadProtocol>[
      const MultipartUploadProtocol(),
      const TusUploadProtocol(chunkSize: 64 * 1024),
    ]) {
      test('pause() + start() while still connecting never double-uploads '
          '(${protocol.runtimeType})', () async {
        final content = bytes(200 * 1024);
        final file = fileWith(content);
        final inner = DelayedUploadClient(
            const HttpUploadClient(), const Duration(milliseconds: 250));
        final manager = managerWith(client: inner);
        final path = protocol is TusUploadProtocol ? '/tus' : '/multipart';
        final task = await manager.createUpload(
            url: '${server.base}$path',
            filePath: file.path,
            protocol: protocol);
        final first = task.start();
        await Future<void>.delayed(const Duration(milliseconds: 60));
        await task.pause();
        final second = task.start();
        await Future.wait([first, second]);
        await untilFinished(task);

        expect(task.status, UploadStatus.completed);
        if (protocol is TusUploadProtocol) {
          expect(server.resources, hasLength(1));
          expect(sameBytes(server.resources.values.single.data, content), isTrue);
        } else {
          expect(server.simpleUploads, hasLength(1));
        }
        await manager.dispose();
      });
    }

    test('a dropped multipart connection restarts the upload and completes',
        () async {
      final content = bytes(300 * 1024);
      final file = fileWith(content);
      server.dropAfterBytes = 100 * 1024;
      final manager = managerWith();
      final task = await manager.createUpload(
          url: '${server.base}/multipart', filePath: file.path);
      await task.start();
      expect(server.dropped, isTrue);
      expect(task.status, UploadStatus.completed);
      expect(server.simpleUploads, hasLength(1));
      await manager.dispose();
    });

    test('a 503 is retried, then the upload succeeds', () async {
      final file = fileWith(bytes(10 * 1024));
      server.failNext.add(503);
      final manager = managerWith();
      final task = await manager.createUpload(
          url: '${server.base}/multipart', filePath: file.path);
      await task.start();
      expect(task.status, UploadStatus.completed);
      expect(server.requests, hasLength(2));
      await manager.dispose();
    });

    test('a 413 fails at once — client errors are not retried', () async {
      final file = fileWith(bytes(10 * 1024));
      server.alwaysStatus = 413;
      final manager = managerWith();
      final task = await manager.createUpload(
          url: '${server.base}/multipart', filePath: file.path);
      await task.start();
      expect(task.status, UploadStatus.failed);
      expect(task.progress.error, isA<ServerException>());
      expect((task.progress.error! as ServerException).statusCode, 413);
      expect(server.requests, hasLength(1));
      await manager.dispose();
    });

    test('a missing file fails with UploadSourceException, no request sent',
        () async {
      final manager = managerWith();
      final task = await manager.createUpload(
          url: '${server.base}/multipart',
          filePath: '${tempDir.path}/nope.bin');
      await task.start();
      expect(task.status, UploadStatus.failed);
      expect(task.progress.error, isA<UploadSourceException>());
      expect(server.requests, isEmpty);
      await manager.dispose();
    });

    test('a failed upload can be started again', () async {
      final file = fileWith(bytes(10 * 1024));
      server.alwaysStatus = 400;
      final manager = managerWith();
      final task = await manager.createUpload(
          url: '${server.base}/multipart', filePath: file.path);
      await task.start();
      expect(task.status, UploadStatus.failed);
      server.alwaysStatus = null;
      await task.start();
      expect(task.status, UploadStatus.completed);
      expect(task.progress.error, isNull);
      await manager.dispose();
    });

    test('offline fails with NoConnectionException unless waitForConnection',
        () async {
      final file = fileWith(bytes(1024));
      final manager = UploadManager(
        config: UploadConfig(
          repository: repository,
          connectivityChecker: const _Offline(),
        ),
      );
      final task = await manager.createUpload(
          url: '${server.base}/multipart', filePath: file.path);
      await task.start();
      expect(task.status, UploadStatus.failed);
      expect(task.progress.error, isA<NoConnectionException>());
      await manager.dispose();
    });
  });

  group('manager', () {
    test('taskById, duplicate ids and disposed tasks', () async {
      final file = fileWith(bytes(1024));
      final manager = managerWith();
      final a = await manager.createUpload(
          url: '${server.base}/multipart', filePath: file.path, id: 'a');
      final b = await manager.createUpload(
          url: '${server.base}/multipart', filePath: file.path);
      expect(a.id, 'a');
      expect(manager.taskById('a'), same(a));
      expect(manager.taskById(b.request.key), same(b));
      await expectLater(
        manager.createUpload(
            url: '${server.base}/multipart', filePath: file.path, id: 'a'),
        throwsArgumentError,
      );
      await manager.remove(a);
      expect(a.start, throwsA(isA<DisposedTaskException>()));
      await manager.dispose();
    });

    test('cancelAll leaves a completed upload alone', () async {
      final file = fileWith(bytes(1024));
      final manager = managerWith();
      final task = await manager.createUpload(
          url: '${server.base}/multipart', filePath: file.path);
      await task.start();
      await manager.cancelAll();
      expect(task.status, UploadStatus.completed);
      await manager.dispose();
    });
  });
}

class _Offline extends ConnectivityChecker {
  const _Offline();
  @override
  Future<bool> hasConnection() async => false;
}
