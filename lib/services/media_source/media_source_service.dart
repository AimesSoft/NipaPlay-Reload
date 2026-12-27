import 'dart:convert';
import 'dart:io';

import 'package:nipaplay/models/database/asset_path_record.dart';
import 'package:nipaplay/models/database/asset_record.dart';
import 'package:nipaplay/services/database/database_service.dart';
import 'package:nipaplay/utils/file_hash.dart';
import 'package:nipaplay/utils/storage_service.dart';
import 'package:path/path.dart' as p;

typedef LocalMediaSource = ({int id, String name, String directory});

/// Only local sources are editable here. Keep other providers' configuration
/// intact when upgrading from a build that already has media_sources.json.
class MediaSourceService {
  int _skipped = 0;
  int get skipped => _skipped;
  MediaSourceService._(this._config, this._entries);
  final File _config;
  Map<String, dynamic> _entries;
  static Future<MediaSourceService>? _opening;
  Future<void> _tail = Future.value();

  static Future<MediaSourceService> open() => _opening ??= _load().catchError(
        (Object error, StackTrace stack) {
          _opening = null;
          Error.throwWithStackTrace(error, stack);
        },
      );

  static Future<MediaSourceService> _load() async {
    final root = await StorageService.getAppStorageDirectory();
    final config = File(p.join(root.path, 'media_sources.json'));
    final entries = await config.exists()
        ? jsonDecode(await config.readAsString()) as Map<String, dynamic>
        : <String, dynamic>{};
    final service = MediaSourceService._(config, entries);
    // Validate before allowing writes to an existing configuration.
    for (final source in service.sources) {
      if (source.id < 0 ||
          !p.isAbsolute(source.directory) ||
          entries[source.id.toString()]?['id'] != source.id) {
        throw const FormatException('媒体源配置无效');
      }
    }
    await DatabaseService.initialize(p.join(root.path, 'nipaplay.db'));
    return service;
  }

  List<LocalMediaSource> get sources => [
        for (final item in _entries.values)
          if (item['type'] == 'local')
            (
              id: item['id'] as int,
              name: item['name'] as String? ?? '',
              directory: item['directory'] as String
            ),
      ];

  // Keep a scan serialized with source edits even if its page is closed.
  Future<T> _run<T>(Future<T> Function() action) {
    final result = _tail.then((_) {
      _skipped = 0;
      return action();
    });
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void> _save(Map<String, dynamic> next) async {
    final tmp = File('${_config.path}.tmp');
    await tmp.writeAsString(jsonEncode(next), flush: true);
    await tmp.rename(_config.path);
    _entries = next;
  }

  Future<void> save(String name, String path, {int? id}) => _run(() async {
        if (name.trim().isEmpty ||
            !p.isAbsolute(path) ||
            !await Directory(path).exists()) {
          throw const FormatException('请输入名称和有效的本地目录绝对路径');
        }
        final directory = p.normalize(path);
        final previous = id == null ? null : _source(id);
        if (sources
            .any((s) => s.id != id && p.equals(s.directory, directory))) {
          throw const FormatException('这个目录已添加');
        }
        var key = id ?? DateTime.now().microsecondsSinceEpoch;
        if (id == null) {
          while (_entries.containsKey('$key')) {
            key++;
          }
        }
        if (previous != null && !p.equals(previous.directory, directory)) {
          await DatabaseService.synchronizeAssetPathRecords(key, {});
        }
        await _save({
          ..._entries,
          '$key': {
            'id': key,
            'type': 'local',
            'name': name.trim(),
            'directory': directory,
          }
        });
      });

  Future<void> remove(int id) => _run(() async {
        _source(id);
        await DatabaseService.synchronizeAssetPathRecords(id, {});
        await _save({..._entries}..remove('$id'));
      });

  LocalMediaSource _source(int id) => sources.singleWhere((s) => s.id == id);

  static const _extensions = {
    '.mkv',
    '.mp4',
    '.avi',
    '.mov',
    '.wmv',
    '.flv',
    '.webm',
    '.m4v',
    '.3gp',
    '.ts',
    '.m2ts',
    '.mpg',
    '.mpeg',
    '.vob',
    '.rmvb',
  };
  static String _time(FileStat stat) => stat.modified.toUtc().toIso8601String();

  static Stream<FileSystemEntity> _children(Directory dir) =>
      dir.list(followLinks: false);

  Future<Map<AssetPathInSource, AssetFileStat>> _list(
    int id,
    Stream<FileSystemEntity> Function(Directory) children, {
    Set<String>? failedDirectories,
    Set<AssetPathInSource>? failedFiles,
  }) async {
    final root = Directory(_source(id).directory);
    final files = <AssetPathInSource, AssetFileStat>{};
    final todo = [root];
    while (todo.isNotEmpty) {
      final directory = todo.removeLast();
      try {
        await for (final entity in children(directory)) {
          if (entity is Directory) {
            todo.add(entity);
            continue;
          }
          if (entity is! File) continue;
          final ext = p.extension(entity.path);
          if (!_extensions.contains(ext.toLowerCase())) continue;
          final relative = p.relative(entity.parent.path, from: root.path);
          final key = (
            path: relative == '.' ? '' : relative,
            nameNoExt: p.basenameWithoutExtension(entity.path),
            ext: ext.substring(1)
          );
          try {
            final stat = await entity.stat();
            if (stat.type == FileSystemEntityType.file) {
              files[key] = (modified: _time(stat), size: stat.size);
              continue;
            }
          } on FileSystemException {
            // Preserve this path without blocking siblings.
          }
          failedFiles?.add(key);
          _skipped++;
        }
      } on FileSystemException {
        if (identical(directory, root)) rethrow;
        failedDirectories?.add(p.relative(directory.path, from: root.path));
        _skipped++;
      }
    }
    return files;
  }

  Future<List<String>> listFiles(int id) => _run(() async {
        final entries = await _list(id, _children);
        return entries.keys.map(_relative).toList()..sort();
      });

  static String _relative(AssetPathInSource key) =>
      p.join(key.path, '${key.nameNoExt}.${key.ext}');

  Future<int> _sync(
      int id, Stream<FileSystemEntity> Function(Directory) children) async {
    final directories = <String>{};
    final inaccessible = <AssetPathInSource>{};
    final files = await _list(id, children,
        failedDirectories: directories, failedFiles: inaccessible);
    await DatabaseService.synchronizeAssetPathRecords(id, files,
        preserveMissing: (key) =>
            inaccessible.contains(key) ||
            directories.any(
                (dir) => p.equals(dir, key.path) || p.isWithin(dir, key.path)));
    return files.length;
  }

  Future<int> _hashPending(int id) async {
    final root = _source(id).directory;
    final pending = await DatabaseService.getAssetPathRecordsNoHash(id);
    var count = 0;
    for (final entry in pending.entries) {
      final file = File(p.join(root, _relative(entry.key)));
      try {
        final before = await file.stat();
        if (before.type != FileSystemEntityType.file ||
            (entry.value != null && _time(before) != entry.value)) {
          _skipped++;
          continue;
        }
        final hash =
            decodeHex(await computeFileHeadMd5(file.path), expectedBytes: 16);
        final after = await file.stat();
        if (after.type != FileSystemEntityType.file ||
            after.size != before.size ||
            after.modified != before.modified) {
          _skipped++;
          continue;
        }
        if (await DatabaseService.registerAssetAtPath(
            id,
            entry.key,
            entry.value,
            DbAssetRecord(hashPre16MiBMd5: hash, size: after.size))) {
          count++;
        }
      } on FileSystemException {
        _skipped++;
      }
    }
    return count;
  }

  Future<int> synchronizeMediaSourceFilesWithDatabase(
    int id, {
    Stream<FileSystemEntity> Function(Directory) children = _children,
  }) =>
      _run(() => _sync(id, children));
  Future<int> updateAssetPathRecordsHash(int id) =>
      _run(() => _hashPending(id));
  Future<int> registerMediaSourceFilesToDatabase(int id) => _run(() async {
        await _sync(id, _children);
        return _hashPending(id);
      });
}
