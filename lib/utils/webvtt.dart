/// Normalizes WebVTT for the plain-text subtitle overlay and managed SRT copies.
/// Keep escaped angle brackets as text when stripping cue tags.
String convertWebVttToSrt(String text) {
  final source = text.trimLeft().replaceAll(RegExp(r'\r\n?'), '\n');
  if (!RegExp(r'^WEBVTT(?:[ \t\n]|$)').hasMatch(source)) {
    throw const FormatException('WebVTT must begin with WEBVTT.');
  }
  final timing = RegExp(
    r'^((?:\d{2,}:)?\d{2}:\d{2}\.\d{3})[ \t]+-->[ \t]+'
    r'((?:\d{2,}:)?\d{2}:\d{2}\.\d{3})(?:[ \t]|$)',
  );
  String time(String value) =>
      (value.split(':').length == 2 ? '00:$value' : value).replaceAll('.', ',');
  final tags = RegExp(r'<[^>\n]*>');
  final comment = RegExp(r'^NOTE(?:[ \t]|$)');
  final cues = <String>[];
  for (final block in source.split(RegExp(r'\n[ \t]*\n+'))) {
    final lines = block.split('\n');
    if (comment.hasMatch(lines.first) ||
        lines.first == 'STYLE' ||
        lines.first == 'REGION') {
      continue;
    }
    // An optional cue identifier can precede the timestamp.
    final index = timing.hasMatch(lines.first) ? 0 : 1;
    if (lines.length <= index + 1) continue;
    final match = timing.firstMatch(lines[index]);
    if (match == null) continue;
    final content = lines
        .skip(index + 1)
        .join('\n')
        .replaceAll(tags, '')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&nbsp;', '\u00a0')
        .replaceAll('&lrm;', '\u200e')
        .replaceAll('&rlm;', '\u200f')
        .replaceAll('&amp;', '&')
        .trim();
    if (content.isEmpty) continue;
    cues.add(
        '${cues.length + 1}\n${time(match[1]!)} --> ${time(match[2]!)}\n$content');
  }
  return cues.join('\n\n');
}
