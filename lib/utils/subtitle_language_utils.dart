const Map<String, String> _subtitleLanguageCodes = <String, String>{
  'gb': '简体中文',
  'zh': '中文',
  'chi': '中文',
  'zho': '中文',
  'eng': '英文',
  'jpn': '日语',
  'kor': '韩语',
  'fra': '法语',
  'deu': '德语',
  'ger': '德语',
  'spa': '西班牙语',
  'ita': '意大利语',
  'rus': '俄语',
  'ind': '印尼语',
  'por': '葡萄牙语',
};

// Codes are tokens, not arbitrary substrings ("description", "matching",
// "hearing impaired" and "credits" occur frequently in subtitle titles).
RegExp _languagePattern(String codes, String labels) => RegExp(
      '(?:^|[^a-z])(?:$codes)(?![a-z])|$labels',
      caseSensitive: false,
    );

final Map<RegExp, String> _subtitleLanguagePatterns = {
  _languagePattern(
    r'simplified|simp|(?:chs|sc)(?:jpn?|eng)?|zh[-_](?:hans|cn|sg|chs)|gb2312',
    r'简体|簡體|简中|簡中|简日|簡日',
  ): '简体中文',
  _languagePattern(
    r'traditional|trad|(?:cht|tc)(?:jpn?|eng)?|zh[-_](?:hant|tw|hk|mo|cht)|big5',
    r'繁体|繁體|繁中|繁日',
  ): '繁体中文',
  _languagePattern(r'chi|zho|chinese|zh|cmn', r'中文|汉语|漢語'): '中文',
  _languagePattern(r'eng|en|english', r'英文|英语|英語'): '英文',
  _languagePattern(r'jpn|ja|japanese', r'日文|日语|日本語'): '日语',
  _languagePattern(r'kor|ko|korean', r'韩文|韓文|韩语|韓語'): '韩语',
  _languagePattern(r'fra|fre|fr|french', r'法文|法语|法語'): '法语',
  _languagePattern(r'ger|deu|de|german', r'德文|德语|德語'): '德语',
  _languagePattern(r'spa|es|spanish', r'西班牙文|西班牙语|西班牙語'): '西班牙语',
  _languagePattern(r'ita|it|italian', r'意大利文|意大利语|意大利語'): '意大利语',
  _languagePattern(r'rus|ru|russian', r'俄文|俄语|俄語'): '俄语',
  _languagePattern(r'ind|id|indonesian', r'印尼文|印尼语|印尼語'): '印尼语',
  _languagePattern(r'por|pt|portuguese', r'葡萄牙语|葡萄牙語'): '葡萄牙语',
};

String? recognizedSubtitleLanguage(String language) {
  final value = language.trim();
  if (value.isEmpty) return null;
  final code = _subtitleLanguageCodes[value.toLowerCase()];
  if (code != null) return code;
  for (final entry in _subtitleLanguagePatterns.entries) {
    if (entry.key.hasMatch(value)) return entry.value;
  }
  return null;
}

String getSubtitleLanguageName(String language, {String unknownLabel = '未知'}) {
  final value = language.trim();
  return recognizedSubtitleLanguage(value) ??
      (value.isEmpty ? unknownLabel : value);
}

final _subtitleNameSeparators = RegExp(r'[.\[\]【】()（）]+');
final _languageCode = RegExp(r'^[a-z]{2,3}(?:-[A-Za-z]+)?$');

String subtitleLanguage(String value) {
  // A suffix like ".en.sdh.srt" is stronger evidence than a language
  // mentioned in the name of the show. Keep hyphenated locale tags intact.
  final parts = value.split(_subtitleNameSeparators);
  for (final part in parts.reversed) {
    final code = switch (recognizedSubtitleLanguage(part)) {
      '简体中文' => 'zh-Hans',
      '繁体中文' => 'zh-Hant',
      '中文' => 'zh',
      '英文' => 'en',
      '日语' => 'ja',
      '韩语' => 'ko',
      '法语' => 'fr',
      '德语' => 'de',
      '西班牙语' => 'es',
      '意大利语' => 'it',
      '俄语' => 'ru',
      '印尼语' => 'id',
      '葡萄牙语' => 'pt',
      _ => null,
    };
    if (code != null) return code;
  }
  return _languageCode.hasMatch(value) ? value : 'und';
}

/// Shared by playback and the catalogue. Language is one part of the match
/// score, applied only after rejecting other episodes and series.
final class SubtitleLanguagePreference {
  const SubtitleLanguagePreference({required this.traditional});

  final bool traditional;

  List<String> get languages => traditional
      ? const ['zh-Hant', 'zh-Hans', 'zh', 'en']
      : const ['zh-Hans', 'zh-Hant', 'zh', 'en'];

  int score(String? language) {
    if (language == null) return 0;
    final order = languages;
    final index = order.indexOf(language);
    return index < 0 ? 0 : (order.length - index) * 100;
  }
}
