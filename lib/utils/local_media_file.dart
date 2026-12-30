import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:nipaplay/services/file_picker_service.dart';
import 'package:nipaplay/utils/globals.dart' as globals;
import 'package:nipaplay/utils/ios_container_path_fixer.dart';

final RegExp _uriScheme = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.\-]*://');

/// Whether [path] is a plain file on this device that cannot be opened now.
///
/// Remote and content URIs are never reported missing: only their own source
/// can tell. Neither is a drive that takes too long to answer, nor a HarmonyOS
/// path, which may only be waiting for directory access.
Future<bool> isLocalMediaFileMissing(String path) async {
  if (kIsWeb || path.isEmpty || _uriScheme.hasMatch(path)) return false;
  if (globals.isHarmonyOS) return false;
  try {
    return !await _exists(path).timeout(const Duration(seconds: 2));
  } catch (_) {
    return false;
  }
}

Future<bool> _exists(String path) async {
  if (await File(path).exists()) return true;
  if (!Platform.isIOS && !Platform.isMacOS) return false;
  // The app container moves between iOS installs, and macOS may first need the
  // security-scoped bookmark.
  return await iOSContainerPathFixer.validateAndFixFilePath(path) != null ||
      await FilePickerService().getValidFilePath(path) != null;
}
