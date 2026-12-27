import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:video_player/video_player.dart';

import 'mdk_player_adapter.dart' show probeLocalFrameRate;

/// video_player exposes the size and duration but no frame rate. Only probe
/// a local file, on demand. Never start another stream to estimate timing.
Future<double?> videoPlayerFrameRate(
  VideoPlayerController controller, {
  Future<double?> Function(String) probe = probeLocalFrameRate,
}) async {
  if (kIsWeb ||
      !controller.value.isInitialized ||
      controller.dataSourceType != DataSourceType.file) {
    return null;
  }
  try {
    final file = Uri.parse(controller.dataSource);
    if (file.scheme != 'file' || file.host.isNotEmpty) return null;
    final rate =
        await probe(file.toFilePath()).timeout(const Duration(seconds: 2));
    return rate != null && rate.isFinite && rate > 0 ? rate : null;
  } catch (_) {
    return null;
  }
}
