import 'package:xml/xml.dart' show XmlException;
import 'package:xml/xml_events.dart';
import 'package:nipaplay/constants/danmaku/mode.dart';

String encodeDanmakuXmlText(String input) {
  return input
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&apos;');
}

String decodeDanmakuXmlText(String input) {
  return input
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&amp;', '&');
}

/// Consume the XML once. The parser resolves entities in text events already,
/// and CDATA must stay literal. Only the current element's text is buffered.
({
  List<Map<String, dynamic>> comments,
  String? server,
  String? videoId,
  bool emptyPool,
}) readDanmakuXml(String content) {
  final comments = <Map<String, dynamic>>[];
  String? root, server, videoId, tag;
  var sawComment = false;
  var attributes = '';
  var depth = 0;
  final text = StringBuffer();
  for (final event
      in parseEvents(content, validateDocument: true, validateNesting: true)) {
    if (event is XmlStartElementEvent) {
      final name = event.localName;
      root ??= name;
      if (name == 'd') sawComment = true;
      if (event.isSelfClosing) continue;
      if (tag != null) {
        depth++;
      } else if (name == 'd' || name == 'chatid' || name == 'chatserver') {
        tag = name;
        if (name == 'd') {
          attributes = '';
          for (final attribute in event.attributes) {
            if (attribute.name == 'p') {
              attributes = attribute.value;
              break;
            }
          }
        }
      }
    } else if (tag != null) {
      if (event is XmlTextEvent) {
        text.write(event.value);
      } else if (event is XmlCDATAEvent) {
        text.write(event.value);
      } else if (event is XmlEndElementEvent) {
        if (depth > 0) {
          depth--;
          continue;
        }
        final value = text.toString();
        text.clear();
        if (tag == 'chatserver') {
          server ??= value.trim().toLowerCase();
        } else if (tag == 'chatid') {
          videoId ??= value.trim();
        } else {
          final row = _buildBilibiliDanmakuComment(
            pAttr: attributes,
            rawTextContent: value,
          );
          if (row != null) comments.add(row);
        }
        tag = null;
      }
    }
  }
  return (
    comments: comments,
    server: server,
    videoId: videoId?.isEmpty == true ? null : videoId,
    emptyPool: root == 'i' && !sawComment,
  );
}

List<Map<String, dynamic>> parseBilibiliXmlDanmakuComments(String xmlContent) {
  try {
    return readDanmakuXml(xmlContent).comments;
  } on XmlException {
    // Preserve the tolerant legacy reader for malformed exports. The file
    // importer calls the strict reader above instead.
  }

  final comments = <Map<String, dynamic>>[];
  final danmakuRegex = RegExp(
    r'<d\b[^>]*\bp="([^"]+)"[^>]*>([\s\S]*?)</d>',
    caseSensitive: false,
  );

  for (final match in danmakuRegex.allMatches(xmlContent)) {
    final parsedComment = _buildBilibiliDanmakuComment(
      pAttr: match.group(1) ?? '',
      rawTextContent: decodeDanmakuXmlText(match.group(2) ?? ''),
    );
    if (parsedComment != null) {
      comments.add(parsedComment);
    }
  }

  return comments;
}

Map<String, dynamic>? _buildBilibiliDanmakuComment({
  required String pAttr,
  required String rawTextContent,
}) {
  try {
    final textContent = rawTextContent;
    if (textContent.isEmpty) return null;

    final pParams = pAttr.split(',');
    if (pParams.length < 4) return null;

    final time = double.tryParse(pParams[0]);
    if (time == null || time < 0 || !(time * 1000).isFinite) return null;
    final typeCode = int.tryParse(pParams[1]) ?? 1;
    final fontSize = int.tryParse(pParams[2]) ?? 25;
    final colorCode = int.tryParse(pParams[3]) ?? 16777215;

    final danmakuType = DanmakuMode.fromCode(typeCode).typeName;

    final r = (colorCode >> 16) & 0xFF;
    final g = (colorCode >> 8) & 0xFF;
    final b = colorCode & 0xFF;
    final color = 'rgb($r,$g,$b)';

    // 可选字段: timestamp, senderId, cid
    final timestamp = pParams.length > 4 ? int.tryParse(pParams[4]) : null;
    final senderId = pParams.length > 6 ? pParams[6].trim() : '';
    final danmakuId = pParams.length > 7 ? pParams[7].trim() : '';

    return {
      't': time,
      'c': textContent,
      'y': danmakuType,
      'r': color,
      'fontSize': fontSize,
      'originalType': typeCode,

      if (timestamp != null && timestamp > 0) 'timestamp': timestamp,
      if (senderId.isNotEmpty && senderId != '0') 'senderId': senderId,
      if (danmakuId.isNotEmpty && danmakuId != '0') 'cid': danmakuId,
      'source': 'bilibili', // 标记来源, 便于后续处理
    };
  } catch (_) {
    return null;
  }
}

int parseDanmakuColorToInt(dynamic colorValue) {
  if (colorValue == null) return 0xFFFFFF;

  if (colorValue is int) return colorValue & 0xFFFFFF;
  if (colorValue is num) return colorValue.toInt() & 0xFFFFFF;

  final text = colorValue.toString().trim();
  if (text.isEmpty) return 0xFFFFFF;

  final rgbMatch = RegExp(
    r'rgb\s*\(\s*(\d{1,3})\s*,\s*(\d{1,3})\s*,\s*(\d{1,3})\s*\)',
    caseSensitive: false,
  ).firstMatch(text);
  if (rgbMatch != null) {
    final r = int.tryParse(rgbMatch.group(1) ?? '') ?? 255;
    final g = int.tryParse(rgbMatch.group(2) ?? '') ?? 255;
    final b = int.tryParse(rgbMatch.group(3) ?? '') ?? 255;
    return (_clampColorComponent(r) << 16) |
        (_clampColorComponent(g) << 8) |
        _clampColorComponent(b);
  }

  if (text.startsWith('#')) {
    var hex = text.substring(1);
    if (hex.length == 3) {
      hex = hex.split('').map((c) => '$c$c').join();
    } else if (hex.length == 8) {
      hex = hex.substring(2);
    }
    final parsed = int.tryParse(hex, radix: 16);
    if (parsed != null) return parsed & 0xFFFFFF;
  }

  if (text.startsWith('0x') || text.startsWith('0X')) {
    final parsed = int.tryParse(text.substring(2), radix: 16);
    if (parsed != null) return parsed & 0xFFFFFF;
  }

  final parsed = int.tryParse(text);
  if (parsed != null) return parsed & 0xFFFFFF;

  return 0xFFFFFF;
}

int _clampColorComponent(int value) {
  return value.clamp(0, 255).toInt();
}
