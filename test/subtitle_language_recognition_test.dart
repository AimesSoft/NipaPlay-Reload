import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/player_abstraction/player_data_models.dart';
import 'package:nipaplay/player_abstraction/subtitle_track_selection.dart';
import 'package:nipaplay/utils/subtitle_language_utils.dart';

void main() {
  test('subtitle tokens distinguish scripts, languages and descriptive words',
      () {
    for (final input in [
      'English description',
      'English for the hearing impaired',
      'English commentary',
      'en-GB',
      'en_GB',
    ]) {
      expect(getSubtitleLanguageName(input), '英文', reason: input);
    }
    for (final input in [
      'Disc',
      'Radio',
      'matching',
      'watching',
      'screen',
      'important'
    ]) {
      expect(recognizedSubtitleLanguage(input), isNull, reason: input);
    }
    for (final input in ['CHS', 'SCJP', 'chs&jpn', 'zh_Hans', '简中', '簡體中文']) {
      expect(getSubtitleLanguageName(input), '简体中文', reason: input);
    }
    for (final input in ['CHT', 'tcjp', 'CHTJPN', 'ZH_hant', '繁中', '繁體中文']) {
      expect(getSubtitleLanguageName(input), '繁体中文', reason: input);
    }
  });

  test('the language tag belongs to the subtitle, not the series title', () {
    const names = {
      'Chinese Paladin.01.en.srt': 'en',
      'French Stories [01] [ja].srt': 'ja',
      'Portuguese Story.01.zh-Hant.vtt': 'zh-Hant',
      'Show.01.pt-BR.ass': 'pt',
      '中文故事.01.English.sdh.vtt': 'en',
      'Show.01.zh-Hans-CN.ass': 'zh-Hans',
      'Show.01.【繁體中文】.srt': 'zh-Hant',
      'Radio.01.srt': 'und',
      'Disc.01.srt': 'und',
      'Itadakimasu.01.srt': 'und',
    };
    for (final entry in names.entries) {
      expect(subtitleLanguage(entry.key), entry.value, reason: entry.key);
    }
  });

  test('tracks ignore synthetic entries and retain the original list index',
      () {
    PlayerSubtitleStreamInfo track(String id, String language, [String? raw]) =>
        PlayerSubtitleStreamInfo(
          metadata: {'id': id, if (raw != null) 'original_mk_language': raw},
          language: language,
          rawRepresentation: language,
        );
    final tracks = [
      track('auto', 'CHS'),
      track('no', 'CHT'),
      track('4', 'English'),
    ];
    int? choose({bool traditional = false, bool fallback = true}) =>
        preferredEmbeddedSubtitleIndex(tracks,
            traditional: traditional, fallbackToFirst: fallback);
    expect(choose(), 2);
    expect(choose(fallback: false), isNull);
    tracks.add(track('9', '中文'));
    expect(choose(), 3);
    tracks.addAll(
        [track('16', '中文', 'zh-TW'), track('17', '简中'), track('21', 'zh-CN')]);
    expect(choose(), 5);
    expect(choose(traditional: true), 4);
  });
}
