import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/next/media/identity_store.dart';
import 'package:nipaplay/next/media/media_service.dart';
import 'package:nipaplay/next/mesh/library_codec.dart';
import 'package:nipaplay/next/mesh/library_projection.dart';
import 'package:nipaplay/next/state/query.dart';
import 'package:nipaplay/next/state/views.dart';
import 'package:nipaplay/next/tasks/sqlite_job_store.dart';
import 'package:nipaplay/next/ui_data/service.dart';
import 'package:nipaplay/next/ui_data/ui_data.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../security/memory_vault.dart';
import 'media_test_support.dart';

final _key = jsonEncode(['tmdb', 'tv', '', '9001']);

/// One work record as the catalogue composes it.
JsonMap _work(String id,
        {bool local = true,
        bool identified = true,
        String? poster,
        String? backdrop,
        String? logo,
        int? tint,
        Set<String> overridden = const {}}) =>
    {
      'kind': 'work',
      'id': id,
      'local': local,
      'keys': identified ? [_key] : <String>[],
      'value': workJson(UiWork(
          workId: id,
          title: id,
          artwork: UiArtwork(
              poster: poster, backdrop: backdrop, logo: logo, tint: tint))),
      'metadata': {
        'fields': {
          for (final kind in overridden)
            'artwork.$kind': {'url': 'https://art.test/$id/$kind.png'}
        }
      },
      'attributes': <String, Object?>{},
    };

/// #6: a merged card's pictures are chosen one kind at a time, so an older
/// leftover member no longer hides the backdrop of the identified work.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('primaryFirst', () {
    test('puts an identified local work before a leftover and remote ones',
        () {
      final leftover = _work('leftover', identified: false);
      final identified = _work('identified');
      final remote = _work('remote', local: false);
      final remoteLeftover =
          _work('remote-leftover', local: false, identified: false);
      expect(
          primaryFirst([remoteLeftover, leftover, remote, identified])
              .map((w) => w['id']),
          ['identified', 'leftover', 'remote', 'remote-leftover']);
    });

    test('keeps the given order among equals', () {
      final a = _work('a'), b = _work('b'), c = _work('c');
      expect(primaryFirst([c, a, b]).map((w) => w['id']), ['c', 'a', 'b']);
    });
  });

  group('mergedArtwork', () {
    test('fills each kind from the first member that has it', () {
      final art = mergedArtwork([
        _work('identified', poster: 'p-new', tint: 1),
        _work('leftover', identified: false, backdrop: 'b-old', tint: 2),
      ]);
      expect(art['poster'], 'p-new');
      expect(art['backdrop'], 'b-old');
      // The tint is the backdrop's, the picture the hero shows.
      expect(art['tint'], 2);
    });

    test('an explicit override wins over the primary member', () {
      final art = mergedArtwork([
        _work('identified', poster: 'p-new', backdrop: 'b-new', tint: 1),
        _work('leftover',
            identified: false,
            poster: 'p-set',
            backdrop: 'b-set',
            logo: 'l-old',
            tint: 2,
            overridden: {'backdrop'}),
      ]);
      expect(art['poster'], 'p-new');
      expect(art['backdrop'], 'b-set');
      expect(art['logo'], 'l-old');
      expect(art['tint'], 2);
    });

    test('an identified work of this device wins over another device', () {
      final art = mergedArtwork([
        _work('remote', local: false, backdrop: 'b-remote', tint: 3),
        _work('leftover', identified: false, backdrop: 'b-old', tint: 2),
        _work('identified', backdrop: 'b-here', tint: 1),
      ]);
      expect(art['backdrop'], 'b-here');
      expect(art['tint'], 1);
    });

    test('nothing anywhere stays null', () {
      final art = mergedArtwork([_work('a'), _work('b', local: false)]);
      expect(art['poster'], isNull);
      expect(art['backdrop'], isNull);
      expect(art['logo'], isNull);
      expect(art['tint'], isNull);
    });
  });

  group('LibraryProjection', () {
    late Directory root;
    late SqliteJobStore jobs;
    late TaskEngine engine;
    late UiDataService ui;
    setUp(() async {
      sqfliteFfiInit();
      root = await Directory.systemTemp.createTemp('nipa-merged-artwork-');
      jobs = await SqliteJobStore.open(root, factory: databaseFactoryFfi);
      engine = TaskEngine(store: jobs, ownerDeviceId: 'fixture', executors: []);
      ui = UiDataService(
          MediaService(
              store: IdentityStore(jobs.database, 'fixture'),
              providers: [],
              classic: MemoryClassic(),
              authorizedRoots: () => [root.path]),
          engine,
          StateCapability([
            StateView(
                name: 'library.files',
                description: 'empty',
                fields: const ObjectSchema({}),
                read: (_, __) async => [])
          ]),
          StateSources(),
          root,
          MemoryVault());
    });
    tearDown(() async {
      await ui.close();
      await engine.close();
      await jobs.database.close();
      await root.delete(recursive: true);
    });

    JsonMap record(JsonMap work, int added) => {
          for (final e in work.entries)
            if (e.key != 'local') e.key: e.value,
          'aliases': <String>[],
          'added': added,
        };

    test('the merged card takes the overridden backdrop and names members',
        () async {
      final projection = LibraryProjection(ui, 'fixture');
      final snapshot = await projection.compose({
        'study': {
          'name': 'Study',
          'records': [
            record(
                _work('old-single-file',
                    identified: true, poster: 'p-old', backdrop: 'b-old'),
                1),
          ],
        },
        'living': {
          'name': 'Living room',
          'records': [
            record(
                _work('season',
                    poster: 'p-season',
                    backdrop: 'b-season',
                    tint: 9,
                    overridden: {'backdrop'}),
                2),
          ],
        },
      }, {
        'study': true,
        'living': true
      }, null);
      final work = snapshot.works.values.single;
      expect(work.workId, startsWith('mesh-work:'));
      expect(work.artwork.poster, 'p-old');
      expect(work.artwork.backdrop, 'b-season');
      expect(work.artwork.tint, 9);
      final entry = ((projection.managementTargets([work.workId])['entries']
                  as List)
              .single as Map)
          .cast<String, Object?>();
      final targets = (entry['targets'] as List).cast<Map>();
      expect(targets.map((t) => t['workId']), ['old-single-file', 'season']);
      expect(targets.every((t) => t['identified'] == true), true);
      expect(targets.every((t) => t['local'] == false), true);
    });
  });
}
