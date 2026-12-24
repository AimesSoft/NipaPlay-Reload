import 'package:nipa_harness/nipa_harness.dart';

import 'identity_store.dart';
import 'presentation.dart';
import 'presentation_store.dart';

/// What one pass over the catalogue has read so far, so that the several
/// parts of a pass that need the same thing about an entity (its merged
/// metadata, its danmaku tracks) read it once. A pass makes one of these
/// and drops it when it ends; what it holds is never used for anything
/// after that. Callers must not change what they are given.
final class LibraryReads {
  LibraryReads(this.store);
  final IdentityStore store;
  final _memo = <Object, Future<Object?>>{};
  final _families = <String, List<JsonMap>>{};
  final _episodes = <String, List<JsonMap>>{};
  final _snapshots = <String, List<JsonMap>>{};
  final _overrides = <String, List<JsonMap>>{};
  final _identities = <String, List<JsonMap>>{};
  PresentationRule? _global;

  /// Only a full build calls this. Reuse its entity scan and group the
  /// remaining data by catalogue page. An episode stands alone, while a work
  /// shares its metadata with all its releases, including hidden ones.
  Future<void> prepareCatalogue(List<JsonMap> entities) async {
    final releases = <String, JsonMap>{};
    for (final row in entities) {
      final id = row['id'] as String;
      if (row['kind'] == 'release') {
        releases[id] = row;
      } else if (row['kind'] == 'work' || row['kind'] == 'episode') {
        _families[id] = [row];
      }
    }
    for (final id in releases.keys.toList()..sort()) {
      final row = releases[id]!;
      _families[row['parent_id']]?.add(row);
    }
    // Entity rows arrive in rowid order, as in localEpisodes.
    for (final row in entities) {
      if (row['kind'] != 'episode') continue;
      final release = releases[row['parent_id']];
      if (release == null || release['parent_id'] == null) continue;
      (_episodes[release['parent_id'] as String] ??= []).add({
        'id': row['id'],
        'attributes': row['attributes'],
        'release_attributes': release['attributes'],
      });
    }
    final db = store.database;
    _global = await readGlobalPresentation(db);
    // Keep the same priority as IdentityStore.mergedMetadata: classic matches
    // last, the work before its releases, then the newest snapshot first.
    final snapshots = await db.rawQuery(r'''
      SELECT s.*, o.provider, o.object_type, o.external_id,
             o.scope AS object_scope, b.entity_id
      FROM (SELECT DISTINCT entity_id, object_id FROM media_bindings
            WHERE status='accepted') b
      JOIN media_entities e ON e.id=b.entity_id
      JOIN media_external_objects o ON o.id=b.object_id
      JOIN media_snapshots s ON s.object_id=o.id
      WHERE e.kind IN ('work','release','episode')
      ORDER BY CASE WHEN json_extract(s.fields,'$.source')='classic_match'
                    THEN 1 ELSE 0 END, e.kind='release', s.fetched_at DESC, s.id DESC
    ''');
    final overrides = await db.rawQuery('''
      SELECT o.* FROM media_overrides o JOIN media_entities e ON e.id=o.entity_id
      WHERE e.kind IN ('work','release','episode')
      ORDER BY o.changed_at DESC, e.kind='release', o.entity_id
    ''');
    void group(List<JsonMap> rows, Map<String, List<JsonMap>> byPage) {
      for (final row in rows) {
        final id = row['entity_id'] as String;
        final page = releases[id]?['parent_id'] as String? ?? id;
        (byPage[page] ??= []).add(row);
      }
    }

    group(snapshots, _snapshots);
    group(overrides, _overrides);
    for (final row in await db.rawQuery('''
      SELECT o.*, b.entity_id FROM media_bindings b
      JOIN media_external_objects o ON o.id=b.object_id
      WHERE b.status='accepted' AND b.relation IN ('exact','contains')
      ORDER BY CASE o.provider WHEN 'tmdb' THEN 0 WHEN 'bangumi' THEN 1 ELSE 2 END, o.id
    ''')) {
      (_identities[row['entity_id'] as String] ??= []).add(row);
    }
  }

  JsonMap? work(String id) {
    final row = _families[id]?.first;
    return row?['kind'] == 'work' ? row : null;
  }

  List<JsonMap>? episodesOf(String id) =>
      work(id) != null ? _episodes[id] ?? const [] : null;

  bool hasEpisode(String id) => _families[id]?.first['kind'] == 'episode';

  List<JsonMap>? artworkIdentities(String id) =>
      _families.containsKey(id) ? _identities[id] ?? const [] : null;

  bool? isFilm(String id, JsonMap attributes) {
    final family = _families[id];
    if (family == null) return null;
    final types = {
      for (final entity in family)
        for (final ref in _identities[entity['id']] ?? const <JsonMap>[])
          if (ref['provider'] == 'tmdb') ref['object_type']
    };
    if (types.contains('tv')) return false;
    return types.contains('movie') || attributes['film'] == true;
  }

  /// [read]'s result for [key], read the first time it is asked for.
  Future<T> once<T>(Object key, Future<T> Function() read) =>
      (_memo[key] ??= read()) as Future<T>;

  Future<JsonMap> metadata(String id) => once(('metadata', id), () async {
        final family = _families[id];
        if (family == null) return store.mergedMetadata(id);
        return IdentityStore.mergeMetadataRows(
            family,
            _snapshots.remove(id) ?? const [],
            _overrides.remove(id) ?? const [],
            _global);
      });
}
