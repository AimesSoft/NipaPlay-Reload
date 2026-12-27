import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:nipaplay/services/update_service.dart';
import 'package:nipaplay/utils/app_build_info.dart';
import 'package:pub_semver/pub_semver.dart';

export 'package:nipaplay/services/update_service.dart' show releaseVersion;

/// Next follows published 2.x+ releases, including alpha/beta.
Future<UpdateInfo> checkNextUpdate() async {
  var current = '';
  try {
    current = await loadAppVersion();
    final bytes = await UpdateService.fetchReleaseBytes(latestOnly: false);
    // The list includes every platform's installers for up to 100 versions.
    // Keep the asset lists and superseded release notes off the UI isolate.
    if (bytes.length > 256 * 1024) {
      return await compute(_readNextUpdate, (current, bytes),
          debugLabel: 'NipaPlay release list');
    }
    return _readNextUpdate((current, bytes));
  } catch (_) {
    return UpdateInfo.failed(current, '没能读取 Next 版本列表，请稍后重试');
  }
}

UpdateInfo _readNextUpdate((String, Uint8List) request) {
  final (current, bytes) = request;
  final release = selectNextRelease(jsonDecode(utf8.decode(bytes)) as List);
  if (release == null) {
    return UpdateInfo.failed(current, '还没有公开的 Next 版本');
  }
  return UpdateInfo.fromRelease(current, release, stableOnly: false);
}

Map<String, Object?>? selectNextRelease(List<Object?> releases) {
  Map<String, Object?>? selected;
  Version? highest;
  for (final raw in releases) {
    if (raw is! Map || raw['draft'] == true || raw['tag_name'] is! String) {
      continue;
    }
    final version = releaseVersion(raw['tag_name'] as String);
    if (version == null || version.major < 2) continue;
    if (highest == null || version.compareTo(highest) > 0) {
      highest = version;
      selected = Map<String, Object?>.from(raw);
    }
  }
  return selected;
}
