import 'package:meta/meta.dart';

import 'upload_protocol.dart';

/// An immutable description of *what* to upload and *where* to send it.
@immutable
class UploadRequest {
  const UploadRequest({
    required this.url,
    required this.filePath,
    this.id,
    this.fileName,
    this.contentType,
    this.headers = const {},
    this.protocol = const MultipartUploadProtocol(),
  });

  /// Where the file is sent. For [TusUploadProtocol] this is the tus
  /// creation endpoint.
  final String url;

  /// The local file to upload.
  final String filePath;

  /// Optional caller-supplied identifier for [UploadManager.taskById] and
  /// for telling apart uploads of the same file to the same URL.
  final Object? id;

  /// Name sent to the server. Defaults to the file's own name.
  final String? fileName;

  /// MIME type of the file (e.g. `image/png`). Defaults to
  /// `application/octet-stream`.
  final String? contentType;

  /// Extra HTTP headers (authorization, API keys, …) sent with every request.
  /// They are never persisted.
  final Map<String, String> headers;

  /// How the file is transferred. Default: [MultipartUploadProtocol].
  final UploadProtocol protocol;

  /// Storage key of this upload's persisted state: the [id] when given,
  /// otherwise `url|filePath`.
  String get key => id?.toString() ?? '$url|$filePath';

  UploadRequest copyWith({
    String? url,
    String? filePath,
    Object? id,
    String? fileName,
    String? contentType,
    Map<String, String>? headers,
    UploadProtocol? protocol,
  }) =>
      UploadRequest(
        url: url ?? this.url,
        filePath: filePath ?? this.filePath,
        id: id ?? this.id,
        fileName: fileName ?? this.fileName,
        contentType: contentType ?? this.contentType,
        headers: headers ?? this.headers,
        protocol: protocol ?? this.protocol,
      );

  @override
  String toString() => 'UploadRequest(url: $url, file: $filePath'
      '${id != null ? ', id: $id' : ''})';
}
