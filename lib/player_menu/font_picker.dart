import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/cupertino.dart' show CupertinoDialogAction;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart'
    show AlertDialog, BuildContext, Navigator, Text, TextButton, Theme, Widget;
import 'package:nipaplay/widgets/in_view_dialog.dart';
import 'package:flutter/services.dart';
import 'package:nipaplay/utils/font_library.dart';
import 'package:path/path.dart' as p;

/// File selector on iOS requires uniform type identifiers even for a single
/// file. Keep the specific identifiers for providers that omit public.font.
const fontFileTypes = XTypeGroup(
  label: 'Font',
  extensions: ['ttf', 'otf', 'ttc', 'otc'],
  uniformTypeIdentifiers: [
    'public.font',
    'public.truetype-ttf-font',
    'public.truetype-collection-font',
    'public.opentype-font',
    'public.opentype-collection-font',
  ],
);

const _folderChannel = MethodChannel('nipaplay/font_folder');
bool _picking = false;

Future<List<String>> _selectFiles(bool multiple) async {
  if (multiple) {
    final files = await openFiles(acceptedTypeGroups: const [fontFileTypes]);
    return files.map((file) => file.path).toList();
  }
  final file = await openFile(acceptedTypeGroups: const [fontFileTypes]);
  return [if (file != null) file.path];
}

/// Returns feedback for the current menu, or null for cancellation. UIKit
/// accepts only one document picker at a time, even across different menus.
Future<String?> pickPlayerFonts({
  required Future<FontImportResult> Function(List<String>) importFiles,
  bool folder = false,
  bool multiple = true,
  bool danmaku = false,
}) async {
  if (_picking) return null;
  _picking = true;
  var releaseFolder = false;
  try {
    final List<String> paths;
    if (folder) {
      final ios = !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;
      final path = ios
          ? await _folderChannel.invokeMethod<String>('pick')
          : await getDirectoryPath();
      if (path == null || path.isEmpty) return null;
      releaseFolder = ios;
      final files = await listFontFiles(Directory(path));
      if (files.isEmpty) return '文件夹中没有 TTF、OTF、TTC 或 OTC 字体';
      paths = files.map((file) => file.path).toList();
    } else {
      paths = await _selectFiles(multiple);
      if (paths.isEmpty) return null;
    }

    final result = await importFiles(paths);
    if (result.paths.isEmpty) return '未能导入，请选择可读取的有效字体文件';
    return [
      if (result.added > 0) '已导入 ${result.added} 个字体',
      if (result.existing > 0) '${result.existing} 个已在字体库中',
      if (result.failed > 0) '跳过 ${result.failed} 个无效或不可读的文件',
      if (danmaku) '已应用 ${p.basename(result.paths.last)}',
    ].join('，');
  } on FileSystemException {
    return '无法读取或保存字体，请检查文件权限和可用空间';
  } on FormatException {
    return '字体加载失败，请选择其他字体文件';
  } catch (error) {
    debugPrint('[FontPicker] ${error.runtimeType}');
    return folder ? '无法导入该文件夹，请尝试直接选择字体文件' : '无法导入字体，请关闭其他弹窗后重试';
  } finally {
    if (releaseFolder) {
      try {
        await _folderChannel.invokeMethod<void>('release');
      } catch (error) {
        debugPrint('[FontPicker] 释放文件夹访问权限失败 ${error.runtimeType}');
      }
    }
    _picking = false;
  }
}

String playerFontDirectoryLabel(String path) {
  if (path.isEmpty) return '默认字体';
  if (defaultTargetPlatform == TargetPlatform.iOS ||
      defaultTargetPlatform == TargetPlatform.android) {
    if (p.basename(path) == 'subtitle_fonts') return '应用内字体库';
    if (p.basename(path).toLowerCase() == 'fonts') return '视频目录中的字体文件夹';
  }
  return path;
}

/// The shared folder contains user-imported files as well as downloaded fonts.
Future<String?> clearPlayerFontLibrary(
  BuildContext context,
  Future<bool> Function() clear,
) async {
  if (_picking) return '正在导入字体，请稍后再试';
  final confirmed = await showInViewDialog<bool>(
    context: context,
    builder: (dialog) {
      final platform = Theme.of(dialog).platform;
      Widget action(String text, bool remove) {
        void close() => Navigator.of(dialog).pop(remove);
        if (platform == TargetPlatform.iOS ||
            platform == TargetPlatform.macOS) {
          return CupertinoDialogAction(
            isDestructiveAction: remove,
            onPressed: close,
            child: Text(text),
          );
        }
        return TextButton(onPressed: close, child: Text(text));
      }

      return AlertDialog.adaptive(
        title: const Text('清空字体库？'),
        content:
            const Text('字幕和弹幕共用这个字体库。清空后会移除已导入和下载的字体，并重置相关字体设置。字体库以外的文件不受影响。'),
        actions: [action('取消', false), action('清空', true)],
      );
    },
  );
  if (confirmed != true || !context.mounted) return null;
  if (_picking) return '正在导入字体，请稍后再试';
  return await clear() ? '已清空字体库' : '未能完全清空字体库，请稍后重试';
}
