import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipa_harness/nipa_harness.dart';

import 'media_test_support.dart';

/// Work → season (release) → episode is our structure: a provider's catalogue
/// attaches to the release that holds its season and does not add a second
/// release for a season, nor a release of its own beside existing ones.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late MediaFixture f;
  setUp(() async {
    f = MediaFixture();
    await f.open(sources: ['tmdb', 'dandanplay']);
  });
  tearDown(() => f.close());

  Future<List<Map>> releases(String workId) async => [
        for (final r in await f.identities.database.query('media_entities',
            where: "kind='release' AND parent_id=?",
            whereArgs: [workId],
            orderBy: 'rowid'))
          {'id': r['id'], ...(jsonDecode(r['attributes'] as String) as Map)}
      ];
  Future<List<Map>> bindings(String entityId) => f.identities.database.rawQuery(
      'SELECT b.relation,o.provider,o.object_type FROM media_bindings b '
      'JOIN media_external_objects o ON o.id=b.object_id '
      "WHERE b.entity_id=? AND b.status='accepted' ORDER BY o.provider",
      [entityId]);
  Future<int> count(String table) async => (await f.identities.database
          .rawQuery('SELECT COUNT(*) AS n FROM $table'))
      .single['n'] as int;

  test('a TMDB season joins the release that already holds that season',
      () async {
    await f.call('media.entities.put_batch', {
      'requestId': 'local',
      'reason': '用户的目录',
      'entries': [
        {'entityId': 'work-local', 'kind': 'work', 'title': '长安'},
        {
          'entityId': 'release-local-1',
          'kind': 'release',
          'parentId': 'work-local',
          'title': '第一季',
          'season': 1
        },
      ]
    });
    final file = await f.file('ep1.mkv');
    final bound = await f.call('media.identity.bind_batch', {
      'requestId': 'tmdb',
      'entries': [
        {...tmdbBinding(file), 'workId': 'work-local'}
      ]
    });
    expect(((bound['entries'] as List).single as Map)['releaseId'],
        'release-local-1');
    expect([for (final r in await releases('work-local')) r['id']],
        ['release-local-1']);
    expect(await bindings('release-local-1'), [
      {'relation': 'contains', 'provider': 'tmdb', 'object_type': 'season'}
    ]);
  });

  test(
      'a catalogue without a season beside existing releases is refused with the facts; a named release takes it',
      () async {
    final file = await f.file('ep1.mkv');
    final bound = await f.call('media.identity.bind_batch', {
      'requestId': 'tmdb',
      'entries': [tmdbBinding(file)]
    });
    final entry = (bound['entries'] as List).single as Map;
    final workId = entry['workId'] as String;
    final releaseId = entry['releaseId'] as String;
    final episodeId = (entry['episodeIds'] as List).single as String;
    final other = await f.file('ep1-dandan.mkv');
    final input = {
      'requestId': 'dandan',
      'entries': [
        {...dandanplayBinding(other), 'workId': workId}
      ]
    };
    final entities = await count('media_entities');
    // The management preview states where the catalogue would go.
    final preview = await f.call('media.management.bind_batch', input);
    final placement =
        (((preview['preview'] as Map)['releasePlacement'] as List).single as Map);
    expect(placement['placement'], 'release_needed');
    expect(placement['season'], isNull);
    expect(
        [for (final r in (placement['releases'] as List).cast<Map>()) r['season']],
        [1]);
    final refused = await f.harness.invokeJson(
        'media.identity.bind_batch', input, Invocation(origin: 'mcp'));
    expect(refused, isA<Failed>());
    final failure = (refused as Failed).failure;
    expect(failure.code, FailureCode.invalidInput);
    expect(((failure.details['releasePlacement'] as Map)['placement']),
        'release_needed');
    expect(await count('media_entities'), entities);

    await f.call('media.identity.bind_batch', {
      'requestId': 'dandan-named',
      'entries': [
        {
          ...dandanplayBinding(other),
          'workId': workId,
          'releaseId': releaseId,
          'localEpisodeIds': [episodeId]
        }
      ]
    });
    expect([for (final r in await releases(workId)) r['id']], [releaseId]);
    expect([for (final b in await bindings(releaseId)) b['provider']],
        ['dandanplay', 'tmdb']);
    expect(
        [for (final b in await bindings(releaseId)) b['relation']].toSet(), {'contains'});
  });

  test('a new work, or a season the work lacks, is created from its input',
      () async {
    final file = await f.file('ep1.mkv');
    final bound = await f.call('media.identity.bind_batch', {
      'requestId': 'tmdb',
      'entries': [tmdbBinding(file)]
    });
    final workId = ((bound['entries'] as List).single as Map)['workId'] as String;
    expect([for (final r in await releases(workId)) r['season']], [1]);
    f.tmdb.responses['/3/tv/9001'] = {
      ...f.tmdb.responses['/3/tv/9001'] as Map,
      'seasons': [
        ...((f.tmdb.responses['/3/tv/9001'] as Map)['seasons'] as List),
        {'id': 9102, 'name': '第 2 季', 'season_number': 2}
      ]
    };
    f.tmdb.responses['/3/tv/9001/season/2'] = {
      'id': 9102,
      'name': '第 2 季',
      'season_number': 2,
      'episodes': [
        {'id': 9301, 'name': '第二季第一集', 'season_number': 2, 'episode_number': 1}
      ]
    };
    final second = await f.file('s2e1.mkv');
    final input = {
      'requestId': 'tmdb-s2',
      'entries': [
        {
          'kind': 'file',
          'entityId': second,
          'workId': workId,
          'workRef': mediaWorkRef,
          'releaseRef': {
            'provider': 'tmdb',
            'objectType': 'season',
            'externalId': '9102',
            'scope': 'tv/9001/season/2'
          },
          'episodeRefs': [
            {
              'provider': 'tmdb',
              'objectType': 'episode',
              'externalId': '9301',
              'scope': 'tv/9001/season/2/episode/1'
            }
          ],
          'reason': '第二季第一集'
        }
      ]
    };
    final preview = await f.call('media.management.bind_batch', input);
    final placement =
        (((preview['preview'] as Map)['releasePlacement'] as List).single as Map);
    expect(placement['placement'], 'new_release');
    expect(placement['season'], 2);
    await f.call('media.identity.bind_batch', input);
    expect([for (final r in await releases(workId)) r['season']], [1, 2]);
  });
}
