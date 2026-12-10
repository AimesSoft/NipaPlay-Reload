import 'dart:io';

import 'package:nipa_harness/nipa_harness.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../capabilities/classic_action.dart';
import '../harness_redaction.dart';
import 'identity_store.dart';
import 'media_service.dart';

/// Stored facts of this device's catalogue in the library's own structure:
/// work → release → episode → files (locations) and sources. Reads only;
/// nothing here judges what is missing or wrong. One instance per call: the
/// fetch-attempt index is read once.
final class LibraryFacts {
  LibraryFacts(this.store);
  final IdentityStore store;
  Database get _db => store.database;
  Map<String, JsonMap>? _fetchErrors;

  /// Accepted bindings of [entityId]; with [states], each source's saved
  /// snapshots and its most recent recorded fetch error.
  Future<List<JsonMap>> bindings(String entityId, {bool states = true}) async {
    final rows = await _db.rawQuery(
        'SELECT b.id,b.object_id,b.relation,b.scope,b.source,b.bound_by,b.created_at,'
        'o.provider,o.object_type,o.external_id,o.scope AS object_scope '
        'FROM media_bindings b JOIN media_external_objects o ON o.id=b.object_id '
        "WHERE b.entity_id=? AND b.status='accepted' ORDER BY b.created_at,b.id",
        [entityId]);
    return [
      for (final row in rows)
        {
          'bindingId': row['id'],
          'ref': {
            'provider': row['provider'],
            'objectType': row['object_type'],
            'externalId': row['external_id'],
            'scope': row['object_scope'],
          },
          'relation': row['relation'],
          'scope': decodeMediaJson(row['scope']),
          'source': row['source'],
          'boundBy': row['bound_by'],
          'createdAt': row['created_at'],
          if (states) ...await sourceState(row['object_id'] as String),
        }
    ];
  }

  /// Whether snapshots of the object are saved, the latest one, and the most
  /// recent failed fetch recorded by a refresh task or an ingest receipt.
  Future<JsonMap> sourceState(String objectId) async {
    final snapshots = await _db.query('media_snapshots',
        columns: ['id', 'language', 'fetched_at', 'fields'],
        where: 'object_id=?',
        whereArgs: [objectId],
        orderBy: 'fetched_at DESC');
    JsonMap? latest;
    if (snapshots.isNotEmpty) {
      final fields = decodeMediaJson(snapshots.first['fields']);
      final acquisition = fields['acquisition'] as Map?;
      latest = {
        'snapshotId': snapshots.first['id'],
        'language': snapshots.first['language'],
        'fetchedAt': snapshots.first['fetched_at'],
        'receivedAt': fields['receivedAt'],
        'acquisition': acquisition?['kind'],
        'unreceivedSections': [
          for (final s in ((acquisition?['sections'] as Map?) ?? const {}).entries)
            if (s.value != 'received') s.key
        ],
        'title': fields['title'] ?? (fields['metadata'] as Map?)?['title'],
      };
    }
    final error = (await _errors())[objectId];
    final savedAt = (latest?['receivedAt'] ?? latest?['fetchedAt']) as String?;
    return {
      'snapshot': {
        'saved': snapshots.isNotEmpty,
        'count': snapshots.length,
        'latest': latest,
      },
      'lastFetchError': error == null
          ? null
          : {
              ...error,
              'snapshotSavedAfter': savedAt != null &&
                  savedAt.compareTo(error['at'] as String? ?? '') > 0,
            },
    };
  }

  Future<Map<String, JsonMap>> _errors() async {
    final known = _fetchErrors;
    if (known != null) return known;
    final errors = <String, JsonMap>{};
    void keep(Map ref, JsonMap error) {
      final id = stableMediaId('object', {
        'provider': ref['provider'],
        'objectType': ref['objectType'],
        'externalId': ref['externalId'],
        'scope': ref['scope'] ?? '',
      });
      final previous = errors[id];
      if (previous == null ||
          '${error['at'] ?? ''}'.compareTo('${previous['at'] ?? ''}') > 0) {
        errors[id] = error;
      }
    }

    for (final row in await _db.query('jobs',
        columns: ['job_id', 'state', 'snapshot'],
        where: "type='media.metadata.refresh' AND state IN ('failed','waiting_retry')")) {
      final job = decodeMediaJson(row['snapshot']);
      final ref = (job['input'] as Map?)?['ref'];
      if (ref is! Map) continue;
      keep(ref, {
        'at': job['updatedAt'],
        'via': 'media.metadata.refresh',
        'jobId': row['job_id'],
        'state': row['state'],
        'error': job['error'],
      });
    }
    for (final row in await _db.query('media_binding_operations',
        columns: ['result'],
        where: 'id LIKE ?',
        whereArgs: ['media.library.ingest_episodes-%'])) {
      final receipt = decodeMediaJson(row['result']);
      for (final entry in (receipt['entries'] as List? ?? const []).cast<Map>()) {
        for (final source in (entry['sources'] as List? ?? const []).cast<Map>()) {
          final fetch = source['fetch'] as Map?;
          if (fetch == null ||
              !const {'failed', 'not_found', 'not_attempted'}
                  .contains(fetch['status'])) {
            continue;
          }
          keep(source['ref'] as Map, {
            'at': receipt['committedAt'],
            'via': 'media.library.ingest_episodes',
            'requestId': receipt['requestId'],
            'state': fetch['status'],
            'error': fetch['error'],
          });
        }
      }
    }
    return _fetchErrors = errors;
  }

  Future<List<JsonMap>> locations(String fileId) async => [
        for (final l in await store.locations(fileId))
          {
            'locationId': l['id'],
            'deviceId': l['owner_device_id'],
            'locator': l['locator'],
            'source': l['source'],
            'available': l['available'] == 1,
            // Checked on this device only; another device's path is not.
            'exists': l['source'] == 'local' &&
                    l['owner_device_id'] == store.ownerDeviceId
                ? await File(l['locator'] as String).exists()
                : null,
          }
      ];

  /// A file's locations, links to episodes and its accepted bindings.
  Future<JsonMap> fileState(String? fileId) async => fileId == null
      ? {'locations': const [], 'links': const [], 'bindings': const []}
      : {
          'locations': await locations(fileId),
          'links': [
            for (final l in await _db.query('media_file_episodes',
                where: 'file_id=?',
                whereArgs: [fileId],
                orderBy: 'ordinal,episode_id'))
              {
                'episodeId': l['episode_id'],
                'relation': l['relation'],
                'ordinal': l['ordinal'],
                'startMs': l['start_ms'],
                'endMs': l['end_ms'],
              }
          ],
          'bindings': await bindings(fileId, states: false),
        };

  Future<List<JsonMap>> episodeFiles(String episodeId) async => [
        for (final l in await _db.query('media_file_episodes',
            where: 'episode_id=?',
            whereArgs: [episodeId],
            orderBy: 'ordinal,file_id'))
          {
            'fileId': l['file_id'],
            'relation': l['relation'],
            'startMs': l['start_ms'],
            'endMs': l['end_ms'],
            'locations': await locations(l['file_id'] as String),
          }
      ];

  Future<JsonMap> episode(String id, int revision, JsonMap attributes,
      {Object? releaseSeason}) async {
    final metadata = await store.mergedMetadata(id);
    final fields = metadata['fields'] as JsonMap;
    return {
      'episodeId': id,
      'revision': revision,
      'number': attributes['number'],
      'season': attributes['season'],
      // The season the library groups it under: its own, else its release's.
      'seasonInLibrary': attributes['season'] ?? releaseSeason,
      'type': attributes['type'],
      'order': attributes['order'],
      'localOnly': attributes['localOnly'] == true,
      'title': fields['title'] ?? attributes['title'],
      'titleSource': (metadata['provenance'] as Map)['title'],
      'files': await episodeFiles(id),
      'sources': await bindings(id),
    };
  }

  Future<JsonMap> release(String id) async {
    final row = await store.entity(id);
    final attrs = row['attributes'] as JsonMap;
    final episodes = <JsonMap>[];
    var removed = 0;
    for (final e in await _db.query('media_entities',
        where: "kind='episode' AND parent_id=?",
        whereArgs: [id],
        orderBy: 'rowid')) {
      final a = decodeMediaJson(e['attributes']);
      if (a['removed'] == true) {
        removed++;
        continue;
      }
      episodes.add(await episode(e['id'] as String, e['revision'] as int, a,
          releaseSeason: attrs['season']));
    }
    num order(JsonMap e) =>
        num.tryParse('${e['number'] ?? ''}') ?? double.infinity;
    episodes.sort((a, b) => order(a).compareTo(order(b)));
    return {
      'releaseId': id,
      'workId': row['parent_id'],
      'season': attrs['season'],
      'title': attrs['title'],
      'localOnly': attrs['localOnly'] == true,
      'sources': await bindings(id),
      'episodes': episodes,
      'removedEpisodes': removed,
    };
  }

  /// A work with its releases; with [episodes], each release in full.
  Future<JsonMap> work(String id, {bool episodes = false}) async {
    final row = await store.entity(id);
    final attrs = row['attributes'] as JsonMap;
    final metadata = await store.mergedMetadata(id);
    return {
      'workId': row['id'],
      'title': (metadata['fields'] as Map)['title'] ?? attrs['title'],
      'localOnly': attrs['localOnly'] == true,
      'sources': await bindings(row['id'] as String),
      'releases': [
        for (final r in await _db.query('media_entities',
            where: "kind='release' AND parent_id=?",
            whereArgs: [row['id']],
            orderBy: 'rowid'))
          if (decodeMediaJson(r['attributes'])['removed'] != true)
            episodes
                ? await release(r['id'] as String)
                : {
                    'releaseId': r['id'],
                    'season': decodeMediaJson(r['attributes'])['season'],
                    'title': decodeMediaJson(r['attributes'])['title'],
                    'sources': await bindings(r['id'] as String),
                  }
      ],
    };
  }
}

/// `media.library.episodes`: the per-episode facts of one work.
final class LibraryFactsCapability implements Capability {
  LibraryFactsCapability(MediaService service)
      : actions = [
          ClassicAction(
              const ActionSpec(
                  id: 'media.library.episodes',
                  title: '按作品读取各季各集的文件与来源事实',
                  description:
                      'Read one work as this device stores it, nested work → release (season) → episode → files and sources. '
                      'workId may be a local or merged mesh-work ID; a merged ID is read for the work on this device, and '
                      'devices lists every owner device with its own workId, online state and reason, for mesh.invoke there. '
                      'Each episode: number, season (its own and the one the library groups it under), type, order, title with its '
                      'source, localOnly; files with relation (exact or local_catalog) and each location\'s device, path, '
                      'available flag and whether the path exists (checked on this device only, null elsewhere); sources with the '
                      'bound ref, relation, scope, source and boundBy, whether snapshots are saved (count, latest fetch time, '
                      'acquisition kind, unreceived sections) and the most recent failed fetch recorded by a media.metadata.refresh '
                      'task or a media.library.ingest_episodes receipt (snapshotSavedAfter tells whether a later snapshot exists). '
                      'Removed tombstones are counted, not listed. Facts only: no completeness verdict, no network request.',
                  effect: Effect.read,
                  input: ObjectSchema({'workId': StringSchema(minLength: 1)},
                      required: ['workId']),
                  output: ObjectSchema({}, additionalProperties: true)),
              (input, invocation) async =>
                  publicHarnessFacts(await episodeFacts(service, input['workId'] as String))
                      as JsonMap),
        ];
  @override
  final List<Action> actions;
}

Future<JsonMap> episodeFacts(MediaService service, String requested) async {
  JsonMap? targets;
  if (requested.startsWith('mesh-work:') && service.mergedTargets != null) {
    final entry = ((await service.mergedTargets!([requested]))['entries'] as List)
        .cast<Map>()
        .single;
    if (entry['error'] != null) {
      throw Failure(FailureCode.notFound, 'Unknown merged work $requested.');
    }
    targets = {
      'devices': [
        for (final t in (entry['targets'] as List? ?? const []).cast<Map>())
          {
            'deviceId': t['deviceId'],
            'workId': t['workId'],
            'local': t['local'],
            'online': t['online'],
            'reason': t['reason'],
            'episodes': (t['episodes'] as List?)?.length,
          }
      ]
    };
    final here = (targets['devices'] as List)
        .cast<Map>()
        .where((t) => t['local'] == true);
    if (here.isEmpty) {
      return {
        'workId': null,
        'requestedWorkId': requested,
        'deviceId': service.store.ownerDeviceId,
        'onThisDevice': false,
        'releases': const [],
        ...targets,
      };
    }
  }
  final local = await service.localWorkId(requested);
  final row = await service.store.entity(local);
  if (row['kind'] != 'work') {
    throw const Failure(FailureCode.invalidInput, 'workId must name a work.');
  }
  final facts = await LibraryFacts(service.store)
      .work(row['id'] as String, episodes: true);
  return {
    ...facts,
    if (requested != facts['workId']) 'requestedWorkId': requested,
    'deviceId': service.store.ownerDeviceId,
    'onThisDevice': true,
    ...?targets,
  };
}
