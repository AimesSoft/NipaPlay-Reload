import 'dart:math';

/// A slow peer should not serialize the whole roster. Bound fan-out so large
/// accounts leave room for playback, interactive calls and other probes.
Future<void> forEachMeshPeer<T>(
    List<T> peers, Future<void> Function(T peer) visit,
    {bool Function()? cancelled}) async {
  var next = 0;
  Future<void> worker() async {
    while (next < peers.length && cancelled?.call() != true) {
      await visit(peers[next++]);
    }
  }

  await Future.wait([for (var i = 0; i < min(4, peers.length); i++) worker()]);
}
