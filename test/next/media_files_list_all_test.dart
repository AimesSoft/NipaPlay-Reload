import 'package:flutter_test/flutter_test.dart';
import 'package:nipa_harness/nipa_harness.dart';

import 'media_test_support.dart';

/// `media.files.list` without root or workId lists every file entity of the
/// catalogue with its locations, a page at a time.
void main() {
  late MediaFixture f;
  setUp(() async {
    f = MediaFixture();
    await f.open();
  });
  tearDown(() => f.close());

  Future<Failure> failure(JsonMap input) async {
    final outcome = await f.harness
        .invokeJson('media.files.list', input, Invocation(origin: 'mcp'));
    expect(outcome, isA<Failed>());
    return (outcome as Failed).failure;
  }

  test('neither root nor workId pages every indexed file', () async {
    final ids = [
      for (var i = 0; i < 5; i++) await f.file('episode-$i.mkv'),
    ]..sort();

    final everything = await f.call('media.files.list', {});
    expect(everything['total'], 5);
    expect(everything['offset'], 0);
    expect(everything['limit'], 200);
    expect(everything['nextOffset'], isNull);
    final files = (everything['files'] as List).cast<Map>();
    expect(files.map((file) => file['fileId']), ids);
    for (final file in files) {
      final locations = (file['locations'] as List).cast<Map>();
      expect(locations, hasLength(1));
      expect(locations.single['source'], 'local');
      expect(locations.single['ownerDeviceId'], 'fixture-device');
      expect(locations.single['local'], true);
      expect(locations.single['available'], true);
      expect(file['path'], locations.single['path']);
      expect(file['durationMs'], 1440000);
    }

    final first = await f.call('media.files.list', {'limit': 2});
    expect(first['total'], 5);
    expect((first['files'] as List).map((file) => (file as Map)['fileId']),
        ids.take(2));
    expect(first['nextOffset'], 2);
    final second = await f.call(
        'media.files.list', {'limit': 2, 'offset': first['nextOffset']});
    expect((second['files'] as List).map((file) => (file as Map)['fileId']),
        ids.skip(2).take(2));
    expect(second['nextOffset'], 4);
    final last = await f.call('media.files.list', {'limit': 2, 'offset': 4});
    expect((last['files'] as List).map((file) => (file as Map)['fileId']),
        [ids.last]);
    expect(last['nextOffset'], isNull);
    final beyond = await f.call('media.files.list', {'offset': 10});
    expect(beyond['files'], isEmpty);
    expect(beyond['total'], 5);
    expect(beyond['nextOffset'], isNull);
  });

  test('sourceId and localOnly narrow the files and their locations',
      () async {
    final local = await f.file('local.mkv');
    final remote = await f.identities
        .ensureRemoteFile('https://dav.test/remote.mkv', 'webdav-1', {});
    final scoped = await f.identities.ensureRemoteFile(
        'https://dav.test/scoped.mkv', 'webdav-1', {'serverId': 'nas'});
    await f.identities.ensureRemoteFile(
        'https://dav.test/other.mkv', 'webdav-10', {});

    final all = await f.call('media.files.list', {});
    expect(all['total'], 4);

    final webdav = await f.call('media.files.list', {'sourceId': 'webdav-1'});
    expect(webdav['total'], 2);
    final listed = (webdav['files'] as List).cast<Map>();
    expect(listed.map((file) => file['fileId']).toSet(), {remote, scoped});
    expect(
        listed.expand((file) => (file['locations'] as List).cast<Map>()).map(
            (l) => l['source']),
        unorderedEquals(['webdav-1', 'webdav-1@nas']));

    final mine = await f.call('media.files.list', {'localOnly': true});
    expect(mine['total'], 1);
    expect(((mine['files'] as List).single as Map)['fileId'], local);

    final none = await f.call(
        'media.files.list', {'sourceId': 'webdav-1', 'localOnly': true});
    expect(none['total'], 0);
    expect(none['files'], isEmpty);
  });

  test('paging and filters are refused with root or workId', () async {
    expect((await failure({'root': f.media.path, 'limit': 10})).code,
        FailureCode.invalidInput);
    expect((await failure({'workId': 'w', 'localOnly': true})).code,
        FailureCode.invalidInput);
    expect((await failure({'root': f.media.path, 'workId': 'w'})).code,
        FailureCode.invalidInput);
    expect((await failure({'limit': 1001})).code, FailureCode.invalidInput);
  });
}
