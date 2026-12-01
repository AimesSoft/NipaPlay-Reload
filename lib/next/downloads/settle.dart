/// How long a caller keeps re-reading a backend after asking it to stop or
/// delete something. qBittorrent answers torrents/stop, torrents/pause and
/// torrents/delete at once and applies them a moment later, so a single
/// immediate read can still see the old state.
final class SettlePolicy {
  const SettlePolicy(
      {this.interval = const Duration(milliseconds: 300),
      this.timeout = const Duration(seconds: 10)});

  /// Time between reads.
  final Duration interval;

  /// How long after the first read to give up; the last value read is then
  /// returned and the caller decides what that means.
  final Duration timeout;

  /// Reads until [settled] holds or [timeout] has passed, and returns the last
  /// value read. The first read happens at once, so a backend that applied
  /// the change synchronously costs nothing extra.
  Future<T> until<T>(
      Future<T> Function() read, bool Function(T value) settled) async {
    final elapsed = Stopwatch()..start();
    var value = await read();
    while (!settled(value) && elapsed.elapsed < timeout) {
      await Future<void>.delayed(interval);
      value = await read();
    }
    return value;
  }
}
