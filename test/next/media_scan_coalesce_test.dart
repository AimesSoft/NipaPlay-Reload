import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipa_harness/nipa_harness.dart';
import 'media_test_support.dart';

// #1181: each start added a scan of every folder, and a scan the previous
// session left unfinished resumed besides; with one scan at a time they
// queued up behind each other.
void main() {
  late MediaFixture f;
  late Completer<void> entered, release;
  late String root;
  setUp(() async {
    f = MediaFixture();
    await f.open();
    entered = Completer<void>();
    release = Completer<void>();
    f.durationProbe = (path) async {
      if (!entered.isCompleted) entered.complete();
      await release.future;
      return 1000;
    };
    await File('${f.media.path}/a.mkv').writeAsString('video a');
    await Directory('${f.media.path}/other').create();
    root = await f.service.authorizedPath(f.media.path, directory: true);
  });
  tearDown(() async {
    if (!release.isCompleted) release.complete();
    await f.close();
  });

  // As the startup scan submits.
  Future<Job> startup([String? path]) => f.service
      .submit('media.scan', {'root': path ?? root}, joinActive: true);
  Future<List<Job>> scans() => f.engine.list(type: 'media.scan');

  test('startup joins the unfinished scan of the same folder', () async {
    final first = await startup();
    final queued = await startup();
    expect(queued.jobId, first.jobId);
    await entered.future;
    final running = await startup();
    expect(running.jobId, first.jobId);
    final other = await startup('$root/other');
    expect(other.jobId, isNot(first.jobId));
    expect(await scans(), hasLength(2));

    release.complete();
    await waitForJob(f.engine, first.jobId, JobState.succeeded);
    await waitForJob(f.engine, other.jobId, JobState.succeeded);
    final next = await startup();
    expect(next.jobId, isNot(first.jobId));
    expect(await scans(), hasLength(3));
  });

  test('a paused or cancelled scan is not joined', () async {
    final first = await startup();
    await entered.future;
    await f.engine.pause(first.jobId);
    final afterPause = await startup();
    expect(afterPause.jobId, isNot(first.jobId));
    await f.engine.cancel(afterPause.jobId);
    final afterCancel = await startup();
    expect({first.jobId, afterPause.jobId, afterCancel.jobId}, hasLength(3));
  });

  test('startup joins the scan the previous session left unfinished',
      () async {
    final first = await startup();
    await entered.future;
    await f.reopen();
    expect((await f.jobs.events(first.jobId)).map((e) => e.kind),
        contains('interrupted'));
    expect((await f.engine.get(first.jobId)).state.isTerminal, isFalse);
    final joined = await startup();
    expect(joined.jobId, first.jobId);
    expect(await scans(), hasLength(1));
    release.complete();
    final done = await waitForJob(f.engine, first.jobId, JobState.succeeded);
    expect(done.receipt!.details['indexed'], 1);
  });

  test('an explicit request still submits its own scan', () async {
    final first = await startup();
    final requested = await f.call(
        'media.library.scan', {'root': root, 'requestId': 'explicit'});
    expect((requested['job'] as Map)['jobId'], isNot(first.jobId));
    expect(await scans(), hasLength(2));
  });
}
