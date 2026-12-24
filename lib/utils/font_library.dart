import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:nipaplay/constants/media_extensions.dart';
import 'package:path/path.dart' as p;

bool isFontFile(String path) =>
    fontExtensions.contains(p.extension(path).toLowerCase());

Future<List<File>> listFontFiles(Directory dir) async {
  final files = <File>[];
  await for (final entity in dir.list(followLinks: false)) {
    if (entity is File && isFontFile(entity.path)) files.add(entity);
  }
  return files..sort((a, b) => a.path.compareTo(b.path));
}

/// Flutter 和 Erika 都按库中显示的名称查找文件，兼容历史大写后缀。
Future<String?> findFontPath(String dir, String names) async {
  if (dir.isEmpty || names.isEmpty) return null;
  List<File>? files;
  for (final raw in names.split(',')) {
    final name = raw.trim();
    if (name.isEmpty ||
        p.basename(name) != name ||
        name == '..' ||
        name == '.') {
      continue;
    }
    for (final ext in fontExtensions) {
      final file = File(p.join(dir, '$name$ext'));
      if (await file.exists()) return file.path;
    }
    try {
      files ??= await listFontFiles(Directory(dir));
      for (final file in files) {
        if (p.basenameWithoutExtension(file.path) == name) return file.path;
      }
    } on FileSystemException {
      return null;
    }
  }
  return null;
}

class FontImportResult {
  const FontImportResult(this.paths, {this.added = 0, this.failed = 0});
  final List<String> paths;
  final int added;
  final int failed;
  int get existing => paths.length - added;
}

/// 字幕与弹幕共享同一目录。串行提交，使同时发起的导入也能复用同一份文件。
Future<void> _pendingImport = Future<void>.value();

Future<FontImportResult> importFontFiles(
    Directory library, Iterable<String> sources) {
  final paths = sources.toSet().toList();
  if (paths.isEmpty) return Future.value(const FontImportResult([]));
  final result =
      _pendingImport.then((_) => Isolate.run(() => _import(library, paths)));
  _pendingImport = result.then<void>((_) {}, onError: (Object _) {});
  return result;
}

FontImportResult _import(Directory library, List<String> sources) {
  library.createSync(recursive: true);
  final byName = <String, List<File>>{};
  void remember(File file) {
    final key = p.basenameWithoutExtension(file.path).toLowerCase();
    (byName[key] ??= []).add(file);
  }

  for (final entry in library.listSync(followLinks: false)) {
    if (entry is File && isFontFile(entry.path)) remember(entry);
  }
  final paths = <String>{};
  var added = 0;
  var failed = 0;
  for (final path in sources) {
    final source = File(path);
    try {
      if (!isFontFile(path) ||
          !source.existsSync() ||
          !_hasFontHeader(source)) {
        failed++;
        continue;
      }
      // 字体选择用逗号分隔，避免文件名在下一次启动时被拆成多个字体。
      var stem = p.basenameWithoutExtension(path).trim().replaceAll(',', '，');
      // 不允许手动导入的字体进入自动清理使用的保留命名空间。
      if (isSharedAttachmentStem(stem.toLowerCase()) &&
          !p.equals(source.parent.absolute.path, library.absolute.path)) {
        stem = '$stem (导入)';
      }
      if (stem.isEmpty) {
        failed++;
        continue;
      }
      final ext = p.extension(path).toLowerCase();
      for (var i = 1;; i++) {
        final name = i == 1 ? stem : '$stem ($i)';
        final matches = byName[name.toLowerCase()];
        if (matches != null) {
          final existing =
              matches.where((file) => _sameBytes(file, source)).firstOrNull;
          if (existing == null) continue;
          paths.add(existing.path);
          break;
        }
        final target = File(p.join(library.path, '$name$ext'));
        if (FileSystemEntity.typeSync(target.path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          continue;
        }
        // 先写入本目录的临时文件，失败时保留原库，避免半份字体出现在列表里。
        final temp = library.createTempSync('.font-');
        try {
          final copy = source.copySync(p.join(temp.path, 'font'));
          if (!_hasFontHeader(copy)) throw FileSystemException('无效字体', path);
          target.createSync(exclusive: true);
          try {
            copy.renameSync(target.path);
          } on FileSystemException {
            target.deleteSync();
            rethrow;
          }
        } finally {
          temp.deleteSync(recursive: true);
        }
        remember(target);
        paths.add(target.path);
        added++;
        break;
      }
    } on FileSystemException {
      failed++;
    }
  }
  return FontImportResult(paths.toList(), added: added, failed: failed);
}

Future<bool> hasFontHeader(File file) =>
    Isolate.run(() => _hasFontHeader(file));

/// 检查 SFNT / TTC 头、首个字体的表目录与边界。字形解码仍交给渲染引擎。
bool _hasFontHeader(File source) {
  final input = source.openSync();
  try {
    final size = input.lengthSync();
    if (size < 28) return false;
    var header = ByteData.sublistView(input.readSync(12));
    if (header.lengthInBytes < 12) return false;
    if (header.getUint32(0) == 0x74746366) {
      // ttcf
      final count = header.getUint32(8);
      if (count == 0 || 12 + count * 4 > size) return false;
      final first = input.readSync(4);
      if (first.length < 4) return false;
      final offset = ByteData.sublistView(first).getUint32(0);
      if (offset < 12 + count * 4 || offset + 12 > size) return false;
      input.setPositionSync(offset);
      header = ByteData.sublistView(input.readSync(12));
      if (header.lengthInBytes < 12) return false;
    }
    const versions = {0x00010000, 0x4f54544f, 0x74727565, 0x74797031};
    if (!versions.contains(header.getUint32(0))) return false;
    final count = header.getUint16(4);
    if (count == 0 || input.positionSync() + count * 16 > size) return false;
    final tables = ByteData.sublistView(input.readSync(count * 16));
    if (tables.lengthInBytes != count * 16) return false;
    var hasHead = false;
    for (var i = 0; i < count * 16; i += 16) {
      final length = tables.getUint32(i + 12);
      if (tables.getUint32(i + 8) + length > size) return false;
      if (tables.getUint32(i) == 0x68656164 && length >= 54) hasHead = true;
    }
    return hasHead;
  } finally {
    input.closeSync();
  }
}

/// 同名但不同内容的文件需要保留两份，即使长度恰好相同。
bool _sameBytes(File a, File b) {
  if (FileSystemEntity.identicalSync(a.path, b.path)) return true;
  if (a.lengthSync() != b.lengthSync()) return false;
  final left = a.openSync();
  try {
    final right = b.openSync();
    try {
      final first = Uint8List(64 * 1024);
      final second = Uint8List(first.length);
      while (true) {
        final n = left.readIntoSync(first);
        if (n != right.readIntoSync(second)) return false;
        if (n == 0) return true;
        for (var i = 0; i < n; i++) {
          if (first[i] != second[i]) return false;
        }
      }
    } finally {
      right.closeSync();
    }
  } finally {
    left.closeSync();
  }
}
