/// 从不同弹幕数据源的字段中读取统一的发送者身份标识
String? resolveDanmakuSenderId(Map<dynamic, dynamic> item) {
  for (final key in const [
    'senderId',
    'sender',
    'userId',
    'userID',
    'uid',
    'midHash',
    'userHash',
    'hash',
  ]) {
    final value = _nonEmptyDanmakuIdentity(item[key]);
    if (value != null) return value;
  }

  for (final identity in [item['user'], item['sender']]) {
    if (identity is! Map) continue;
    for (final key in const ['id', 'uid', 'hash']) {
      final value = _nonEmptyDanmakuIdentity(identity[key]);
      if (value != null) return value;
    }
  }

  final p = item['p']?.toString().split(',');
  if (p != null && p.length > 3) {
    final value = _nonEmptyDanmakuIdentity(p[3]);
    if (value != null) return value;
  }
  return _nonEmptyDanmakuIdentity(item['cid']);
}

String? _nonEmptyDanmakuIdentity(dynamic value) {
  if (value == null || value is Map || value is Iterable) return null;
  final text = value.toString().trim();
  if (text.isEmpty || text == '0' || text.toLowerCase() == 'null') return null;
  return text;
}

const _normalizedFields = {
  't',
  'c',
  'y',
  'r',
  'time',
  'content',
  'type',
  'color',
  'senderId',
};

/// Convert compact XML fields and full JSON entries without cloning the
/// entire raw map first. A bad row must not invalidate adjacent comments.
List<Map<String, dynamic>> parseDanmakuListInBackground(
    List<dynamic>? rawDanmakuList) {
  final parsed = <Map<String, dynamic>>[];
  if (rawDanmakuList == null) return parsed;
  for (final item in rawDanmakuList) {
    if (item is! Map) continue;
    final content = (item['c'] ?? item['content'])?.toString();
    if (content == null || content.isEmpty) continue;
    final rawTime = item['t'] ?? item['time'];
    final time = rawTime is num
        ? rawTime.toDouble()
        : rawTime is String
            ? double.tryParse(rawTime)
            : rawTime == null && item['sourceTimeMs'] is int
                ? (item['sourceTimeMs'] as int) / 1000
                : null;
    if (time == null || time < 0 || !(time * 1000).isFinite) continue;

    final type = item['type'];
    final mode = item.containsKey('y')
        ? switch (item['y']?.toString().toLowerCase()) {
            'top' => 'top',
            'bottom' => 'bottom',
            _ => 'scroll',
          }
        : type is num && type.isFinite
            ? type.toInt()
            : type?.toString() ?? 'scroll';
    final row = <String, dynamic>{
      'time': time,
      'content': content,
      'type': mode,
      'color': (item['r'] ?? item['color'])?.toString() ?? 'rgb(255,255,255)',
    };
    for (final key in item.keys) {
      if (key is String && !_normalizedFields.contains(key)) {
        row[key] = item[key];
      }
    }
    final sender = resolveDanmakuSenderId(item);
    if (sender != null) row['senderId'] = sender;
    parsed.add(row);
  }
  return parsed;
}
