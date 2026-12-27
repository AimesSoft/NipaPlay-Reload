import 'dart:collection';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:nipaplay/utils/dandanplay_comments.dart';
import 'package:nipaplay/utils/danmaku_parser.dart';

/// Coalesces only active requests. The caller supplies a key scoped to the
/// selected provider, conversion setting and episode.
final class DandanplayCommentRequests {
  final _pending = <String, Future<Map<String, dynamic>>>{};

  Future<Map<String, dynamic>> get(
    String key,
    Future<Map<String, dynamic>> Function() load,
  ) async {
    final request = _pending.putIfAbsent(
        key,
        () => Future.sync(load).whenComplete(() {
              _pending.remove(key);
            }));
    final result = await request;
    final rows = result['comments'];
    // Rows are read-only snapshots. Each player can sort or filter its list.
    return {...result, if (rows is List) 'comments': List<dynamic>.of(rows)};
  }
}

typedef _CommentKey = (Object?, Object?, Object?, Object?, Object?, Object?);

_CommentKey _key(Map entry) => (
      entry['time'],
      entry['content'],
      entry['type'],
      entry['color'],
      entry['originSource'] ?? entry['source'],
      entry['platformVideoId'],
    );

/// Do not collapse identical text from different platforms. Origin filtering
/// depends on retaining their individual entries.
List<dynamic> _uniqueComments(List<dynamic> rows) {
  final seen = <_CommentKey>{};
  return [
    for (final entry in rows)
      if (entry is Map && seen.add(_key(entry))) entry,
  ];
}

List<dynamic> _parseComments(Uint8List bytes) {
  final payload = jsonDecode(utf8.decode(bytes));
  if (payload is! Map ||
      payload['success'] == false ||
      payload['comments'] is! List) {
    throw const FormatException('弹幕响应格式错误');
  }
  final rows = payload['comments'] as List;
  final seen = <_CommentKey>{};
  final comments = <dynamic>[];
  for (final row in rows) {
    if (row is! Map<String, dynamic>) continue;
    try {
      final entry = parseDandanplayComment(row);
      if (seen.add(_key(entry))) {
        comments.add(UnmodifiableMapView(entry));
      }
    } on FormatException {
      // A single malformed upstream entry should not discard a whole episode.
    }
  }
  if (comments.isEmpty && rows.isNotEmpty) {
    throw const FormatException('弹幕响应中没有可用的条目');
  }
  return comments;
}

/// Keep the encoded payload out of the hot memory cache. Encoding alongside
/// normalization avoids copying thousands of maps to another isolate.
final class DandanplayCommentBatch {
  const DandanplayCommentBatch._(this.data, this.bytes);

  final Map<String, dynamic> data;
  final List<int>? bytes;
  List<dynamic> get comments => data['comments'] as List;

  static DandanplayCommentBatch _prepare(
    List<dynamic> comments,
    int? animeId,
  ) {
    final data = <String, dynamic>{
      'timestamp': DateTime.now().millisecondsSinceEpoch,
      'animeId': animeId,
      'comments': comments,
      'count': comments.length,
      'cacheVersion': 1,
    };
    return DandanplayCommentBatch._(
      data,
      animeId == null ? null : JsonUtf8Encoder().convert(data),
    );
  }

  static DandanplayCommentBatch _decodeResponse((Uint8List, int?) input) =>
      _prepare(_parseComments(input.$1), input.$2);

  /// Web clients have no filesystem cache and omit [cacheAnimeId].
  static Future<DandanplayCommentBatch> parse(
    Uint8List bytes, {
    int? cacheAnimeId,
  }) async {
    final input = (bytes, cacheAnimeId);
    if (bytes.length < 64 * 1024) return _decodeResponse(input);
    return compute(_decodeResponse, input,
        debugLabel: 'parse-dandanplay-comments');
  }

  static DandanplayCommentBatch _snapshot((List<dynamic>, int) input) {
    final rows = _uniqueComments(input.$1);
    final entries = [
      for (final row in rows) Map<String, dynamic>.unmodifiable(row as Map)
    ];
    return _prepare(entries, input.$2);
  }

  static Future<DandanplayCommentBatch> fromRows(
    List<dynamic> rows,
    int animeId,
  ) async {
    final input = (rows, animeId);
    if (rows.length < 256) return _snapshot(input);
    return compute(_snapshot, input, debugLabel: 'prepare-danmaku-cache');
  }

  /// Existing on-disk payloads predate the normalization marker. They may
  /// contain duplicate rows and do not always have a count.
  static Map<String, dynamic> restore(Map<String, dynamic> data) {
    final comments = data['comments'];
    if (data['timestamp'] is! int ||
        data['animeId'] is! int ||
        comments is! List) {
      throw const FormatException('弹幕缓存格式错误');
    }
    final rows =
        data['cacheVersion'] == 1 ? comments : _uniqueComments(comments);
    final entries = <dynamic>[
      for (final row in rows)
        if (row is Map<String, dynamic>) UnmodifiableMapView(row),
    ];
    if (comments.isNotEmpty && entries.isEmpty) {
      throw const FormatException('弹幕缓存无有效条目');
    }
    return {
      'timestamp': data['timestamp'],
      'animeId': data['animeId'],
      'comments': entries,
      'count': entries.length,
    };
  }
}

List<Map<String, dynamic>> _legacyTrack(List<dynamic> rows) =>
    parseDanmakuListInBackground(restoreDandanplayOrigins(rows));

/// New service responses already have typed, normalized fields. Only older
/// cache files and relay responses need a second parsing pass.
Future<List<Map<String, dynamic>>> prepareDandanplayTrack(
  List<dynamic> rows,
) async {
  final track = <Map<String, dynamic>>[];
  for (final row in rows) {
    if (row is! Map<String, dynamic> ||
        row['sourceId'] != 'dandanplay' ||
        row['time'] is! double ||
        row['content'] is! String ||
        !row.containsKey('originSource')) {
      if (rows.length < 256) return _legacyTrack(rows);
      return compute(_legacyTrack, rows, debugLabel: 'read-legacy-danmaku');
    }
    if ((row['content'] as String).isNotEmpty) track.add(row);
  }
  return track;
}
