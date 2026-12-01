import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/next/ui/dev/fake_world.dart';

/// The development world's `media.files.list` answers the list-all mode
/// (neither root nor workId) in the real Action's paged shape.
void main() {
  test('the fake media.files.list lists every file of this device, paged',
      () async {
    final dir = await Directory.systemTemp.createTemp('fake-files-list-');
    // The works the world seeds its downloads and history with.
    await File('${dir.path}/meta.json').writeAsString(jsonEncode({
      for (final (key, episodes) in [
        ('bocchi', 3),
        ('edgerunners', 2),
        ('lycoris', 1),
        ('violet', 1),
      ])
        key: {'title': key, 'genres': <String>[], 'episodes': episodes},
    }));
    final world = FakeWorld.load(dir.path, tasks: false)!;
    addTearDown(() async {
      world.dispose();
      await dir.delete(recursive: true);
    });
    Future<JsonMap> call(JsonMap input) async {
      final outcome = await world.calls.harness
          .invokeJson('media.files.list', input, Invocation(origin: 'test'));
      expect(outcome, isA<Completed>(), reason: jsonEncode(outcome.toEnvelope()));
      return (outcome as Completed).value.toJson();
    }

    // Every work's own files on this device, one list.
    final expected = <String>[
      for (final key in ['bocchi', 'edgerunners', 'lycoris', 'violet'])
        for (final f in ((await call({'workId': 'fake:$key'}))['files'] as List)
            .cast<Map>())
          f['fileId'] as String
    ]..sort();
    expect(expected.length, greaterThanOrEqualTo(5));

    final all = await call({});
    expect(all['total'], expected.length);
    expect(all['offset'], 0);
    expect(all['limit'], 200);
    expect(all['nextOffset'], isNull);
    final files = (all['files'] as List).cast<Map>();
    final ids = [for (final f in files) f['fileId'] as String];
    expect(ids, expected);
    for (final f in files) {
      expect(f['locations'], [
        {
          'path': f['path'],
          'source': 'local',
          'ownerDeviceId': 'this-mac',
          'local': true,
          'available': true,
        }
      ]);
    }

    final page = await call({'limit': 2, 'offset': 2});
    expect(page['total'], expected.length);
    expect([for (final f in (page['files'] as List).cast<Map>()) f['fileId']],
        ids.sublist(2, 4));
    expect(page['nextOffset'], 4);
    final last = await call({'limit': 1000, 'offset': 4});
    expect((last['files'] as List).length, expected.length - 4);
    expect(last['nextOffset'], isNull);

    // A work's own files are as before.
    final work = await call({'workId': 'fake:bocchi'});
    expect(work['total'], 3);
    expect(work.containsKey('nextOffset'), false);
    expect((work['files'] as List).cast<Map>().first.containsKey('locations'),
        false);
  });
}
