import '../player_abstraction/player_data_models.dart';
import 'subtitle_language_utils.dart';

/// A sidecar can carry a language in its title even if the decoder did
/// not expose a language tag. Prefer an explicit language over the title.
String audioLanguageLabel(String? language, {String? title}) {
  final tag = language?.trim() ?? '';
  if (!const {'', 'unknown', 'und', '未知'}.contains(tag.toLowerCase())) {
    return recognizedSubtitleLanguage(tag) ?? tag;
  }
  return recognizedSubtitleLanguage(title ?? '') ?? '未知';
}

String audioTrackLabel(int index, PlayerAudioStreamInfo track) {
  final metadata = track.metadata;
  var title = track.title?.trim() ?? '';
  if (title.isEmpty || title == 'Audio track $index' || title == '轨道 $index') {
    title = metadata['title']?.trim() ?? '';
  }
  if (title.isEmpty) title = '轨道 ${index + 1}';
  final codec = (metadata['codec'] ?? track.codec.name ?? '').trim();
  final details = <String>[];
  if (codec.isNotEmpty &&
      codec != 'Unknown Audio Codec' &&
      !title.toLowerCase().contains(codec.toLowerCase())) {
    details.add(codec);
  }
  if (track.isExternal) {
    title = '[外挂] $title';
    final channels =
        metadata['channels'] ?? track.codec.channels?.toString() ?? '';
    if (channels.isNotEmpty && channels != '0') {
      final label = int.tryParse(channels) == null ? channels : '$channels 声道';
      if (!title.contains(label)) details.add(label);
    }
    final rate =
        track.codec.sampleRate ?? int.tryParse(metadata['samplerate'] ?? '');
    if (rate != null && rate > 0 && !title.contains('$rate')) {
      details.add('${rate}Hz');
    }
  }
  return details.isEmpty ? title : '$title (${details.join(', ')})';
}
