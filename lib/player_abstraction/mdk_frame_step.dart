import 'package:fvp/mdk.dart' as mdk;

/// FromNow | Frame with -1 can skip a picture. An accurate time seek just
/// before the current video timestamp finds its immediate predecessor.
({int position, mdk.SeekFlag flags})? mdkFrameStep(
    int currentMs, bool forward) {
  if (!forward && currentMs <= 0) return null;
  return (
    position: forward ? 1 : currentMs - 1,
    flags: forward
        ? const mdk.SeekFlag(mdk.SeekFlag.frame | mdk.SeekFlag.fromNow)
        : const mdk.SeekFlag(mdk.SeekFlag.fromStart | mdk.SeekFlag.inCache),
  );
}
