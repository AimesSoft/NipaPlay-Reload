import 'package:flutter/cupertino.dart' as cupertino;
import 'package:flutter/material.dart';
import 'package:kmbal_ionicons/kmbal_ionicons.dart';
import 'package:nipaplay/l10n/l10n.dart';
import 'package:nipaplay/providers/downloader_settings_provider.dart';
import 'package:nipaplay/providers/service_provider.dart';
import 'package:nipaplay/settings/adaptive_settings_scope.dart';
import 'package:nipaplay/settings/adaptive_settings_widgets.dart';
import 'package:provider/provider.dart';

class DownloaderSettingsContent extends StatelessWidget {
  const DownloaderSettingsContent({super.key});

  @override
  Widget build(BuildContext context) {
    return Consumer<DownloaderSettingsProvider>(
      builder: (context, provider, _) {
        if (!provider.isLoaded) {
          return AdaptiveSettingsPage(
            children: [
              Padding(
                padding: const EdgeInsets.all(32),
                child: Center(
                  child: AdaptiveSettingsScope.isPhoneLayout(context)
                      ? const cupertino.CupertinoActivityIndicator()
                      : const CircularProgressIndicator(),
                ),
              ),
            ],
          );
        }

        return AdaptiveSettingsPage(
          children: [
            AdaptiveSettingsSection(
              dividerIndent: 56,
              children: [
                AdaptiveSettingsTile.toggle(
                  title:
                      _text(context, '启用本机 BT', '啟用本機 BT', 'Enable local BT'),
                  subtitle: _text(
                    context,
                    '关闭后停止本机 BT 并隐藏下载器，不影响 Seedbox 或 HTTP',
                    '關閉後停止本機 BT 並隱藏下載器，不影響 Seedbox 或 HTTP',
                    'Stop local BT and hide the downloader. Seedbox and HTTP are independent.',
                  ),
                  icon: Ionicons.cloud_download_outline,
                  phoneIcon: cupertino.CupertinoIcons.arrow_down_circle,
                  value: provider.enabled,
                  onChanged: (value) async {
                    await provider.setEnabled(value);
                    await _apply(provider);
                  },
                ),
                AdaptiveSettingsTile.toggle(
                  title: _text(context, '本机 BT 下载完成后继续做种', '本機 BT 下載完成後繼續做種',
                      'Keep seeding local BT downloads after completion'),
                  subtitle: _text(
                      context,
                      '下载期间正常上传，默认完成后自动暂停。切换不会打断下载。',
                      '下載期間正常上傳，預設完成後自動暫停。切換不會中斷下載。',
                      'Upload normally while downloading. By default, pause when complete. Changing this does not interrupt downloads.'),
                  icon: Ionicons.cloud_upload_outline,
                  phoneIcon: cupertino.CupertinoIcons.arrow_up_circle,
                  value: provider.seedAfterCompletion,
                  onChanged: (value) async {
                    await provider.setSeedAfterCompletion(value);
                    await _apply(provider);
                  },
                ),
                AdaptiveSettingsTile.toggle(
                  title: _text(
                    context,
                    '下载时创建同名文件夹',
                    '下載時創建同名文件夾',
                    'Create a Folder Per Task',
                  ),
                  subtitle: _text(
                    context,
                    '开启后新任务会放入同名文件夹，文件夹名会忽略后缀名',
                    '開啟後新任務會放入同名文件夾，文件夾名會忽略後綴名',
                    'Put new tasks into a same-name folder without the extension.',
                  ),
                  icon: Ionicons.folder_outline,
                  phoneIcon: cupertino.CupertinoIcons.folder,
                  value: provider.createFolderForTask,
                  onChanged: provider.setCreateFolderForTask,
                ),
                AdaptiveSettingsTile.toggle(
                  title: _text(
                    context,
                    '完成后自动加入媒体库',
                    '完成後自動加入媒體庫',
                    'Auto-add Completed Tasks',
                  ),
                  subtitle: _text(
                    context,
                    '任务下载完成后，仅扫描该任务的视频文件并加入媒体库',
                    '任務下載完成後，僅掃描該任務的影片檔案並加入媒體庫',
                    'Scan only this task’s completed video files into the media library.',
                  ),
                  icon: Ionicons.library_outline,
                  phoneIcon: cupertino.CupertinoIcons.collections,
                  value: provider.autoScanCompletedTasks,
                  onChanged: provider.setAutoScanCompletedTasks,
                ),
              ],
            ),
          ],
        );
      },
    );
  }

  Future<void> _apply(DownloaderSettingsProvider provider) async {
    final runtime = await ServiceProvider.nextCore.downloadsReady;
    await runtime.updateAdmission(
        setting: provider.enabled,
        seedAfterCompletion: provider.seedAfterCompletion);
  }

  String _text(
    BuildContext context,
    String simplified,
    String traditional,
    String english,
  ) {
    final localeName = context.l10n.localeName;
    if (localeName.startsWith('zh_Hant')) {
      return traditional;
    }
    if (localeName.startsWith('en')) {
      return english;
    }
    return simplified;
  }
}
