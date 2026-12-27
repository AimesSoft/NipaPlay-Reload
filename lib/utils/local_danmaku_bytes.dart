import 'dart:convert';
import 'dart:typed_data';
import 'legacy_charset_decoder.dart';
import 'dandanplay_comments.dart';
import 'danmaku_xml_parse.dart';
import 'danmaku_parser.dart';

/// 手动导入与同名自动加载共用的解析入口，不依赖文件扩展名或本地路径。
/// [allowEmpty] 允许显式空数组或不含 d 元素的 i 根节点作为空池。
Map<String, dynamic> parseLocalDanmakuBytes(Uint8List bytes,
    {bool allowEmpty = false}) {
  String content;
  if (bytes.length >= 2 &&
      ((bytes[0] == 0xff && bytes[1] == 0xfe) ||
          (bytes[0] == 0xfe && bytes[1] == 0xff))) {
    if (bytes.length.isOdd) throw const FormatException('UTF-16 弹幕文件不完整');
    final littleEndian = bytes[0] == 0xff;
    content = String.fromCharCodes([
      for (var i = 2; i + 1 < bytes.length; i += 2)
        littleEndian
            ? bytes[i] | (bytes[i + 1] << 8)
            : (bytes[i] << 8) | bytes[i + 1],
    ]);
  } else {
    try {
      content = utf8.decode(bytes);
    } on FormatException {
      final header = latin1.decode(bytes.take(200).toList());
      final declared = RegExp(
        r'''encoding\s*=\s*["']([^"']+)["']''',
        caseSensitive: false,
      ).firstMatch(header)?.group(1);
      content = LegacyCharsetDecoder.decode(bytes, declared ?? 'gbk') ??
          (throw const FormatException('无法识别弹幕文件编码'));
    }
  }
  content = content.replaceFirst(RegExp(r'^\uFEFF'), '').trimLeft();
  dynamic comments;
  var explicitEmptyPool = false;
  String platform = 'unknown';
  String? platformVideoId;
  if (content.startsWith('<')) {
    final document = readDanmakuXml(content);
    explicitEmptyPool = document.emptyPool;
    platform = switch (document.server) {
      'comment.bilibili.com' || 'bilibili' || 'api.bilibili.com' => 'bilibili',
      'youku' || 'acs.youku.com' => 'youku',
      'dandanplay' || 'api.dandanplay.net' => 'dandanplay',
      _ => 'unknown'
    };
    platformVideoId = document.videoId;
    for (final row in document.comments) {
      row['source'] = platform;
      row['platformVideoId'] = platformVideoId;
      row['platformDanmakuId'] = row['cid']?.toString();
    }
    comments = document.comments;
  } else {
    final decoded = jsonDecode(content);
    if (decoded is List) {
      comments = decoded;
    } else if (decoded is Map) {
      final declared = decoded['platform'];
      if (declared != null && declared is! String) {
        throw const FormatException('弹幕文件的 platform 字段必须是字符串');
      }
      platform = declared as String? ?? 'unknown';
      platformVideoId = decoded['platformVideoId']?.toString();
      comments = decoded['comments'] ?? decoded['data'];
      if (comments is String) comments = jsonDecode(comments);
    }
    explicitEmptyPool = comments is List && comments.isEmpty;
    if (comments is List) comments = _normalizeRawComments(comments);
  }
  if (comments is! List) {
    throw const FormatException('弹幕文件必须包含 comments/data 数组或 XML 弹幕');
  }
  if (comments.isEmpty && !(allowEmpty && explicitEmptyPool)) {
    throw const FormatException('弹幕文件中没有弹幕数据');
  }
  return {
    'comments': comments,
    'count': comments.length,
    'platform': platform,
    'platformVideoId': platformVideoId
  };
}

List<dynamic> _normalizeRawComments(List<dynamic> comments) {
  List<dynamic>? converted;
  for (var i = 0; i < comments.length; i++) {
    final row = comments[i];
    if (row is! Map || !row.containsKey('p') || !row.containsKey('m')) {
      converted?.add(row);
      continue;
    }
    converted ??= List<dynamic>.of(comments.take(i));
    try {
      converted.add(parseDandanplayComment(
        row is Map<String, dynamic> ? row : Map<String, dynamic>.from(row),
      ));
    } on FormatException {
      // Ignore only this row, keeping valid neighbours in file order.
    }
  }
  return converted ?? comments;
}

/// File parsing and field conversion happen in the same worker so a large
/// list of maps never needs to travel back to a second isolate.
Map<String, dynamic> prepareLocalDanmakuBytes(Uint8List bytes) =>
    _playableTrack(parseLocalDanmakuBytes(bytes));

Map<String, dynamic> prepareLocalDanmakuData(Map<String, dynamic> data) {
  var rows = data['comments'] ?? data['data'];
  if (rows is String) rows = jsonDecode(rows);
  if (rows is! List) throw const FormatException('弹幕文件需包含 comments 或 data 数组');
  return _playableTrack({...data, 'comments': _normalizeRawComments(rows)});
}

Map<String, dynamic> _playableTrack(Map<String, dynamic> data) {
  final rows = parseDanmakuListInBackground(data['comments'] as List);
  if (rows.isEmpty) throw const FormatException('弹幕文件中没有可播放的内容');
  return {
    'comments': rows,
    'count': rows.length,
    'platform': data['platform']?.toString() ?? 'unknown',
    'platformVideoId': data['platformVideoId']?.toString(),
    if (data['filePath'] != null) 'filePath': data['filePath'],
  };
}
