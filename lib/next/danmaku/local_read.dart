import 'dart:io';
import 'dart:isolate';

import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/utils/local_danmaku_bytes.dart';

import 'import.dart';
import 'source.dart';

typedef _FileVersion = ({int size, DateTime modified, DateTime changed});
typedef LocalDanmakuTrack = ({JsonMap facts, List<DanmakuEntry> entries});

Future<_FileVersion> _version(File file) async {
  final stat = await file.stat();
  if (stat.type != FileSystemEntityType.file) {
    throw FileSystemException('Not a readable danmaku file', file.path);
  }
  return (size: stat.size, modified: stat.modified, changed: stat.changed);
}

Future<LocalDanmakuTrack> readSidecar(String path) =>
    Isolate.run(() => _read(path, facts: true, entries: true));

/// Catalogue scans need the histogram, not the full set of playback objects.
Future<JsonMap> readSidecarFacts(String path) =>
    Isolate.run(() => readSidecarFactsHere(path));

Future<JsonMap> readSidecarFactsHere(String path) async =>
    (await _read(path, facts: true, entries: false)).facts;

Future<LocalDanmakuTrack> _read(
  String path, {
  required bool facts,
  required bool entries,
  _FileVersion? expected,
}) async {
  final watch = Stopwatch()..start();
  final file = File(path);
  final before = await _version(file);
  final changed = FileSystemException('Danmaku changed while reading', path);
  if (expected != null && before != expected) throw changed;
  final bytes = await file.readAsBytes();
  if (bytes.length != before.size) throw changed;
  final data = prepareLocalDanmakuBytes(bytes);
  final rows = data['comments'] as List<Map<String, dynamic>>;
  final platform = data['platform'] as String;
  final videoId = data['platformVideoId'] as String?;
  final comments = <DanmakuEntry>[];
  final times = <String, int>{};
  for (var i = 0; i < rows.length; i++) {
    final row = rows[i];
    if (entries) {
      comments.add(classicDanmakuEntry(
        row,
        i,
        'local',
        path,
        platform: platform == 'unknown'
            ? row['source']?.toString() ?? 'unknown'
            : platform,
        originVideoId: row['platformVideoId']?.toString() ?? videoId,
        preserveDeclaredOrigin: true,
      ));
    }
    if (facts) {
      final t = ((row['time'] as num) * 1000).round().toString();
      times[t] = (times[t] ?? 0) + 1;
    }
  }
  if (before != await _version(file)) throw changed;
  return (
    facts: facts
        ? <String, Object?>{
            'path': path,
            'available': true,
            'platform': platform,
            'platformVideoId': videoId,
            'size': before.size,
            'modifiedAt': before.modified.toUtc().toIso8601String(),
            'changedAt': before.changed.toUtc().toIso8601String(),
            'readAt': DateTime.now().toUtc().toIso8601String(),
            'readMs': watch.elapsedMilliseconds,
            'count': rows.length,
            'timeCounts': times,
          }
        : const <String, Object?>{},
    entries: comments,
  );
}

Future<List<DanmakuEntry>> _decode(String path, _FileVersion version) =>
    Isolate.run(() async =>
        (await _read(path, facts: false, entries: true, expected: version))
            .entries);

/// The entries are immutable. Each consumer owns its list so a sort or filter
/// in one player cannot affect the next reader of the same file.
final class LocalDanmakuReader {
  LocalDanmakuReader({
    this.maxFiles = 4,
    this.maxEntries = 100000,
    this.maxBytes = 16 * 1024 * 1024,
  });

  final int maxFiles, maxEntries, maxBytes;
  final _cache =
      <String, ({_FileVersion version, List<DanmakuEntry> entries})>{};
  final _pending =
      <String, ({_FileVersion version, Future<List<DanmakuEntry>> read})>{};

  Future<List<DanmakuEntry>> read(String path, {int? fileSizeLimit}) async {
    final version = await _version(File(path));
    if (fileSizeLimit != null && version.size > fileSizeLimit) {
      throw const FormatException('Local danmaku file is too large');
    }
    final cached = _cache.remove(path);
    if (cached != null && cached.version == version) {
      _cache[path] = cached;
      return List.of(cached.entries);
    }
    final pending = _pending[path];
    if (pending != null && pending.version == version) {
      return List.of(await pending.read);
    }
    final read = _decode(path, version);
    _pending[path] = (version: version, read: read);
    try {
      final entries = await read;
      if (identical(_pending[path]?.read, read) &&
          entries.length <= maxEntries &&
          version.size <= maxBytes) {
        _cache[path] = (version: version, entries: entries);
        _evict();
      }
      return List.of(entries);
    } finally {
      if (identical(_pending[path]?.read, read)) _pending.remove(path);
    }
  }

  void _evict() {
    var count = 0, bytes = 0;
    for (final item in _cache.values) {
      count += item.entries.length;
      bytes += item.version.size;
    }
    while (_cache.isNotEmpty &&
        (_cache.length > maxFiles || count > maxEntries || bytes > maxBytes)) {
      final removed = _cache.remove(_cache.keys.first)!;
      count -= removed.entries.length;
      bytes -= removed.version.size;
    }
  }
}

final _reader = LocalDanmakuReader();

Future<List<DanmakuEntry>> readSidecarEntries(String path,
        {int? fileSizeLimit}) =>
    _reader.read(path, fileSizeLimit: fileSizeLimit);
