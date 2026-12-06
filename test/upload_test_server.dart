import 'dart:async';
import 'dart:io';

/// A tiny in-process HTTP server for upload tests: a multipart/raw sink and a
/// minimal tus 1.0.0 implementation (create / HEAD / PATCH / DELETE with
/// upload locking), with switches to inject failures.
class UploadTestServer {
  UploadTestServer._(this._server);

  static Future<UploadTestServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final instance = UploadTestServer._(server);
    server.listen(instance._handle);
    return instance;
  }

  final HttpServer _server;
  String get base => 'http://127.0.0.1:${_server.port}';

  /// Pause after each received body chunk (slows the client down).
  Duration readDelay = Duration.zero;

  /// Kill the connection once, after this many body bytes of one request.
  int? dropAfterBytes;
  bool dropped = false;

  /// Answer the next requests with these status codes (consumed in order).
  final List<int> failNext = [];

  /// Answer every upload request with this status code.
  int? alwaysStatus;

  final List<RecordedRequest> requests = [];
  final List<SimpleUpload> simpleUploads = [];
  final Map<String, TusResource> resources = {};
  int deleted = 0;
  int patchBytesReceived = 0;

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest req) async {
    final headers = <String, String>{};
    req.headers.forEach((n, v) => headers[n.toLowerCase()] = v.join(','));
    requests.add(RecordedRequest(req.method, req.uri.path, headers));
    try {
      if (failNext.isNotEmpty) {
        final code = failNext.removeAt(0);
        await req.drain<void>();
        req.response.statusCode = code;
        await req.response.close();
        return;
      }
      final path = req.uri.path;
      final isUpload = path == '/multipart' || path == '/raw' || path == '/tus';
      if (alwaysStatus != null && isUpload) {
        await req.drain<void>();
        req.response.statusCode = alwaysStatus!;
        await req.response.close();
        return;
      }
      if (path == '/multipart' || path == '/raw') {
        await _simple(req, headers);
      } else if (path == '/tus' && req.method == 'POST') {
        await _tusCreate(req, headers);
      } else if (path.startsWith('/tus/files/')) {
        await _tusResource(req, headers);
      } else {
        req.response.statusCode = 404;
        await req.response.close();
      }
    } on Object {
      // The client went away mid-request — nothing to answer.
    }
  }

  bool _shouldDrop(int received) {
    final limit = dropAfterBytes;
    if (limit == null || received < limit) return false;
    dropAfterBytes = null;
    dropped = true;
    return true;
  }

  Future<void> _drop(HttpRequest req) async {
    final socket = await req.response.detachSocket(writeHeaders: false);
    socket.destroy();
  }

  Future<void> _simple(HttpRequest req, Map<String, String> headers) async {
    final body = <int>[];
    await for (final chunk in req) {
      body.addAll(chunk);
      if (_shouldDrop(body.length)) {
        await _drop(req);
        return;
      }
      if (readDelay > Duration.zero) await Future<void>.delayed(readDelay);
    }
    simpleUploads.add(SimpleUpload(req.method, req.uri.path, headers, body));
    req.response
      ..statusCode = 200
      ..headers.contentType = ContentType.json
      ..write('{"ok":true,"bytes":${body.length}}');
    await req.response.close();
  }

  Future<void> _tusCreate(HttpRequest req, Map<String, String> headers) async {
    await req.drain<void>();
    final length = int.tryParse(headers['upload-length'] ?? '');
    if (length == null) {
      req.response.statusCode = 400;
      await req.response.close();
      return;
    }
    final id = 'u${resources.length + deleted + 1}';
    resources[id] = TusResource(id, length, headers['upload-metadata'] ?? '');
    req.response
      ..statusCode = 201
      ..headers.set('Location', '/tus/files/$id')
      ..headers.set('Tus-Resumable', '1.0.0')
      ..contentLength = 0;
    await req.response.close();
  }

  Future<void> _tusResource(HttpRequest req, Map<String, String> headers) async {
    final id = req.uri.pathSegments.last;
    final resource = resources[id];
    final res = req.response;
    if (resource == null) {
      await req.drain<void>();
      res.statusCode = 404;
      await res.close();
      return;
    }
    switch (req.method) {
      case 'HEAD':
        if (resource.locked) {
          res.statusCode = 423;
        } else {
          res
            ..statusCode = 200
            ..headers.set('Upload-Offset', '${resource.offset}')
            ..headers.set('Upload-Length', '${resource.length}');
        }
        res.contentLength = 0;
        await res.close();
      case 'DELETE':
        resources.remove(id);
        deleted++;
        res
          ..statusCode = 204
          ..contentLength = 0;
        await res.close();
      case 'PATCH':
        if (resource.locked) {
          res
            ..statusCode = 423
            ..contentLength = 0;
          await res.close();
          return;
        }
        if (headers['upload-offset'] != '${resource.offset}') {
          await req.drain<void>();
          res
            ..statusCode = 409
            ..contentLength = 0;
          await res.close();
          return;
        }
        resource.locked = true;
        var received = 0;
        try {
          await for (final chunk in req) {
            resource.data.addAll(chunk);
            patchBytesReceived += chunk.length;
            received += chunk.length;
            if (_shouldDrop(received)) {
              await _drop(req);
              return;
            }
            if (readDelay > Duration.zero) await Future<void>.delayed(readDelay);
          }
        } finally {
          resource.locked = false;
        }
        res
          ..statusCode = 204
          ..headers.set('Upload-Offset', '${resource.offset}')
          ..contentLength = 0;
        await res.close();
      default:
        res.statusCode = 405;
        await res.close();
    }
  }
}

class RecordedRequest {
  RecordedRequest(this.method, this.path, this.headers);
  final String method;
  final String path;
  final Map<String, String> headers;
}

class SimpleUpload {
  SimpleUpload(this.method, this.path, this.headers, this.body);
  final String method;
  final String path;
  final Map<String, String> headers;
  final List<int> body;
}

class TusResource {
  TusResource(this.id, this.length, this.metadata);
  final String id;
  final int length;
  final String metadata;
  final List<int> data = [];
  bool locked = false;
  int get offset => data.length;
}
