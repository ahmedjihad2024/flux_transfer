import 'dart:convert';
import 'dart:math';

import 'upload_client.dart';
import 'upload_record.dart';
import 'upload_request.dart';
import 'upload_session.dart';

/// How a file travels to the server. Implement it to support another API;
/// the task handles progress, speed limit, pause / cancel, retries and
/// persistence around it.
abstract class UploadProtocol {
  const UploadProtocol();

  /// Whether an interrupted upload can continue from the byte the server
  /// already has. When `false`, pause / network loss restarts from zero.
  bool get supportsResume;

  /// Performs (or continues) the upload and returns the server's final
  /// response. Must be safe to call again after a failure.
  Future<UploadResponse> run(UploadSession session);

  /// Best-effort cleanup on the server when the user cancels (e.g. tus
  /// `DELETE`). Errors must not escape.
  Future<void> discard(
          UploadClient client, UploadRequest request, UploadRecord record) async {}
}

/// `multipart/form-data` POST — what most web APIs and form handlers expect.
///
/// One request carries the whole file, so pausing (or losing the connection)
/// restarts the upload from zero: [supportsResume] is `false`.
class MultipartUploadProtocol extends UploadProtocol {
  const MultipartUploadProtocol({
    this.method = 'POST',
    this.fileFieldName = 'file',
    this.fields = const {},
  });

  final String method;

  /// Form field name of the file part.
  final String fileFieldName;

  /// Extra text fields sent before the file.
  final Map<String, String> fields;

  @override
  bool get supportsResume => false;

  @override
  Future<UploadResponse> run(UploadSession session) async {
    final boundary = '----nice-uploader-${_randomToken()}';
    final head = utf8.encode([
      for (final e in fields.entries)
        '--$boundary\r\n'
            'Content-Disposition: form-data; name="${_escape(e.key)}"\r\n\r\n'
            '${e.value}\r\n',
      '--$boundary\r\n'
          'Content-Disposition: form-data; name="${_escape(fileFieldName)}"; '
          'filename="${_escape(session.fileName)}"\r\n'
          'Content-Type: ${session.request.contentType ?? 'application/octet-stream'}'
          '\r\n\r\n',
    ].join());
    final tail = utf8.encode('\r\n--$boundary--\r\n');
    final length = session.fileLength;

    session.setSent(0);
    Stream<List<int>> body() async* {
      yield head;
      yield* session.fileStream(0, length);
      yield tail;
    }

    final response = await session.send(UploadHttpRequest(
      method: method,
      url: session.request.url,
      headers: {
        ...session.request.headers,
        'Content-Type': 'multipart/form-data; boundary=$boundary',
      },
      contentLength: head.length + length + tail.length,
      body: body(),
    ));
    ensureSuccess(response);
    return response;
  }

  static String _escape(String v) => v
      .replaceAll('"', '%22')
      .replaceAll('\r', '%0D')
      .replaceAll('\n', '%0A');

  static String _randomToken() {
    final r = Random();
    return List.generate(16, (_) => r.nextInt(16).toRadixString(16)).join();
  }
}

/// The file's bytes as the raw request body (usually `PUT`) — what pre-signed
/// storage URLs (S3, GCS, Supabase signed upload URLs, …) expect.
///
/// Like [MultipartUploadProtocol] this is a single request: [supportsResume]
/// is `false`.
class RawUploadProtocol extends UploadProtocol {
  const RawUploadProtocol({this.method = 'PUT'});

  final String method;

  @override
  bool get supportsResume => false;

  @override
  Future<UploadResponse> run(UploadSession session) async {
    final length = session.fileLength;
    session.setSent(0);
    final response = await session.send(UploadHttpRequest(
      method: method,
      url: session.request.url,
      headers: {
        'Content-Type': session.request.contentType ?? 'application/octet-stream',
        ...session.request.headers,
      },
      contentLength: length,
      body: session.fileStream(0, length),
    ));
    ensureSuccess(response);
    return response;
  }
}
