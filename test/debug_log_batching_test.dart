import 'dart:io';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/services/debug_log_service.dart';
import 'package:nipaplay/services/file_log_service_io.dart';

void main() {
  test('tags reflect evictions and only change when tags come or go', () {
    final logs = DebugLogService.forTesting();
    addTearDown(logs.dispose);
    logs.addLog('first', tag: 'only-once');
    logs.addLog('second', tag: 'common');
    final tags = logs.tags;
    expect(tags, ['common', 'only-once']);
    expect(() => tags.clear(), throwsUnsupportedError);
    for (var i = 0; i < 4998; i++) {
      logs.addLog('entry $i', tag: 'common');
    }
    expect(logs.tags, same(tags));
    logs.addLog('newest', tag: 'common');
    expect(logs.tags, ['common']);
    expect(logs.hasTag('only-once'), isFalse);
    expect(logs.getLogStatistics()['tag_common'], 5000);
    logs.clearLogs();
    expect(logs.tags, ['LogService']);
  });

  test('filter snapshots stay consistent across counters, searches and updates',
      () {
    final logs = DebugLogService.forTesting();
    addTearDown(logs.dispose);
    final view = DebugLogView(logs);
    logs
      ..addLog('OK', tag: 'player')
      ..addError('Media FORMAT', tag: 'player')
      ..addError('Other FORMAT', tag: 'remote');
    final all = view.entries();
    final match = view.entries(tag: 'player', level: 'ERROR', search: 'format');
    expect(match.single.message, 'Media FORMAT');
    expect(view.entries(search: 'FORMAT', level: 'ERROR', tag: 'player'),
        same(match));
    expect(() => match.clear(), throwsUnsupportedError);
    logs.addError('new format', tag: 'player');
    expect(view.entries(tag: 'player', level: 'ERROR', search: 'format'),
        hasLength(2));
    expect(all, hasLength(3));
    expect(view.entries(), hasLength(4));
    logs.clearLogs();
    expect(view.entries(tag: 'player'), isEmpty);
  });

  test('stop queued during startup leaves the writer stopped', () async {
    final directory =
        await Directory.systemTemp.createTemp('nipaplay-log-lifecycle-');
    final logs = DebugLogService.forTesting();
    final files = FileLogService.forTesting(logs, directory);
    logs.addLog('startup');
    await Future.wait([files.start(), files.stop()]);
    expect(files.isRunning, isFalse);
    final file = await directory
        .list()
        .where((entry) => entry is File)
        .cast<File>()
        .single;
    expect(await file.readAsString(), contains('startup'));
    await directory.delete(recursive: true);
    logs.dispose();
  });

  test('a failed disk batch is retried', () async {
    final directory =
        await Directory.systemTemp.createTemp('nipaplay-log-retry-');
    final logs = DebugLogService.forTesting();
    final files = FileLogService.forTesting(logs, directory);
    await files.start();
    final moved = await directory.rename('${directory.path}-moved');
    logs.addLog('retry-me');
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    await moved.rename(directory.path);
    for (var i = 0; i < 10; i++) {
      logs.addLog('later-$i');
    }
    await files.stop();
    final file = await directory
        .list()
        .where((entry) => entry is File)
        .cast<File>()
        .single;
    expect(await file.readAsString(), contains('retry-me'));
    await directory.delete(recursive: true);
    logs.dispose();
  });

  test('overflow is bounded and shutdown preserves the newest queued entries',
      () async {
    final directory =
        await Directory.systemTemp.createTemp('nipaplay-log-overflow-');
    final logs = DebugLogService.forTesting();
    final files = FileLogService.forTesting(logs, directory);
    await files.start();
    for (var i = 0; i < 6000; i++) {
      logs.addLog('queued-$i');
    }
    await Future.wait([files.stop(), files.stop()]);
    final file = await directory
        .list()
        .where((entry) => entry is File)
        .cast<File>()
        .single;
    final content = await file.readAsString();
    expect(content, contains('丢弃 1000 条旧日志'));
    expect(content, contains('queued-5999'));
    expect(content, isNot(contains('queued-999\n')));
    expect(content.split('\n').where((line) => line.contains('queued-')),
        hasLength(5000));
    await directory.delete(recursive: true);
    logs.dispose();
  });

  testWidgets(
      'a burst has one UI notification and every entry reaches the sink',
      (tester) async {
    await tester.pumpWidget(const SizedBox());
    final service = DebugLogService.forTesting();
    var notifications = 0;
    void listener() => notifications++;
    service.addListener(listener);
    final entries = <LogEntry>[];
    final subscription = service.entries.listen(entries.add);
    for (var i = 0; i < 6000; i++) {
      service.addLog('message $i');
    }
    expect(entries, hasLength(6000));
    expect(service.logCount, 5000);
    expect(service.revision, 6000);
    expect(notifications, 0);
    await tester.pump();
    expect(notifications, 1);
    service.stopCollecting();
    await tester.pump();
    expect(notifications, 2);
    service.clearLogs();
    await tester.pump();
    expect(service.logCount, 0);
    expect(notifications, 3);
    service.removeListener(listener);
    await tester.runAsync(subscription.cancel);
  });

  test('file sink keeps duplicates and flushes new entries when stopped',
      () async {
    final directory =
        await Directory.systemTemp.createTemp('nipaplay-log-batch-');
    final logs = DebugLogService.forTesting();
    final files = FileLogService.forTesting(logs, directory);
    addTearDown(() async {
      await files.stop();
      await directory.delete(recursive: true);
    });
    logs.addLog('initial');
    await Future.wait([files.start(), files.start()]);
    logs.addLog('duplicate');
    logs.addLog('duplicate');
    logs.clearLogs();
    logs.addLog('after clear');
    await files.stop();
    final output =
        await directory.list().where((f) => f is File).cast<File>().single;
    final content = await output.readAsString();
    expect('duplicate'.allMatches(content), hasLength(2));
    expect(content, contains('initial'));
    expect(content, contains('after clear'));
    expect(files.isRunning, isFalse);
  });
}
