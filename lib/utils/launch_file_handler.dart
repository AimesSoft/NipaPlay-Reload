import 'package:flutter/foundation.dart';
import 'package:nipaplay/models/playable_item.dart';
import 'package:nipaplay/models/watch_history_model.dart';
import 'package:nipaplay/plugins/url_resolver.dart';
import 'package:nipaplay/services/file_association_service.dart';
import 'package:nipaplay/services/playback_service.dart';
import 'package:nipaplay/services/plugin_playback_service.dart';
import 'package:nipaplay/utils/globals.dart' as globals;
import 'package:path/path.dart' as path;

class LaunchFileHandler {
  static Future<void> handle(
    String filePath, {
    void Function(String message)? onError,
  }) async {
    try {
      debugPrint('[FileAssociation] 处理启动文件: $filePath');

      if (FileAssociationService.isNetworkUrl(filePath)) {
        await _handleUrl(filePath);
        return;
      }

      WatchHistoryItem? historyItem =
          await WatchHistoryManager.getHistoryItem(filePath);

      historyItem ??= WatchHistoryItem(
        filePath: filePath,
        animeName: path.basenameWithoutExtension(filePath),
        watchProgress: 0,
        lastPosition: 0,
        duration: 0,
        lastWatchTime: DateTime.now(),
      );

      final playableItem = PlayableItem(
        videoPath: filePath,
        title: historyItem.animeName,
        historyItem: historyItem,
      );

      await PlaybackService().play(playableItem);
      debugPrint('[FileAssociation] 启动文件已提交给PlaybackService');
    } catch (e) {
      debugPrint('[FileAssociation] 启动文件播放失败: $e');
      onError?.call('无法播放启动文件: $e');
    }
  }

  /// 与“输入链接”一致：先交给插件解析，未命中则直接播放链接。
  static Future<void> _handleUrl(String url) async {
    PlayableItem? resolved;
    final context = globals.navigatorKey.currentContext;
    if (context != null && url.startsWith(RegExp('https?://'))) {
      try {
        resolved = await PluginPlaybackService.prepare(context, url);
      } on PluginResolutionCancelled {
        return;
      }
    }
    // false 只来自取消选集或界面已关闭，播放出错会抛到 handle 的 onError。
    final started =
        await PlaybackService().play(resolved ?? PlayableItem(videoPath: url));
    debugPrint(
        '[FileAssociation] 启动链接${started ? '已提交给PlaybackService' : '未开始播放'}');
  }
}
