import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../state/change_history.dart';

/// `attributes.removedReason` of a source-catalogue entity this cleanup hid.
const sourceCatalogSupersededReason = 'source_catalog_superseded';

/// `attributes` flag of a source-catalogue entity whose cleanup the user
/// undid with `media.entities.restore`. The cleanup never hides it, or drops
/// its file link, again: a restore sticks across later browses and starts.
const sourceCatalogKeptKey = 'sourceCatalogKept';

/// `body_changes.type` of each cleanup; its facts name the undoId.
const sourceCatalogSupersededChange = 'media.source_catalog.superseded';

Object? _json(Object? value) {
  if (value is! String) return null;
  try {
    return jsonDecode(value);
  } on FormatException {
    return null;
  }
}

/// Unreadable attributes read as empty: such a row is never hidden, and a
/// child that cannot be read counts as present (its parent is kept).
Map<String, Object?> _attributes(Object? value) => switch (_json(value)) {
      final Map map => Map<String, Object?>.from(map),
      _ => <String, Object?>{},
    };

/// An entity ID named by UI state: a local ID, or a Mesh ref
/// (`mesh-ref:` + base64url(JSON [device, id]), padding stripped).
String? _entityRef(Object? key) {
  if (key is! String || key.isEmpty) return null;
  if (!key.startsWith('mesh-ref:')) return key;
  try {
    final ref = jsonDecode(utf8.decode(base64Url
        .decode(base64Url.normalize(key.substring('mesh-ref:'.length)))));
    return ref is List && ref.length > 1 && ref[1] is String
        ? ref[1] as String
        : null;
  } on FormatException {
    return null;
  }
}

/// A link of the file (`o`) that takes its place in the library over the
/// browse placeholder: a local catalogue entry, or an episode the file was
/// explicitly bound to. Explicit is the bind_batch rule: the file has an
/// accepted binding that is not an automatic Classic match, and the episode
/// an accepted binding, to the same external object. A Classic match alone
/// is a guess and leaves the placeholder in place.
const _supersedingLink = "o.relation<>'source_catalog' AND "
    "(o.relation='local_catalog' OR EXISTS (SELECT 1 FROM media_bindings f "
    'JOIN media_bindings e ON e.object_id=f.object_id '
    "WHERE f.entity_id=o.file_id AND f.status='accepted' "
    "AND f.source NOT IN ('classic_match','source_catalog') "
    "AND e.entity_id=o.episode_id AND e.status='accepted'))";

/// A placeholder link (`l`) the cleanup may drop: its episode was given no
/// identity of its own and was not restored by the user.
const _retirableLink = "l.relation='source_catalog' "
    'AND NOT EXISTS (SELECT 1 FROM media_bindings b WHERE b.entity_id=l.episode_id '
    "AND b.status='accepted' AND b.source<>'source_catalog') "
    'AND NOT EXISTS (SELECT 1 FROM media_entities k WHERE k.id=l.episode_id '
    "AND CASE WHEN json_valid(k.attributes) THEN json_extract(k.attributes,'\$.$sourceCatalogKeptKey') END=1)";

/// A source browse links each file to its own `source-` episode (and work and
/// release) so it shows in the library. Once the file has another home — an
/// explicit binding or a local catalogue entry ([_supersedingLink]) — that
/// placeholder is superseded: its `source_catalog` link is deleted and the
/// source entities left with nothing are tombstoned.
///
/// A file whose other links are only automatic Classic matches is left alone,
/// and so is a link to a source episode that was itself given an identity (an
/// explicit bind onto that episode keeps the original link row) or that the
/// user restored ([sourceCatalogKeptKey]). Returns the IDs tombstoned; the
/// undoId is in the receipt and in `body_changes`.
Future<List<String>> retireSupersededSourceCatalogLinks(
    DatabaseExecutor tx, String fileId) async {
  final batch = _Cleanup(tx);
  await batch.retire(fileId);
  await batch.commit();
  return batch.done;
}

/// Tombstones each source-catalogue entity in [ids], then its source parents,
/// that nothing holds any more:
///
/// * it was made by a source browse (`source-` ID with `sourceCatalog`), is
///   not already removed and was not restored by the user;
/// * no file is linked to it and every child is removed;
/// * it has no accepted binding other than its own `source_catalog` one;
/// * it has no metadata override or edit;
/// * no saved watch observation (`mesh:progress`) or home shelf names it.
///
/// Tombstoning matches `media.entities.remove_batch`: `attributes.removed` is
/// set and the revision moves; nothing is deleted. The batch is recorded as a
/// remove_batch receipt — with the placeholder file links it dropped — so
/// `media.entities.restore` with its undoId puts the entities and links back,
/// marked [sourceCatalogKeptKey]. The undoId is logged to `body_changes`.
Future<List<String>> tombstoneOrphanedSourceEntities(
    DatabaseExecutor tx, Iterable<String> ids) async {
  final batch = _Cleanup(tx);
  await batch.tombstone(ids);
  await batch.commit();
  return batch.done;
}

/// One cleanup: the entities it tombstoned and the one receipt that undoes
/// them. The holds (progress, shelves) are read once, on first need.
final class _Cleanup {
  _Cleanup(this.tx);

  final DatabaseExecutor tx;
  final done = <String>[];
  final _before = <Map<String, Object?>>[];

  /// Dropped placeholder links, by episode, in the restore receipt format:
  /// the link row and every link the file had before (ordered by episode).
  final _dropped = <String, List<Map<String, Object?>>>{};
  Set<String>? _held;

  Future<void> retire(String fileId) async {
    final links = await tx.rawQuery(
        'SELECT l.* FROM media_file_episodes l WHERE l.file_id=? AND $_retirableLink '
        'AND EXISTS (SELECT 1 FROM media_file_episodes o WHERE o.file_id=l.file_id '
        'AND $_supersedingLink)',
        [fileId]);
    if (links.isEmpty) return;
    final associations = await tx.query('media_file_episodes',
        where: 'file_id=?', whereArgs: [fileId], orderBy: 'episode_id');
    final episodes = <String>[];
    for (final link in links) {
      final episode = link['episode_id'] as String;
      await tx.delete('media_file_episodes',
          where: "file_id=? AND episode_id=? AND relation='source_catalog'",
          whereArgs: [fileId, episode]);
      (_dropped[episode] ??= []).add({
        'link': Map<String, Object?>.from(link),
        'associations': associations,
      });
      episodes.add(episode);
    }
    await tombstone(episodes);
  }

  Future<void> tombstone(Iterable<String> ids) async {
    for (final start in ids) {
      final seen = <String>{};
      String? id = start;
      while (id != null && seen.add(id)) {
        final rows =
            await tx.query('media_entities', where: 'id=?', whereArgs: [id]);
        if (rows.isEmpty) break;
        final row = rows.single;
        final attrs = _attributes(row['attributes']);
        if (!await _orphaned(id, row, attrs)) break;
        await tx.update(
            'media_entities',
            {
              'revision': (row['revision'] as int) + 1,
              'attributes': jsonEncode({
                ...attrs,
                'removed': true,
                'removedReason': sourceCatalogSupersededReason,
              })
            },
            where: 'id=?',
            whereArgs: [id]);
        _before.add({
          // What restore writes back: the entity as it was, marked so this
          // cleanup leaves it alone from then on.
          'entity': {
            ...row,
            'attributes': {...attrs, sourceCatalogKeptKey: true}
          },
          'files': _dropped.remove(id) ?? const <Object?>[],
          'sources': const <Object?>[],
        });
        done.add(id);
        id = row['parent_id'] as String?;
      }
    }
  }

  /// Writes the receipt and its change record; returns the undoId, if any.
  Future<String?> commit() async {
    if (_before.isEmpty) return null;
    final at = DateTime.now().toUtc().toIso8601String();
    final digest = sha256.convert(
        utf8.encode(jsonEncode([sourceCatalogSupersededReason, done, at])));
    final undoId = 'media.entities.remove_batch-$digest';
    await tx.insert(
        'media_binding_operations',
        {
          'id': undoId,
          'fingerprint': 'input-$digest',
          'result': jsonEncode({
            'undoId': undoId,
            'before': _before,
            'filesRetained': true,
            'progressRetained': true,
            'reason': sourceCatalogSupersededReason,
          })
        },
        conflictAlgorithm: ConflictAlgorithm.ignore);
    final invocation = BodyChanges.invocation;
    await tx.insert('body_changes', {
      'at': at,
      'type': sourceCatalogSupersededChange,
      'subject_id': undoId,
      'actor': 'system',
      'origin': invocation?.origin ?? 'application',
      'invocation_id': invocation?.id,
      'facts': jsonEncode({
        'reason': sourceCatalogSupersededReason,
        'undoId': undoId,
        'entityIds': done,
        'filesRetained': true,
        'progressRetained': true,
      }),
    });
    return undoId;
  }

  Future<bool> _orphaned(
      String id, Map<String, Object?> row, Map<String, Object?> attrs) async {
    if (!id.startsWith('source-') ||
        attrs['sourceCatalog'] == null ||
        attrs['removed'] == true ||
        attrs[sourceCatalogKeptKey] == true ||
        row['kind'] == 'file') {
      return false;
    }
    if ((await tx.query('media_file_episodes',
            columns: ['file_id'],
            where: 'episode_id=?',
            whereArgs: [id],
            limit: 1))
        .isNotEmpty) {
      return false;
    }
    for (final child in await tx.rawQuery(
        'SELECT attributes FROM media_entities WHERE parent_id=? '
        'AND id NOT IN (SELECT old_id FROM media_entity_aliases)',
        [id])) {
      if (_attributes(child['attributes'])['removed'] != true) return false;
    }
    if ((await tx.rawQuery(
            "SELECT 1 FROM media_bindings WHERE entity_id=? AND status='accepted' "
            "AND source<>'source_catalog' LIMIT 1",
            [id]))
        .isNotEmpty) {
      return false;
    }
    for (final table in ['media_overrides', 'media_metadata_edits']) {
      if ((await tx.rawQuery(
              'SELECT 1 FROM $table WHERE entity_id=? LIMIT 1', [id]))
          .isNotEmpty) {
        return false;
      }
    }
    return !(_held ??= await _heldEntities(tx)).contains(id);
  }
}

/// Entity IDs that UI state holds on to: saved watch observations (the Mesh
/// projection keys an episode's progress by its ref) and home shelf items.
Future<Set<String>> _heldEntities(DatabaseExecutor tx) async {
  final result = <String>{};
  for (final row in await tx.query('ui_cache',
      columns: ['payload'], where: 'id=?', whereArgs: ['mesh:progress'])) {
    final payload = _json(row['payload']);
    if (payload is! Map) continue;
    for (final key in payload.keys) {
      if (key is String && key.startsWith('mesh-ref:')) {
        if (_entityRef(key) case final String id) result.add(id);
      }
    }
  }
  for (final row in await tx.query('ui_shelves', columns: ['payload'])) {
    final items = switch (_json(row['payload'])) {
      {'items': final List items} => items,
      _ => const <Object?>[],
    };
    for (final item in items) {
      if (item is Map) {
        if (_entityRef(item['workId']) case final String id) result.add(id);
      }
    }
  }
  return result;
}

/// Brings back source entities this cleanup hid when a file has no other home
/// again (it was unbound and is browsed anew): [id] and every source parent
/// up the chain that the cleanup hid. Parents still shown, or hidden for
/// another reason, are passed over, not revived.
Future<void> reviveSupersededSourceEntity(
    DatabaseExecutor tx, String id) async {
  final seen = <String>{};
  String? current = id;
  while (current != null && seen.add(current)) {
    final rows = await tx
        .query('media_entities', where: 'id=?', whereArgs: [current]);
    if (rows.isEmpty) return;
    final row = rows.single;
    final attrs = _attributes(row['attributes']);
    if (attrs['removed'] == true &&
        attrs['removedReason'] == sourceCatalogSupersededReason) {
      attrs
        ..remove('removed')
        ..remove('removedReason');
      await tx.update(
          'media_entities',
          {
            'revision': (row['revision'] as int) + 1,
            'attributes': jsonEncode(attrs)
          },
          where: 'id=?',
          whereArgs: [current]);
    }
    current = row['parent_id'] as String?;
  }
}

/// Files the startup sweep cleans: a retirable placeholder link next to a
/// superseding one.
const _sweepFiles = 'SELECT DISTINCT l.file_id FROM media_file_episodes l '
    'WHERE $_retirableLink AND EXISTS (SELECT 1 FROM media_file_episodes o '
    'WHERE o.file_id=l.file_id AND $_supersedingLink)';

/// Startup sweep for libraries bound before the bind path cleaned up after
/// itself: applies [retireSupersededSourceCatalogLinks] to every such file in
/// one transaction with one receipt. Idempotent — once those files are
/// cleaned the query finds none, so it adds no marker table and costs one
/// read of the link table on later starts. Returns the undoId, if any.
Future<String?> sweepSupersededSourceCatalog(Database db) async {
  if ((await db.rawQuery('$_sweepFiles LIMIT 1')).isEmpty) return null;
  return db.transaction((tx) async {
    final batch = _Cleanup(tx);
    for (final row in await tx.rawQuery(_sweepFiles)) {
      await batch.retire(row['file_id'] as String);
    }
    return batch.commit();
  });
}
