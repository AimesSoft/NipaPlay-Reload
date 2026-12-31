import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/next/capabilities/bt_session_capability.dart';
import 'package:nipaplay/next/capabilities/classic_action.dart';
import 'download_test_support.dart';

void main() {
  late FakeDownloadBackend local;
  late BtSessionCapability bt;
  late bool allowed, started;
  const auth = {'userAuthorization': 'test: manage the local test backend'};
  Future<JsonMap> run(String id, [JsonMap input = const {}]) =>
      (bt.actions.singleWhere((a) => a.spec.id == 'download.bt.$id')
              as ClassicAction)
          .execute(input, Invocation(origin: 'test'));
  setUp(() {
    local = FakeDownloadBackend(Directory.systemTemp)..present = true;
    allowed = started = false;
    bt = BtSessionCapability(
        backend: local,
        allowed: () async => allowed,
        refresh: () async {},
        status: () => {'sessionInitialized': started},
        disable: (_) async {
          allowed = started = false;
        });
  });
  test('disabled reads do not even contact the backend', () async {
    local.online = false;
    expect((await run('status'))['allowed'], false);
    expect((await run('list'))['items'], isEmpty);
    await expectLater(run('start', auth), throwsA(isA<Failure>()));
    expect(local.initializations, 0);
  });
  test('explicit start respects policy; stop persists and verifies', () async {
    allowed = true;
    await expectLater(run('start'), throwsA(isA<Failure>()));
    expect(local.initializations, 0);
    started = true;
    await run('start', auth);
    expect(local.initializations, 1);
    expect((await run('stop', auth))['allowed'], false);
    expect(started, false);
  });
  test('stop seeding never touches incomplete or unmatched downloads',
      () async {
    allowed = started = true;
    await run('stop_seeding', auth);
    expect(local.pauses, 0);
    local.finished = true;
    await expectLater(run('stop_seeding', {...auth, 'infoHash': 'f' * 40}),
        throwsA(isA<Failure>()));
    expect(local.pauses, 0);
    expect(
        (await run(
            'stop_seeding', {...auth, 'infoHash': testHash}))['verified'],
        true);
    expect(local.paused, true);
    await run('stop_seeding', auth);
    expect(local.pauses, 1);
    expect(local.deletions, 0);
  });
}
