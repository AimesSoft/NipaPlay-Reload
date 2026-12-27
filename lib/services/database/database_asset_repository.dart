part of 'database_service.dart';

class _AssetRepository {
  const _AssetRepository(this.database);

  final Database database;

  Future<void> upsert(DbAssetRecord asset) =>
      database.transaction((txn) => upsertInTransaction(txn, asset));

  Future<void> upsertInTransaction(Transaction txn, DbAssetRecord asset) async {

    final size = asset.size;
    if (size != null && size < 0) throw ArgumentError.value(size, 'asset.size', '不能小于 0');
    final hash = _validateHash(asset.hashPre16MiBMd5, 16);
    final sha256 = asset.hashSha256 == null ? null : _validateHash(asset.hashSha256!, 32);

    final values = <String, Object?>{
      if (size != null) 'asset_size': size,
      if (asset.codec != null) 'asset_codec': asset.codec,
      if (sha256 != null) 'asset_sha256': sha256,
    };
    final exists = await _hasRow(txn, 'asset', 'asset_pre16mib_md5', hash);
    if (exists && values.isNotEmpty) {
      await txn.update(
        'asset',
        values,
        where: 'asset_pre16mib_md5 = ?',
        whereArgs: <Object?>[hash],
      );
    }
    if (!exists) {
      await txn.insert(
        'asset',
        <String, Object?>{'asset_pre16mib_md5': hash, ...values},
      );
    }
    if (!await _hasRow(
      txn,
      'asset_episode',
      'asset_pre16mib_md5',
      hash,
    )) {
      final episodeId = await _createEpisode(txn, await _createAnime(txn));
      await txn.insert(
        'asset_episode',
        <String, Object?>{
          'asset_pre16mib_md5': hash,
          'episode_id': episodeId,
        },
      );
    }

  }

  Future<DbAssetRecord?> find(Uint8List assetHash) async {
    final hash = _validateHash(assetHash, 16);
    final rows = await database.query(
      'asset',
      columns: const <String>[
        'asset_pre16mib_md5',
        'asset_size',
        'asset_codec',
        'asset_sha256',
      ],
      where: 'asset_pre16mib_md5 = ?',
      whereArgs: <Object?>[hash],
      limit: 1,
    );
    if (rows.isEmpty) return null;

    final row = rows.first;
    final storedHash = row['asset_pre16mib_md5'] as Uint8List;
    final sha256 = row['asset_sha256'] as Uint8List?;
    return DbAssetRecord(
      hashPre16MiBMd5: Uint8List.fromList(storedHash),
      size: (row['asset_size'] as num?)?.toInt(),
      codec: row['asset_codec'] as String?,
      hashSha256: sha256 == null ? null : Uint8List.fromList(sha256),
    );
  }

  Future<void> linkToEpisode(Uint8List assetHash, int episodeId) async {

    _requireNonNegative(episodeId, 'episodeId');
    final hash = _validateHash(assetHash, 16);

    await database.transaction((txn) async {

      episodeId = await _canonicalId(txn, 'episode', episodeId) ?? episodeId;

      final oldEpisodeId = await _readIntColumn(txn, 'asset_episode', 'episode_id', 'asset_pre16mib_md5', hash);
      if (oldEpisodeId == null) throw StateError('关联 Episode 前必须先写入视频资产记录');

      final animeId = await _readIntColumn(txn, 'episode', 'anime_id', 'episode_id', oldEpisodeId);
      if (animeId == null) throw StateError('视频资产关联的通用 Episode 不存在');

      // 插入共通剧集记录
      await txn.insert(
        'episode',
        <String, Object?>{
          'episode_id': episodeId,
          'anime_id': animeId,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      if (oldEpisodeId == episodeId) return;

      // 更新视频资产关联的共通剧集 ID
      await txn.update(
        'asset_episode',
        <String, Object?>{'episode_id': episodeId},
        where: 'asset_pre16mib_md5 = ?',
        whereArgs: <Object?>[hash],
      );
      await _redirectEpisodeIfUnreferenced(txn, oldEpisodeId, episodeId);
    });
  }

  Future<int?> findCommonEpisodeId(Uint8List assetHash) {
    return _readIntColumn(
      database,
      'asset_episode',
      'episode_id',
      'asset_pre16mib_md5',
      _validateHash(assetHash, 16),
    );
  }

  Future<int?> findDandanplayEpisodeId(Uint8List assetHash) async {
    final commonEpisodeId = await findCommonEpisodeId(assetHash);
    if (commonEpisodeId == null) return null;
    return _readIntColumn(
      database,
      'dandanplay_episode',
      'dandanplay_episode_id',
      'episode_id',
      commonEpisodeId,
    );
  }

}
