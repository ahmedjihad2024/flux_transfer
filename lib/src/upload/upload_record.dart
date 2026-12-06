import 'package:meta/meta.dart';

/// Persisted state of a resumable upload, used to continue it after an app
/// restart. Only protocols with `supportsResume == true` are persisted.
@immutable
class UploadRecord {
  const UploadRecord({
    required this.key,
    required this.url,
    required this.filePath,
    required this.totalBytes,
    required this.fileModifiedMs,
    required this.createdAt,
    this.id,
    this.remoteUrl,
    this.offset = 0,
  });

  factory UploadRecord.fromJson(Map<String, Object?> json) => UploadRecord(
        key: json['key']! as String,
        url: json['url']! as String,
        filePath: json['filePath']! as String,
        totalBytes: json['totalBytes']! as int,
        fileModifiedMs: json['fileModifiedMs']! as int,
        createdAt:
            DateTime.fromMillisecondsSinceEpoch(json['createdAt']! as int),
        id: json['id'],
        remoteUrl: json['remoteUrl'] as String?,
        offset: (json['offset'] as int?) ?? 0,
      );

  /// Unique storage key — see [UploadRequest.key].
  final String key;

  /// The endpoint the upload was created against.
  final String url;

  /// The local file being uploaded.
  final String filePath;

  /// File size when the upload started — used to detect a changed file.
  final int totalBytes;

  /// File modification time when the upload started (ms since epoch).
  final int fileModifiedMs;

  final DateTime createdAt;

  /// Caller-supplied id (`String`, `int`, `double` or `bool` survive a
  /// restart).
  final Object? id;

  /// Server-side upload resource (e.g. the tus upload URL).
  final String? remoteUrl;

  /// Last server-confirmed offset (informational; the server is asked again
  /// on resume).
  final int offset;

  UploadRecord copyWith({String? remoteUrl, int? offset}) => UploadRecord(
        key: key,
        url: url,
        filePath: filePath,
        totalBytes: totalBytes,
        fileModifiedMs: fileModifiedMs,
        createdAt: createdAt,
        id: id,
        remoteUrl: remoteUrl ?? this.remoteUrl,
        offset: offset ?? this.offset,
      );

  Map<String, Object?> toJson() => {
        'key': key,
        'url': url,
        'filePath': filePath,
        'totalBytes': totalBytes,
        'fileModifiedMs': fileModifiedMs,
        'createdAt': createdAt.millisecondsSinceEpoch,
        if (id is String || id is int || id is double || id is bool) 'id': id,
        if (remoteUrl != null) 'remoteUrl': remoteUrl,
        'offset': offset,
      };

  @override
  String toString() =>
      'UploadRecord(key: $key, offset: $offset/$totalBytes, remote: $remoteUrl)';
}
