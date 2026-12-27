import 'dart:convert';

typedef ClassicSubtitlePreferences = ({
  List<Map<String, dynamic>> subtitles,
  int? activeIndex,
});

/// Read-only decoding for catalogue scans. A damaged preference should not
/// hide unrelated files or cause the indexer to write back a repaired value.
Map<String, dynamic> decodeSubtitlePathMap(Object? raw) {
  if (raw is String && raw.isNotEmpty) {
    try {
      final result = jsonDecode(raw);
      if (result is Map<String, dynamic>) return result;
    } on FormatException {
      // Use the individual menu selection if available.
    }
  }
  return const {};
}

ClassicSubtitlePreferences decodeClassicSubtitlePreferences(
    Object? raw, Object? activeIndex) {
  final subtitles = <Map<String, dynamic>>[];
  int? selected;
  if (raw is String && raw.isNotEmpty) {
    try {
      final entries = jsonDecode(raw);
      if (entries is List) {
        for (final (i, item) in entries.indexed) {
          if (item is! Map<String, dynamic>) continue;
          final path = item['path'];
          if (path is! String || path.isEmpty) continue;
          if (item['name'] is! String) item.remove('name');
          if (activeIndex is int && activeIndex == i) {
            selected = subtitles.length;
          }
          subtitles.add(item);
        }
      }
    } on FormatException {
      // Keep matching by filename.
    }
  }
  return (subtitles: subtitles, activeIndex: selected);
}
