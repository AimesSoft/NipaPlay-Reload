part of 'database_service.dart';

class _AssetPathRepository {
  const _AssetPathRepository(this.database);
  final Database database;

  static const _where = 'source_id = ? AND asset_address = ? '
      'AND asset_name_no_ext = ? AND asset_extension = ?';
  static List<Object> _args(int id, AssetPathInSource file) =>
      [id, file.path, file.nameNoExt, file.ext];
  static AssetPathInSource _key(Map<String, Object?> row) => (
        path: row['asset_address'] as String,
        nameNoExt: row['asset_name_no_ext'] as String,
        ext: row['asset_extension'] as String,
      );

  Future<void> synchronize(int id, Map<AssetPathInSource, AssetFileStat> files,
      bool Function(AssetPathInSource)? preserveMissing) async {
    _requireNonNegative(id, 'sourceId');
    await database.transaction((txn) async {
      final rows = await txn.rawQuery(
          'SELECT p.*, a.asset_size FROM path_asset p LEFT JOIN asset a '
          'ON p.asset_pre16mib_md5 = a.asset_pre16mib_md5 WHERE p.source_id = ?',
          [id]);
      final existing = {for (final row in rows) _key(row): row};
      final batch = txn.batch();
      final now = DateTime.now().toUtc().toIso8601String();
      for (final file in existing.keys) {
        if (!files.containsKey(file) &&
            !(preserveMissing?.call(file) ?? false)) {
          batch.delete('path_asset', where: _where, whereArgs: _args(id, file));
        }
      }
      for (final entry in files.entries) {
        final file = entry.key;
        final stat = entry.value;
        final old = existing[file];
        if (old == null) {
          batch.insert('path_asset', {
            'source_id': id,
            'asset_address': file.path,
            'asset_name_no_ext': file.nameNoExt,
            'asset_extension': file.ext,
            'updated_at': now,
            'asset_updated_at': stat.modified,
          });
          continue;
        }
        // Re-listing a directory is not a request to replace an existing
        // hash with NULL. Invalidate it only on evidence of a file change.
        // Several files can share their first 16 MiB and differ in length.
        // The size on the shared asset is not a per-path fingerprint.
        final modified = old['asset_updated_at'];
        final changed = modified != null
            ? modified != stat.modified
            : old['asset_size'] != null && old['asset_size'] != stat.size;
        if (changed || old['asset_updated_at'] == null) {
          batch.update(
              'path_asset',
              {
                if (changed) 'asset_pre16mib_md5': null,
                if (changed) 'updated_at': now,
                'asset_updated_at': stat.modified,
              },
              where: _where,
              whereArgs: _args(id, file));
        }
      }
      await batch.commit(noResult: true);
    });
  }

  Future<Map<AssetPathInSource, String?>> pending(int id) async {
    final rows = await database.query('path_asset',
        where: 'source_id = ? AND asset_pre16mib_md5 IS NULL', whereArgs: [id]);
    return {
      for (final row in rows) _key(row): row['asset_updated_at'] as String?
    };
  }

  Future<bool> register(
      int id, AssetPathInSource file, String? modified, DbAssetRecord asset) {
    return database.transaction((txn) async {
      final args = [..._args(id, file), modified];
      const pending =
          '$_where AND asset_pre16mib_md5 IS NULL AND asset_updated_at IS ?';
      // A sync may have removed or replaced the file while hashing.
      final row = await txn.query('path_asset',
          where: pending, whereArgs: args, limit: 1);
      if (row.isEmpty) return false;
      await _AssetRepository(database).upsertInTransaction(txn, asset);
      final count = await txn.update(
          'path_asset',
          {
            'asset_pre16mib_md5': asset.hashPre16MiBMd5,
            'updated_at': DateTime.now().toUtc().toIso8601String(),
          },
          where: pending,
          whereArgs: args);
      if (count != 1) throw StateError('媒体源文件关联失败');
      return true;
    });
  }
}
