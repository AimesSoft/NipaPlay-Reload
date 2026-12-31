import 'package:flutter/foundation.dart';
import 'package:nipaplay/constants/settings_keys.dart';
import 'package:nipaplay/next/downloads/builtin_download_backend.dart';
import 'package:nipaplay/next/downloads/download_library.dart';
import 'package:nipaplay/next/media/classic_projection.dart';
import 'package:nipaplay/next/media/classic_metadata_view.dart';
import 'package:nipaplay/services/bangumi_service.dart';
import 'package:nipaplay/services/playback_source_service.dart';
import 'package:nipaplay/next/next_core.dart';
import 'package:nipaplay/services/torrent_download_service.dart';
import 'package:nipaplay/utils/globals.dart' as globals;
import 'package:nipaplay/utils/settings_storage.dart';
import 'package:nipaplay/services/server_history_sync_service.dart';
import 'package:nipaplay/services/web_server_service.dart';
import 'package:nipaplay/services/scan_service.dart';
import 'package:nipaplay/services/remote_control_settings.dart';

import 'dandanplay_remote_provider.dart';
import 'emby_provider.dart';
import 'jellyfin_provider.dart';
import 'watch_history_provider.dart';

class ServiceProvider {
  ServiceProvider._();

  static final WebServerService webServer = WebServerService();
  static final JellyfinProvider jellyfinProvider = JellyfinProvider();
  static final EmbyProvider embyProvider = EmbyProvider();
  static final DandanplayRemoteProvider dandanplayRemoteProvider =
      DandanplayRemoteProvider();
  static final WatchHistoryProvider watchHistoryProvider =
      WatchHistoryProvider();
  static final ScanService scanService = ScanService();
  static NextCore? _nextCore;
  static NextCore get nextCore => _nextCore!;
  static final ServerHistorySyncService serverHistorySyncService =
      ServerHistorySyncService.instance;

  static Future<void> initialize({bool deferBackground = false}) async {
    if (!kIsWeb) {
      final native = TorrentDownloadService.instance;
      _nextCore ??= NextCore(
        downloadBackend: BuiltinDownloadBackend(native),
        downloadLibrary: AppDownloadLibrary(native),
        isDownloaderEnabled: () async =>
            globals.isDownloaderSupportedPlatform &&
            await SettingsStorage.loadBool(SettingsKeys.downloaderEnabled,
                defaultValue: true),
        seedAfterCompletion: () => SettingsStorage.loadBool(
            SettingsKeys.downloaderSeedAfterCompletion, defaultValue: false),
        loadImportedKeys: native.loadAutoScannedCompletedTaskKeys,
        classic: WatchHistoryMetadataPort(
            changed: watchHistoryProvider.refresh,
            historyChanges: watchHistoryProvider),
        authorizedRoots: () => scanService.scannedFolders,
      );
    }
    // 可以在这里添加服务的初始化逻辑
    // 并行初始化网络媒体库服务，不等待连接验证完成
    await Future.wait([
      if (!kIsWeb) nextCore.ready,
      jellyfinProvider.initialize(loadCredentials: false),
      embyProvider.initialize(loadCredentials: false),
      dandanplayRemoteProvider.initialize(loadCredentials: false),
    ]);

    if (!kIsWeb) {
      final metadata = ClassicMetadataView(nextCore.media.service.store);
      BangumiService.instance.metadataView = metadata.apply;
      PlaybackSourceService.metadataView = metadata.applyForPath;
    }

    watchHistoryProvider.setScanService(scanService);
    if (!deferBackground) await initializeAfterFirstFrame();
  }

  static Future<void>? _backgroundInitialization;
  static Future<void> initializeAfterFirstFrame() =>
      _backgroundInitialization ??= _initializeBackground();

  static Future<void> _initializeBackground() async {
    await watchHistoryProvider.loadHistory();

    // 初始化服务器观看历史同步（当前仅支持 Jellyfin 下行同步）
    serverHistorySyncService.initialize(
      onHistoryUpdated: () => watchHistoryProvider.refresh(),
    );

    // 远程访问服务：若用户开启了“软件启动自动开启”，则在此启动服务
    try {
      await webServer.loadSettings();
      if (!kIsWeb) {
        final receiverEnabled = await RemoteControlSettings.isReceiverEnabled();
        if (receiverEnabled && !webServer.isRunning) {
          final started = await webServer.startServer();
          if (!started) {
            debugPrint(
              'ServiceProvider: 遥控接收端启动失败: ${webServer.lastStartErrorMessage ?? 'unknown'}',
            );
          }
        }
      }
    } catch (e) {
      debugPrint('ServiceProvider: WebServer 初始化失败: $e');
    }
  }
}
