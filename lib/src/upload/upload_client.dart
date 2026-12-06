import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

/// One HTTP request issued by an upload protocol.
class UploadHttpRequest {
  const UploadHttpRequest({
    required this.method,
    required this.url,
    required this.body,
    this.headers = const {},
    this.contentLength,
  });

  final String method;
  final String url;
  final Map<String, String> headers;

  /// Exact number of body bytes, when known. Always set by the built-in
  /// protocols so servers never see `Transfer-Encoding: chunked`.
  final int? contentLength;

  /// The request body. Pulled lazily, so a slow network slows the source
  /// down (back-pressure) instead of buffering the whole file in memory.
  final Stream<List<int>> body;
}

/// The server's answer to an [UploadHttpRequest].
@immutable
class UploadResponse {
  const UploadResponse({
    required this.statusCode,
    this.headers = const {},
    required this.bodyBytes,
  });

  final int statusCode;

  /// Response headers with lower-case names.
  final Map<String, String> headers;

  /// Raw response body.
  final Uint8List bodyBytes;

  /// The body decoded as UTF-8 (malformed bytes are replaced).
  String get body => utf8.decode(bodyBytes, allowMalformed: true);

  /// Whether [statusCode] is 2xx.
  bool get isSuccess => statusCode >= 200 && statusCode < 300;

  @override
  String toString() => 'UploadResponse($statusCode, ${bodyBytes.length} bytes)';
}

/// A request in flight: await [response], or [abort] it.
abstract class UploadCall {
  Future<UploadResponse> get response;

  /// Tears the connection down. [response] then completes with an error.
  Future<void> abort();
}

/// Strategy for sending requests. The default is [HttpUploadClient]; provide
/// your own to use Dio, add a proxy, or fake the network in tests.
abstract class UploadClient {
  const UploadClient();

  UploadCall send(UploadHttpRequest request);
}

/// Thrown by [UploadCall.response] after [UploadCall.abort].
class UploadAbortedException implements Exception {
  const UploadAbortedException();
  @override
  String toString() => 'UploadAbortedException: the request was aborted.';
}

/// Default [UploadClient] backed by `package:http`.
class HttpUploadClient extends UploadClient {
  const HttpUploadClient();

  @override
  UploadCall send(UploadHttpRequest request) => _HttpUploadCall(request);
}

class _HttpUploadCall implements UploadCall {
  _HttpUploadCall(UploadHttpRequest request) {
    final client = _client = http.Client();
    final httpRequest = http.StreamedRequest(request.method, Uri.parse(request.url))
      ..headers.addAll(request.headers);
    final length = request.contentLength;
    if (length != null) httpRequest.contentLength = length;
    unawaited(_feed(httpRequest, request.body));
    response = Future.any<UploadResponse>([
      _send(client, httpRequest),
      _aborted.future,
    ]);
  }

  late final http.Client _client;
  final Completer<UploadResponse> _aborted = Completer<UploadResponse>();

  @override
  late final Future<UploadResponse> response;

  /// `sink.addStream` honors back-pressure: the source is only pulled while
  /// the HTTP layer is draining the socket.
  Future<void> _feed(
      http.StreamedRequest request, Stream<List<int>> body) async {
    try {
      await request.sink.addStream(body);
    } finally {
      try {
        await request.sink.close();
      } on Object {
        // The request was already torn down (abort / network failure).
      }
    }
  }

  Future<UploadResponse> _send(
      http.Client client, http.StreamedRequest request) async {
    try {
      final streamed = await client.send(request);
      final builder = BytesBuilder(copy: false);
      await for (final chunk in streamed.stream) {
        builder.add(chunk);
      }
      return UploadResponse(
        statusCode: streamed.statusCode,
        headers: {
          for (final e in streamed.headers.entries) e.key.toLowerCase(): e.value,
        },
        bodyBytes: builder.takeBytes(),
      );
    } finally {
      client.close();
    }
  }

  @override
  Future<void> abort() async {
    if (!_aborted.isCompleted) {
      // Keep the error from becoming "unhandled" when nobody awaits it.
      unawaited(_aborted.future.then<void>((_) {}, onError: (Object _) {}));
      _aborted.completeError(const UploadAbortedException());
    }
    _client.close();
  }
}
