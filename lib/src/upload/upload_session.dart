import '../core/exceptions.dart';
import '../network/http_download_client.dart' show parseRetryAfter;
import 'upload_client.dart';
import 'upload_record.dart';
import 'upload_request.dart';

/// Thrown inside a protocol when the task was paused / canceled / disposed
/// while a request was in flight. Protocols just let it propagate.
class UploadStoppedException implements Exception {
  const UploadStoppedException();
  @override
  String toString() => 'UploadStoppedException';
}

/// What an [UploadProtocol] can do while it runs. Implemented by the task;
/// handed to [UploadProtocol.run].
abstract class UploadSession {
  /// What is being uploaded.
  UploadRequest get request;

  /// Name sent to the server (request override or the file's base name).
  String get fileName;

  /// Size of the local file in bytes.
  int get fileLength;

  /// `true` once the task was paused, canceled or disposed.
  bool get isStopped;

  /// State saved by an earlier attempt / session (resumable protocols only).
  UploadRecord? get savedState;

  /// Persists [remoteUrl] / [offset] so the upload can continue after an app
  /// restart.
  Future<void> saveState({String? remoteUrl, required int offset});

  /// Sets the absolute number of file bytes the server is known to have.
  /// Call before streaming from a new offset.
  void setSent(int bytes);

  /// Streams bytes `[start, end)` of the file. Counts them as sent, applies
  /// the speed limit, and stops when the task is stopped.
  Stream<List<int>> fileStream(int start, int end);

  /// Sends a request. Throws [UploadStoppedException] if the task was
  /// stopped meanwhile.
  Future<UploadResponse> send(UploadHttpRequest request);

  /// Sends a small request on behalf of the task even while stopping
  /// (used for best-effort cleanup).
  UploadClient get client;
}

/// Throws a [ServerException] unless [response] is 2xx.
void ensureSuccess(UploadResponse response) {
  if (response.isSuccess) return;
  throw ServerException(
    response.statusCode,
    retryAfter: parseRetryAfter(response.headers['retry-after']),
  );
}
