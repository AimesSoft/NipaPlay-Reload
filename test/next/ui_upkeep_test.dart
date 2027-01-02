import 'dart:async';

import 'package:flutter/material.dart' show Material, MaterialApp;
import 'package:flutter/widgets.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:nipa_harness/nipa_harness.dart' hide Invocation;
import 'package:nipa_harness/nipa_harness.dart' as h show Invocation;
import 'package:nipaplay/next/ui/data/gui_calls.dart';
import 'package:nipaplay/next/ui/data/settings_data.dart';
import 'package:nipaplay/next/system/storage.dart';
import 'package:nipaplay/next/ui/data/upkeep.dart';
import 'package:nipaplay/next/ui/dev/fake_settings.dart';
import 'package:nipaplay/next/ui/settings/registry_rows.dart';
import 'package:nipaplay/next/ui/settings/section_misc.dart';

/// The upkeep pages read the capability layer through these: caches by
/// the kinds a person knows, cleared with the plan they were shown; a
/// check for updates that failed says so; sync and folders as they are.
void main() {
  Future<void> about(WidgetTester tester, GuiCalls calls, {bool? auto}) async {
    final settings = FakeSettings();
    final model = SettingsModel(settings);
    if (auto != null) {
      model.all = [
        UiSetting(
          key: 'general.autoCheckUpdates',
          kind: UiSettingKind.toggle,
          title: '自动检查更新',
          value: auto,
        ),
      ];
    }
    addTearDown(model.dispose);
    await tester.pumpWidget(MaterialApp(
      home: Material(
        child: SingleChildScrollView(
          child: AboutSection(
            data: settings,
            upkeep: NextUpkeep(calls),
            model: model,
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
  }

  for (final auto in [true, false]) {
    testWidgets('About honors auto check setting when no result exists ($auto)',
        (tester) async {
      var requests = 0;
      final harness = Harness([
        _Capability([
          _Action('app.update.status', (_) => {'result': null}),
          _Action('app.update.check', (_) {
            requests++;
            return {'hasUpdate': false};
          }),
        ]),
      ]);
      await about(tester, GuiCalls(() async => harness), auto: auto);
      expect(requests, auto ? 1 : 0);
      if (!auto) {
        await tester.tap(find.text('检查更新'));
        await tester.pumpAndSettle();
        expect(requests, 1);
      }
      expect(find.text('已是最新'), findsOneWidget);
    });
  }

  testWidgets('About distinguishes an earlier failed check from no update',
      (tester) async {
    final world = _World()
      ..checked = {
        'hasUpdate': null,
        'error': {'code': 'update_check_failed'},
      };
    await about(tester, world.calls);
    expect(find.text('没能检查'), findsOneWidget);
    expect(find.text('已是最新'), findsNothing);
  });

  testWidgets('a late previous result cannot replace a fresh manual check',
      (tester) async {
    final previous = Completer<Harness>();
    final manual = Harness([
      _Capability([
        _Action('app.update.check', (_) => {'hasUpdate': false}),
      ]),
    ]);
    var first = true;
    await about(tester, GuiCalls(() async {
      if (!first) return manual;
      first = false;
      return previous.future;
    }));
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    expect(find.text('已是最新'), findsOneWidget);
    final stale = _World()
      ..checked = {'hasUpdate': true, 'latestVersion': '2.0.1'};
    previous.complete(stale.harness);
    await tester.pumpAndSettle();
    expect(find.text('已是最新'), findsOneWidget);
    expect(find.textContaining('有新版本'), findsNothing);
  });

  test('GUI cleanup categories use only backend disposable cache kinds', () {
    for (final group in UiCacheKind.all) {
      expect(group.$3, everyElement(isIn(SystemStorage.disposable)));
    }
  });

  test('caches: each kind gathers its stores; clearing prunes its own plan',
      () async {
    final world = _World();
    final upkeep = NextUpkeep(world.calls);

    final kinds = await upkeep.caches();
    expect([for (final k in kinds) k.id], ['images', 'danmaku', 'thumbnails']);
    expect([for (final k in kinds) k.title], ['图片', '弹幕缓存', '缩略图']);
    expect(world.plans, [
      ['images', 'nextArtwork'],
      ['classicDanmaku'],
      ['thumbnails', 'timeline'],
    ]);
    final danmaku = kinds[1];
    expect(danmaku.bytes, 300);
    expect(danmaku.kept, 0);
    expect(kinds[2].kept, 0);

    world.plans.clear();
    final freed = await upkeep.clear('danmaku');
    expect(world.plans, [
      ['classicDanmaku']
    ]);
    // The plan just made, not one shown earlier.
    expect(world.pruned, ['plan-4']);
    expect(freed, 300);
    expect(world.caches['nextDanmaku'], 100,
        reason: 'saved danmaku is persistent media data');
    expect((await upkeep.caches())[1].bytes, 0);
  });

  test('space: the downloads inside NipaPlay’s folder are not counted twice',
      () async {
    final world = _World();
    final space = await NextUpkeep(world.calls).space();
    expect(space.downloads, 4000);
    expect(space.app, 5000 - 4000);
    expect(space.free, 200000);
    expect(space.total, 1000000);

    world.downloadsElsewhere = true;
    final apart = await NextUpkeep(world.calls).space();
    expect(apart.app, 5000);
    expect(apart.downloads, 4000);
  });

  test('a check that failed is a failure; none yet is nothing', () async {
    final found = UiUpdateCheck.from({
      'currentVersion': '1.9.3',
      'latestVersion': '1.9.4',
      'hasUpdate': true,
      'publicReleaseUrl': 'https://github.com/x/releases/tag/v1.9.4',
      'error': null,
    });
    expect(found.newer, isTrue);
    expect(found.latest, '1.9.4');
    expect(found.page, isTrue);
    expect(found.failed, isFalse);

    final failed = UiUpdateCheck.from({
      'currentVersion': '1.9.3',
      'latestVersion': null,
      'hasUpdate': null,
      'publicReleaseUrl': null,
      'error': {'code': 'update_check_failed', 'retryable': true},
    });
    expect(failed.failed, isTrue);
    expect(failed.newer, isNull);
    expect(failed.page, isFalse);

    final world = _World();
    final upkeep = NextUpkeep(world.calls);
    expect(await upkeep.lastUpdate(), isNull);
    world.checked = {'currentVersion': '1.9.3', 'hasUpdate': false};
    final last = await upkeep.lastUpdate();
    expect(last!.newer, isFalse);
    expect(last.failed, isFalse);
  });

  test('sync reads its configuration and state', () async {
    final at = DateTime.utc(2026, 10, 13, 8, 30);
    final s = UiSync.from({
      'configuration': {
        'url': 'https://dav.example.net/dav',
        'username': 'hikari',
        'remotePath': '/NipaPlay',
        'intervalMinutes': 15,
        'categories': ['watchHistory', 'preferences'],
        'syncOnRecordChange': true,
      },
      'enabled': true,
      'syncing': false,
      'lastSyncAt': at.toIso8601String(),
      'lastError': '',
      'hasPassword': true,
    });
    expect(s.url, 'https://dav.example.net/dav');
    expect(s.username, 'hikari');
    expect(s.folder, '/NipaPlay');
    expect(s.minutes, 15);
    expect(s.kinds, ['watchHistory', 'preferences']);
    expect(s.onChange, isTrue);
    expect(s.enabled, isTrue);
    expect(s.configured, isTrue);
    expect(s.last, at.toLocal());
    expect(s.error, isNull);
    expect(s.hasPassword, isTrue);

    final fresh = UiSync.from({
      'configuration': {'url': '', 'categories': []},
      'lastSyncAt': null,
      'lastError': 'Unauthorized',
    });
    expect(fresh.configured, isFalse);
    expect(fresh.minutes, 30);
    expect(fresh.last, isNull);
    expect(fresh.error, 'Unauthorized');
    expect(fresh.hasPassword, isFalse);

    final world = _World()..syncAnswers = false;
    expect(await NextSync(world.calls).test(), isFalse);
  });

  test('a plugin’s own actions: listed, invoked as the person by id', () async {
    final p = UiPlugin.from({
      'id': 'bilibili-danmaku',
      'name': 'B 站弹幕',
      'actions': [
        {'id': 'login', 'title': '登录哔哩哔哩', 'description': '扫码登录'},
      ],
    }, installed: true);
    expect([for (final a in p.actions) (a.id, a.title)], [('login', '登录哔哩哔哩')]);
    expect(UiPlugin.from({'id': 'x'}, installed: true).actions, isEmpty);

    final world = _World();
    final plugins = NextPlugins(world.calls);
    final r =
        UiPluginResult.from(await plugins.invoke('bilibili-danmaku', 'login'));
    expect(
        world.invoked.single, {'id': 'bilibili-danmaku', 'actionId': 'login'});
    expect(world.origins.single, 'gui');
    expect((r!.title, r.content), ('已登录', 'hikari'));
    expect(UiPluginResult.from({'id': 'x', 'actionId': 'y', 'result': null}),
        isNull);
  });

  test('folders: roots, the files a scan could not take, where each is',
      () async {
    final f = UiFolders.from({
      'roots': ['/Users/hikari/Movies/番剧', '/Volumes/NAS/动画'],
      'scanning': true,
      'failedFiles': [
        {'path': '/Volumes/NAS/动画/broken.mkv', 'reason': 'unreadable'},
        {'path': '/Volumes/NAS/动画/S1/bad.mp4', 'reason': 'unreadable'},
      ],
    });
    expect(f.paths, hasLength(2));
    expect(f.scanning, isTrue);
    expect(f.failed, 2);
    expect(f.failedIn('/Volumes/NAS/动画'), 2);
    expect(f.failedIn('/Users/hikari/Movies/番剧'), 0);
    expect(f.failedIn('/Volumes/NAS/动'), 0);

    final world = _World();
    final folders = NextFolders(world.calls);
    expect(await folders.add(), ['/Users/hikari/Movies/电影']);
    expect(await folders.scan(['/Users/hikari/Movies/电影']), 'index-1');
    expect(world.scanned, isEmpty);
    expect(world.indexed, ['/Users/hikari/Movies/电影'],
        reason: 'Next indexes files without asking Classic to identify them');
    await expectLater(folders.scan([]), throwsA(isA<Failure>()));
  });

  test('only explicit folder addition asks for Agent organization', () async {
    final world = _World();
    final folders = NextFolders(world.calls);
    await folders.scan(['/library']);
    await folders.scan(['/library'], true);
    expect(world.scanRequests.first.containsKey('organizeAddedFolder'), false);
    expect(world.scanRequests.last['organizeAddedFolder'], true);
  });

  test('folder indexing failure does not fall back to Classic recognition',
      () async {
    final world = _World()..indexAvailable = false;
    await expectLater(NextFolders(world.calls).scan(['/unavailable']),
        throwsA(isA<Failure>()));
    expect(world.scanned, isEmpty);
  });

  testWidgets('storage: the room left, each cache, and 空 once cleared',
      (tester) async {
    final world = _World();
    final model = SettingsModel(FakeSettings());
    await tester.runAsync(model.load);
    await tester.pumpWidget(MaterialApp(
      home: Material(
        child: SingleChildScrollView(
          child: StorageSection(
            upkeep: NextUpkeep(world.calls),
            model: model,
            more: false,
            onMore: () {},
          ),
        ),
      ),
    ));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('195 KB'), findsNothing);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(find.text('195 KB'), findsOneWidget);
    expect(find.text('共 977 KB'), findsOneWidget);
    expect(find.text('3.9 KB'), findsOneWidget);
    expect(find.text('图片'), findsOneWidget);
    expect(find.text('保留 12 B'), findsNothing);
    expect(find.text('300 B'), findsOneWidget);

    await tester.tap(find.text('清理').at(1));
    await tester.pumpAndSettle();
    expect(world.pruned, hasLength(1));
    expect(find.text('空'), findsOneWidget);
  });
}

/// A capability layer with just the upkeep Actions, its stores in bytes.
final class _World {
  final caches = {
    'images': 800,
    'nextArtwork': 200,
    'classicDanmaku': 300,
    'nextDanmaku': 100,
    'thumbnails': 50,
    'timeline': 25,
  };
  final plans = <List<String>>[];
  final _planned = <String, List<String>>{};
  final pruned = <String>[];
  final scanned = <List<String>>[];
  final scanRequests = <JsonMap>[];
  final indexed = <String>[];
  bool indexAvailable = true;
  JsonMap? checked;
  bool downloadsElsewhere = false;
  bool syncAnswers = true;
  final invoked = <JsonMap>[];
  final origins = <String?>[];

  late final harness = Harness([
    _Capability([
      _Action(
          'storage.status',
          (_) => {
                'directories': [
                  {'role': 'app', 'path': '/Library/NipaPlay', 'bytes': 5000},
                  {
                    'role': 'downloads',
                    'path': downloadsElsewhere
                        ? '/Volumes/NAS/下载'
                        : '/Library/NipaPlay/downloads',
                    'bytes': 4000
                  },
                ],
                'volumes': [
                  {'availableBytes': 200000, 'totalBytes': 1000000}
                ],
              }),
      _Action('cache.plan', (input) {
        final kinds = (input['kinds'] as List).cast<String>();
        plans.add(kinds);
        final id = 'plan-${_planned.length + 1}';
        _planned[id] = kinds;
        return {
          'planId': id,
          'reclaimableBytes': kinds.fold<int>(0, (n, k) => n + caches[k]!),
          'retained': [
            if (kinds.contains('nextDanmaku'))
              {'kind': 'nextDanmaku', 'bytes': 12},
          ],
        };
      }),
      _Action('cache.prune', (input) {
        final id = input['planId'] as String;
        pruned.add(id);
        var removed = 0;
        for (final k in _planned[id]!) {
          removed += caches[k]!;
          caches[k] = 0;
        }
        return {'planId': id, 'removedBytes': removed};
      }),
      _Action(
          'app.update.status', (_) => {'checking': false, 'result': checked}),
      _Action('plugins.invoke', (input) {
        invoked.add(input);
        return {
          ...input,
          'result': {'type': 'text', 'title': '已登录', 'content': 'hikari'}
        };
      }, origins: origins),
      _Action('sync.test', (_) {
        if (!syncAnswers) {
          throw const Failure(FailureCode.unavailable, 'No server.');
        }
        return {'connected': true};
      }),
      _Action(
          'media.library.roots.add',
          (_) => {
                'selected': ['/Users/hikari/Movies/电影'],
                'roots': []
              }),
      _Action('media.library.scan', (input) {
        scanRequests.add(Map.of(input));
        if (!indexAvailable) {
          throw const Failure(
              FailureCode.unavailable, 'Unavailable directory.');
        }
        indexed.add(input['root'] as String);
        return {
          'job': {'jobId': 'index-${indexed.length}'}
        };
      }),
      _Action('media.library.scan_classic', (input) {
        scanned.add((input['paths'] as List).cast<String>());
        return {'jobId': 'scan-${scanned.length}'};
      }),
    ]),
  ]);

  GuiCalls get calls => GuiCalls(() async => harness);
}

final class _Json implements JsonEncodable {
  const _Json(this.value);
  final JsonMap value;
  @override
  JsonMap toJson() => value;
}

final class _Action extends Action<_Json, _Json> {
  _Action(this.id, this.answer, {this.origins});
  final String id;
  final JsonMap Function(JsonMap input) answer;
  final List<String?>? origins;

  @override
  ActionSpec get spec => ActionSpec(
        id: id,
        title: id,
        description: 'Test.',
        effect: Effect.write,
        input: const ObjectSchema({}, additionalProperties: true),
        output: const ObjectSchema({}, additionalProperties: true),
      );

  @override
  _Json decodeInput(JsonMap json) => _Json(json);

  @override
  Future<Outcome<_Json>> run(_Json input, h.Invocation invocation) async {
    origins?.add(invocation.origin);
    try {
      return Completed(_Json(answer(input.value)));
    } on Failure catch (f) {
      return Failed(f);
    }
  }
}

final class _Capability implements Capability {
  _Capability(this.actions);
  @override
  final List<Action> actions;
}
