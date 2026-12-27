/// Seek-only players display either the frame containing the requested time
/// (video_player), or the first frame at/after it (Erika). Aim inside that
/// interval. Rounding each step to whole milliseconds would accumulate error,
/// especially at fractional rates like 24000/1001.
({int requestMs, int pictureMs})? frameStepTarget({
  required int positionMs,
  required int durationMs,
  required double? frameRate,
  required bool forward,
  required bool firstFrameAtOrAfter,
  bool pendingSeek = false,
  bool atPicture = false,
}) {
  final fps = frameRate != null && frameRate > 0 && frameRate <= 1000
      ? frameRate
      : 24.0;
  final index = (positionMs < 0 ? 0 : positionMs) * fps / 1000;
  // A freshly requested Erika seek still reports its target until the
  // first presentation event. The eventual picture can start later.
  final current = switch ((atPicture, firstFrameAtOrAfter, pendingSeek)) {
    (true, _, _) => index.round(),
    (false, true, true) => (index - 1e-8).ceil(),
    (false, true, false) => index.round(),
    _ => index.floor(),
  };
  final next = current + (forward ? 1 : -1);
  if (next < 0) return null;
  final picture = (next * 1000 / fps).round();
  if (durationMs > 0 && picture >= durationMs) return null;
  final offset = firstFrameAtOrAfter ? -1 / 3 : 1 / 3;
  var request = ((next + offset) * 1000 / fps).round();
  if (request < 0) request = 0;
  if (durationMs > 0 && request >= durationMs) request = durationMs - 1;
  return (requestMs: request, pictureMs: picture);
}
