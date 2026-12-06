import '../core/exceptions.dart';

/// Fails [source] with a [StalledConnectionException] when no event arrives
/// for [timeout]. The countdown is paused while the subscription is paused
/// (speed limiting), so throttling never triggers it. `null` disables it.
Stream<List<int>> guardStall(Stream<List<int>> source, Duration? timeout) {
  if (timeout == null) return source;
  return source.timeout(timeout, onTimeout: (sink) {
    sink.addError(const StalledConnectionException());
    sink.close();
  });
}
