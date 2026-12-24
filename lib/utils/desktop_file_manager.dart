import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

/// A file on this desktop. Playback URLs (including local proxy URLs) do not
/// identify a file the user can reveal or whose path they can copy.
String? desktopFilePath(String? location) {
  if (kIsWeb || location == null || location.isEmpty) return null;
  if (p.isAbsolute(location)) return location;
  // Uri.parse normalizes file:relative.mkv into file:///relative.mkv.
  if (!location.toLowerCase().startsWith('file:/')) return null;
  final uri = Uri.tryParse(location);
  if (uri == null || uri.hasQuery || uri.hasFragment) {
    return null;
  }
  try {
    final path = uri.toFilePath();
    return p.isAbsolute(path) ? path : null;
  } on UnsupportedError {
    return null;
  } on ArgumentError {
    return null;
  } on FormatException {
    return null;
  }
}

/// Ask the desktop to show an already resolved local path. Linux opens the
/// containing directory. Windows and macOS can select the file itself.
Future<bool> revealDesktopFile(String native) async {
  if (kIsWeb || !p.isAbsolute(native)) return false;
  final result = switch (Platform.operatingSystem) {
    'macos' => await Process.run('/usr/bin/open', ['-R', native]),
    'windows' => await Process.run('explorer.exe', ['/select,', native]),
    'linux' => await Process.run('xdg-open', [p.dirname(native)]),
    _ => null,
  };
  return result?.exitCode == 0;
}
