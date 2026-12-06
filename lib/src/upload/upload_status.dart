/// The lifecycle state of an upload.
enum UploadStatus {
  /// Created but never started.
  idle,

  /// Checking connectivity / opening the connection / re-connecting after an
  /// interruption.
  connecting,

  /// Bytes are actively being sent.
  uploading,

  /// Stopped by the user. Whether it continues from the same byte or starts
  /// over depends on the protocol — see [UploadTask.canResume].
  paused,

  /// The server accepted the whole file.
  completed,

  /// Stopped by an unrecoverable error (after the retry policy gave up).
  failed,

  /// Canceled by the user; saved state was removed.
  canceled;

  /// Whether the task is doing work right now.
  bool get isActive => this == connecting || this == uploading;

  /// Whether the task reached a terminal state.
  bool get isFinished =>
      this == completed || this == failed || this == canceled;

  /// Whether the task can be (re)started from its current state.
  bool get canStart => !isActive && this != completed;
}
