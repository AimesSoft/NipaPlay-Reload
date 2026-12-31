import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/constants/settings_keys.dart';
import 'package:nipaplay/providers/downloader_settings_provider.dart';
import 'package:nipaplay/services/torrent_download_service.dart';
import 'package:nipaplay/utils/globals.dart' as globals;
import 'package:nipaplay/utils/settings_storage.dart';
import 'package:nipaplay/utils/storage_service.dart';

import '../downloads/download_paths.dart';
import 'registry.dart';

abstract final class DownloadSettings {
  static DownloaderSettingsProvider? provider;

  static List<SettingEntry> entries() {
    SettingEntry toggle(
            String key,
            String storageKey,
            String title,
            String description,
            Future<void> Function(DownloaderSettingsProvider, bool) setter,
            {bool initial = true}) =>
        SettingEntry(
          key: key,
          title: title,
          description: description,
          schema: const BooleanSchema(),
          defaultValue: initial,
          storageKey: storageKey,
          reader: 'SettingsStorage.loadBool',
          writer: switch (key) {
            'download.enabled' => 'DownloaderSettingsProvider.setEnabled',
            'download.seedAfterCompletion' =>
              'DownloaderSettingsProvider.setSeedAfterCompletion',
            'download.createFolderForTask' =>
              'DownloaderSettingsProvider.setCreateFolderForTask',
            _ => 'DownloaderSettingsProvider.setAutoScanCompletedTasks',
          },
          visible: () => globals.isDownloaderSupportedPlatform,
          appliesTo: const {
            'capabilities': ['downloader']
          },
          appliesNow: () => globals.isDownloaderSupportedPlatform,
          appliesReason: () =>
              globals.isDownloaderSupportedPlatform ? null : '当前平台不支持下载器。',
          decodeStorage: (value) => value ?? initial,
          read: () =>
              SettingsStorage.loadBool(storageKey, defaultValue: initial),
          write: (value) async {
            final attached = provider;
            if (attached == null) {
              throw const Failure(FailureCode.unavailable,
                  'Downloader settings are not attached.');
            }
            await attached.loaded;
            await setter(attached, value as bool);
          },
        );
    return [
      toggle(
          'download.enabled',
          SettingsKeys.downloaderEnabled,
          '启用本机 BT',
          '关闭后停止本机 BT 会话并阻止恢复，保留文件和进度。不影响 Seedbox 或 HTTP。',
          (p, v) => p.setEnabled(v)),
      toggle(
          'download.seedAfterCompletion',
          SettingsKeys.downloaderSeedAfterCompletion,
          '允许本机 BT 上传和完成后做种',
          '默认不上传，下载完成后自动暂停。更改会停止当前本机会话，不会自动恢复已暂停的种子。不影响远端。',
          (p, v) => p.setSeedAfterCompletion(v),
          initial: false),
      toggle(
          'download.createFolderForTask',
          SettingsKeys.downloaderCreateFolderForTask,
          '下载时创建同名文件夹',
          '用于新任务；download.add 可单次覆盖。',
          (p, v) => p.setCreateFolderForTask(v)),
      toggle(
          'download.autoScanCompletedTasks',
          SettingsKeys.downloaderAutoScanCompletedTasks,
          'Classic 下载完成后自动识别',
          '仅控制 Classic 的完成后扫描。Next 始终登记已验证文件，不运行 Classic 匹配；作品与剧集身份由 Agent 显式绑定。',
          (p, v) => p.setAutoScanCompletedTasks(v)),
      SettingEntry(
        key: 'download.directory',
        title: '默认下载目录',
        description:
            '新任务的绝对路径；空字符串恢复应用默认目录。操作系统目录授权使用 playback.authorize_directory。不会移动已有任务。',
        schema: const StringSchema(),
        defaultValue: '',
        scope: 'device',
        storageKey: SettingsKeys.torrentDownloadDirectory,
        reader:
            'SettingsStorage.loadString / StorageService.getDownloadsDirectory',
        writer: 'TorrentDownloadService.setDownloadDirectory',
        visible: () => globals.isDownloaderSupportedPlatform,
        appliesTo: const {
          'capabilities': ['downloader']
        },
        appliesNow: () => globals.isDownloaderSupportedPlatform,
        appliesReason: () =>
            globals.isDownloaderSupportedPlatform ? null : '当前平台不支持下载器。',
        decodeStorage: (value) => value ?? '',
        read: () async {
          final saved = await SettingsStorage.loadString(
              SettingsKeys.torrentDownloadDirectory);
          return saved.isEmpty
              ? (await StorageService.getDownloadsDirectory()).path
              : saved;
        },
        write: (value) async {
          var path = value as String;
          if (path.isEmpty) {
            path = (await StorageService.getDownloadsDirectory()).path;
          }
          validateDownloadDirectory(path);
          await TorrentDownloadService.instance.setDownloadDirectory(path);
        },
      ),
    ];
  }
}
