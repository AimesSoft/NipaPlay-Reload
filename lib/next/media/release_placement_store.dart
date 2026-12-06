part of 'identity_store.dart';

/// The season a TMDB season identity names, from its scope `tv/<id>/season/<n>`.
int? tmdbSeasonOfScope(String scope) {
  final parts = scope.split('/');
  return parts.length == 4 && parts[0] == 'tv' && parts[2] == 'season'
      ? int.tryParse(parts[3])
      : null;
}

/// Our structure decides seasons. A provider's catalogue is attached to the
/// release that holds its season; it creates a release of its own only for a
/// new work, or for a season its input names that the work does not have.
extension ReleasePlacement on IdentityStore {
  /// The work's current releases and the season each one holds: its own
  /// `season` attribute, else the season of an accepted TMDB season identity.
  Future<List<JsonMap>> workReleases(DatabaseExecutor db, String workId) async {
    final result = <JsonMap>[];
    for (final row in await db.query('media_entities',
        where: "kind='release' AND parent_id=?",
        whereArgs: [workId],
        orderBy: 'rowid')) {
      final attrs = decodeMediaJson(row['attributes']);
      if (attrs['removed'] == true) continue;
      final sources = await db.rawQuery(
          'SELECT b.relation,o.provider,o.object_type,o.external_id,o.scope AS object_scope '
          'FROM media_bindings b JOIN media_external_objects o ON o.id=b.object_id '
          "WHERE b.entity_id=? AND b.status='accepted' ORDER BY b.created_at,b.id",
          [row['id']]);
      final tmdb = [
        for (final s in sources)
          if (s['provider'] == 'tmdb' && s['object_type'] == 'season')
            tmdbSeasonOfScope(s['object_scope'] as String)
      ].whereType<int>().toSet();
      result.add({
        'releaseId': row['id'],
        'season': attrs['season'] as int? ?? (tmdb.length == 1 ? tmdb.single : null),
        'title': attrs['title'],
        'localOnly': attrs['localOnly'] == true,
        'sources': [
          for (final s in sources)
            {
              'provider': s['provider'],
              'objectType': s['object_type'],
              'externalId': s['external_id'],
              'scope': s['object_scope'],
              'relation': s['relation'],
            }
        ],
      });
    }
    return result;
  }

  /// Where a catalogue whose release the caller did not name goes in
  /// [workId]. `releaseId` is set when an existing release takes it;
  /// `new_release` creates one; `release_needed` and
  /// `several_same_season` leave the choice to the caller.
  Future<JsonMap> releasePlacement(DatabaseExecutor db, ExternalRef ref,
      int? season, String workId) async {
    final releases = await workReleases(db, workId);
    final facts = {'season': season, 'releases': releases};
    final object = stableMediaId('object', ref.toJson());
    final owners = [
      for (final r in await db.rawQuery(
          "SELECT DISTINCT b.entity_id FROM media_bindings b WHERE b.object_id=? AND b.status='accepted'",
          [object]))
        if (releases.any((x) => x['releaseId'] == r['entity_id']))
          r['entity_id'] as String
    ];
    if (owners.length == 1) {
      return {'placement': 'bound_release', 'releaseId': owners.single, ...facts};
    }
    if (owners.length > 1) {
      return {'placement': 'several_bound_releases', 'releaseIds': owners, ...facts};
    }
    final candidate = stableMediaId('release', ref.toJson());
    if (releases.any((r) => r['releaseId'] == candidate)) {
      return {'placement': 'existing_release', 'releaseId': candidate, ...facts};
    }
    if (releases.isEmpty) return {'placement': 'new_release', ...facts};
    if (season == null) return {'placement': 'release_needed', ...facts};
    final same = [
      for (final r in releases)
        if (r['season'] == season) r['releaseId'] as String
    ];
    if (same.length == 1) {
      return {'placement': 'same_season_release', 'releaseId': same.single, ...facts};
    }
    if (same.length > 1) {
      return {'placement': 'several_same_season', 'releaseIds': same, ...facts};
    }
    if (releases.any((r) => r['season'] == null)) {
      return {'placement': 'release_needed', ...facts};
    }
    return {'placement': 'new_release', ...facts};
  }

  /// bind_batch's catalogue path, when no releaseId was given.
  Future<String> _placeRelease(
      DatabaseExecutor tx, MetadataRecord release, String workId) async {
    final placed = await releasePlacement(tx, release.ref, release.season, workId);
    if (placed['releaseId'] case final String id) return id;
    if (placed['placement'] == 'new_release') {
      return _materialize(tx, 'release', release, workId);
    }
    final releases = [
      for (final r in (placed['releases'] as List).cast<JsonMap>())
        '${r['releaseId']} (season ${r['season'] ?? 'unknown'})'
    ];
    throw Failure(
        FailureCode.invalidInput,
        placed['placement'] == 'release_needed'
            ? 'The work already has releases [${releases.join(', ')}] and this catalogue does not name a season that one of them holds; give releaseId (the release it belongs to). No release was created.'
            : 'Several releases of the work match this catalogue (${placed['placement']}): [${releases.join(', ')}]; give releaseId. No release was created.',
        details: {'releasePlacement': placed});
  }
}
