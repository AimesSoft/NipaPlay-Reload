part of 'identity_store.dart';

/// The binding scope the catalogue path (`bind_batch` with workRef +
/// episodeRefs) gives an episode and its file. TMDB seasons, Bangumi
/// subjects and Dandanplay anime share their episodes' order and season, so
/// the episode record alone determines it.
JsonMap ingestScope(MetadataRecord record) => {
      'order': record.order,
      'season': record.season,
      'cour': null,
      'numbers': [record.number],
      'startMs': null,
      'endMs': null,
    };

/// The attributes the catalogue path writes on an episode it materializes.
JsonMap ingestAttributes(MetadataRecord record) => {
      'title': record.title,
      'type': record.episodeType,
      'number': record.number,
      'season': record.season,
      'order': record.order,
    };

/// Writes of `media.library.ingest_episodes` / `undo_ingest`. Each entry is
/// one transaction, which also records its undo in the ingest's receipt; the
/// shapes are the catalogue path's, not put_batch's.
extension EpisodeIngestStore on IdentityStore {
  /// What must not change between the planning reads and the write: the
  /// target episode (for a new one, the release's episodes), the release
  /// row (its work and season), and the file's content, links and bindings.
  Future<String> ingestGuard(DatabaseExecutor db,
      {String? episodeId,
      required String releaseId,
      required String fileId}) async {
    final episodes = episodeId != null
        ? await db.query('media_entities',
            columns: ['id', 'revision', 'attributes', 'parent_id'],
            where: 'id=?',
            whereArgs: [episodeId])
        : await db.query('media_entities',
            columns: ['id', 'revision', 'attributes'],
            where: "kind='episode' AND parent_id=?",
            whereArgs: [releaseId],
            orderBy: 'id');
    final ids = [for (final e in episodes) e['id']];
    final marks = List.filled(ids.length, '?').join(',');
    final file = await entity(fileId, db: db);
    final probe = (file['attributes'] as JsonMap)['probe'] as JsonMap? ?? const {};
    return stableMediaId('ingest-guard', [
      episodes,
      await db.query('media_entities',
          columns: ['parent_id', 'revision', 'attributes'],
          where: 'id=?',
          whereArgs: [releaseId]),
      [
        file['revision'],
        (file['attributes'] as JsonMap)['bindingRevision'],
        for (final k in ['size', 'modifiedAt', 'headMd5']) probe[k],
      ],
      if (ids.isNotEmpty)
        await db.rawQuery(
            'SELECT id,status FROM media_bindings WHERE entity_id IN ($marks) ORDER BY id',
            ids),
      await db.query('media_file_episodes',
          where: 'file_id=?${episodeId == null ? '' : ' OR episode_id=?'}',
          whereArgs: [fileId, if (episodeId != null) episodeId],
          orderBy: 'file_id,episode_id'),
      await db.query('media_bindings',
          columns: ['id', 'status', 'relation'],
          where: 'entity_id=?',
          whereArgs: [fileId],
          orderBy: 'id'),
    ]);
  }

  /// Records the receipt of an ingest about to write, before its first
  /// entry: the entries then add their undo records to it as they commit.
  /// Returns the receipt already stored under [key] instead, when there is
  /// one; a different input under [key] is a conflict.
  Future<JsonMap?> beginEpisodeIngest(
          String key, String fingerprint, Object? requestId) =>
      _transaction((tx) async {
        final saved = await operation(key, fingerprint, db: tx);
        if (saved != null) return saved;
        await tx.insert('media_binding_operations', {
          'id': key,
          'fingerprint': fingerprint,
          'result': jsonEncode({
            'mode': 'committing',
            'requestId': requestId,
            'startedAt': _now,
            'atomic': false,
            'entries': const [],
          })
        });
        return null;
      });

  /// Completes the receipt with every entry's result. An entry whose write
  /// transaction recorded it stays written with its undo record, whatever was
  /// reported for it after that write (kept under afterWrite).
  Future<JsonMap> finishEpisodeIngest(String key, JsonMap receipt) =>
      _transaction((tx) async {
        final row = (await tx.query('media_binding_operations',
                where: 'id=?', whereArgs: [key]))
            .single;
        final recorded = {
          for (final e in (decodeMediaJson(row['result'])['entries'] as List)
              .cast<JsonMap>())
            e['index']: e
        };
        final finished = {
          ...receipt,
          'entries': [
            for (final e in (receipt['entries'] as List).cast<JsonMap>())
              if (recorded[e['index']] case final JsonMap written
                  when e['status'] != 'written')
                {...written, 'afterWrite': e}
              else
                e
          ],
        };
        await tx.update(
            'media_binding_operations', {'result': jsonEncode(finished)},
            where: 'id=?', whereArgs: [key]);
        return finished;
      });

  Future<JsonMap> writeEpisodeIngest(
          JsonMap entry, Invocation invocation, String requestKey) =>
      _filesChanged((changed) => _transaction((tx) async {
        final fileId = entry['fileId'] as String;
        final create = entry['create'] as JsonMap?;
        var episodeId = entry['episodeId'] as String;
        var releaseId = entry['releaseId'] as String;
        final guard = await ingestGuard(tx,
            episodeId: create == null ? episodeId : null,
            releaseId: releaseId,
            fileId: fileId);
        if (guard != entry['guard']) {
          throw const Failure(FailureCode.conflict,
              'The episode, its release or the file changed while this entry was prepared; preview again with a new requestId.');
        }
        // Where the plan puts the entry, as it is now: the release of the
        // plan's work (and the episode's release), not removed. The guard
        // only says nothing changed since it was read, after indexing.
        final workId = entry['workId'] as String;
        Future<JsonMap?> placeRow(String id) async => (await tx.query(
                'media_entities',
                columns: ['parent_id', 'attributes'],
                where: 'id=?',
                whereArgs: [id]))
            .firstOrNull;
        bool placed(JsonMap? row, String? parent) =>
            row != null &&
            row['parent_id'] == parent &&
            decodeMediaJson(row['attributes'])['removed'] != true;
        if (!(entry['newRelease'] != null
                ? placed(await placeRow(workId), null)
                : placed(await placeRow(releaseId), workId) &&
                    (create != null ||
                        placed(await placeRow(episodeId), releaseId)))) {
          throw const Failure(FailureCode.conflict,
              'The release or episode no longer belongs to the work this entry was previewed for, or was removed; preview again with a new requestId.');
        }
        // The file's content changed since it was indexed: re-indexed here,
        // so its old identities are revoked only together with this write.
        JsonMap? contentChange;
        if (entry['reindex'] case final JsonMap reindex) {
          contentChange =
              await _contentChanged(tx, fileId, reindex['probe'] as JsonMap);
          changed.add({'fileId': fileId, 'path': reindex['path']});
        }
        final contentRevoked =
            (contentChange?['revokedFileBindings'] as List? ?? const [])
                .cast<String>();
        final localOnly = entry['localOnly'] == true;
        final actor = invocation.origin == 'gui' ? 'user' : 'agent';
        final audit = <String, Object?>{
          'reason': entry['reason'],
          'evidence': entry['evidence'] ?? const [],
        };
        final records = [
          for (final r in (entry['records'] as List).cast<JsonMap>())
            MetadataRecord.fromJson(r)
        ];
        final stored = [
          for (final r in (entry['storedRecords'] as List? ?? const [])
              .cast<JsonMap>())
            MetadataRecord.fromJson(r)
        ];
        final now = _now;

        // A season the caller asked for: our release, with the season
        // identities that were fetched attached as the catalogue path does.
        final wanted = entry['newRelease'] as JsonMap?;
        final releaseBindings = <String, JsonMap>{};
        final releaseSnapshots = <String, String>{};
        if (wanted != null) {
          final workId = entry['workId'] as String;
          final season = wanted['season'] as int;
          if ((await workReleases(tx, workId)).any((r) => r['season'] == season)) {
            throw Failure(FailureCode.conflict,
                'The work now has a release holding season $season; preview again.');
          }
          final seasonRecords = [
            for (final r in (wanted['records'] as List).cast<JsonMap>())
              MetadataRecord.fromJson(r)
          ];
          releaseId = seasonRecords.isEmpty
              ? releaseId
              : stableMediaId('release', seasonRecords.first.ref.toJson());
          if ((await tx.query('media_entities', where: 'id=?', whereArgs: [releaseId]))
              .isNotEmpty) {
            releaseId = stableMediaId('release', [releaseId, workId]);
          }
          final title = wanted['title'] as String?;
          await tx.insert('media_entities', {
            'id': releaseId,
            'kind': 'release',
            'parent_id': workId,
            'revision': 0,
            'attributes': jsonEncode(seasonRecords.isEmpty
                ? {'title': title, 'season': season}
                : {
                    ...ingestAttributes(seasonRecords.first),
                    'title': title ?? seasonRecords.first.title,
                    'season': season,
                  }),
          });
          for (final record in seasonRecords) {
            final objectId = await _object(tx, record.ref);
            final refKey = stableMediaId('ref', record.ref.toJson());
            releaseSnapshots[refKey] = await _snapshot(tx, objectId, record);
            await _checkObjects(tx, releaseId, [record], invocation);
            final id = await _bindRecord(
                tx,
                releaseId,
                record,
                'contains',
                {
                  'order': record.order,
                  'season': record.season,
                  'cour': null,
                  'numbers': <String>[],
                  'startMs': null,
                  'endMs': null
                },
                actor,
                'explicit_binding',
                invocation,
                requestKey,
                0,
                saveMetadata: false);
            await _audit(tx, id, audit, invocation,
                extra: {'action': 'media.library.ingest_episodes'});
            releaseBindings[refKey] = {'bindingId': id, 'created': true};
          }
        }

        // The episode: created in the catalogue path's shape with our season
        // and number, or kept.
        JsonMap? before;
        if (create != null) {
          if (!localOnly &&
              (await tx.query('media_entities',
                      where: 'id=?', whereArgs: [episodeId]))
                  .isNotEmpty) {
            episodeId = stableMediaId('episode', [episodeId, releaseId]);
          }
          await tx.insert('media_entities', {
            'id': episodeId,
            'kind': 'episode',
            'parent_id': releaseId,
            'revision': 0,
            'attributes': jsonEncode(localOnly
                ? {
                    'localOnly': true,
                    'removed': false,
                    'title': create['title'],
                    'number': create['number'],
                    if (entry['season'] != null) 'season': entry['season'],
                  }
                : {
                    ...ingestAttributes(records.first),
                    if (records.first.title.trim().isEmpty)
                      'title': create['title'],
                    'number': create['number'],
                    'season': entry['season'],
                  }),
          });
        } else {
          final row = (await tx
                  .query('media_entities', where: 'id=?', whereArgs: [episodeId]))
              .single;
          before = {
            'revision': row['revision'],
            'attributes': decodeMediaJson(row['attributes']),
          };
        }

        // Each fetched record: snapshot, and the episode's exact identity.
        final saved = <String, String>{};
        final episodeBindings = <String, JsonMap>{};
        for (final record in records) {
          final objectId = await _object(tx, record.ref);
          final refKey = stableMediaId('ref', record.ref.toJson());
          saved[refKey] = await _snapshot(tx, objectId, record);
          final current = await tx.query('media_bindings',
              where: "entity_id=? AND object_id=? AND status='accepted'",
              whereArgs: [episodeId, objectId]);
          if (current.isNotEmpty) {
            episodeBindings[refKey] = {
              'bindingId': current.first['id'],
              'created': false
            };
            continue;
          }
          await _checkObjects(tx, episodeId, [record], invocation);
          final id = await _bindRecord(tx, episodeId, record, 'exact',
              ingestScope(record), actor, 'explicit_binding', invocation,
              requestKey, 0,
              saveMetadata: false);
          await _audit(tx, id, audit, invocation,
              extra: {'action': 'media.library.ingest_episodes'});
          episodeBindings[refKey] = {'bindingId': id, 'created': true};
        }

        // Attributes from source data, when there is source data.
        final identities = await tx.rawQuery(
            'SELECT b.id,b.object_id,b.scope,o.provider,o.object_type,o.external_id,o.scope AS object_scope '
            'FROM media_bindings b JOIN media_external_objects o ON o.id=b.object_id '
            "WHERE b.entity_id=? AND b.status='accepted' AND b.relation='exact' ORDER BY b.created_at,b.id",
            [episodeId]);
        var revision = 0;
        final danmaku = <String>[];
        if (before != null) {
          final old = before['attributes'] as JsonMap;
          revision = before['revision'] as int;
          final source = [...records, ...stored].firstOrNull;
          var next = {...old};
          if (!localOnly && source != null && identities.isNotEmpty) {
            if (old['localOnly'] == true) {
              // A local catalogue episode given source identities takes the
              // catalogue path's attributes; a value the source lacks stays.
              next
                ..remove('localOnly')
                ..remove('removed');
              final fresh = ingestAttributes(source);
              for (final e in fresh.entries) {
                final value = e.value is String && (e.value as String).trim().isEmpty
                    ? null
                    : e.value;
                next[e.key] = value ?? old[e.key];
              }
              // Season and number are ours: the source's stay in its binding.
              next['number'] = old['number'];
              next['season'] = old['season'];
            } else {
              for (final e in ingestAttributes(source).entries) {
                if (e.key == 'number' || e.key == 'season') continue;
                if (next[e.key] == null && e.value != null) next[e.key] = e.value;
              }
            }
          }
          if (stableMediaId('attrs', next) != stableMediaId('attrs', old)) {
            revision++;
            await tx.update('media_entities',
                {'revision': revision, 'attributes': jsonEncode(next)},
                where: 'id=?', whereArgs: [episodeId]);
            // Danmaku pools follow the episode across this revision, as a
            // work merge carries them; nothing else of them changes.
            for (final b in await tx.query('danmaku_bindings',
                columns: ['id'],
                where: 'entity_id=? AND entity_revision=?',
                whereArgs: [episodeId, revision - 1])) {
              danmaku.add(b['id'] as String);
            }
            if (danmaku.isNotEmpty) {
              await tx.rawUpdate(
                  'UPDATE danmaku_bindings SET entity_revision=?,revision=revision+1 '
                  'WHERE id IN (${List.filled(danmaku.length, '?').join(',')})',
                  [revision, ...danmaku]);
            }
          }
        }

        // File: replaced bindings, then exact bindings to every identity.
        final file = await entity(fileId, db: tx);
        final fileAttrs = file['attributes'] as JsonMap;
        final linksBefore = await tx.query('media_file_episodes',
            where: 'file_id=?', whereArgs: [fileId], orderBy: 'episode_id');
        final revoked = <JsonMap>[];
        for (final id
            in (entry['revokeFileBindings'] as List? ?? const []).cast<String>()) {
          // Already revoked with the old content; listed there, not here.
          if (contentRevoked.contains(id)) continue;
          final rows = await tx.rawQuery(
              'SELECT b.*,o.provider,o.external_id,o.scope AS object_scope FROM media_bindings b '
              'JOIN media_external_objects o ON o.id=b.object_id '
              "WHERE b.id=? AND b.entity_id=? AND b.status='accepted' AND b.source!='classic_match'",
              [id, fileId]);
          if (rows.isEmpty) {
            throw Failure(FailureCode.conflict,
                'File binding $id is no longer an accepted explicit binding of this file.');
          }
          await tx.update('media_bindings', {'status': 'revoked'},
              where: 'id=?', whereArgs: [id]);
          await _audit(tx, id, audit, invocation,
              event: 'unbind',
              extra: {'action': 'media.library.ingest_episodes', 'replaced': true});
          revoked.add(rows.single);
        }
        if (revoked.isNotEmpty) await _pruneFileLinks(tx, fileId);
        final linksAfterPrune = await tx.query('media_file_episodes',
            where: 'file_id=?', whereArgs: [fileId], orderBy: 'episode_id');
        final pruned = [
          for (final link in linksBefore)
            if (!linksAfterPrune.any((l) => l['episode_id'] == link['episode_id']))
              link
        ];
        final fileBindings = <String, JsonMap>{};
        final added = <String>[];
        if (!localOnly) {
          for (final row in identities) {
            final ref = ExternalRef(row['provider'] as String,
                row['object_type'] as String, row['external_id'] as String,
                scope: row['object_scope'] as String);
            final refKey = stableMediaId('ref', ref.toJson());
            final current = await tx.query('media_bindings',
                where:
                    "entity_id=? AND object_id=? AND status='accepted' AND source!='classic_match'",
                whereArgs: [fileId, row['object_id']]);
            if (current.isNotEmpty) {
              fileBindings[refKey] = {
                'ref': ref.toJson(),
                'bindingId': current.first['id'],
                'created': false
              };
              continue;
            }
            final record = MetadataRecord(
                ref: ref, title: '', kind: 'episode', fetchedAt: DateTime.now().toUtc());
            await _checkObjects(tx, fileId, [record], invocation);
            final id = await _bindRecord(
                tx,
                fileId,
                record,
                'exact',
                decodeMediaJson(row['scope']),
                actor,
                'explicit_binding',
                invocation,
                requestKey,
                fileAttrs['bindingRevision'] as int? ?? 0,
                saveMetadata: false);
            await _audit(tx, id, audit, invocation,
                file: file, extra: {'action': 'media.library.ingest_episodes'});
            fileBindings[refKey] = {
              'ref': ref.toJson(),
              'bindingId': id,
              'created': true
            };
            added.add(id);
          }
        }

        // The file—episode relation.
        final relation = localOnly ? 'local_catalog' : 'exact';
        final linkRows = await tx.query('media_file_episodes',
            where: 'file_id=? AND episode_id=?', whereArgs: [fileId, episodeId]);
        final linkBefore = linkRows.firstOrNull;
        if (linkBefore == null) {
          final last = await tx.rawQuery(
              'SELECT MAX(ordinal) AS m FROM media_file_episodes WHERE file_id=?',
              [fileId]);
          await tx.insert('media_file_episodes', {
            'file_id': fileId,
            'episode_id': episodeId,
            'relation': relation,
            'ordinal': ((last.single['m'] as int?) ?? -1) + 1,
            'start_ms': null,
            'end_ms': null,
          });
        } else if (linkBefore['relation'] == 'local_catalog' &&
            relation == 'exact') {
          await tx.update('media_file_episodes', {'relation': 'exact'},
              where: 'file_id=? AND episode_id=?',
              whereArgs: [fileId, episodeId]);
        }
        final linkAfter = (await tx.query('media_file_episodes',
                where: 'file_id=? AND episode_id=?',
                whereArgs: [fileId, episodeId]))
            .single;

        // File binding revision and the Classic projection, as bind_batch.
        final bindingRevisionBefore = fileAttrs['bindingRevision'] as int? ?? 0;
        var bindingRevision = bindingRevisionBefore;
        JsonMap? projection;
        if (added.isNotEmpty || revoked.isNotEmpty) {
          bindingRevision++;
          for (final id in added) {
            await tx.update('media_bindings', {'revision': bindingRevision},
                where: 'id=?', whereArgs: [id]);
          }
          final current = (await entity(fileId, db: tx))['attributes'] as JsonMap;
          await tx.update(
              'media_entities',
              {
                'attributes':
                    jsonEncode({...current, 'bindingRevision': bindingRevision})
              },
              where: 'id=?',
              whereArgs: [fileId]);
          // This projection supersedes the one the content change queued;
          // the Dandanplay match that change removed is removed here too.
          final contentRemoved = contentRevoked.isEmpty
              ? const <JsonMap>[]
              : await tx.rawQuery(
                  'SELECT b.relation,o.provider,o.external_id,o.scope AS object_scope FROM media_bindings b '
                  'JOIN media_external_objects o ON o.id=b.object_id '
                  'WHERE b.id IN (${List.filled(contentRevoked.length, '?').join(',')})',
                  contentRevoked);
          try {
            await _queueFileProjection(
                tx, fileId, file['revision'] as int, bindingRevision,
                removed: [
                  for (final b in [...revoked, ...contentRemoved])
                    if (b['provider'] == 'dandanplay') b
                ]);
            final queued = await tx.query('media_projection_outbox',
                columns: ['id'],
                where: 'file_id=? AND binding_revision=?',
                whereArgs: [fileId, bindingRevision]);
            projection = {
              'queued': queued.isNotEmpty,
              'projectionId': queued.firstOrNull?['id'],
            };
          } on Failure catch (error) {
            // Raised before the outbox write: identities still commit.
            projection = {'queued': false, 'error': error.toJson()};
          }
        }
        final finalEpisode = (await tx
                .query('media_entities', where: 'id=?', whereArgs: [episodeId]))
            .single;
        final undo = {
          'at': now,
          'episode': {
            'id': episodeId,
            'created': create != null,
            'before': before,
            'after': {
              'revision': finalEpisode['revision'],
              'attributes': decodeMediaJson(finalEpisode['attributes']),
            },
          },
          'episodeBindings': [
            for (final b in episodeBindings.values)
              if (b['created'] == true) b['bindingId']
          ],
          'fileBindings': added,
          'revokedFileBindings': [for (final b in revoked) b['id']],
          'prunedLinks': pruned,
          'link': {'before': linkBefore, 'after': linkAfter},
          'danmakuBindings': danmaku,
          if (wanted != null)
            'release': {
              'id': releaseId,
              'created': true,
              'bindings': [
                for (final b in releaseBindings.values) b['bindingId']
              ],
            },
          'file': {
            'id': fileId,
            'bindingRevisionBefore': bindingRevisionBefore,
            'bindingRevisionAfter': bindingRevision,
          },
          // Facts only: a content change is not reverted by undo.
          if (contentChange != null) 'contentChange': contentChange,
        };
        // The undo record commits with the entry it reverts.
        final receipt = (await tx.query('media_binding_operations',
                where: 'id=?', whereArgs: [requestKey]))
            .firstOrNull;
        if (receipt == null) {
          throw const Failure(FailureCode.internal,
              'The ingest receipt was not recorded before its entries.');
        }
        final recorded = decodeMediaJson(receipt['result']);
        await tx.update(
            'media_binding_operations',
            {
              'result': jsonEncode({
                ...recorded,
                'entries': [
                  ...(recorded['entries'] as List),
                  {
                    'index': entry['index'],
                    'status': 'written',
                    'episodeId': episodeId,
                    'fileId': fileId,
                    'undo': undo,
                  }
                ],
              })
            },
            where: 'id=?',
            whereArgs: [requestKey]);
        return {
          'episodeId': episodeId,
          'releaseId': releaseId,
          'releaseCreated': wanted != null,
          'releaseSnapshots': releaseSnapshots,
          'releaseBindings': releaseBindings,
          'created': create != null,
          'fileId': fileId,
          'relation': linkAfter['relation'],
          'snapshots': saved,
          'episodeBindings': episodeBindings,
          'fileBindings': fileBindings.values.toList(),
          'revokedFileBindings': [for (final b in revoked) b['id']],
          'attributes': {
            'before': before?['attributes'],
            'after': decodeMediaJson(finalEpisode['attributes']),
          },
          if (projection != null) 'classicProjection': projection,
          if (contentChange != null) 'contentChange': contentChange,
          'undo': undo,
        };
      }), via: 'episode_ingest');

  /// Reverts the written entries of one ingest receipt in one transaction,
  /// refusing when anything they wrote has changed since.
  Future<JsonMap> undoEpisodeIngest(String ingestKey, JsonMap input,
          Invocation invocation, String key, String fingerprint) =>
      _transaction((tx) async {
        final saved = await operation(key, fingerprint, db: tx);
        if (saved != null) return saved;
        final rows = await tx.query('media_binding_operations',
            where: 'id=?', whereArgs: [ingestKey]);
        if (rows.isEmpty) {
          throw const Failure(FailureCode.notFound,
              'No ingest receipt for this requestId from this calling origin.');
        }
        final receipt = decodeMediaJson(rows.single['result']);
        if (receipt['undone'] != null) {
          throw const Failure(
              FailureCode.conflict, 'This ingest was already undone.');
        }
        final audit = <String, Object?>{
          'reason': input['reason'],
          'evidence': const [],
        };
        final results = <JsonMap>[];
        final written = [
          for (final e in (receipt['entries'] as List).cast<JsonMap>())
            if (e['status'] == 'written') e
        ].reversed;
        for (final entry in written) {
          final undo = entry['undo'] as JsonMap;
          final episode = undo['episode'] as JsonMap;
          final episodeId = episode['id'] as String;
          final after = episode['after'] as JsonMap;
          final file = undo['file'] as JsonMap;
          final fileId = file['id'] as String;
          final row = (await tx
                  .query('media_entities', where: 'id=?', whereArgs: [episodeId]))
              .single;
          final fileRow = await entity(fileId, db: tx);
          final fileAttrs = fileRow['attributes'] as JsonMap;
          final release = undo['release'] as JsonMap?;
          final created = [
            ...(undo['episodeBindings'] as List).cast<String>(),
            ...(undo['fileBindings'] as List).cast<String>(),
            ...(release?['bindings'] as List? ?? const []).cast<String>(),
          ];
          final stillAccepted = created.isEmpty
              ? <Map>[]
              : await tx.rawQuery(
                  "SELECT id FROM media_bindings WHERE status='accepted' AND id IN (${List.filled(created.length, '?').join(',')})",
                  created);
          final link = await tx.query('media_file_episodes',
              where: 'file_id=? AND episode_id=?',
              whereArgs: [fileId, episodeId]);
          final linkAfter = (undo['link'] as JsonMap)['after'] as JsonMap;
          final before = episode['before'] as JsonMap?;
          // Only an entry that created or changed the episode reverts it.
          final changed = episode['created'] == true ||
              before!['revision'] != after['revision'];
          if (changed &&
                  (row['revision'] != after['revision'] ||
                      stableMediaId('attrs', decodeMediaJson(row['attributes'])) !=
                          stableMediaId('attrs', after['attributes'] as JsonMap)) ||
              stillAccepted.length != created.length ||
              link.length != 1 ||
              stableMediaId('link', link.single) !=
                  stableMediaId('link', linkAfter) ||
              fileAttrs['bindingRevision'] != file['bindingRevisionAfter']) {
            throw Failure(FailureCode.conflict,
                'Entry ${entry['index']} changed after the ingest (episode, its identities, the file link or file bindings); nothing was undone.');
          }
          final dependents = await _dependents(tx, undo, fileId);
          if (dependents.isNotEmpty) {
            throw Failure(FailureCode.conflict,
                'Entry ${entry['index']}: other content depends on what undo would remove (an identity a file is linked through, or an episode or season files, identities or episodes are attached to); undo or move that first. Nothing was undone.',
                details: {'index': entry['index'], 'dependents': dependents});
          }
          final revokedRows = <JsonMap>[];
          for (final id in created) {
            final b = await tx.rawQuery(
                'SELECT b.*,o.provider,o.external_id,o.scope AS object_scope FROM media_bindings b '
                'JOIN media_external_objects o ON o.id=b.object_id WHERE b.id=?',
                [id]);
            if (b.single['entity_id'] == fileId) revokedRows.add(b.single);
            await tx.update('media_bindings', {'status': 'revoked'},
                where: 'id=?', whereArgs: [id]);
            await _audit(tx, id, audit, invocation,
                event: 'unbind', extra: {'action': 'media.library.undo_ingest'});
          }
          for (final id
              in (undo['revokedFileBindings'] as List).cast<String>()) {
            await tx.update('media_bindings', {'status': 'accepted'},
                where: 'id=?', whereArgs: [id]);
            await _audit(tx, id, audit, invocation,
                event: 'restore', extra: {'action': 'media.library.undo_ingest'});
          }
          final linkBefore = (undo['link'] as JsonMap)['before'] as JsonMap?;
          if (linkBefore == null) {
            await tx.delete('media_file_episodes',
                where: 'file_id=? AND episode_id=?',
                whereArgs: [fileId, episodeId]);
          } else {
            await tx.update('media_file_episodes', linkBefore,
                where: 'file_id=? AND episode_id=?',
                whereArgs: [fileId, episodeId]);
          }
          // After the link: a replaced binding may have held this very link.
          for (final pruned
              in (undo['prunedLinks'] as List).cast<JsonMap>()) {
            await tx.insert('media_file_episodes', pruned,
                conflictAlgorithm: ConflictAlgorithm.ignore);
          }
          if (changed) {
            final revision = (after['revision'] as int) + 1;
            await tx.update(
                'media_entities',
                {
                  'revision': revision,
                  'attributes': jsonEncode(episode['created'] == true
                      ? {
                          ...after['attributes'] as JsonMap,
                          'removed': true,
                          'removedBy': undoneIngestRemoval
                        }
                      : before!['attributes']),
                },
                where: 'id=?',
                whereArgs: [episodeId]);
            // Every pool on the episode follows it, including pools bound
            // since the ingest.
            await tx.rawUpdate(
                'UPDATE danmaku_bindings SET entity_revision=?,revision=revision+1 '
                'WHERE entity_id=? AND entity_revision=?',
                [revision, episodeId, after['revision']]);
          }
          if (release != null) {
            final row = (await tx.query('media_entities',
                    where: 'id=?', whereArgs: [release['id']]))
                .single;
            await tx.update(
                'media_entities',
                {
                  'revision': (row['revision'] as int) + 1,
                  'attributes': jsonEncode({
                    ...decodeMediaJson(row['attributes']),
                    'removed': true,
                    'removedBy': undoneIngestRemoval
                  }),
                },
                where: 'id=?',
                whereArgs: [release['id']]);
          }
          if (file['bindingRevisionAfter'] != file['bindingRevisionBefore']) {
            final bindingRevision = (fileAttrs['bindingRevision'] as int) + 1;
            await tx.update(
                'media_entities',
                {
                  'attributes': jsonEncode(
                      {...fileAttrs, 'bindingRevision': bindingRevision})
                },
                where: 'id=?',
                whereArgs: [fileId]);
            try {
              await _queueFileProjection(
                  tx, fileId, fileRow['revision'] as int, bindingRevision,
                  removed: [
                    for (final b in revokedRows)
                      if (b['provider'] == 'dandanplay') b
                  ]);
            } on Failure {
              // Raised before the outbox write; Classic keeps its value.
            }
          }
          results.add({
            'index': entry['index'],
            'episodeId': episodeId,
            'fileId': fileId,
            if (release != null) 'release': 'removed',
            'episode': !changed
                ? 'unchanged'
                : episode['created'] == true
                    ? 'removed'
                    : 'restored',
            'revokedBindings': created,
            'restoredFileBindings': undo['revokedFileBindings'],
          });
        }
        final result = <String, Object?>{
          'undone': true,
          'ingestRequestId': input['ingestRequestId'],
          'entries': results,
          'snapshotsRetained': true,
          'filesRetained': true,
        };
        await tx.update(
            'media_binding_operations',
            {
              'result': jsonEncode({
                ...receipt,
                'undone': {'requestId': input['requestId'], 'at': _now}
              })
            },
            where: 'id=?',
            whereArgs: [ingestKey]);
        await tx.insert('media_binding_operations',
            {'id': key, 'fingerprint': fingerprint, 'result': jsonEncode(result)});
        return result;
      });

  /// Content other than the entry's own file that depends on what undo
  /// would remove: a file linked (not as a local catalogue entry) through an
  /// episode identity undo revokes, anything attached to an episode or season
  /// undo removes. Content undo leaves intact does not count.
  Future<List<JsonMap>> _dependents(
      DatabaseExecutor tx, JsonMap undo, String fileId) async {
    final episode = undo['episode'] as JsonMap;
    final episodeId = episode['id'] as String;
    final revoked = (undo['episodeBindings'] as List).cast<String>();
    final dependents = <JsonMap>[];
    if (episode['created'] == true) {
      final files = [
        for (final l in await tx.query('media_file_episodes',
            columns: ['file_id'],
            where: 'episode_id=? AND file_id!=?',
            whereArgs: [episodeId, fileId],
            orderBy: 'file_id'))
          l['file_id']
      ];
      if (files.isNotEmpty) {
        dependents.add({'episodeId': episodeId, 'files': files});
      }
      final identities = [
        for (final b in await tx.query('media_bindings',
            columns: ['id'],
            where: "entity_id=? AND status='accepted'",
            whereArgs: [episodeId],
            orderBy: 'id'))
          if (!revoked.contains(b['id'])) b['id']
      ];
      if (identities.isNotEmpty) {
        dependents.add({'episodeId': episodeId, 'bindings': identities});
      }
    } else if (revoked.isNotEmpty) {
      final files = [
        for (final l in await tx.rawQuery(
            'SELECT DISTINCT l.file_id FROM media_file_episodes l '
            "JOIN media_bindings f ON f.entity_id=l.file_id AND f.status='accepted' "
            'JOIN media_bindings e ON e.object_id=f.object_id '
            "WHERE l.episode_id=? AND l.file_id!=? AND l.relation!='local_catalog' "
            'AND e.id IN (${List.filled(revoked.length, '?').join(',')}) ORDER BY l.file_id',
            [episodeId, fileId, ...revoked]))
          l['file_id']
      ];
      if (files.isNotEmpty) {
        dependents.add({'episodeId': episodeId, 'linkedThrough': files});
      }
    }
    if (undo['release'] case final JsonMap release) {
      final releaseId = release['id'] as String;
      final episodes = [
        for (final e in await tx.query('media_entities',
            columns: ['id', 'attributes'],
            where: "kind='episode' AND parent_id=? AND id!=?",
            whereArgs: [releaseId, episodeId],
            orderBy: 'id'))
          if (decodeMediaJson(e['attributes'])['removed'] != true) e['id']
      ];
      if (episodes.isNotEmpty) {
        dependents.add({'releaseId': releaseId, 'episodes': episodes});
      }
      final own = (release['bindings'] as List).toSet();
      final bindings = [
        for (final b in await tx.query('media_bindings',
            columns: ['id'],
            where: "entity_id=? AND status='accepted'",
            whereArgs: [releaseId],
            orderBy: 'id'))
          if (!own.contains(b['id'])) b['id']
      ];
      if (bindings.isNotEmpty) {
        dependents.add({'releaseId': releaseId, 'bindings': bindings});
      }
    }
    return dependents;
  }
}
