import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../core/exceptions.dart';
import 'upload_client.dart';
import 'upload_protocol.dart';
import 'upload_record.dart';
import 'upload_request.dart';
import 'upload_session.dart';

/// Resumable uploads with the open [tus 1.0.0](https://tus.io) protocol.
///
/// The file is sent in `PATCH` chunks; after a pause, a dropped connection
/// or an app restart the client asks the server how many bytes it has
/// (`HEAD` → `Upload-Offset`) and continues from there. Needs a tus-capable
/// server (tusd, Supabase Storage, Cloudflare Stream, Vimeo, Uppy
/// Companion, …).
class TusUploadProtocol extends UploadProtocol {
  const TusUploadProtocol({
    this.chunkSize = 5 * 1024 * 1024,
    this.metadata = const {},
    this.creationQueryParameters = const {},
    this.creationHeaders = const {},
  }) : assert(chunkSize > 0, 'chunkSize must be > 0');

  /// Bytes per `PATCH` request. Smaller chunks confirm progress more often;
  /// larger ones need fewer round trips. Some servers require a specific
  /// size (Supabase Storage: 6 MB).
  final int chunkSize;

  /// Extra `Upload-Metadata` entries (`filename` and `filetype` are added
  /// automatically).
  final Map<String, String> metadata;

  /// Optional service-specific query parameters added only to the initial
  /// `POST` request. Use this for APIs that associate an upload with a parent
  /// resource, for example `{'horseId': '123'}`. The parameter map is merged
  /// with any query parameters already present in the creation URL.
  ///
  /// These parameters are an application-specific convention; tus itself
  /// does not assign them meaning. For a portable association, use
  /// [metadata] and have the server read `Upload-Metadata`.
  final Map<String, String> creationQueryParameters;

  /// Additional headers sent only to the initial `POST` request. Common
  /// headers such as authorization should usually be set on
  /// [UploadRequest.headers], so they also reach `HEAD`, `PATCH`, and
  /// `DELETE` requests.
  final Map<String, String> creationHeaders;

  static const String _version = '1.0.0';

  @override
  bool get supportsResume => true;

  @override
  Future<UploadResponse> run(UploadSession session) async {
    final total = session.fileLength;
    var remoteUrl = session.savedState?.remoteUrl;
    var offset = 0;
    UploadResponse? last;

    if (remoteUrl != null) {
      final known = await _serverOffset(session, remoteUrl);
      if (known == null) {
        remoteUrl = null; // expired / deleted on the server — start over
      } else {
        offset = known;
      }
    }
    if (remoteUrl == null) {
      remoteUrl = await _create(session);
      offset = 0;
      await session.saveState(remoteUrl: remoteUrl, offset: 0);
    }
    session.setSent(offset);

    var emptyFile = total == 0;
    while (offset < total || emptyFile) {
      emptyFile = false;
      if (total == 0) break; // creating a zero-length upload completes it
      final end = min(offset + chunkSize, total);
      final response = await session.send(UploadHttpRequest(
        method: 'PATCH',
        url: remoteUrl!,
        headers: {
          ...session.request.headers,
          'Tus-Resumable': _version,
          'Upload-Offset': '$offset',
          'Content-Type': 'application/offset+octet-stream',
        },
        contentLength: end - offset,
        body: session.fileStream(offset, end),
      ));

      if (response.statusCode == 409) {
        // Offset mismatch: the server has a different idea — ask it.
        final known = await _serverOffset(session, remoteUrl);
        if (known == null) throw const ServerException(404);
        offset = known;
        session.setSent(offset);
        continue;
      }
      if (response.statusCode == 404 || response.statusCode == 410) {
        remoteUrl = await _create(session);
        offset = 0;
        await session.saveState(remoteUrl: remoteUrl, offset: 0);
        session.setSent(0);
        continue;
      }
      ensureSuccess(response);
      last = response;
      final confirmed = int.tryParse(response.headers['upload-offset'] ?? '');
      if (confirmed == null) {
        throw const ServerException(502,
            cause: 'tus server did not send Upload-Offset');
      }
      offset = confirmed;
      session.setSent(offset);
      await session.saveState(remoteUrl: remoteUrl, offset: offset);
    }
    return last ?? UploadResponse(statusCode: 204, bodyBytes: Uint8List(0));
  }

  @override
  Future<void> discard(
      UploadClient client, UploadRequest request, UploadRecord record) async {
    final remote = record.remoteUrl;
    if (remote == null) return;
    try {
      await client
          .send(UploadHttpRequest(
            method: 'DELETE',
            url: remote,
            headers: {...request.headers, 'Tus-Resumable': _version},
            contentLength: 0,
            body: const Stream<List<int>>.empty(),
          ))
          .response
          .timeout(const Duration(seconds: 5));
    } on Object {
      // Best effort — the server expires abandoned uploads on its own.
    }
  }

  Future<String> _create(UploadSession session) async {
    final response = await session.send(UploadHttpRequest(
      method: 'POST',
      url: _creationUrl(session.request.url),
      headers: {
        ...session.request.headers,
        ...creationHeaders,
        'Tus-Resumable': _version,
        'Upload-Length': '${session.fileLength}',
        'Upload-Metadata': _metadata(session),
      },
      contentLength: 0,
      body: const Stream<List<int>>.empty(),
    ));
    ensureSuccess(response);
    final location = response.headers['location'];
    if (location == null || location.isEmpty) {
      throw const ServerException(502,
          cause: 'tus server did not send a Location header');
    }
    return Uri.parse(session.request.url).resolve(location).toString();
  }

  String _creationUrl(String url) {
    if (creationQueryParameters.isEmpty) return url;
    final uri = Uri.parse(url);
    return uri
        .replace(queryParameters: {
          ...uri.queryParameters,
          ...creationQueryParameters,
        })
        .toString();
  }

  /// The server's byte count, or `null` when the upload no longer exists.
  /// A just-aborted `PATCH` may still hold a lock on the server for a moment
  /// (HTTP 423) — retry shortly.
  Future<int?> _serverOffset(UploadSession session, String remoteUrl) async {
    for (var attempt = 0;; attempt++) {
      final response = await session.send(UploadHttpRequest(
        method: 'HEAD',
        url: remoteUrl,
        headers: {...session.request.headers, 'Tus-Resumable': _version},
        contentLength: 0,
        body: const Stream<List<int>>.empty(),
      ));
      if (response.statusCode == 404 || response.statusCode == 410) return null;
      if (response.statusCode == 423 && attempt < 5) {
        await Future<void>.delayed(Duration(milliseconds: 200 * (attempt + 1)));
        continue;
      }
      ensureSuccess(response);
      final offset = int.tryParse(response.headers['upload-offset'] ?? '');
      if (offset == null) {
        throw const ServerException(502,
            cause: 'tus server did not send Upload-Offset');
      }
      return offset;
    }
  }

  String _metadata(UploadSession session) {
    final entries = <String, String>{
      'filename': session.fileName,
      if (session.request.contentType != null)
        'filetype': session.request.contentType!,
      ...metadata,
    };
    return entries.entries
        .map((e) => e.value.isEmpty
            ? e.key
            : '${e.key} ${base64.encode(utf8.encode(e.value))}')
        .join(',');
  }

}
