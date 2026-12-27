import '../utils/subtitle_language_utils.dart';
import 'player_data_models.dart';

/// Index in the original player list. Preserve source order within each
/// language and ignore mpv's synthetic "auto" and "no" choices.
int? preferredEmbeddedSubtitleIndex(
  List<PlayerSubtitleStreamInfo> tracks, {
  required bool traditional,
  bool fallbackToFirst = true,
}) {
  final preferred = traditional ? '繁体中文' : '简体中文';
  int? otherScript;
  int? chinese;
  int? first;
  for (var i = 0; i < tracks.length; i++) {
    final track = tracks[i];
    final id = track.metadata['id'];
    if (id == 'auto' || id == 'no') continue;
    first ??= i;
    // MDK and Erika pass language codes. Media Kit also exposes translated
    // labels and stores the container's original tags in metadata.
    for (final value in {
      track.metadata['original_mk_language'],
      track.language,
      track.metadata['language'],
      track.metadata['original_mk_title'],
      track.title,
      track.metadata['title'],
      track.rawRepresentation,
    }) {
      if (value == null || value.isEmpty) continue;
      final label = recognizedSubtitleLanguage(value);
      if (label == preferred) return i;
      if (label == '简体中文' || label == '繁体中文') {
        otherScript ??= i;
        break;
      }
      if (label == '中文') chinese ??= i;
    }
  }
  return otherScript ?? chinese ?? (fallbackToFirst ? first : null);
}
