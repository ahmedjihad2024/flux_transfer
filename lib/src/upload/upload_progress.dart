import 'package:meta/meta.dart';

import '../utils/byte_format.dart';
import 'upload_client.dart';
import 'upload_status.dart';

/// An immutable snapshot of an upload at a point in time — the upload twin
/// of `DownloadProgress`.
@immutable
class UploadProgress {
  const UploadProgress({
    required this.status,
    required this.sentBytes,
    required this.totalBytes,
    this.bytesPerSecond,
    this.error,
    this.response,
  });

  const UploadProgress.initial()
      : this(status: UploadStatus.idle, sentBytes: 0, totalBytes: 0);

  final UploadStatus status;

  /// File bytes handed to the network so far. This can run slightly ahead of
  /// what the server has stored (by the OS send buffer); a resumable
  /// protocol corrects it to the server-confirmed value after every chunk.
  final int sentBytes;

  /// Size of the file. `0` until the upload started.
  final int totalBytes;

  /// Current upload speed; `null` when not actively uploading.
  final double? bytesPerSecond;

  /// The error that moved the task to [UploadStatus.failed].
  final Object? error;

  /// The server's final answer — set when [status] is
  /// [UploadStatus.completed] (read the new file's URL / id from its body).
  final UploadResponse? response;

  /// Completion percentage in `0.0 .. 100.0`.
  double get percent {
    if (totalBytes <= 0) return 0;
    return double.parse(
        (sentBytes * 100 / totalBytes).clamp(0, 100).toStringAsFixed(2));
  }

  ByteFormat get readableSent => sentBytes.readableSize;
  ByteFormat get readableTotal => totalBytes.readableSize;
  ByteFormat? get readableSpeed => bytesPerSecond?.readableSpeed;

  static const Object _unset = Object();

  UploadProgress copyWith({
    UploadStatus? status,
    int? sentBytes,
    int? totalBytes,
    Object? bytesPerSecond = _unset,
    Object? error = _unset,
    Object? response = _unset,
  }) =>
      UploadProgress(
        status: status ?? this.status,
        sentBytes: sentBytes ?? this.sentBytes,
        totalBytes: totalBytes ?? this.totalBytes,
        bytesPerSecond: identical(bytesPerSecond, _unset)
            ? this.bytesPerSecond
            : bytesPerSecond as double?,
        error: identical(error, _unset) ? this.error : error,
        response: identical(response, _unset)
            ? this.response
            : response as UploadResponse?,
      );

  @override
  String toString() =>
      'UploadProgress(status: ${status.name}, $readableSent / $readableTotal, '
      '$percent%${readableSpeed != null ? ', $readableSpeed' : ''})';
}
