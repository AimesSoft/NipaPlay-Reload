import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/services/danmaku_cache_manager.dart';
import 'package:nipaplay/utils/storage_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late Directory dir;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('nipaplay_comment_cache_');
    StorageService.debugAppStorageDirectoryOverride = root;
    dir = Directory('${root.path}/cache/danmaku');
    await dir.create(recursive: true);
  });
  tearDown(DanmakuCacheManager.clearAllCache);
  tearDownAll(() async {
    StorageService.debugAppStorageDirectoryOverride = null;
    await root.delete(recursive: true);
  });

  Map<String, dynamic> entry(int i) =>
      {'time': i * .1, 'content': '弹幕 $i', 'type': 1, 'color': 0};

  File cached(String id) => File('${dir.path}/danmaku_cache_$id.json');

  Future<void> releaseMemory() =>
      DanmakuCacheManager.maintainRecoverableCache(() async {});

  Future<List<dynamic>?> read(String id) =>
      DanmakuCacheManager.getDanmakuFromCache(id);

  test('input and output changes never alter cached comment rows', () async {
    final original = [entry(1), entry(1), entry(2)];
    await DanmakuCacheManager.saveDanmakuToCache('saved', 19000, original);
    original.first['content'] = 'changed';
    final first = (await read('saved'))!;
    expect(first, [entry(1), entry(2)]);
    expect(() => first.first['time'] = 4, throwsUnsupportedError);
    first.clear();
    expect(await read('saved'), [entry(1), entry(2)]);
    await releaseMemory();
    final fromDisk = (await read('saved'))!;
    expect(() => fromDisk.first['time'] = 4, throwsUnsupportedError);
    fromDisk.clear();
    expect(await read('saved'), [entry(1), entry(2)]);
  });

  test('a large batch round trips with its sidecar and no scratch files',
      () async {
    final rows = List.generate(3000, entry);
    await DanmakuCacheManager.saveDanmakuToCache(
        'large', 19000, [...rows, ...rows]);
    await releaseMemory();
    final file = cached('large');
    final meta = File('${file.path}.meta');
    final sidecar = jsonDecode(await meta.readAsString());
    expect(sidecar['count'], rows.length);
    expect(await meta.length(), lessThan(256));
    expect(await dir.list().length, 2);
    expect(await DanmakuCacheManager.isCacheValid('large'), isTrue);
    expect(await read('large'), rows);
    final onDisk = jsonDecode(await file.readAsString());
    expect(onDisk['comments'], rows);
  });

  test('expiring or malformed data does not poison the following read',
      () async {
    for (final timestamp in [
      0,
      DateTime.now().add(const Duration(days: 3)).millisecondsSinceEpoch
    ]) {
      await cached('old').writeAsString(jsonEncode({
        'timestamp': timestamp,
        'animeId': 18000,
        'comments': [entry(0)],
      }));
      expect(await DanmakuCacheManager.isCacheValid('old'), isFalse);
      expect(
          await DanmakuCacheManager.getDanmakuFromCache('old',
              allowExpired: true),
          isNull);
    }
    await cached('broken').writeAsString('{broken');
    expect(await DanmakuCacheManager.isCacheValid('broken'), isFalse);
    expect(await read('broken'), isNull);
    await DanmakuCacheManager.saveDanmakuToCache('broken', 1, [entry(1)]);
    expect(await read('broken'), [entry(1)]);
  });

  test('legacy files get deduplicated once and keep their original order',
      () async {
    await cached('legacy').writeAsString(jsonEncode({
      'timestamp': DateTime.now().millisecondsSinceEpoch,
      'animeId': 100,
      'comments': [entry(3), entry(1), entry(3), entry(2)],
    }));
    final comments = await read('legacy');
    expect(comments, [entry(3), entry(1), entry(2)]);
    expect(await read('legacy'), comments);
  });

  test('the memory cache evicts least recently used episodes', () async {
    for (var i = 0; i < 8; i++) {
      await DanmakuCacheManager.saveDanmakuToCache('$i', 1, [entry(i)]);
    }
    expect(await read('0'), [entry(0)]);
    await DanmakuCacheManager.saveDanmakuToCache('8', 1, [entry(8)]);
    await cached('0').delete();
    await cached('1').delete();
    expect(await read('0'), [entry(0)]);
    expect(await read('1'), isNull);
    expect(await read('8'), [entry(8)]);
  });

  test('recreates an evicted directory before the next disk save', () async {
    await DanmakuCacheManager.saveDanmakuToCache('a', 10, [entry(1)]);
    await dir.delete(recursive: true);
    await DanmakuCacheManager.saveDanmakuToCache('b', 10, [entry(2)]);
    await releaseMemory();
    expect(await read('b'), [entry(2)]);
  });

  test('switching storage locations isolates memory and disk', () async {
    final other = await Directory.systemTemp.createTemp('np-alt-cache-');
    try {
      await DanmakuCacheManager.saveDanmakuToCache('same', 10, [entry(1)]);
      StorageService.debugAppStorageDirectoryOverride = other;
      expect(await read('same'), isNull);
      await DanmakuCacheManager.saveDanmakuToCache('same', 10, [entry(2)]);
      await releaseMemory();
      expect(await read('same'), [entry(2)]);
      StorageService.debugAppStorageDirectoryOverride = root;
      expect(await read('same'), [entry(1)]);
    } finally {
      StorageService.debugAppStorageDirectoryOverride = root;
      await other.delete(recursive: true);
    }
  });
}
