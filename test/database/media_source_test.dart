import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/models/database/asset_record.dart';
import 'package:nipaplay/services/database/database_service.dart';
import 'package:nipaplay/services/media_source/media_source_service.dart';
import 'package:nipaplay/utils/storage_service.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late Directory folder;
  late MediaSourceService service;
  late Database db;
  late int id;
  late File file;
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('nipaplay-source-');
    StorageService.debugAppStorageDirectoryOverride = root;
    await File(p.join(root.path, 'media_sources.json'))
        .writeAsString(jsonEncode({
      '1': {'id': 1, 'type': 'webDav', 'name': 'Existing'}
    }));
    service = await MediaSourceService.open();
    db =
        await databaseFactoryFfi.openDatabase(p.join(root.path, 'nipaplay.db'));
  });
  setUp(() async {
    folder = await Directory(p.join(root.path, 'videos')).create();
    await service.save('Test', folder.path);
    id = service.sources.single.id;
    final nested = await Directory(p.join(folder.path, 'Season 1')).create();
    file = await File(p.join(nested.path, 'Show.01.MKV'))
        .writeAsString('new video');
    await File(p.join(folder.path, 'notes.txt')).writeAsString('ignore');
  });
  tearDown(() async {
    for (final source in service.sources) {
      await service.remove(source.id);
    }
    if (await folder.exists()) await folder.delete(recursive: true);
  });
  tearDownAll(() async {
    await DatabaseService.close();
    StorageService.debugAppStorageDirectoryOverride = null;
    await root.delete(recursive: true);
  });

  test('first hash joins a real parent, repeat sync preserves the entire row',
      () async {
    expect(await db.getVersion(), 3);
    expect((await db.rawQuery('PRAGMA foreign_keys')).single.values.single, 1);
    expect(await service.synchronizeMediaSourceFilesWithDatabase(id), 1);
    expect(await DatabaseService.getAssetPathRecordsNoHash(id), hasLength(1));
    expect(await service.updateAssetPathRecordsHash(id), 1);
    final hash =
        Uint8List.fromList(md5.convert(utf8.encode('new video')).bytes);
    expect((await DatabaseService.getAssetRecord(hash))?.size, 9);
    expect(
        await DatabaseService.getCommonEpisodeIdByAssetHash(hash), isNotNull);
    final row = (await db.query('path_asset')).single;
    expect(row['asset_pre16mib_md5'], hash);
    expect(await service.registerMediaSourceFilesToDatabase(id), 0);
    expect((await db.query('path_asset')).single, equals(row));
    expect(await db.rawQuery('PRAGMA foreign_key_check'), isEmpty);
  });

  test(
      'a changed file is rehashed, stale writes and partial commits are rejected',
      () async {
    expect(await service.registerMediaSourceFilesToDatabase(id), 1);
    await file.writeAsString('replacement video');
    await file.setLastModified(DateTime.utc(2020));
    await service.synchronizeMediaSourceFilesWithDatabase(id);
    final pending =
        (await DatabaseService.getAssetPathRecordsNoHash(id)).entries.single;
    final hash =
        Uint8List.fromList(md5.convert(utf8.encode('replacement video')).bytes);
    expect(
        await DatabaseService.registerAssetAtPath(
            id, pending.key, 'older', DbAssetRecord(hashPre16MiBMd5: hash)),
        isFalse);
    expect(await DatabaseService.getAssetRecord(hash), isNull);
    await db.execute(
        "CREATE TRIGGER fail_test BEFORE UPDATE ON path_asset BEGIN SELECT RAISE(ABORT, 'test'); END");
    try {
      await expectLater(service.updateAssetPathRecordsHash(id),
          throwsA(isA<DatabaseException>()));
      expect(await DatabaseService.getAssetRecord(hash), isNull);
      expect(await DatabaseService.getAssetPathRecordsNoHash(id), hasLength(1));
    } finally {
      await db.execute('DROP TRIGGER fail_test');
    }
    expect(await service.registerMediaSourceFilesToDatabase(id), 1);
    expect((await db.query('path_asset')).single['asset_pre16mib_md5'], hash);
    expect(await db.rawQuery('PRAGMA foreign_key_check'), isEmpty);
  });

  test('an offline folder never removes paths, and removals are scoped',
      () async {
    await service.synchronizeMediaSourceFilesWithDatabase(id);
    final sibling = await Directory(p.join(root.path, 'second')).create();
    await File(p.join(sibling.path, 'b.mp4')).writeAsString('b');
    await service.save('Other', sibling.path);
    final other = service.sources.singleWhere((s) => s.id != id);
    await service.synchronizeMediaSourceFilesWithDatabase(other.id);
    final offline = await folder.rename('${folder.path}-offline');
    await expectLater(service.synchronizeMediaSourceFilesWithDatabase(id),
        throwsA(isA<FileSystemException>()));
    expect(await db.query('path_asset'), hasLength(2));
    await offline.rename(folder.path);
    await file.delete();
    expect(await service.synchronizeMediaSourceFilesWithDatabase(id), 0);
    expect((await db.query('path_asset')).single['source_id'], other.id);
    await service.remove(other.id);
    expect(await db.query('path_asset'), isEmpty);
    final entries = jsonDecode(
        await File(p.join(root.path, 'media_sources.json')).readAsString());
    expect(entries['1']['name'], 'Existing');
    expect(await db.rawQuery('PRAGMA foreign_key_check'), isEmpty);
  });
  test('a shared file prefix cannot invalidate a stable path', () async {
    const a = (path: '', nameNoExt: 'a', ext: 'mkv');
    const b = (path: '', nameNoExt: 'b', ext: 'mkv');
    const files = {
      a: (modified: '10', size: 17000000),
      b: (modified: '11', size: 19000000)
    };
    await DatabaseService.synchronizeAssetPathRecords(id, files);
    for (final file in files.entries) {
      await DatabaseService.registerAssetAtPath(
          id,
          file.key,
          file.value.modified,
          DbAssetRecord(hashPre16MiBMd5: Uint8List(16), size: file.value.size));
    }
    await DatabaseService.synchronizeAssetPathRecords(id, files);
    expect(await DatabaseService.getAssetPathRecordsNoHash(id), isEmpty);
  });

  test('a blocked child preserves its paths while accessible files are added',
      () async {
    final sibling = await Directory(p.join(folder.path, 'Season 10')).create();
    final removed = await File(p.join(sibling.path, 'gone.mkv')).create();
    await service.synchronizeMediaSourceFilesWithDatabase(id);
    await removed.delete();
    await File(p.join(folder.path, 'other.mkv')).writeAsString('other');
    final count = await service.synchronizeMediaSourceFilesWithDatabase(id,
        children: (dir) => dir.path == file.parent.path
            ? Stream.error(FileSystemException('permission denied', dir.path))
            : dir.list(followLinks: false));
    expect(count, 1);
    expect(service.skipped, 1);
    expect(await db.query('path_asset'), hasLength(2));
    expect((await db.query('path_asset')).map((r) => r['asset_name_no_ext']),
        unorderedEquals(['Show.01', 'other']));
    await file.delete();
    expect(await service.updateAssetPathRecordsHash(id), 1);
    expect(service.skipped, 1);
    expect(await DatabaseService.getAssetPathRecordsNoHash(id), hasLength(1));
  });
}
