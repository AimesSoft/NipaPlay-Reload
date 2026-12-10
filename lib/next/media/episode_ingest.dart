import 'dart:convert';
import 'dart:io';

import 'package:nipa_harness/nipa_harness.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../capabilities/classic_action.dart';
import '../harness_redaction.dart';
import 'file_identity_merge.dart';
import 'identity_store.dart';
import 'library_facts.dart';
import 'media_service.dart';
import 'metadata_coverage.dart';
import 'metadata_provider.dart';

const _text = StringSchema(minLength: 1);
const _ref = ObjectSchema({
  'provider': _text,
  'objectType': _text,
  'externalId': _text,
  'scope': StringSchema(
      description:
          'Provider namespace exactly as returned by metadata: Dandanplay episode "anime/<animeId>", '
          'Bangumi episode "subject/<subjectId>", TMDB episode "tv/<tvId>/season/<n>/episode/<k>".'),
}, required: [
  'provider',
  'objectType',
  'externalId',
  'scope'
]);
const _builtIn = ['tmdb', 'bangumi', 'dandanplay'];

const _ingestDescription =
    'Put files of this device into the library as episodes of an existing work. The work → season (release) → '
    'episode structure is ours; provider seasons and episode lists only attach as identities. '
    'Inputs you decide and supply: workId (local or merged mesh-work ID), the target — episodeId of an existing episode '
    '(a source episode or a local catalogue placeholder) or create {number, season?, releaseId?, release?, title?} — and '
    'sources: the episode refs (TMDB/Bangumi/Dandanplay or other) this file is, or [] with localOnly:true for a local '
    'catalogue episode. Season and number are ours: an existing episode keeps its own, create uses yours, a converted '
    'placeholder keeps its own; a source\'s numbering stays in its binding scope and is listed in numberingDifferences '
    '(ours / the source\'s / ref) — the split-cour case where Dandanplay says 13 and we say season 2 episode 1. '
    'Without releaseId, create goes to the release holding create.season (or the only release); a season the work does not '
    'have is created only when you ask with create.release {season, title?, sources?}. '
    'Without expectedPlan nothing is written: the preview lists facts — the file (path existence, size and modifiedAt, '
    'changedSinceIndexed, locations, current links and bindings with relation/scope/source/boundBy), the work and its '
    'releases with their seasons and source objects, every '
    'episode of the target release (number, localOnly, file relations, file locations and existence, bound refs), episodes '
    'with the same number, where each ref is already bound, and the writes below with problems the host invariants would '
    'refuse (one season, one release; sources are episode refs, a TMDB movie ref for a film; no removed release). One entry '
    'per file, named by path or fileId. With the returned expectedPlan each entry, independently: requires up to its write '
    'the file\'s size and modifiedAt unchanged since the preview and the release (and an existing episode) still in the '
    'previewed work; indexes the file only if it is not indexed; a file whose content changed since it was '
    'indexed is re-indexed in the transaction of the entry\'s write, which revokes the explicit bindings of the old content '
    'and the links they held, as a scan does (listed as contentChange; undo keeps them revoked), and is not re-indexed when '
    'the entry writes nothing; never moves or renames it; fetches every given ref and saves the '
    'snapshot; binds each fetched ref to the episode as bind_batch\'s catalogue path does (relation exact, catalogue scope '
    'carrying the source\'s numbering); creates a new episode in that path\'s shape (ID episode-<hash of the first fetched '
    'ref>; title/type/order from the record, season/number ours); turns a local catalogue episode that now has source '
    'identities into the same shape in place (same ID, so progress, danmaku, subtitles and edits stay; localOnly dropped); '
    'binds the file to every exact identity of the episode and links it exact (localOnly: local_catalog, no identities), '
    'keeping the episode\'s other files. A ref that cannot be fetched is not bound; its error (code, retryable) or the '
    'provider\'s not_found is reported and other refs proceed. Existing file bindings are kept unless you name them in '
    'replaceFileBindingIds or set replaceFileBindings:true (explicit bindings only). Work identities are not written. '
    'Returns per entry and per ref what was written, then reads back facts: file locations and whether each path exists, '
    'the episode\'s identities, title/overview/still with their sources, sourceCoverage and ui_facts-style missing groups. '
    'requestId is per calling origin; the same input replays the receipt with a fresh readback, other input under it is '
    'refused. Each entry records its undo in the receipt in the transaction of its write: an ingest that stopped midway '
    'replays with interrupted:true and the entries it wrote; while it is still writing, the same input is refused as '
    'retryable. An entry stays written once its write commits; a later Classic delivery failure is reported in its '
    'classicProjection. media.library.undo_ingest reverts a receipt, including a season it created.';

final class EpisodeIngestCapability implements Capability {
  EpisodeIngestCapability(MediaService service)
      : actions = _actions(EpisodeIngest(service));
  @override
  final List<Action> actions;

  static List<Action> _actions(EpisodeIngest ingest) => [
        ClassicAction(
            const ActionSpec(
                id: 'media.library.ingest_episodes',
                title: '把文件入库为作品的某一集',
                description: _ingestDescription,
                effect: Effect.write,
                input: ObjectSchema({
                  'requestId': _text,
                  'reason': _text,
                  'language': _text,
                  'expectedPlan': _text,
                  'entries': ArraySchema(ObjectSchema({
                    'path': StringSchema(
                        minLength: 1,
                        description:
                            'Absolute path on this device; indexed when not yet indexed.'),
                    'fileId': _text,
                    'workId': _text,
                    'episodeId': StringSchema(
                        minLength: 1,
                        description:
                            'Existing episode (local, alias or merged mesh-episode ID) under workId.'),
                    'create': ObjectSchema({
                      'number': _text,
                      'releaseId': _text,
                      'season': IntegerSchema(minimum: 0),
                      'title': _text,
                      'release': ObjectSchema({
                        'season': IntegerSchema(minimum: 0),
                        'title': _text,
                        'sources': ArraySchema(_ref),
                      }, required: [
                        'season'
                      ], description: 'Create this season in the work (it has no release holding it): our release with that season; sources are season-level refs (e.g. a TMDB season) bound contains when fetched.'),
                    }, required: [
                      'number'
                    ], description: 'A new episode in our structure: number and season are ours (season defaults to its release\'s); title/type/order come from the first fetched source record. Without releaseId the release is the one holding create.season (or the only one); a season the work lacks needs create.release.'),
                    'sources': ArraySchema(_ref),
                    'localOnly': BooleanSchema(
                        description:
                            'Link as a local catalogue entry (relation local_catalog) without identities; sources must be [].'),
                    'replaceFileBindings': BooleanSchema(
                        description:
                            'Revoke every accepted explicit binding of the file before binding it.'),
                    'replaceFileBindingIds': ArraySchema(_text),
                    'reason': _text,
                    'evidence': ArraySchema(
                        ObjectSchema({}, additionalProperties: true)),
                  }, required: [
                    'workId',
                    'sources'
                  ])),
                }, required: [
                  'requestId',
                  'reason',
                  'entries'
                ]),
                output: ObjectSchema({}, additionalProperties: true)),
            ingest.run),
        ClassicAction(
            const ActionSpec(
                id: 'media.library.undo_ingest',
                title: '撤回一次入库',
                description:
                    'Revert the written entries of one media.library.ingest_episodes receipt (same calling origin): revoke the '
                    'bindings it created on episodes and files, restore file bindings it replaced and the links they held, '
                    'restore the file link and the episode\'s previous attributes (a local catalogue episode becomes local '
                    'again; an episode or season it created becomes a removed tombstone, shown again when the same node is '
                    'created again), with every danmaku pool of the episode following its revision. Refuses the whole undo '
                    'when any of those changed afterwards, or when other content depends on what it would remove: a file '
                    'linked (not as local catalogue) through an episode identity it revokes, or files, identities or episodes '
                    'attached to an episode or season it removes (dependents lists them; undo or move those first). Content '
                    'it leaves intact does not block it. Bindings a content change revoked stay revoked. Snapshots and files remain; requestId is idempotent per origin.',
                effect: Effect.write,
                input: ObjectSchema({
                  'ingestRequestId': _text,
                  'requestId': _text,
                  'reason': _text,
                }, required: [
                  'ingestRequestId',
                  'requestId',
                  'reason'
                ]),
                output: ObjectSchema({}, additionalProperties: true)),
            ingest.undo),
      ];
}

/// `media.library.ingest_episodes`: mechanical steps around the agent's
/// identification. No title, filename or number matching happens here.
final class EpisodeIngest {
  EpisodeIngest(this.service) : _facts = LibraryFacts(service.store);
  final MediaService service;
  IdentityStore get store => service.store;
  Database get _db => store.database;
  LibraryFacts _facts;

  static String operationKey(String origin, Object? requestId) =>
      stableMediaId('media.library.ingest_episodes', [origin, requestId]);

  /// Ingests writing their entries in this process, by database and key.
  static final _committing = <String>{};
  String _running(String key) => '${_db.path}\u0000$key';

  /// A stored receipt: complete, or the entries written before the ingest
  /// stopped. One still being written is not replayed.
  Future<JsonMap> _replay(String key, JsonMap saved) async {
    final stopped = saved['mode'] == 'committing';
    if (stopped && _committing.contains(_running(key))) {
      throw const Failure(FailureCode.conflict,
          'An ingest with this requestId is being written now; replay the same input after it returns.',
          retryable: true);
    }
    return _public({
      ...saved,
      'replayed': true,
      if (stopped) ...{
        'interrupted': true,
        'note':
            'The ingest stopped before every entry was processed. entries lists the ones written, each with its undo record; '
            'media.library.undo_ingest reverts them. Ingest the remaining files with a new requestId.',
      },
      'entries':
          await _withReadback((saved['entries'] as List).cast<JsonMap>()),
    });
  }

  Future<JsonMap> run(JsonMap input, Invocation invocation) async {
    _facts = LibraryFacts(store);
    final request = {...input}..remove('expectedPlan');
    final entries = (request['entries'] as List).cast<JsonMap>();
    if (entries.isEmpty || entries.length > 50) {
      throw const Failure(
          FailureCode.invalidInput, 'entries must contain 1 to 50 items.');
    }
    final seenFiles = <String>{};
    for (final e in entries) {
      final key = (e['path'] ?? e['fileId'])?.toString();
      if (key != null && !seenFiles.add(key)) {
        throw Failure(FailureCode.invalidInput,
            'The file $key appears twice; one entry per file.');
      }
    }
    final key = operationKey(invocation.origin, request['requestId']);
    final fingerprint = stableMediaId('input', request);
    final saved = await store.operation(key, fingerprint);
    if (saved != null) return _replay(key, saved);
    final plans = <JsonMap>[];
    for (var i = 0; i < entries.length; i++) {
      try {
        plans.add(await _planEntry(i, entries[i], request));
      } on Failure catch (error) {
        plans.add({'index': i, 'error': error.toJson()});
      }
    }
    // One file is one entry, however each entry names it.
    final files = <String, int>{};
    for (final plan in plans) {
      if (plan['error'] != null) continue;
      final file = plan['file'] as JsonMap;
      for (final name in {
        if (file['fileId'] case final String id) 'file:$id',
        if (file['canonicalPath'] ?? file['path'] case final String path)
          'path:$path',
      }) {
        final other = files[name];
        if (other != null && other != plan['index']) {
          throw Failure(FailureCode.invalidInput,
              'Entries $other and ${plan['index']} name the same file; one entry per file.');
        }
        files[name] = plan['index'] as int;
      }
    }
    final creates = <String>{};
    for (final plan in plans) {
      if (plan['error'] != null || (plan['writes'] as Map)['episode'] != 'create') {
        continue;
      }
      final target = plan['target'] as JsonMap;
      if (!creates.add(jsonEncode(
          [plan['releaseId'], target['season'], target['number']]))) {
        throw const Failure(FailureCode.invalidInput,
            'Two entries create the same release/season/number; create it once, then attach further files by episodeId.');
      }
    }
    final expectedPlan = stableMediaId('episode-ingest-plan', [
      request,
      for (final plan in plans)
        {
          for (final e in plan.entries)
            if (!e.key.startsWith('_')) e.key: e.value
        }
    ]);
    if (input['expectedPlan'] == null) {
      final releases = <String, JsonMap>{};
      final works = <String, JsonMap>{};
      for (final plan in plans) {
        if (plan['error'] != null) continue;
        if (plan['newRelease'] == null) {
          releases[plan['releaseId'] as String] ??=
              await _facts.release(plan['releaseId'] as String);
        }
        works[plan['workId'] as String] ??=
            await _facts.work(plan['workId'] as String);
      }
      return _public({
        'mode': 'preview',
        'requestId': request['requestId'],
        'expectedPlan': expectedPlan,
        'works': works.values.toList(),
        'releases': releases.values.toList(),
        'entries': [
          for (final plan in plans)
            {
              for (final e in plan.entries)
                if (!e.key.startsWith('_')) e.key: e.value
            }
        ],
        'note':
            'Facts only; nothing was written or fetched. Entries with problems or error are not written. '
            'Resubmit the same input with expectedPlan to write.',
      });
    }
    if (input['expectedPlan'] != expectedPlan) {
      throw const Failure(FailureCode.conflict,
          'The ingest preview is stale (the file, episodes or bindings changed); preview again.');
    }
    final language = request['language'] as String? ?? 'zh-CN';
    final running = _running(key);
    if (!_committing.add(running)) {
      throw const Failure(FailureCode.conflict,
          'An ingest with this requestId is being written now; replay the same input after it returns.',
          retryable: true);
    }
    final JsonMap? stored;
    final results = <JsonMap>[];
    late final JsonMap receipt;
    try {
      // The receipt exists before the first entry writes; each entry adds
      // its undo record in its own transaction.
      stored = await store.beginEpisodeIngest(
          key, fingerprint, request['requestId']);
      if (stored == null) {
        for (final plan in plans) {
          results.add(
              await _commitPlan(plan, request, key, invocation, language));
        }
        receipt = await store.finishEpisodeIngest(key, {
          'mode': 'committed',
          'requestId': request['requestId'],
          'committedAt': DateTime.now().toUtc().toIso8601String(),
          'atomic': false,
          'entries': results,
        });
      }
    } finally {
      _committing.remove(running);
    }
    if (stored != null) return _replay(key, stored);
    _facts = LibraryFacts(store);
    return _public({
      ...receipt,
      'entries':
          await _withReadback((receipt['entries'] as List).cast<JsonMap>())
    });
  }

  Future<JsonMap> _commitPlan(JsonMap plan, JsonMap request, String key,
      Invocation invocation, String language) async {
    final index = plan['index'];
    if (plan['error'] != null || (plan['problems'] as List).isNotEmpty) {
      return {
        'index': index,
        'status': 'not_written',
        if (plan['error'] != null) 'error': plan['error'],
        if (plan['problems'] != null) 'problems': plan['problems'],
      };
    }
    try {
      return await _commitEntry(plan, request, key, invocation, language);
    } on Failure catch (error) {
      return {'index': index, 'status': 'failed', 'error': error.toJson()};
    } on DatabaseException catch (error) {
      return {
        'index': index,
        'status': 'failed',
        'error': Failure(FailureCode.internal, error.toString()).toJson()
      };
    }
  }

  Future<JsonMap> undo(JsonMap input, Invocation invocation) async {
    final ingestKey = operationKey(invocation.origin, input['ingestRequestId']);
    if (_committing.contains(_running(ingestKey))) {
      throw const Failure(FailureCode.conflict,
          'This ingest is still writing its entries; undo it after it returns.',
          retryable: true);
    }
    final key = stableMediaId(
        'media.library.undo_ingest', [invocation.origin, input['requestId']]);
    final result = await service.mutate(() => store.undoEpisodeIngest(
        ingestKey, input, invocation, key, stableMediaId('input', input)));
    for (final entry in (result['entries'] as List).cast<JsonMap>()) {
      try {
        await service.projection.drain(fileId: entry['fileId'] as String);
      } on Failure catch (error) {
        entry['classicProjection'] = {'delivered': false, 'error': error.toJson()};
      }
    }
    return _public(result);
  }

  JsonMap _public(JsonMap value) => publicHarnessFacts(value) as JsonMap;

  // ---------------------------------------------------------------- planning

  Future<JsonMap> _planEntry(int index, JsonMap entry, JsonMap request) async {
    if ((entry['path'] is String) == (entry['fileId'] is String)) {
      throw const Failure(
          FailureCode.invalidInput, 'Give exactly one of path or fileId.');
    }
    if ((entry['episodeId'] is String) == (entry['create'] is Map)) {
      throw const Failure(FailureCode.invalidInput,
          'Give exactly one of episodeId (an existing episode) or create.');
    }
    final localOnly = entry['localOnly'] == true;
    final sources = [
      for (final s in (entry['sources'] as List).cast<Map>())
        canonicalExternalRef(Map<String, Object?>.from(s))
    ];
    if (localOnly && sources.isNotEmpty) {
      throw const Failure(FailureCode.invalidInput,
          'localOnly links the file as a local catalogue entry without identities; give sources or localOnly:true, not both.');
    }
    if (localOnly &&
        (entry['replaceFileBindings'] == true ||
            entry['replaceFileBindingIds'] != null)) {
      throw const Failure(FailureCode.invalidInput,
          'File bindings are replaced only when binding sources.');
    }
    final requestedWork = entry['workId'] as String;
    final work = await store.entity(await service.localWorkId(requestedWork));
    if (work['kind'] != 'work') {
      throw const Failure(
          FailureCode.invalidInput, 'workId must name a work.');
    }
    final workId = work['id'] as String;
    final file = await _fileFacts(entry);
    final problems = <JsonMap>[];
    void problem(String code, String message, [JsonMap facts = const {}]) =>
        problems.add({'code': code, 'message': message, ...facts});
    if (file['exists'] != true) {
      problem('file_missing', 'No existing file on this device for this entry.');
    } else if (file['authorized'] == false) {
      problem('path_not_authorized',
          'The path is outside the media folders and verified downloads.',
          {'error': file['authorizationError']});
    }

    // Target episode.
    JsonMap? newRelease;
    final String releaseId;
    final String episodeId;
    final JsonMap target;
    if (entry['episodeId'] case final String requested) {
      final id = await service.localEpisodeId(requested);
      final row = await store.entity(id);
      if (row['kind'] != 'episode') {
        throw const Failure(
            FailureCode.invalidInput, 'episodeId must name an episode.');
      }
      final release = await store.entity(row['parent_id'] as String);
      if (release['parent_id'] != workId) {
        throw Failure(FailureCode.invalidInput,
            'Episode ${row['id']} belongs to work ${release['parent_id']}, not $workId.');
      }
      releaseId = release['id'] as String;
      episodeId = row['id'] as String;
      target = {
        'kind': 'existing',
        if (requested != episodeId) 'requestedEpisodeId': requested,
        ...await _facts.episode(episodeId, row['revision'] as int,
            row['attributes'] as JsonMap),
      };
      if ((row['attributes'] as JsonMap)['removed'] == true) {
        problem('episode_removed',
            'The episode is a removed tombstone; restore it or choose another.');
      }
    } else {
      final create = Map<String, Object?>.from(entry['create'] as Map);
      final releases = await store.workReleases(_db, workId);
      final wanted = create['release'] as Map?;
      if (wanted != null && create['releaseId'] != null) {
        throw const Failure(FailureCode.invalidInput,
            'Give create.releaseId (an existing release) or create.release (a new season), not both.');
      }
      if (create['releaseId'] case final String requested) {
        final id = await canonicalFileId(_db, requested);
        final row = await store.entity(id);
        if (row['kind'] != 'release' || row['parent_id'] != workId) {
          throw const Failure(FailureCode.invalidInput,
              'create.releaseId must be a release of the work.');
        }
        if ((row['attributes'] as JsonMap)['removed'] == true) {
          problem('release_removed',
              'The release is a removed tombstone; choose a release the work shows, or create.release for its season.');
        }
        releaseId = id;
      } else if (wanted != null) {
        // A season the caller decided to add; created only on commit.
        final season = wanted['season'] as int;
        if (create['season'] != null && create['season'] != season) {
          throw const Failure(FailureCode.invalidInput,
              'create.season and create.release.season differ.');
        }
        final refs = [
          for (final s in (wanted['sources'] as List? ?? const []).cast<Map>())
            canonicalExternalRef(Map<String, Object?>.from(s))
        ];
        var planned = refs.isEmpty
            ? stableMediaId('release', [workId, season])
            : stableMediaId('release', refs.first.toJson());
        if ((await _db.query('media_entities',
                columns: ['id'], where: 'id=?', whereArgs: [planned]))
            .isNotEmpty) {
          planned = stableMediaId('release', [planned, workId]);
        }
        releaseId = planned;
        newRelease = {
          'releaseId': planned,
          'season': season,
          'title': wanted['title'],
          'sources': [for (final ref in refs) ref.toJson()],
          'releaseIdNote': refs.isEmpty
              ? 'Release ID of this work and season.'
              : 'release-<hash of the first fetched season ref>; another ID results when that ref is not fetched.',
        };
        final same = [
          for (final r in releases)
            if (r['season'] == season) r
        ];
        if (same.isNotEmpty) {
          problem('season_release_exists',
              'The work already has a release holding this season; one season has one release. Use create.releaseId.',
              {'releases': same});
        }
      } else {
        final season = create['season'] as int?;
        final same = [
          for (final r in releases)
            if (season == null || r['season'] == season) r
        ];
        if (same.length == 1) {
          releaseId = same.single['releaseId'] as String;
        } else {
          throw Failure(
              FailureCode.invalidInput,
              season == null
                  ? (releases.isEmpty
                      ? 'The work has no release; give create.release {season, title?, sources?} to create its season.'
                      : 'The work has ${releases.length} releases; give create.season or create.releaseId.')
                  : same.isEmpty
                      ? 'The work has no release holding season $season. Give create.release {season: $season, title?, sources?} to create that season, or create.releaseId if an existing release holds it.'
                      : 'Several releases hold season $season; give create.releaseId.',
              details: {'season': season, 'releases': releases});
        }
      }
      var planned = localOnly
          ? stableMediaId('episode-local',
              [releaseId, create['season'], create['number']])
          : sources.isEmpty
              ? null
              : stableMediaId('episode', sources.first.toJson());
      if (planned != null &&
          (await _db.query('media_entities',
                  columns: ['id'], where: 'id=?', whereArgs: [planned]))
              .isNotEmpty) {
        planned = stableMediaId('episode', [planned, releaseId]);
      }
      if (planned == null) {
        throw const Failure(FailureCode.invalidInput,
            'A new episode needs sources, or localOnly:true for a local catalogue episode.');
      }
      episodeId = planned;
      final seasonOfRelease = newRelease?['season'] ??
          releases
              .where((r) => r['releaseId'] == releaseId)
              .firstOrNull?['season'];
      target = {
        'kind': 'create',
        'episodeId': planned,
        'number': create['number'],
        'season': create['season'] ?? seasonOfRelease,
        'title': create['title'],
        'episodeIdNote': localOnly
            ? 'Local catalogue episode ID.'
            : 'episode-<hash of the first fetched ref>; another ID results when that ref is not fetched.',
      };
    }
    // The release's season as the work lists it: its own, else its TMDB
    // season identity's.
    final releaseSeason = newRelease?['season'] ??
        (await store.workReleases(_db, workId))
            .where((r) => r['releaseId'] == releaseId)
            .firstOrNull?['season'] ??
        ((await store.entity(releaseId))['attributes'] as JsonMap)['season'];

    // Facts: same number in this release.
    final number = num.tryParse('${target['number'] ?? ''}');
    final sameNumber = <JsonMap>[];
    if (number != null) {
      for (final row in await _db.query('media_entities',
          where: "kind='episode' AND parent_id=?",
          whereArgs: [releaseId],
          orderBy: 'rowid')) {
        final attrs = decodeMediaJson(row['attributes']);
        if (row['id'] == episodeId ||
            attrs['removed'] == true ||
            num.tryParse('${attrs['number'] ?? ''}') != number) {
          continue;
        }
        sameNumber.add({
          'episodeId': row['id'],
          'season': attrs['season'] ?? releaseSeason,
          'localOnly': attrs['localOnly'] == true,
          'sources': [
            for (final b in await _facts.bindings(row['id'] as String)) b['ref']
          ],
          'files': [
            for (final l in await _db.query('media_file_episodes',
                where: 'episode_id=?', whereArgs: [row['id']]))
              {'fileId': l['file_id'], 'relation': l['relation']}
          ],
        });
      }
    }

    // Facts: each given ref, where it is already bound.
    final targetBindings = target['kind'] == 'existing'
        ? (target['sources'] as List).cast<JsonMap>()
        : <JsonMap>[];
    final providers = <String>{};
    final sourceFacts = <JsonMap>[];
    for (final ref in sources) {
      final objectId = stableMediaId('object', ref.toJson());
      final owners = await _db.rawQuery(
          'SELECT b.id,b.entity_id,b.relation,b.source,e.kind FROM media_bindings b '
          "JOIN media_entities e ON e.id=b.entity_id WHERE b.object_id=? AND b.status='accepted' "
          "AND e.kind!='file' ORDER BY b.id",
          [objectId]);
      final onTarget = owners.where((o) => o['entity_id'] == episodeId);
      final elsewhere = [
        for (final o in owners)
          if (o['entity_id'] != episodeId)
            {
              'entityId': o['entity_id'],
              'kind': o['kind'],
              'bindingId': o['id'],
              'relation': o['relation'],
              'source': o['source']
            }
      ];
      final snapshot = (await _db.query('media_snapshots',
              columns: ['fields', 'fetched_at'],
              where: 'object_id=?',
              whereArgs: [objectId],
              orderBy: 'fetched_at DESC',
              limit: 1))
          .firstOrNull;
      final stored = snapshot == null ? null : decodeMediaJson(snapshot['fields']);
      sourceFacts.add({
        'ref': ref.toJson(),
        'providerOnThisHost': service.providers.containsKey(ref.provider),
        'onTarget': onTarget.firstOrNull?['id'],
        'boundElsewhere': elsewhere,
        'storedSnapshot': stored == null
            ? null
            : {
                'title': stored['title'],
                'number': stored['number'],
                'season': stored['season'],
                'acquisition': (stored['acquisition'] as Map?)?['kind'],
                'fetchedAt': snapshot!['fetched_at'],
              },
      });
      // The refs the catalogue path takes for an episode: a provider's
      // episode, or a TMDB film for the film's own episode.
      if (_builtIn.contains(ref.provider) &&
          ref.objectType != 'episode' &&
          !(ref.provider == 'tmdb' && ref.objectType == 'movie')) {
        problem('ref_not_episode',
            'sources are the episode refs of this file (a TMDB movie ref for a film); a ${ref.objectType} ref names a series or season. A season ref goes in create.release.sources.',
            {'ref': ref.toJson()});
      }
      if (!providers.add(ref.provider)) {
        problem('several_refs_from_one_provider',
            'An episode holds one identity per provider.', {'provider': ref.provider});
      }
      for (final other in elsewhere) {
        if (other['kind'] == 'episode') {
          problem('ref_bound_to_other_episode',
              'This ref is an accepted identity of another episode.',
              {'ref': ref.toJson(), 'episodeId': other['entityId']});
        }
      }
      for (final b in targetBindings) {
        final r = b['ref'] as JsonMap;
        if (r['provider'] == ref.provider &&
            b['source'] != 'classic_match' &&
            stableMediaId('object', r) != objectId) {
          problem('target_has_other_ref_from_provider',
              'The episode already holds another identity from this provider.',
              {'existing': b});
        }
      }
    }

    // Identities the episode will hold, and the file's existing bindings.
    final finalRefs = <String, JsonMap>{
      for (final b in targetBindings)
        if (b['relation'] == 'exact')
          stableMediaId('object', b['ref'] as JsonMap): b['ref'] as JsonMap,
      for (final ref in sources)
        stableMediaId('object', ref.toJson()): ref.toJson(),
    };
    if (!localOnly && finalRefs.isEmpty) {
      throw const Failure(FailureCode.invalidInput,
          'The episode has no source identity and no sources were given; give sources, or localOnly:true to link a local catalogue entry.');
    }
    final fileBindings = (file['bindings'] as List).cast<JsonMap>();
    final explicit = [
      for (final b in fileBindings)
        if (b['source'] != 'classic_match') b
    ];
    final replace = entry['replaceFileBindings'] == true
        ? [for (final b in explicit) b['bindingId'] as String]
        : (entry['replaceFileBindingIds'] as List? ?? const []).cast<String>();
    for (final id in replace) {
      if (!explicit.any((b) => b['bindingId'] == id)) {
        throw Failure(FailureCode.invalidInput,
            'replaceFileBindingIds: $id is not an accepted explicit binding of this file.');
      }
    }
    final kept = [
      for (final b in explicit)
        if (!replace.contains(b['bindingId'])) b
    ];
    if (!localOnly) {
      for (final b in kept) {
        final r = b['ref'] as JsonMap;
        final object = stableMediaId('object', r);
        if (finalRefs.containsKey(object)) {
          if (b['relation'] != 'exact') {
            problem('file_binding_relation_differs',
                'The file already holds this identity with another relation; replace that binding to bind it exact.',
                {'binding': b});
          }
        } else if (finalRefs.values.any((f) => f['provider'] == r['provider'])) {
          problem('file_has_other_ref_from_provider',
              'The file holds another identity from this provider; replace that binding or choose another target.',
              {'binding': b});
        }
      }
      for (final link in (file['links'] as List).cast<JsonMap>()) {
        if (link['episodeId'] == episodeId || link['relation'] == 'local_catalog') {
          continue;
        }
        final held = await _db.rawQuery(
            "SELECT 1 FROM media_bindings e WHERE e.entity_id=? AND e.status='accepted' AND e.object_id IN "
            "(SELECT object_id FROM media_bindings WHERE entity_id=? AND status='accepted' AND source!='classic_match' "
            "${replace.isEmpty ? '' : 'AND id NOT IN (${List.filled(replace.length, '?').join(',')})'}) LIMIT 1",
            [link['episodeId'], file['fileId'], ...replace]);
        if (held.isNotEmpty) {
          problem('file_linked_to_other_episode',
              'Explicit bindings link this file to another episode; replace them or keep both by choosing that episode.',
              {'link': link});
        }
      }
    }
    final convert = target['kind'] == 'existing' &&
        target['localOnly'] == true &&
        !localOnly;
    return {
      'index': index,
      'workId': workId,
      if (requestedWork != workId) 'requestedWorkId': requestedWork,
      'releaseId': releaseId,
      'file': file,
      'target': target,
      'sameNumber': sameNumber,
      'sources': sourceFacts,
      if (newRelease != null) 'newRelease': newRelease,
      'writes': {
        'indexFile': file['fileId'] == null,
        'release': newRelease != null ? 'create' : 'existing',
        'episode': target['kind'] == 'create'
            ? 'create'
            : convert
                ? 'convert_local_catalog'
                : 'keep',
        'episodeId': episodeId,
        'fetchAndSave': [for (final ref in sources) ref.toJson()],
        'bindEpisodeWhenFetched': [
          for (final ref in sources)
            if (!targetBindings.any((b) =>
                stableMediaId('object', b['ref'] as JsonMap) ==
                stableMediaId('object', ref.toJson())))
              ref.toJson()
        ],
        'fileRelation': localOnly ? 'local_catalog' : 'exact',
        'bindFile': localOnly ? const [] : finalRefs.values.toList(),
        'revokeFileBindings': replace,
      },
      'problems': problems,
      '_entry': entry,
      '_sources': [for (final ref in sources) ref.toJson()],
      '_releaseSeason': releaseSeason,
    };
  }

  Future<JsonMap> _fileFacts(JsonMap entry) async {
    if (entry['path'] case final String path) {
      if (!p.isAbsolute(path)) {
        throw const Failure(
            FailureCode.invalidInput, 'path must be an absolute path on this device.');
      }
      final exists = await File(path).exists();
      String? canonical;
      JsonMap? authorization;
      if (exists) {
        try {
          canonical = await service.authorizedPath(path);
        } on Failure catch (error) {
          authorization = error.toJson();
        }
      }
      String? fileId;
      final direct = await _db.query('media_locations',
          columns: ['file_id'],
          where: 'owner_device_id=? AND locator=?',
          whereArgs: [store.ownerDeviceId, path]);
      if (direct.isNotEmpty) {
        fileId = await canonicalFileId(_db, direct.first['file_id'] as String);
      } else if (canonical != null) {
        fileId = await store.registeredFileId(canonical);
      }
      return {
        'path': path,
        'canonicalPath': canonical,
        'exists': exists,
        'authorized': canonical != null,
        if (authorization != null) 'authorizationError': authorization,
        'fileId': fileId,
        'indexed': fileId != null,
        ...await _content(exists ? path : null, fileId),
        ...await _facts.fileState(fileId),
      };
    }
    final id = await canonicalFileId(_db, entry['fileId'] as String);
    final row = await store.entity(id);
    if (row['kind'] != 'file') {
      throw const Failure(FailureCode.invalidInput, 'fileId must name a file.');
    }
    final state = await _facts.fileState(id);
    final here = [
      for (final l in (state['locations'] as List).cast<JsonMap>())
        if (l['exists'] == true) l
    ];
    final path = here.firstOrNull?['locator'] as String?;
    return {
      'fileId': id,
      'indexed': true,
      'path': path,
      'exists': here.isNotEmpty,
      ...await _content(path, id),
      ...state,
    };
  }

  /// The file's size and modification time as it is now, which the commit
  /// requires unchanged, and whether they differ from what was indexed (the
  /// commit then re-indexes it).
  Future<JsonMap> _content(String? path, String? fileId) async {
    if (path == null) return const {};
    final stat = await File(path).stat();
    if (stat.type == FileSystemEntityType.notFound) return const {};
    final size = stat.size;
    final modifiedAt = stat.modified.toUtc().toIso8601String();
    final probe = fileId == null
        ? null
        : ((await store.entity(fileId))['attributes'] as JsonMap)['probe']
            as JsonMap?;
    return {
      'size': size,
      'modifiedAt': modifiedAt,
      if (probe != null && !isLocationOnlyMediaProbe(probe))
        'changedSinceIndexed':
            probe['size'] != size || probe['modifiedAt'] != modifiedAt,
    };
  }

  // ------------------------------------------------------------------ commit

  Future<JsonMap> _commitEntry(JsonMap plan, JsonMap request, String key,
      Invocation invocation, String language) async {
    final index = plan['index'];
    final entry = plan['_entry'] as JsonMap;
    final file = plan['file'] as JsonMap;
    final target = plan['target'] as JsonMap;
    final localOnly = entry['localOnly'] == true;

    // 1. The file: indexed only when it is not. It must be the file the
    // preview saw: same size and modification time.
    final locator = file['canonicalPath'] as String? ?? file['path'] as String;
    void unchanged(JsonMap probe) {
      if (probe['size'] != file['size'] ||
          probe['modifiedAt'] != file['modifiedAt']) {
        throw const Failure(FailureCode.conflict,
            'The file changed after the preview (size or modification time); preview again with a new requestId.');
      }
    }

    var fileId = file['fileId'] as String?;
    var indexing = 'already_indexed';
    // A changed file is re-indexed in the transaction that writes the entry,
    // so its old identities are revoked only together with that write.
    JsonMap? reindex;
    if (fileId == null) {
      fileId = await service.index(locator, via: 'episode_ingest');
      indexing = 'indexed';
      unchanged(((await store.entity(fileId))['attributes'] as JsonMap)['probe']
          as JsonMap);
    } else {
      final row = await store.entity(fileId);
      final stored = (row['attributes'] as JsonMap)['probe'] as JsonMap? ?? const {};
      final fresh = await service.probe(locator, includeDuration: false);
      unchanged(fresh);
      if (isLocationOnlyMediaProbe(stored)) {
        // Never probed: nothing of its content is recorded to change.
        fileId = await service.index(locator, via: 'episode_ingest');
        indexing = 'indexed';
      } else if (probeContentChanged(stored, fresh)) {
        final probe = await service.probe(locator);
        unchanged(probe);
        reindex = {'probe': probe, 'path': locator};
        indexing = 'reindexed_changed_content';
      }
    }
    final create = target['kind'] == 'create';
    final releaseId = plan['releaseId'] as String;
    var episodeId = (plan['writes'] as JsonMap)['episodeId'] as String;
    final guard = await store.ingestGuard(_db,
        episodeId: create ? null : episodeId,
        releaseId: releaseId,
        fileId: fileId);

    // 2. Each given ref from its provider; failures are facts, not fallbacks.
    final sources = [
      for (final s in (plan['_sources'] as List).cast<JsonMap>())
        ExternalRef.fromJson(s)
    ];
    final fetched = <JsonMap>[];
    for (final ref in sources) {
      fetched.add(await _fetch(ref, language));
    }
    // A new season's own identities, when the caller gave any.
    final newRelease = plan['newRelease'] as JsonMap?;
    final seasonRefs = [
      for (final s in (newRelease?['sources'] as List? ?? const []).cast<JsonMap>())
        ExternalRef.fromJson(s)
    ];
    final seasonFetched = <JsonMap>[];
    for (final ref in seasonRefs) {
      seasonFetched.add(await _fetch(ref, language));
    }
    final records = [
      for (final f in fetched)
        if (f['record'] case final MetadataRecord record) record
    ];
    final identities = create
        ? const <JsonMap>[]
        : [
            for (final b in await _facts.bindings(episodeId))
              if (b['relation'] == 'exact') b
          ];
    List<JsonMap> sourceResults([JsonMap? written]) => [
          for (var i = 0; i < sources.length; i++)
            () {
              final refKey = stableMediaId('ref', sources[i].toJson());
              final f = fetched[i];
              final record = f['record'] as MetadataRecord?;
              final binding =
                  (written?['episodeBindings'] as Map?)?[refKey] as Map?;
              final fileBinding = ((written?['fileBindings'] as List?) ?? const [])
                  .cast<Map>()
                  .where((b) =>
                      stableMediaId('ref', b['ref'] as Map) == refKey)
                  .firstOrNull;
              return <String, Object?>{
                'ref': sources[i].toJson(),
                'fetch': {
                  'status': record == null
                      ? f['status']
                      : written == null
                          ? 'fetched_not_saved'
                          : 'fetched_saved',
                  if (record != null) ...{
                    'title': record.title,
                    'number': record.number,
                    'season': record.season,
                    'acquisition': record.acquisition,
                    'snapshotId': (written?['snapshots'] as Map?)?[refKey],
                  },
                  if (f['error'] != null) 'error': f['error'],
                },
                'episodeBinding': binding,
                'fileBinding': fileBinding == null
                    ? null
                    : {
                        'bindingId': fileBinding['bindingId'],
                        'created': fileBinding['created']
                      },
              };
            }()
        ];
    if (!localOnly && records.isEmpty && identities.isEmpty) {
      return {
        'index': index,
        'status': 'not_written',
        'fileId': fileId,
        'fileIndexing': reindex != null ? 'changed_content_not_reindexed' : indexing,
        'why':
            'No given ref returned a record and the episode has no source identity, so there is no identity to bind. '
            'Nothing was written but indexing a file that was not indexed; a changed file keeps its bindings and links until it is re-indexed.',
        'sources': sourceResults(),
      };
    }
    if (create && !localOnly) {
      episodeId = stableMediaId('episode', records.first.ref.toJson());
    }
    // A local episode whose refs were saved earlier converts from those
    // snapshots when this call fetched none.
    final storedRecords = <JsonMap>[];
    if (!create && records.isEmpty && target['localOnly'] == true) {
      for (final b in identities) {
        final row = (await _db.query('media_snapshots',
                columns: ['fields'],
                where: 'object_id=?',
                whereArgs: [stableMediaId('object', b['ref'] as JsonMap)],
                orderBy: 'fetched_at DESC',
                limit: 1))
            .firstOrNull;
        if (row == null) continue;
        try {
          storedRecords.add(MetadataRecord.fromJson(decodeMediaJson(row['fields'])).toJson());
        } on Object {
          // A snapshot of another shape (imported fields) is not a record.
        }
      }
    }
    final written = await service.mutate(() async {
      // Replaced while the refs were fetched: not the previewed file.
      final now = await File(locator).stat();
      unchanged({
        'size': now.size,
        'modifiedAt': now.modified.toUtc().toIso8601String()
      });
      return store.writeEpisodeIngest({
          'index': index,
          'fileId': fileId,
          'episodeId': episodeId,
          'releaseId': releaseId,
          'workId': plan['workId'],
          if (create) 'create': entry['create'],
          if (create)
            'season': (entry['create'] as Map)['season'] ?? plan['_releaseSeason'],
          if (newRelease != null)
            'newRelease': {
              'season': newRelease['season'],
              'title': newRelease['title'],
              'records': [
                for (final f in seasonFetched)
                  if (f['record'] case final MetadataRecord record) record.toJson()
              ],
            },
          'localOnly': localOnly,
          'guard': guard,
          'records': [for (final r in records) r.toJson()],
          'storedRecords': storedRecords,
          'revokeFileBindings': (plan['writes'] as JsonMap)['revokeFileBindings'],
          if (reindex != null) 'reindex': reindex,
          'reason': entry['reason'] ?? request['reason'],
          'evidence': entry['evidence'],
        }, invocation, key);
    });
    // Our season and number against each source's numbering: facts only;
    // the source's stays in its binding and changes nothing here.
    final ours = (written['attributes'] as Map)['after'] as Map;
    final ourSeason = ours['season'] ?? plan['_releaseSeason'];
    final numbering = <JsonMap>[
      for (final record in records)
        for (final (field, our, recorded) in [
          ('number', ours['number'], record.number),
          ('season', ourSeason, record.season),
        ])
          if (recorded != null &&
              '$our' != '$recorded' &&
              (our == null || num.tryParse('$our') != num.tryParse('$recorded')))
            {
              'field': field,
              'ours': our,
              'source': recorded,
              'ref': record.ref.toJson(),
            }
    ];
    // The entry is committed: a failed delivery to Classic (its own
    // database included) is a fact about it, not a failure of the entry.
    JsonMap? delivery;
    try {
      await service.projection.drain(fileId: fileId);
    } on Exception catch (error) {
      delivery = {
        'delivered': false,
        'error': (error is Failure
                ? error
                : Failure(FailureCode.internal, error.toString()))
            .toJson()
      };
    }
    return {
      'index': index,
      'status': 'written',
      'workId': plan['workId'],
      'releaseId': written['releaseId'],
      if (written['releaseCreated'] == true) ...{
        'releaseCreated': true,
        'releaseSources': [
          for (var i = 0; i < seasonRefs.length; i++)
            {
              'ref': seasonRefs[i].toJson(),
              'fetch': {
                'status': seasonFetched[i]['record'] == null
                    ? seasonFetched[i]['status']
                    : 'fetched_saved',
                if (seasonFetched[i]['error'] != null)
                  'error': seasonFetched[i]['error'],
              },
              'releaseBinding': (written['releaseBindings'] as Map)[
                  stableMediaId('ref', seasonRefs[i].toJson())],
            }
        ],
      },
      'episodeId': written['episodeId'],
      'episodeCreated': written['created'],
      'fileId': fileId,
      'fileIndexing': indexing,
      'relation': written['relation'],
      'sources': sourceResults(written),
      'fileBindings': written['fileBindings'],
      'revokedFileBindings': written['revokedFileBindings'],
      if (written['contentChange'] != null)
        'contentChange': written['contentChange'],
      'attributes': written['attributes'],
      if (numbering.isNotEmpty) 'numberingDifferences': numbering,
      if (written['classicProjection'] != null || delivery != null)
        'classicProjection': {
          ...?written['classicProjection'] as JsonMap?,
          ...?delivery,
        },
      'undo': written['undo'],
    };
  }

  Future<JsonMap> _fetch(ExternalRef ref, String language) async {
    final provider = service.providers[ref.provider];
    if (provider == null) {
      return {
        'status': 'not_attempted',
        'error': Failure(FailureCode.unavailable,
                'No metadata provider ${ref.provider} on this host; its data can be handed in with media.metadata.import_batch.')
            .toJson(),
      };
    }
    try {
      final record = await provider.get(ref, language: language).timeout(
          const Duration(seconds: 60),
          onTimeout: () => throw const Failure(FailureCode.unavailable,
              'Metadata fetch timed out.',
              retryable: true));
      if (stableMediaId('object', record.ref.toJson()) !=
          stableMediaId('object', ref.toJson())) {
        return {
          'status': 'failed',
          'error': const Failure(FailureCode.conflict,
                  'The provider returned a different object than the requested ref.')
              .toJson(),
        };
      }
      return {'status': 'fetched', 'record': record};
    } on ProviderRetry catch (error) {
      return {
        'status': 'failed',
        'error': Failure(FailureCode.unavailable,
            '${error.provider}: ${error.reason}',
            retryable: true,
            details: {'retryAt': error.at.toUtc().toIso8601String()}).toJson(),
      };
    } on Failure catch (error) {
      return {
        'status': error.code == FailureCode.notFound ? 'not_found' : 'failed',
        'error': error.toJson(),
      };
    }
  }

  // ---------------------------------------------------------------- readback

  Future<List<JsonMap>> _withReadback(List<JsonMap> entries) async => [
        for (final e in entries)
          e['status'] == 'written'
              ? {
                  ...e,
                  'readback': await _readback(
                      e['episodeId'] as String, e['fileId'] as String)
                }
              : e
      ];

  /// Facts after the write; the path's existence and the metadata are
  /// separate groups and nothing here is a verdict.
  Future<JsonMap> _readback(String episodeId, String fileId) async {
    final row = await store.entity(episodeId);
    final attrs = row['attributes'] as JsonMap;
    final release = await store.entity(row['parent_id'] as String);
    final workId = release['parent_id'] as String;
    final metadata = await store.mergedMetadata(episodeId);
    final fields = metadata['fields'] as JsonMap;
    final provenance = metadata['provenance'] as JsonMap;
    final identities = [
      for (final b in await _facts.bindings(episodeId))
        if (b['relation'] == 'exact') b
    ];
    final coverage = metadataSourceCoverage(
        [for (final b in identities) b['ref'] as JsonMap], metadata);
    final still = (fields['artwork.still'] as Map?)?['url'] ??
        (fields['artworkUrls'] as Map?)?['still'] ??
        fields['imageUrl'];
    final title = fields['title'] ?? attrs['title'];
    final titleSource = provenance['title'] as Map?;
    final workProviders = <String>{
      for (final id in [
        workId,
        for (final r in await _db.query('media_entities',
            columns: ['id'], where: "kind='release' AND parent_id=?", whereArgs: [workId]))
          r['id'] as String
      ])
        for (final b in await _facts.bindings(id)) (b['ref'] as Map)['provider'] as String
    };
    final locations = await _facts.locations(fileId);
    bool present(Object? v) => v is String ? v.trim().isNotEmpty : v != null;
    return {
      'file': {
        'fileId': fileId,
        'locations': locations,
        'pathExists': locations.any((l) => l['exists'] == true),
      },
      'episode': {
        'episodeId': episodeId,
        'releaseId': release['id'],
        'workId': workId,
        'revision': row['revision'],
        'attributes': attrs,
        'identities': identities,
        'files': await _facts.episodeFiles(episodeId),
        'title': {'value': title, 'source': titleSource},
        'overview': {
          'available': present(fields['overview']),
          'source': provenance['overview']
        },
        'still': {
          'available': present(still),
          'url': still,
          'source': provenance['artwork.still'] ??
              provenance['artworkUrls'] ??
              provenance['imageUrl']
        },
        'sourceCoverage': coverage,
      },
      'missing': {
        'fields': [
          if (!present(title)) 'title',
          if (present(title) &&
              (titleSource == null ||
                  const {'local', null}.contains(titleSource['provider'])))
            'sourceTitle',
          if (!present(fields['overview'])) 'overview',
          if (!present(still)) 'still',
        ],
        'sourceDetails': [
          for (final c in coverage)
            if (_builtIn.contains((c['ref'] as Map)['provider']) &&
                c['state'] != 'detail_fetched')
              c
        ],
        'identities': [
          for (final provider in _builtIn)
            if (workProviders.contains(provider) &&
                !identities.any((b) => (b['ref'] as Map)['provider'] == provider))
              provider
        ],
        'meaning':
            'identities: providers the work or its releases hold that this episode does not. Path existence is under file.',
      },
    };
  }
}
