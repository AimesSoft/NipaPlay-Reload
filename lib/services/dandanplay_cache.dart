import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MissingPluginException;
import 'package:nipaplay/constants/settings_keys.dart';
import 'package:nipaplay/utils/network_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Both official gateways expose the same provider. Keep custom URL paths
/// and credentials out of preference keys and file names.
String dandanplayProviderKey(String endpoint) {
  if (!NetworkSettings.isCustomServer(endpoint)) return '';
  return sha256.convert(utf8.encode(endpoint.trim())).toString();
}

final class DandanplayCommentScope {
  const DandanplayCommentScope._(this.provider, this.convert);

  final String provider;
  final bool convert;

  static Future<DandanplayCommentScope> current() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return DandanplayCommentScope._(
        dandanplayProviderKey(await NetworkSettings.getDandanplayServer()),
        prefs.getBool(SettingsKeys.danmakuConvertToSimplified) ?? true,
      );
    } on MissingPluginException {
      // Standalone cache maintenance without a preferences backend.
      return const DandanplayCommentScope._('', true);
    }
  }

  String key(String episodeId) {
    // Preserve pre-existing official Chinese-conversion cache files.
    final suffix = convert ? '' : '_original';
    final prefix = provider.isEmpty ? '' : '${provider}_';
    return '$prefix$episodeId$suffix';
  }
}

typedef _Key = ({String endpoint, int id});
typedef _CachedDetails = ({
  DateTime savedAt,
  Map<String, dynamic> data,
  int episodes,
});

/// Stores JSON returned by the selected Dandanplay service or Web relay.
/// The owner of a response may edit nested episode lists, so every consumer
/// gets its own snapshot, including callers that share a request.
final class DandanplayDetailsCache {
  DandanplayDetailsCache({
    this.maxEntries = 128,
    this.maxEpisodes = 20000,
    DateTime Function()? now,
  })  : assert(maxEntries > 0),
        assert(maxEpisodes > 0),
        _now = now ?? DateTime.now;

  final int maxEntries;
  final int maxEpisodes;
  final DateTime Function() _now;
  final _entries = <_Key, _CachedDetails>{};
  final _pending = <_Key, Future<Map<String, dynamic>>>{};
  int _episodeCount = 0;

  void clear([int? animeId]) {
    if (animeId == null) {
      _entries.clear();
      _pending.clear();
      _episodeCount = 0;
      return;
    }
    _entries.removeWhere((key, entry) {
      if (key.id != animeId) return false;
      _episodeCount -= entry.episodes;
      return true;
    });
    _pending.removeWhere((key, _) => key.id == animeId);
  }

  Future<Map<String, dynamic>> get({
    required String endpoint,
    required int id,
    required Duration maxAge,
    required bool useCache,
    required Future<Map<String, dynamic>> Function() load,
  }) async {
    final key = (endpoint: endpoint, id: id);
    final cached = _entries.remove(key);
    if (cached != null) {
      final age = _now().difference(cached.savedAt);
      if (useCache && !age.isNegative && age < maxAge) {
        _entries[key] = cached;
        return _snapshot(cached.data);
      }
      _episodeCount -= cached.episodes;
    }
    if (useCache) {
      final pending = _pending[key];
      if (pending != null) return _snapshot(await pending);
    }

    // A forced refresh supersedes any earlier request. Checking identity
    // also makes clear(id) safe while other anime are still being fetched.
    final request = Future.sync(load);
    _pending[key] = request;
    try {
      final data = await request;
      if (useCache &&
          data['success'] == true &&
          identical(_pending[key], request)) {
        _store(key, data);
      }
      return _snapshot(data);
    } finally {
      if (identical(_pending[key], request)) _pending.remove(key);
    }
  }

  void _store(_Key key, Map<String, dynamic> data) {
    final bangumi = data['bangumi'];
    final raw = bangumi is Map ? bangumi['episodes'] : data['episodes'];
    final count = raw is List ? raw.length : 0;
    if (count > maxEpisodes) return;
    _entries[key] = (data: data, savedAt: _now(), episodes: count);
    _episodeCount += count;
    while (_entries.length > maxEntries || _episodeCount > maxEpisodes) {
      final oldest = _entries.remove(_entries.keys.first)!;
      _episodeCount -= oldest.episodes;
    }
  }
}

Map<String, dynamic> _snapshot(Map<String, dynamic> data) =>
    data.map((key, value) => MapEntry(key, _copy(value)));

dynamic _copy(dynamic value) {
  if (value is Map<String, dynamic>) return _snapshot(value);
  if (value is List) return value.map(_copy).toList();
  return value;
}

/// Retains the original on-disk JSON map and its preference key. Decode one
/// snapshot per change, and serialize concurrent updates together.
final class _PreferenceTable {
  _PreferenceTable(this.name, {this.maxEntries});

  final String name;
  final int? maxEntries;
  String? _raw;
  Future<Map<String, dynamic>>? _decoded;
  final _pending = <String, Map<String, dynamic>?>{};
  Future<void>? _writing;

  static Map<String, dynamic> _decode(String raw) {
    try {
      final data = jsonDecode(raw);
      if (data is Map<String, dynamic>) return data;
    } on FormatException {
      // A truncated cache is disposable. Allow the next write to repair it.
    }
    return {};
  }

  static String _encode(Map<String, dynamic> entries) => jsonEncode(entries);

  Future<Map<String, dynamic>> _read(Object? source) {
    final raw = source is String ? source : '';
    if (raw == _raw && _decoded != null) return _decoded!;
    _raw = raw;
    return _decoded = raw.length > 64 * 1024
        ? compute(_decode, raw, debugLabel: 'decode-$name')
        : Future.value(raw.isEmpty ? <String, dynamic>{} : _decode(raw));
  }

  Future<Map<String, dynamic>?> get(String key) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final data = await _read(prefs.get(name));
      final entry = _pending.containsKey(key) ? _pending[key] : data[key];
      if (entry is Map<String, dynamic>) return _snapshot(entry);
    } catch (error) {
      debugPrint('读取匹配缓存失败 (${error.runtimeType})');
    }
    return null;
  }

  Future<void> put(String key, Map<String, dynamic>? value) {
    _pending[key] = value == null ? null : _snapshot(value);
    return _writing ??= Future.microtask(_flush);
  }

  Future<void> _flush() async {
    try {
      while (_pending.isNotEmpty) {
        final prefs = await SharedPreferences.getInstance();
        final source = prefs.get(name);
        final entries = Map<String, dynamic>.of(await _read(source));
        if (prefs.get(name) != source) continue;
        final changes = Map.of(_pending);
        for (final entry in changes.entries) {
          if (entry.value == null) {
            entries.remove(entry.key);
          } else {
            entries[entry.key] = entry.value;
          }
        }
        final limit = maxEntries;
        if (limit != null && entries.length > limit) {
          final keys = entries.keys.toList();
          int timestamp(String key) {
            final entry = entries[key];
            if (entry is! Map) return 0;
            return int.tryParse(entry['timestamp'].toString()) ?? 0;
          }

          keys.sort((a, b) => timestamp(a).compareTo(timestamp(b)));
          for (final key in keys.take(keys.length - limit)) {
            entries.remove(key);
          }
        }
        final encoded = entries.length > 100 ||
                (source is String && source.length > 64 * 1024)
            ? await compute(_encode, entries, debugLabel: 'encode-$name')
            : _encode(entries);
        // Preserve edits made while the worker ran. A preferences reset
        // should not resurrect the whole old table.
        if (prefs.get(name) != source) continue;
        final stored = prefs.setString(name, encoded);
        _raw = encoded;
        _decoded = Future.value(entries);
        await stored;
        changes.forEach((key, value) {
          if (identical(_pending[key], value)) _pending.remove(key);
        });
      }
    } catch (error) {
      _pending.clear();
      debugPrint('保存匹配缓存失败 (${error.runtimeType})');
    } finally {
      _writing = null;
    }
  }
}

typedef DandanplayMatchRequest = Future<Map<String, dynamic>?> Function({
  required String fileName,
  required String fileHash,
  required int fileSize,
});
typedef _RecognitionKey = ({
  String provider,
  String hash,
  String name,
  int size,
  bool allowFallback,
});

/// Shared by the native and web clients. Only metadata is persisted.
final class DandanplayMatchCache {
  static const filenameFallbackVersion = 2;
  final _videos = _PreferenceTable('video_recognition_cache');
  final _searches = _PreferenceTable(
    'dandanplay_anime_search_cache',
    maxEntries: 300,
  );
  final _searching = <String, Future<List<Map<String, dynamic>>?>>{};

  final _recognizing = <_RecognitionKey, Future<Map<String, dynamic>>>{};

  /// Only share recognition. A scanner and a player can request the same file
  /// while only one of them needs the (much larger) comment list.
  Future<Map<String, dynamic>> recognize({
    required String fileName,
    required String fileHash,
    required int fileSize,
    required bool includeComments,
    required Future<String> Function() endpoint,
    required DandanplayMatchRequest match,
    required DandanplayMatchRequest fallback,
    required Future<Map<String, dynamic>> Function(String, int) comments,
  }) async {
    final provider = dandanplayProviderKey(await endpoint());
    final prefs = await SharedPreferences.getInstance();
    final key = (
      provider: provider,
      hash: fileHash,
      name: fileName,
      size: fileSize,
      allowFallback: prefs.getBool(
            SettingsKeys.autoMatchDanmakuFirstSearchResultOnHashFail,
          ) ??
          true,
    );
    final request = _recognizing.putIfAbsent(
      key,
      () => _recognize(key, match, fallback, endpoint).whenComplete(() {
        _recognizing.remove(key);
      }),
    );
    final info = _snapshot(await request)..remove('comments');
    info['fileName'] = fileName;
    info['fileHash'] = fileHash;
    info['fileSize'] = fileSize;
    if (info['isMatched'] != true) return info;

    final first = info['matches'].first as Map;
    final animeId = _positive(first['animeId'])!;
    final episodeId = _positive(first['episodeId'])!;
    first['animeId'] = animeId;
    first['episodeId'] = episodeId;
    for (final title in ['animeTitle', 'episodeTitle']) {
      if ((info[title]?.toString().trim() ?? '').isEmpty) {
        info[title] = first[title]?.toString();
      }
    }
    final number = _positive(first['episodeNumber']);
    if ((info['episodeTitle']?.toString().trim() ?? '').isEmpty &&
        number != null) {
      info['episodeTitle'] = '第$number话';
    }

    if (includeComments &&
        dandanplayProviderKey(await endpoint()) == provider) {
      try {
        final data = await comments('$episodeId', animeId);
        info['comments'] = data['comments'];
      } catch (error) {
        debugPrint('获取弹幕失败 (${error.runtimeType})');
      }
    }
    return info;
  }

  static int? _positive(Object? value) {
    final id = int.tryParse(value.toString());
    return id != null && id > 0 ? id : null;
  }

  static bool _matched(Map<String, dynamic> data) {
    final matches = data['matches'];
    return data['isMatched'] == true &&
        matches is List &&
        matches.isNotEmpty &&
        matches.first is Map &&
        _positive(matches.first['episodeId']) != null &&
        _positive(matches.first['animeId']) != null;
  }

  Future<Map<String, dynamic>> _recognize(
    _RecognitionKey key,
    DandanplayMatchRequest match,
    DandanplayMatchRequest fallback,
    Future<String> Function() endpoint,
  ) async {
    final cacheKey = key.hash.isEmpty || key.provider.isEmpty
        ? key.hash
        : '${key.provider}|${key.hash}';
    final cached = await video(cacheKey);
    if (cached != null &&
        (cached['fileSize'] == null || cached['fileSize'] == key.size)) {
      final sameName =
          cached['fileName'] == null || cached['fileName'] == key.name;
      if (_matched(cached) &&
          (cached['matchMode'] != 'fileNameFirstResult' ||
              (key.allowFallback && sameName))) {
        return cached;
      }
      if (cached['isMatched'] == false &&
          sameName &&
          cached['allowFallback'] == key.allowFallback) {
        return cached;
      }
    }

    Future<Map<String, dynamic>?> load(DandanplayMatchRequest request) =>
        request(fileName: key.name, fileHash: key.hash, fileSize: key.size);

    final exact = await load(match);
    if (exact == null ||
        exact['success'] == false ||
        (exact['isMatched'] != false && !_matched(exact))) {
      throw const FormatException('弹幕匹配响应格式错误');
    }
    Map<String, dynamic>? result = _matched(exact) ? exact : null;
    var cacheable = true;
    if (result == null && key.allowFallback) {
      try {
        final alternative = await load(fallback);
        if (alternative != null && _matched(alternative)) result = alternative;
      } catch (error) {
        cacheable = false;
        debugPrint('按文件名匹配失败 (${error.runtimeType})');
      }
    }
    if (dandanplayProviderKey(await endpoint()) != key.provider) {
      throw StateError('匹配期间弹幕服务器已更改');
    }
    final info = <String, dynamic>{
      if (result != null)
        ...result
      else ...{
        'isMatched': false,
        'matches': [],
        'cachedAt': DateTime.now().millisecondsSinceEpoch,
        'filenameFallbackVersion': filenameFallbackVersion,
        'allowFallback': key.allowFallback,
      },
      'fileName': key.name,
      'fileHash': key.hash,
      'fileSize': key.size,
    }..remove('comments');
    if (cacheable) await saveVideo(cacheKey, info);
    return info;
  }

  static bool _fresh(dynamic timestamp, Duration duration) {
    final saved = int.tryParse(timestamp?.toString() ?? '');
    if (saved == null || saved <= 0) return false;
    final age = DateTime.now().millisecondsSinceEpoch - saved;
    return age >= 0 && age < duration.inMilliseconds;
  }

  Future<Map<String, dynamic>?> video(String hash) async {
    if (hash.isEmpty) return null;
    final info = await _videos.get(hash);
    if (info == null) return null;
    final matches = info['matches'];
    if (matches != null &&
        (matches is! List || matches.any((entry) => entry is! Map))) {
      return null;
    }
    if (info['isMatched'] == false) {
      final version =
          int.tryParse(info['filenameFallbackVersion'].toString()) ?? 0;
      if (version < filenameFallbackVersion ||
          !_fresh(info['cachedAt'], const Duration(days: 3))) {
        await _videos.put(hash, null);
        return null;
      }
    }
    return info;
  }

  Future<void> saveVideo(String hash, Map<String, dynamic> video) {
    if (hash.isEmpty) return Future.value();
    return _videos.put(hash, video);
  }

  /// A null response is an unavailable service. Only an empty list means
  /// there were genuinely no matches.
  Future<List<Map<String, dynamic>>?> search({
    required String endpoint,
    required String keyword,
    required bool useCache,
    required Future<List<Map<String, dynamic>>?> Function() load,
  }) async {
    final key = '${endpoint.trim()}|${keyword.toLowerCase()}';
    if (useCache) {
      final entry = await _searches.get(key);
      final results = entry?['results'];
      if (results is List) {
        final expiry = results.isEmpty
            ? const Duration(hours: 12)
            : const Duration(days: 7);
        if (_fresh(entry?['timestamp'], expiry)) {
          return results.whereType<Map<String, dynamic>>().toList();
        }
      }
    }
    final pending = _searching[key];
    if (pending != null) {
      return (await pending)?.map(_snapshot).toList();
    }
    final request = Future.sync(load);
    _searching[key] = request;
    try {
      final results = await request;
      if (results == null) return null;
      if (useCache) {
        await _searches.put(key, {
          'timestamp': DateTime.now().millisecondsSinceEpoch,
          'results': results,
        });
      }
      return results.map(_snapshot).toList();
    } finally {
      _searching.remove(key);
    }
  }
}
