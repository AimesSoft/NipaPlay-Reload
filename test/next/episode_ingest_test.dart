import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/next/media/identity_store.dart';
import 'package:nipaplay/next/media/metadata_provider.dart';

import 'media_test_support.dart';

/// media.library.ingest_episodes: the agent names the work, the episode and
/// the refs; the host indexes, binds, fetches, saves and reads back.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late MediaFixture f;
  late String workId, releaseId, normalEpisodeId, normalFileId;
  const dandanplay2 = {
    'provider': 'dandanplay',
    'objectType': 'episode',
    'externalId': '7102',
    'scope': 'anime/7001'
  };
  const dandanplayAbsent = {
    'provider': 'dandanplay',
    'objectType': 'episode',
    'externalId': '7109',
    'scope': 'anime/7001'
  };

  Future<String> downloaded(String name) async {
    final file = File('${f.media.path}/$name');
    await file.writeAsString('fixture bytes for $name');
    return file.path;
  }

  JsonMap request(String requestId, List<JsonMap> entries) => {
        'requestId': requestId,
        'reason': '用户刚下载的这一集，作品与集号已核实',
        'entries': entries,
      };

  Future<JsonMap> ingest(String requestId, List<JsonMap> entries) async {
    final input = request(requestId, entries);
    final preview = await f.call('media.library.ingest_episodes', input);
    expect(preview['mode'], 'preview');
    return f.call('media.library.ingest_episodes',
        {...input, 'expectedPlan': preview['expectedPlan']});
  }

  Future<List<Map>> bindings(String entityId) => f.identities.database.rawQuery(
      'SELECT b.relation,b.scope,b.source,b.bound_by,b.status,o.provider,o.object_type,'
      'o.external_id,o.scope AS object_scope FROM media_bindings b '
      'JOIN media_external_objects o ON o.id=b.object_id '
      "WHERE b.entity_id=? AND b.status='accepted' ORDER BY o.provider",
      [entityId]);

  // Binding structure without the values that name the particular episode.
  Map shape(Map b) => {
        ...b,
        'scope': {...jsonDecode(b['scope'] as String) as Map}..remove('numbers'),
        'external_id': null,
        'object_scope': null,
      };

  Future<JsonMap> attributes(String id) async =>
      (await f.identities.entity(id))['attributes'] as JsonMap;

  Future<String?> relation(String fileId, String episodeId) async =>
      (await f.identities.database.query('media_file_episodes',
              where: 'file_id=? AND episode_id=?',
              whereArgs: [fileId, episodeId]))
          .firstOrNull?['relation'] as String?;

  Future<void> placeholder(String fileId, {List<String> also = const []}) =>
      f.call('media.entities.put_batch', {
        'requestId': 'local-2',
        'reason': '来源暂时连不上时建的临时本地集',
        'entries': [
          {
            'entityId': 'episode-local-2',
            'kind': 'episode',
            'parentId': releaseId,
            'title': '第2集',
            'number': '2',
            'season': 1,
            'fileIds': [fileId, ...also],
          }
        ],
      });

  Map single(JsonMap receipt) => (receipt['entries'] as List).single as Map;

  setUp(() async {
    f = MediaFixture();
    await f.open(sources: ['tmdb', 'dandanplay']);
    f.tmdb.responses['/3/tv/9001/season/1/episode/2'] = {
      'id': 9202,
      'name': '第二集',
      'season_number': 1,
      'episode_number': 2,
      'air_date': '2019-06-28',
      'overview': '第二集简介',
      'still_path': '/still2.jpg',
      'credits': {'cast': [], 'crew': []},
      'external_ids': {'id': 9202},
    };
    // The normal path: bind_batch with workRef + releaseRef + episodeRefs.
    normalFileId = await f.file('ep1.mkv');
    final bound = await f.call('media.identity.bind_batch', {
      'requestId': 'normal-ep1',
      'entries': [tmdbBinding(normalFileId)]
    });
    final entry = (bound['entries'] as List).single as Map;
    workId = entry['workId'] as String;
    releaseId = entry['releaseId'] as String;
    normalEpisodeId = (entry['episodeIds'] as List).single as String;
  });
  tearDown(() => f.close());

  test('preview lists the release, same-number episodes and the file; writes nothing',
      () async {
    final old = await f.file('ep2-old.mkv');
    await placeholder(old);
    final path = await downloaded('ep2.mkv');
    Future<Map> counts() async => (await f.identities.database.rawQuery(
            'SELECT (SELECT COUNT(*) FROM media_entities) AS e,'
            '(SELECT COUNT(*) FROM media_bindings) AS b,'
            '(SELECT COUNT(*) FROM media_file_episodes) AS l,'
            '(SELECT COUNT(*) FROM media_snapshots) AS s'))
        .single;
    final before = await counts();
    final requests = f.tmdb.requests.length;
    final preview = await f.call(
        'media.library.ingest_episodes',
        request('look', [
          {
            'path': path,
            'workId': workId,
            'create': {'number': '2'},
            'sources': [mediaEpisodeRef(2)]
          }
        ]));
    expect(await counts(), before);
    expect(f.tmdb.requests.length, requests, reason: 'preview fetches nothing');
    final entry = (preview['entries'] as List).single as Map;
    expect(entry['problems'], isEmpty);
    expect(entry['file'],
        allOf(containsPair('exists', true), containsPair('indexed', false)));
    final same = (entry['sameNumber'] as List).single as Map;
    expect(same['episodeId'], 'episode-local-2');
    expect(same['localOnly'], true);
    expect(same['files'], [
      {'fileId': old, 'relation': 'local_catalog'}
    ]);
    expect((entry['writes'] as Map)['episode'], 'create');
    expect((entry['writes'] as Map)['fileRelation'], 'exact');
    final release = (preview['releases'] as List).single as Map;
    final episodes = (release['episodes'] as List).cast<Map>();
    final normal = episodes.singleWhere((e) => e['episodeId'] == normalEpisodeId);
    expect(normal['localOnly'], false);
    expect(((normal['sources'] as List).single as Map)['ref'], mediaEpisodeRef(1));
    final normalFile = (normal['files'] as List).single as Map;
    expect(normalFile['relation'], 'exact');
    expect(((normalFile['locations'] as List).single as Map)['exists'], true);
    final local = episodes.singleWhere((e) => e['episodeId'] == 'episode-local-2');
    expect(local['localOnly'], true);
    expect(((local['files'] as List).single as Map)['relation'], 'local_catalog');
    final work = (preview['works'] as List).single as Map;
    expect([for (final s in (work['sources'] as List).cast<Map>()) s['ref']],
        contains(equals(mediaWorkRef)));
  });

  test('create: a new episode has the same shape as a normal source episode',
      () async {
    final path = await downloaded('ep2.mkv');
    final entry = single(await ingest('ingest-ep2', [
      {
        'path': path,
        'workId': workId,
        'create': {'number': '2'},
        'sources': [mediaEpisodeRef(2)]
      }
    ]));
    expect(entry['status'], 'written', reason: jsonEncode(entry));
    expect(entry['fileIndexing'], 'indexed');
    final episodeId = entry['episodeId'] as String;
    final fileId = entry['fileId'] as String;
    expect(episodeId, stableMediaId('episode', mediaEpisodeRef(2)));
    final normal = await attributes(normalEpisodeId);
    final ingested = await attributes(episodeId);
    expect(ingested.keys.toSet(), normal.keys.toSet());
    expect(ingested, {
      'title': '第二集',
      'type': 'regular',
      'number': '2',
      'season': 1,
      'order': 'aired'
    });
    expect(await relation(fileId, episodeId), 'exact');
    expect(await relation(normalFileId, normalEpisodeId), 'exact');
    expect((await bindings(episodeId)).map(shape).toList(),
        (await bindings(normalEpisodeId)).map(shape).toList());
    expect((await bindings(fileId)).map(shape).toList(),
        (await bindings(normalFileId)).map(shape).toList());
    final source = (entry['sources'] as List).single as Map;
    expect((source['fetch'] as Map)['status'], 'fetched_saved');
    expect((source['episodeBinding'] as Map)['created'], true);
    final readback = entry['readback'] as Map;
    expect((readback['file'] as Map)['pathExists'], true);
    final episode = readback['episode'] as Map;
    expect((episode['title'] as Map)['value'], '第二集');
    expect(((episode['title'] as Map)['source'] as Map)['provider'], 'tmdb');
    expect(((episode['sourceCoverage'] as List).single as Map)['state'],
        'detail_fetched');
    expect((readback['missing'] as Map)['fields'], isEmpty);
    expect((readback['missing'] as Map)['identities'], isEmpty);
    // The same requestId replays the receipt with a fresh readback.
    final replay = await f.call('media.library.ingest_episodes',
        request('ingest-ep2', [
          {
            'path': path,
            'workId': workId,
            'create': {'number': '2'},
            'sources': [mediaEpisodeRef(2)]
          }
        ]));
    expect(replay['replayed'], true);
    expect(single(replay)['episodeId'], episodeId);
  });

  test('episodeId: another file of an existing source episode is linked exact',
      () async {
    final path = await downloaded('ep1-v2.mkv');
    final entry = single(await ingest('attach', [
      {
        'path': path,
        'workId': workId,
        'episodeId': normalEpisodeId,
        'sources': []
      }
    ]));
    expect(entry['status'], 'written', reason: jsonEncode(entry));
    expect(entry['episodeId'], normalEpisodeId);
    expect(entry['episodeCreated'], false);
    final fileId = entry['fileId'] as String;
    expect(await relation(fileId, normalEpisodeId), 'exact');
    expect(await relation(normalFileId, normalEpisodeId), 'exact');
    expect((await bindings(fileId)).map(shape).toList(),
        (await bindings(normalFileId)).map(shape).toList());
    final files = (((entry['readback'] as Map)['episode'] as Map)['files'] as List)
        .cast<Map>();
    expect(files.map((e) => e['fileId']).toSet(), {normalFileId, fileId});
  });

  test(
      'a local placeholder given sources becomes the normal shape in place; danmaku follows; undo restores it',
      () async {
    final fileId = await f.file('ep2.mkv');
    await placeholder(fileId);
    final db = f.identities.database;
    final revision =
        (await f.identities.entity('episode-local-2'))['revision'] as int;
    await db.insert('media_external_objects', {
      'id': 'object-danmaku-fixture',
      'provider': 'dandanplay',
      'object_type': 'episode',
      'external_id': '7999',
      'scope': 'anime/7999'
    });
    await db.insert('danmaku_bindings', {
      'id': 'danmaku-fixture',
      'entity_id': 'episode-local-2',
      'entity_revision': revision,
      'object_id': 'object-danmaku-fixture',
      'video': '{}',
      'status': 'accepted',
      'enabled': 1,
      'offset_ms': 0,
      'alignment': '{}',
      'evidence': '{}',
      'bound_by': 'agent',
      'invocation_id': 'fixture',
      'revision': 0,
      'created_at': '2026-12-06T00:00:00Z',
    });
    final preview = await f.call(
        'media.library.ingest_episodes',
        request('convert', [
          {
            'fileId': fileId,
            'workId': workId,
            'episodeId': 'episode-local-2',
            'sources': [mediaEpisodeRef(2)]
          }
        ]));
    expect(((preview['entries'] as List).single as Map)['writes'],
        containsPair('episode', 'convert_local_catalog'));
    final entry = single(await ingest('convert', [
      {
        'fileId': fileId,
        'workId': workId,
        'episodeId': 'episode-local-2',
        'sources': [mediaEpisodeRef(2)]
      }
    ]));
    expect(entry['status'], 'written', reason: jsonEncode(entry));
    expect(entry['episodeId'], 'episode-local-2');
    final converted = await attributes('episode-local-2');
    expect(converted.keys.toSet(), (await attributes(normalEpisodeId)).keys.toSet());
    expect(converted['title'], '第二集');
    expect(converted.containsKey('localOnly'), false);
    expect(await relation(fileId, 'episode-local-2'), 'exact');
    expect((await bindings('episode-local-2')).map(shape).toList(),
        (await bindings(normalEpisodeId)).map(shape).toList());
    expect((await bindings(fileId)).map(shape).toList(),
        (await bindings(normalFileId)).map(shape).toList());
    final after = await f.identities.entity('episode-local-2');
    expect(after['revision'], revision + 1);
    Future<Object?> pool() async => (await db.query('danmaku_bindings',
            where: 'id=?', whereArgs: ['danmaku-fixture']))
        .single['entity_revision'];
    expect(await pool(), after['revision']);

    final undone = await f.call('media.library.undo_ingest', {
      'ingestRequestId': 'convert',
      'requestId': 'undo-convert',
      'reason': '撤回测试'
    });
    expect(undone['undone'], true, reason: jsonEncode(undone));
    final restored = await attributes('episode-local-2');
    expect(restored['localOnly'], true);
    expect(restored['title'], '第2集');
    expect(await relation(fileId, 'episode-local-2'), 'local_catalog');
    expect(await bindings('episode-local-2'), isEmpty);
    expect(await bindings(fileId), isEmpty);
    expect(await pool(), (await f.identities.entity('episode-local-2'))['revision']);
  });

  test(
      'a ref that cannot be fetched is reported and not bound; other refs proceed; nothing local is made up',
      () async {
    f.tmdb.handlers['/3/tv/9001/season/1/episode/2'] = (_) => throw ProviderRetry(
        'tmdb',
        DateTime.now().toUtc().add(const Duration(seconds: 30)),
        'Network unavailable.');
    final second = await downloaded('ep2.mkv');
    final third = await downloaded('ep3.mkv');
    final receipt = await ingest('partial', [
      {
        'path': second,
        'workId': workId,
        'create': {'number': '2'},
        'sources': [mediaEpisodeRef(2), dandanplay2]
      },
      {
        'path': third,
        'workId': workId,
        'create': {'number': '3'},
        'sources': [dandanplayAbsent]
      },
    ]);
    final entries = (receipt['entries'] as List).cast<Map>();
    final written = entries[0];
    expect(written['status'], 'written', reason: jsonEncode(written));
    final episodeId = written['episodeId'] as String;
    expect(episodeId, stableMediaId('episode', dandanplay2));
    final sources = (written['sources'] as List).cast<Map>();
    expect((sources[0]['fetch'] as Map)['status'], 'failed');
    expect(((sources[0]['fetch'] as Map)['error'] as Map)['retryable'], true);
    expect(sources[0]['episodeBinding'], isNull);
    expect((sources[1]['fetch'] as Map)['status'], 'fetched_saved');
    expect((sources[1]['episodeBinding'] as Map)['created'], true);
    final attrs = await attributes(episodeId);
    expect(attrs.keys.toSet(), (await attributes(normalEpisodeId)).keys.toSet());
    expect(attrs.containsKey('localOnly'), false);
    expect([for (final b in await bindings(episodeId)) b['provider']],
        ['dandanplay']);
    expect(await relation(written['fileId'] as String, episodeId), 'exact');
    expect(
        ((written['readback'] as Map)['missing'] as Map)['identities'], ['tmdb']);

    final absent = entries[1];
    expect(absent['status'], 'not_written', reason: jsonEncode(absent));
    expect(
        (((absent['sources'] as List).single as Map)['fetch'] as Map)['status'],
        'not_found');
    expect(absent['fileIndexing'], 'indexed');
    final threes = [
      for (final row in await f.identities.database.query('media_entities',
          where: "kind='episode' AND parent_id=?", whereArgs: [releaseId]))
        if ((jsonDecode(row['attributes'] as String) as Map)['number'] == '3') row
    ];
    expect(threes, isEmpty);
  });

  test('a merged mesh-work ID resolves to the local work', () async {
    f.service.mergedWorkIds = (id) async => id == 'mesh-work:merged-1'
        ? [workId]
        : throw const Failure(FailureCode.notFound, 'Unknown merged work.');
    final path = await downloaded('ep2.mkv');
    final entries = <JsonMap>[
      {
        'path': path,
        'workId': 'mesh-work:merged-1',
        'create': {'number': '2'},
        'sources': [mediaEpisodeRef(2)]
      }
    ];
    final preview =
        await f.call('media.library.ingest_episodes', request('merged', entries));
    final planned = (preview['entries'] as List).single as Map;
    expect(planned['workId'], workId);
    expect(planned['requestedWorkId'], 'mesh-work:merged-1');
    expect(planned['releaseId'], releaseId);
    final entry = single(await ingest('merged', entries));
    expect(entry['status'], 'written', reason: jsonEncode(entry));
    expect((await f.identities.entity(entry['episodeId'] as String))['parent_id'],
        releaseId);
  });

  test('existing file bindings are facts; replacing them is the caller\'s choice',
      () async {
    final fileId = await f.file('ep2.mkv');
    await f.call('media.identity.bind_batch', {
      'requestId': 'wrong-episode',
      'entries': [tmdbBinding(fileId)]
    });
    JsonMap entry([JsonMap extra = const {}]) => {
          'fileId': fileId,
          'workId': workId,
          'create': {'number': '2'},
          'sources': [mediaEpisodeRef(2)],
          ...extra,
        };
    final preview =
        await f.call('media.library.ingest_episodes', request('keep', [entry()]));
    final planned = (preview['entries'] as List).single as Map;
    final codes = [
      for (final p in (planned['problems'] as List).cast<Map>()) p['code']
    ];
    expect(codes,
        containsAll(['file_has_other_ref_from_provider', 'file_linked_to_other_episode']));
    final existing =
        ((planned['file'] as Map)['bindings'] as List).single as Map;
    expect(existing['ref'], mediaEpisodeRef(1));
    expect(existing['boundBy'], 'agent');
    expect(existing['relation'], 'exact');
    final refused = await f.call('media.library.ingest_episodes',
        {...request('keep', [entry()]), 'expectedPlan': preview['expectedPlan']});
    expect(single(refused)['status'], 'not_written');
    expect(await relation(fileId, normalEpisodeId), 'exact');

    final written = single(await ingest('replace', [
      entry({
        'replaceFileBindingIds': [existing['bindingId']]
      })
    ]));
    expect(written['status'], 'written', reason: jsonEncode(written));
    expect(written['revokedFileBindings'], [existing['bindingId']]);
    expect(await relation(fileId, written['episodeId'] as String), 'exact');
    expect(await relation(fileId, normalEpisodeId), isNull);
    expect([for (final b in await bindings(fileId)) jsonDecode(b['scope'] as String)['numbers']],
        [
          ['2']
        ]);
  });

  test('season and number are ours; the source\'s numbering is a listed fact',
      () async {
    final path = await downloaded('ep2.mkv');
    final entry = single(await ingest('numbering', [
      {
        'path': path,
        'workId': workId,
        'create': {'number': '14'},
        'sources': [mediaEpisodeRef(2)]
      }
    ]));
    expect(entry['status'], 'written', reason: jsonEncode(entry));
    expect(entry['numberingDifferences'], [
      {'field': 'number', 'ours': '14', 'source': '2', 'ref': mediaEpisodeRef(2)},
    ]);
    final episodeId = entry['episodeId'] as String;
    expect(await attributes(episodeId), {
      'title': '第二集',
      'type': 'regular',
      'number': '14',
      'season': 1,
      'order': 'aired'
    });
    // The source's numbering stays in its binding.
    expect([for (final b in await bindings(episodeId)) jsonDecode(b['scope'] as String)['numbers']],
        [
          ['2']
        ]);
    // Attached to an existing episode, its own numbering stays.
    final again = single(await ingest('numbering-existing', [
      {
        'path': await downloaded('ep2-v2.mkv'),
        'workId': workId,
        'episodeId': episodeId,
        'sources': [mediaEpisodeRef(2)]
      }
    ]));
    expect(again['status'], 'written', reason: jsonEncode(again));
    expect((await attributes(episodeId))['number'], '14');
    expect(again['numberingDifferences'], [
      {'field': 'number', 'ours': '14', 'source': '2', 'ref': mediaEpisodeRef(2)},
    ]);
  });

  test(
      'split cour: Dandanplay episode 13 is our season 2 episode 1; a missing season is created only when asked',
      () async {
    f.dandanplay.responses['/api/v2/bangumi/7002'] = {
      'success': true,
      'bangumi': {
        'animeId': 7002,
        'animeTitle': '动画样本 分割第二部分',
        'episodes': [
          {'episodeId': 70020013, 'episodeTitle': '第十三话', 'episodeNumber': '13'}
        ]
      }
    };
    f.tmdb.responses['/3/tv/9001/season/2'] = {
      'id': 9102,
      'name': '第 2 季',
      'season_number': 2,
      'air_date': '2020-01-01',
      'episodes': [],
      'aggregate_credits': {'cast': [], 'crew': []},
      'external_ids': {'id': 9102},
    };
    const thirteen = {
      'provider': 'dandanplay',
      'objectType': 'episode',
      'externalId': '70020013',
      'scope': 'anime/7002'
    };
    const season2 = {
      'provider': 'tmdb',
      'objectType': 'season',
      'externalId': '9102',
      'scope': 'tv/9001/season/2'
    };
    final path = await downloaded('s2e01.mkv');
    JsonMap entry([JsonMap create = const {}]) => {
          'path': path,
          'workId': workId,
          'create': {'number': '1', 'season': 2, ...create},
          'sources': [thirteen],
        };
    // Season 2 is not in the work: the preview says so and creates nothing.
    final preview = await f.call(
        'media.library.ingest_episodes', request('split', [entry()]));
    final refused = (preview['entries'] as List).single as Map;
    expect((refused['error'] as Map)['code'], 'invalid_input');
    expect(
        [
          for (final r in (((refused['error'] as Map)['details'] as Map)['releases']
                  as List)
              .cast<Map>())
            r['season']
        ],
        [1]);
    final written = single(await ingest('split-new-season', [
      entry({
        'release': {
          'season': 2,
          'title': '第二季',
          'sources': [season2]
        }
      })
    ]));
    expect(written['status'], 'written', reason: jsonEncode(written));
    expect(written['releaseCreated'], true);
    final release = written['releaseId'] as String;
    expect(release, stableMediaId('release', season2));
    expect((await attributes(release)), containsPair('season', 2));
    expect([for (final b in await bindings(release)) b['relation']], ['contains']);
    final episodeId = written['episodeId'] as String;
    expect((await f.identities.entity(episodeId))['parent_id'], release);
    final attrs = await attributes(episodeId);
    expect(attrs.keys.toSet(), (await attributes(normalEpisodeId)).keys.toSet());
    expect(attrs, {
      'title': '第十三话',
      'type': 'regular',
      'number': '1',
      'season': 2,
      'order': 'provider'
    });
    expect([for (final b in await bindings(episodeId)) jsonDecode(b['scope'] as String)['numbers']],
        [
          ['13']
        ]);
    expect(written['numberingDifferences'], [
      {'field': 'number', 'ours': '1', 'source': '13', 'ref': thirteen},
    ]);
    // One season, one release: asking for season 2 again is a listed problem.
    final again = await f.call(
        'media.library.ingest_episodes',
        request('split-again', [
          {
            ...entry({
              'release': {'season': 2}
            }),
            'path': await downloaded('s2e01-v2.mkv'),
          }
        ]));
    expect(
        [
          for (final p in (((again['entries'] as List).single as Map)['problems'] as List)
              .cast<Map>())
            p['code']
        ],
        contains('season_release_exists'));
    // Undo removes the season it created along with the episode.
    await f.call('media.library.undo_ingest', {
      'ingestRequestId': 'split-new-season',
      'requestId': 'undo-split',
      'reason': '撤回测试'
    });
    expect((await attributes(release))['removed'], true);
    expect(await bindings(release), isEmpty);
  });

  Future<Outcome<JsonEncodable>> invoke(String id, JsonMap input) =>
      f.harness.invokeJson(id, input, Invocation(origin: 'mcp'));

  Future<JsonMap> undoIngest(String ingestRequestId, String requestId) =>
      f.call('media.library.undo_ingest', {
        'ingestRequestId': ingestRequestId,
        'requestId': requestId,
        'reason': '撤回测试'
      });

  Future<Failure> refusedUndo(String ingestRequestId, String requestId) async {
    final outcome = await invoke('media.library.undo_ingest', {
      'ingestRequestId': ingestRequestId,
      'requestId': requestId,
      'reason': '撤回测试'
    });
    expect(outcome, isA<Failed>(), reason: jsonEncode(outcome.toEnvelope()));
    return (outcome as Failed).failure;
  }

  List<String> problemCodes(JsonMap preview) => [
        for (final p in (((preview['entries'] as List).single as Map)['problems']
                as List)
            .cast<Map>())
          p['code'] as String
      ];

  test('an entry written before the ingest stops keeps its undo record',
      () async {
    // The second entry's fetch ends the call the way a stopped host would.
    f.dandanplay.handlers['/api/v2/bangumi/7001'] =
        (_) => throw StateError('host stopped');
    final input = request('stopped', [
      {
        'path': await downloaded('ep2.mkv'),
        'workId': workId,
        'create': {'number': '2'},
        'sources': [mediaEpisodeRef(2)]
      },
      {
        'path': await downloaded('ep3.mkv'),
        'workId': workId,
        'create': {'number': '3'},
        'sources': [dandanplay2]
      },
    ]);
    final preview = await f.call('media.library.ingest_episodes', input);
    final stopped = await invoke('media.library.ingest_episodes',
        {...input, 'expectedPlan': preview['expectedPlan']});
    expect(stopped, isA<Failed>(), reason: jsonEncode(stopped.toEnvelope()));
    final episodeId = stableMediaId('episode', mediaEpisodeRef(2));
    expect((await attributes(episodeId))['removed'], isNot(true));
    final undone = await undoIngest('stopped', 'undo-stopped');
    expect(undone['undone'], true, reason: jsonEncode(undone));
    expect((await attributes(episodeId))['removed'], true);
    expect(await bindings(episodeId), isEmpty);
    final replay = await f.call('media.library.ingest_episodes', input);
    expect(replay['interrupted'], true, reason: jsonEncode(replay));
    expect([for (final e in (replay['entries'] as List).cast<Map>()) e['status']],
        ['written']);
  });

  test('another commit under a requestId being committed is refused, not dropped',
      () async {
    final first = request('shared-id', [
      {
        'path': await downloaded('ep2.mkv'),
        'workId': workId,
        'create': {'number': '2'},
        'sources': [mediaEpisodeRef(2)]
      }
    ]);
    final second = request('shared-id', [
      {
        'path': await downloaded('ep3.mkv'),
        'workId': workId,
        'create': {'number': '3'},
        'sources': [dandanplay2]
      }
    ]);
    final firstPlan = (await f.call('media.library.ingest_episodes', first))[
        'expectedPlan'];
    final secondPlan = (await f.call('media.library.ingest_episodes', second))[
        'expectedPlan'];
    f.tmdb
      ..entered = Completer()
      ..release = Completer();
    final running = invoke('media.library.ingest_episodes',
        {...first, 'expectedPlan': firstPlan});
    await f.tmdb.entered!.future;
    final refused = await invoke('media.library.ingest_episodes',
        {...second, 'expectedPlan': secondPlan});
    f.tmdb.release!.complete();
    final committed = await running;
    expect(committed, isA<Completed>(),
        reason: jsonEncode(committed.toEnvelope()));
    expect(refused, isA<Failed>(), reason: jsonEncode(refused.toEnvelope()));
    expect((refused as Failed).failure.code, FailureCode.conflict);
    expect(await bindings(stableMediaId('episode', dandanplay2)), isEmpty);
    final undone = await undoIngest('shared-id', 'undo-shared');
    expect([for (final e in (undone['entries'] as List).cast<Map>()) e['episode']],
        ['removed']);
  });

  // A file bound to episode 1 whose download was then replaced at the same
  // path; the entry names that binding to be replaced.
  Future<(String, String, JsonMap)> changedFile() async {
    final path = '${f.media.path}/ep2.mkv';
    final fileId = await f.file('ep2.mkv');
    await f.call('media.identity.bind_batch', {
      'requestId': 'wrong-episode',
      'entries': [tmdbBinding(fileId)]
    });
    final existing = (await f.identities.database.query('media_bindings',
            where: "entity_id=? AND status='accepted'", whereArgs: [fileId]))
        .single['id'] as String;
    await File(path).writeAsString('the second, complete download of ep2');
    return (
      fileId,
      existing,
      <String, Object?>{
        'path': path,
        'workId': workId,
        'create': {'number': '2'},
        'sources': [mediaEpisodeRef(2)],
        'replaceFileBindingIds': [existing],
      }
    );
  }

  test('a changed file whose entry writes nothing keeps its bindings and links',
      () async {
    final (fileId, _, entry) = await changedFile();
    f.tmdb.handlers['/3/tv/9001/season/1/episode/2'] = (_) => throw ProviderRetry(
        'tmdb',
        DateTime.now().toUtc().add(const Duration(seconds: 30)),
        'Network unavailable.');
    final failed = single(await ingest('changed-offline', [entry]));
    expect(failed['status'], 'not_written', reason: jsonEncode(failed));
    expect(await relation(fileId, normalEpisodeId), 'exact');
    expect([for (final b in await bindings(fileId)) b['status']], ['accepted']);
  });

  test('a changed file is re-indexed in the transaction of the entry\'s write',
      () async {
    final (fileId, existing, entry) = await changedFile();
    final written = single(await ingest('changed', [entry]));
    expect(written['status'], 'written', reason: jsonEncode(written));
    expect(written['fileIndexing'], 'reindexed_changed_content');
    expect((written['contentChange'] as Map)['revokedFileBindings'], [existing]);
    expect(await relation(fileId, normalEpisodeId), isNull);
    expect(await relation(fileId, written['episodeId'] as String), 'exact');
    final undone = await undoIngest('changed', 'undo-changed');
    expect(undone['undone'], true, reason: jsonEncode(undone));
    // The old content's binding stays revoked, as a scan would leave it.
    expect(await bindings(fileId), isEmpty);
  });

  test('a file replaced after the preview is not bound', () async {
    final path = await downloaded('ep2.mkv');
    final input = request('replaced', [
      {
        'path': path,
        'workId': workId,
        'create': {'number': '2'},
        'sources': [mediaEpisodeRef(2)]
      }
    ]);
    final preview = await f.call('media.library.ingest_episodes', input);
    await File(path).writeAsString('another file now sits at this path');
    final outcome = await invoke('media.library.ingest_episodes',
        {...input, 'expectedPlan': preview['expectedPlan']});
    expect(outcome, isA<Failed>(), reason: jsonEncode(outcome.toEnvelope()));
    expect((outcome as Failed).failure.code, FailureCode.conflict);
    expect(await bindings(stableMediaId('episode', mediaEpisodeRef(2))), isEmpty);
  });

  // Merges the work into another one; its release moves there.
  Future<void> mergeIntoOtherWork() async {
    await f.call('media.entities.put_batch', {
      'requestId': 'other-work',
      'reason': '另一部作品',
      'entries': [
        {'entityId': 'work-other', 'kind': 'work', 'title': '另一部'}
      ]
    });
    final merge = {
      'sourceWorkId': workId,
      'targetWorkId': 'work-other',
      'mappings': <JsonMap>[],
      'metadataPolicy': 'prefer_target',
      'requestId': 'merge',
      'reason': '同一部作品',
    };
    final mergePreview = await f.call('media.management.merge_work', merge);
    expect(mergePreview['canCommit'], true, reason: jsonEncode(mergePreview));
    await f.call('media.management.merge_work',
        {...merge, 'expectedPlan': mergePreview['expectedPlan']});
    expect((await f.identities.entity(releaseId))['parent_id'], 'work-other');
  }

  test('a release moved to another work while refs are fetched is not written',
      () async {
    final input = request('moved', [
      {
        'path': await downloaded('ep2.mkv'),
        'workId': workId,
        'create': {'number': '2'},
        'sources': [mediaEpisodeRef(2)]
      }
    ]);
    final preview = await f.call('media.library.ingest_episodes', input);
    f.tmdb
      ..entered = Completer()
      ..release = Completer();
    final running = f.call('media.library.ingest_episodes',
        {...input, 'expectedPlan': preview['expectedPlan']});
    await f.tmdb.entered!.future;
    await mergeIntoOtherWork();
    f.tmdb.release!.complete();
    final entry = single(await running);
    expect(entry['status'], 'failed', reason: jsonEncode(entry));
    expect((entry['error'] as Map)['code'], 'conflict');
  });

  test('undo refuses when another file was attached to the episode it created',
      () async {
    final first = single(await ingest('first', [
      {
        'path': await downloaded('ep2.mkv'),
        'workId': workId,
        'create': {'number': '2'},
        'sources': [mediaEpisodeRef(2)]
      }
    ]));
    final episodeId = first['episodeId'] as String;
    final later = single(await ingest('later-file', [
      {
        'path': await downloaded('ep2-v2.mkv'),
        'workId': workId,
        'episodeId': episodeId,
        'sources': []
      }
    ]));
    expect(later['status'], 'written', reason: jsonEncode(later));
    final failure = await refusedUndo('first', 'undo-first');
    expect(failure.code, FailureCode.conflict);
    expect((await attributes(episodeId))['removed'], isNot(true));
    // Undoing the later ingest first leaves nothing that depends on it.
    await undoIngest('later-file', 'undo-later');
    expect((await undoIngest('first', 'undo-first-again'))['undone'], true);
    expect((await attributes(episodeId))['removed'], true);
  });

  test('undo refuses when an episode was added to the season it created',
      () async {
    f.tmdb.responses['/3/tv/9001/season/2'] = {
      'id': 9102,
      'name': '第 2 季',
      'season_number': 2,
      'air_date': '2020-01-01',
      'episodes': [],
      'aggregate_credits': {'cast': [], 'crew': []},
      'external_ids': {'id': 9102},
    };
    final written = single(await ingest('season-2', [
      {
        'path': await downloaded('s2e01.mkv'),
        'workId': workId,
        'create': {
          'number': '1',
          'season': 2,
          'release': {
            'season': 2,
            'sources': [
              {
                'provider': 'tmdb',
                'objectType': 'season',
                'externalId': '9102',
                'scope': 'tv/9001/season/2'
              }
            ]
          }
        },
        'sources': [dandanplay2]
      }
    ]));
    expect(written['status'], 'written', reason: jsonEncode(written));
    final release = written['releaseId'] as String;
    final local = single(await ingest('season-2-local', [
      {
        'path': await downloaded('s2e02.mkv'),
        'workId': workId,
        'create': {'number': '2', 'season': 2},
        'sources': [],
        'localOnly': true
      }
    ]));
    expect(local['status'], 'written', reason: jsonEncode(local));
    expect((await f.identities.entity(local['episodeId'] as String))['parent_id'],
        release);
    final failure = await refusedUndo('season-2', 'undo-season-2');
    expect(failure.code, FailureCode.conflict);
    expect((await attributes(release))['removed'], isNot(true));
  });

  test('undo moves every danmaku pool on the episode, including later ones',
      () async {
    final fileId = await f.file('ep2.mkv');
    await placeholder(fileId);
    final db = f.identities.database;
    final entry = single(await ingest('convert-pools', [
      {
        'fileId': fileId,
        'workId': workId,
        'episodeId': 'episode-local-2',
        'sources': [mediaEpisodeRef(2)]
      }
    ]));
    expect(entry['status'], 'written', reason: jsonEncode(entry));
    final revision =
        (await f.identities.entity('episode-local-2'))['revision'] as int;
    await db.insert('media_external_objects', {
      'id': 'object-danmaku-later',
      'provider': 'dandanplay',
      'object_type': 'episode',
      'external_id': '7998',
      'scope': 'anime/7998'
    });
    // A pool bound after the ingest, on the episode's current revision.
    await db.insert('danmaku_bindings', {
      'id': 'danmaku-later',
      'entity_id': 'episode-local-2',
      'entity_revision': revision,
      'object_id': 'object-danmaku-later',
      'video': '{}',
      'status': 'accepted',
      'enabled': 1,
      'offset_ms': 0,
      'alignment': '{}',
      'evidence': '{}',
      'bound_by': 'agent',
      'invocation_id': 'fixture',
      'revision': 0,
      'created_at': '2026-12-07T00:00:00Z',
    });
    await undoIngest('convert-pools', 'undo-convert-pools');
    final after = (await f.identities.entity('episode-local-2'))['revision'];
    expect(after, revision + 1);
    expect(
        (await db.query('danmaku_bindings',
                where: 'id=?', whereArgs: ['danmaku-later']))
            .single['entity_revision'],
        after);
  });

  test('one file named by path in one entry and by fileId in another is refused',
      () async {
    final fileId = await f.file('ep2.mkv');
    final outcome = await invoke(
        'media.library.ingest_episodes',
        request('twice', [
          {
            'path': '${f.media.path}/ep2.mkv',
            'workId': workId,
            'create': {'number': '2'},
            'sources': [mediaEpisodeRef(2)]
          },
          {
            'fileId': fileId,
            'workId': workId,
            'episodeId': normalEpisodeId,
            'sources': []
          },
        ]));
    expect(outcome, isA<Failed>(), reason: jsonEncode(outcome.toEnvelope()));
    expect((outcome as Failed).failure.code, FailureCode.invalidInput);
  });

  const season2 = {
    'provider': 'tmdb',
    'objectType': 'season',
    'externalId': '9102',
    'scope': 'tv/9001/season/2'
  };

  // Season 2 (a TMDB season with one episode) created by an ingest that was
  // then undone; returns its release ID.
  Future<String> undoneSeason() async {
    final work = Map<String, Object?>.from(f.tmdb.responses['/3/tv/9001'] as Map);
    f.tmdb.responses['/3/tv/9001'] = {
      ...work,
      'seasons': [
        ...(work['seasons'] as List),
        {'id': 9102, 'name': '第 2 季', 'season_number': 2, 'episode_count': 1}
      ],
    };
    f.tmdb.responses['/3/tv/9001/season/2'] = {
      'id': 9102,
      'name': '第 2 季',
      'season_number': 2,
      'air_date': '2020-01-01',
      'episodes': [
        {'id': 9211, 'name': '第二季第一集', 'season_number': 2, 'episode_number': 1}
      ],
      'aggregate_credits': {'cast': [], 'crew': []},
      'external_ids': {'id': 9102},
    };
    final written = single(await ingest('season-2', [
      {
        'path': await downloaded('s2e01.mkv'),
        'workId': workId,
        'create': {
          'number': '1',
          'release': {
            'season': 2,
            'sources': [season2]
          }
        },
        'sources': [dandanplay2]
      }
    ]));
    final release = written['releaseId'] as String;
    expect(release, stableMediaId('release', season2));
    await undoIngest('season-2', 'undo-season-2');
    expect((await attributes(release))['removed'], true);
    return release;
  }

  test('create.releaseId naming a removed season is a listed problem',
      () async {
    final release = await undoneSeason();
    final again = await f.call(
        'media.library.ingest_episodes',
        request('into-removed', [
          {
            'path': await downloaded('s2e01-v2.mkv'),
            'workId': workId,
            'create': {'number': '1', 'releaseId': release},
            'sources': [dandanplay2]
          }
        ]));
    expect(problemCodes(again), contains('release_removed'));
  });

  test('a season an undone ingest created shows again when bind_batch creates it',
      () async {
    final release = await undoneSeason();
    final file = await f.file('s2e01-tmdb.mkv');
    final bound = await f.call('media.identity.bind_batch', {
      'requestId': 'season-2-catalogue',
      'entries': [
        {
          ...tmdbBinding(file),
          'releaseRef': season2,
          'episodeRefs': [
            {
              'provider': 'tmdb',
              'objectType': 'episode',
              'externalId': '9211',
              'scope': 'tv/9001/season/2/episode/1'
            }
          ],
        }
      ]
    });
    final entry = (bound['entries'] as List).single as Map;
    expect(entry['releaseId'], release);
    expect((await attributes(release))['removed'], isNot(true));
  });

  test('an episode an undone ingest created shows again when bind_batch binds it',
      () async {
    final written = single(await ingest('ep2', [
      {
        'path': await downloaded('ep2.mkv'),
        'workId': workId,
        'create': {'number': '2'},
        'sources': [mediaEpisodeRef(2)]
      }
    ]));
    final episodeId = written['episodeId'] as String;
    await undoIngest('ep2', 'undo-ep2');
    expect((await attributes(episodeId))['removed'], true);
    final file = await f.file('ep2-tmdb.mkv');
    final bound = await f.call('media.identity.bind_batch', {
      'requestId': 'ep2-catalogue',
      'entries': [
        tmdbBinding(file, episodes: [2])
      ]
    });
    expect(((bound['entries'] as List).single as Map)['episodeIds'], [episodeId]);
    expect((await attributes(episodeId))['removed'], isNot(true));
    expect(await relation(file, episodeId), 'exact');
  });

  test('a series or season ref in sources is a listed problem', () async {
    final preview = await f.call(
        'media.library.ingest_episodes',
        request('series-ref', [
          {
            'path': await downloaded('ep2.mkv'),
            'workId': workId,
            'create': {'number': '2'},
            'sources': [mediaWorkRef]
          }
        ]));
    expect(problemCodes(preview), contains('ref_not_episode'));
  });

  test('a release whose season is its TMDB identity\'s gives it to a new episode',
      () async {
    // A release stored without its own season attribute.
    final row = await f.identities.entity(releaseId);
    await f.identities.database.update(
        'media_entities',
        {
          'attributes': jsonEncode(
              {...row['attributes'] as JsonMap}..remove('season'))
        },
        where: 'id=?',
        whereArgs: [releaseId]);
    final input = [
      <String, Object?>{
        'path': await downloaded('ep2.mkv'),
        'workId': workId,
        'create': {'number': '2'},
        'sources': [mediaEpisodeRef(2)]
      }
    ];
    final preview = await f.call(
        'media.library.ingest_episodes', request('inferred-season', input));
    expect(((((preview['entries'] as List).single as Map)['target']) as Map)['season'],
        1);
    final entry = single(await ingest('inferred-season', input));
    expect(entry['status'], 'written', reason: jsonEncode(entry));
    expect((await attributes(entry['episodeId'] as String))['season'], 1);
  });

  test('a write whose Classic delivery fails stays written with its undo record',
      () async {
    // A Dandanplay work, so the ingest's Dandanplay identity is projected.
    final other = await f.file('dandanplay-ep1.mkv');
    await f.call('media.identity.bind_batch', {
      'requestId': 'dandanplay-work',
      'entries': [dandanplayBinding(other)]
    });
    // Classic's own database fails while the match is delivered.
    f.classic.beforeApply = () =>
        f.identities.database.rawQuery('SELECT * FROM classic_database_locked');
    final entry = single(await ingest('classic-down', [
      {
        'path': await downloaded('ep2.mkv'),
        'workId': workId,
        'create': {'number': '2'},
        'sources': [dandanplay2]
      }
    ]));
    expect(entry['status'], 'written', reason: jsonEncode(entry));
    expect((entry['classicProjection'] as Map)['delivered'], false);
    f.classic.beforeApply = null;
    final undone = await undoIngest('classic-down', 'undo-classic-down');
    expect([for (final e in (undone['entries'] as List).cast<Map>()) e['episode']],
        ['removed']);
  });

  test('a content change in the write clears the old file\'s Classic match',
      () async {
    final path = '${f.media.path}/ep2.mkv';
    final fileId = await f.file('ep2.mkv');
    await f.call('media.identity.bind_batch', {
      'requestId': 'dandanplay-match',
      'entries': [dandanplayBinding(fileId)]
    });
    final locator =
        (await f.identities.locations(fileId)).single['locator'] as String;
    expect(f.classic.rows[locator]?['episodeId'], 7101);
    await File(path).writeAsString('the second, complete download of ep2');
    final entry = single(await ingest('replaced-match', [
      {
        'path': path,
        'workId': workId,
        'create': {'number': '2'},
        'sources': [mediaEpisodeRef(2)],
        'replaceFileBindings': true,
      }
    ]));
    expect(entry['status'], 'written', reason: jsonEncode(entry));
    expect(f.classic.rows[locator]?['animeName'], '',
        reason: jsonEncode(f.classic.rows[locator]));
  });

  test('a film\'s TMDB movie ref is the ref of its episode', () async {
    const film = {
      'provider': 'tmdb',
      'objectType': 'movie',
      'externalId': '9301',
      'scope': ''
    };
    final first = await f.file('film.mkv');
    final bound = await f.call('media.identity.bind_batch', {
      'requestId': 'film',
      'entries': [
        {
          'kind': 'file',
          'entityId': first,
          'workRef': film,
          'episodeRefs': [film],
          'reason': '电影本身'
        }
      ]
    });
    final filmEntry = (bound['entries'] as List).single as Map;
    final entries = [
      <String, Object?>{
        'path': await downloaded('film-4k.mkv'),
        'workId': filmEntry['workId'],
        'episodeId': (filmEntry['episodeIds'] as List).single,
        'sources': [film]
      }
    ];
    final preview = await f.call(
        'media.library.ingest_episodes', request('film-4k', entries));
    expect(problemCodes(preview), isEmpty);
    final entry = single(await ingest('film-4k', entries));
    expect(entry['status'], 'written', reason: jsonEncode(entry));
  });

  test('resending the same input while it is being written may be retried',
      () async {
    final input = request('resent', [
      {
        'path': await downloaded('ep2.mkv'),
        'workId': workId,
        'create': {'number': '2'},
        'sources': [mediaEpisodeRef(2)]
      }
    ]);
    final plan =
        (await f.call('media.library.ingest_episodes', input))['expectedPlan'];
    f.tmdb
      ..entered = Completer()
      ..release = Completer();
    final running = invoke(
        'media.library.ingest_episodes', {...input, 'expectedPlan': plan});
    await f.tmdb.entered!.future;
    final resent = await invoke(
        'media.library.ingest_episodes', {...input, 'expectedPlan': plan});
    f.tmdb.release!.complete();
    expect(await running, isA<Completed>());
    expect(resent, isA<Failed>(), reason: jsonEncode(resent.toEnvelope()));
    expect((resent as Failed).failure.code, FailureCode.conflict);
    expect(resent.failure.retryable, true);
    final replay = await f.call(
        'media.library.ingest_episodes', {...input, 'expectedPlan': plan});
    expect(replay['replayed'], true);
  });

  test('a release moved to another work while the file is indexed is not written',
      () async {
    final input = request('moved-indexing', [
      {
        'path': await downloaded('ep2.mkv'),
        'workId': workId,
        'create': {'number': '2'},
        'sources': [mediaEpisodeRef(2)]
      }
    ]);
    final preview = await f.call('media.library.ingest_episodes', input);
    var merged = false;
    // The commit indexes the new file; the merge lands while it is probed.
    f.durationProbe = (path) async {
      if (!merged) {
        merged = true;
        await mergeIntoOtherWork();
      }
      return 1440000;
    };
    final entry = single(await f.call('media.library.ingest_episodes',
        {...input, 'expectedPlan': preview['expectedPlan']}));
    expect(merged, true);
    expect(entry['status'], 'failed', reason: jsonEncode(entry));
    expect((entry['error'] as Map)['code'], 'conflict');
  });

  test('undo refuses when another file\'s exact link rests on an identity it adds',
      () async {
    final first = await f.file('ep2.mkv');
    final second = await f.file('ep2-v2.mkv');
    await placeholder(first, also: [second]);
    final converted = single(await ingest('convert-two', [
      {
        'fileId': first,
        'workId': workId,
        'episodeId': 'episode-local-2',
        'sources': [mediaEpisodeRef(2)]
      }
    ]));
    expect(converted['status'], 'written', reason: jsonEncode(converted));
    expect(await relation(second, 'episode-local-2'), 'local_catalog');
    // The second file is then linked exact through the identity it added.
    final promoted = single(await ingest('promote-second', [
      {
        'fileId': second,
        'workId': workId,
        'episodeId': 'episode-local-2',
        'sources': []
      }
    ]));
    expect(promoted['status'], 'written', reason: jsonEncode(promoted));
    expect(await relation(second, 'episode-local-2'), 'exact');
    final failure = await refusedUndo('convert-two', 'undo-convert-two');
    expect(failure.code, FailureCode.conflict);
    expect(await relation(second, 'episode-local-2'), 'exact');
    expect([for (final b in await bindings('episode-local-2')) b['provider']],
        ['tmdb']);
  });

  test('undo of an identity added to an episode leaves a later local link alone',
      () async {
    const dandanplay1 = {
      'provider': 'dandanplay',
      'objectType': 'episode',
      'externalId': '7101',
      'scope': 'anime/7001'
    };
    final added = single(await ingest('add-dandanplay', [
      {
        'path': await downloaded('ep1-v2.mkv'),
        'workId': workId,
        'episodeId': normalEpisodeId,
        'sources': [dandanplay1]
      }
    ]));
    expect(added['status'], 'written', reason: jsonEncode(added));
    final local = single(await ingest('later-local', [
      {
        'path': await downloaded('ep1-sp.mkv'),
        'workId': workId,
        'episodeId': normalEpisodeId,
        'sources': [],
        'localOnly': true
      }
    ]));
    expect(local['relation'], 'local_catalog');
    final undone = await undoIngest('add-dandanplay', 'undo-add-dandanplay');
    expect(undone['undone'], true, reason: jsonEncode(undone));
    expect([for (final b in await bindings(normalEpisodeId)) b['provider']],
        ['tmdb']);
    expect(await relation(local['fileId'] as String, normalEpisodeId),
        'local_catalog');
  });

  test('a local catalogue create gets the season the preview shows', () async {
    final entries = [
      <String, Object?>{
        'path': await downloaded('ep3.mkv'),
        'workId': workId,
        'create': {'number': '3'},
        'sources': [],
        'localOnly': true
      }
    ];
    final preview = await f.call(
        'media.library.ingest_episodes', request('local-3', entries));
    final season = (((preview['entries'] as List).single as Map)['target']
        as Map)['season'];
    expect(season, 1);
    final entry = single(await ingest('local-3', entries));
    expect(entry['status'], 'written', reason: jsonEncode(entry));
    expect((await attributes(entry['episodeId'] as String))['season'], season);
  });
}
