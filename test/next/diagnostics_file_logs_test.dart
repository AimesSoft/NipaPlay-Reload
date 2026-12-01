import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/next/system/diagnostics.dart';
import 'package:nipaplay/services/debug_log_service.dart';
import 'package:nipaplay/services/file_log_files.dart';
import 'package:nipaplay/services/file_log_service_io.dart';
import 'package:path/path.dart' as p;

void main() {
  test('diagnostics.file_logs reads the files the log writer creates',
      () async {
    final directory =
        await Directory.systemTemp.createTemp('nipaplay-file-logs-');
    final logs = DebugLogService.forTesting();
    final writer = FileLogService.forTesting(logs, directory);
    addTearDown(() async {
      await writer.stop();
      logs.dispose();
      await directory.delete(recursive: true);
    });
    logs.addLog('written-by-the-writer');
    await writer.start();
    await writer.stop();

    final written =
        await directory.list().where((f) => f is File).cast<File>().single;
    expect(p.extension(written.path), fileLogExtension);

    final result =
        await SystemDiagnostics.readFileLogs(directory.path, const {});
    final files = (result['files'] as List).cast<Map>();
    expect(files.map((f) => f['fileId']), [p.basename(written.path)]);
    expect(result['fileId'], p.basename(written.path));
    expect((result['lines'] as List).join('\n'),
        contains('written-by-the-writer'));
  });

  test('diagnostics.file_logs also lists legacy .log files', () async {
    final directory =
        await Directory.systemTemp.createTemp('nipaplay-file-logs-legacy-');
    addTearDown(() => directory.delete(recursive: true));
    await File(p.join(directory.path, '1700000000000.txt'))
        .writeAsString('current\n');
    await File(p.join(directory.path, 'legacy.log')).writeAsString('old\n');
    await File(p.join(directory.path, 'notes.md')).writeAsString('no\n');

    final result =
        await SystemDiagnostics.readFileLogs(directory.path, const {});
    final ids = [
      for (final f in (result['files'] as List).cast<Map>()) f['fileId']
    ];
    expect(ids, unorderedEquals(['1700000000000.txt', 'legacy.log']));

    final legacy = await SystemDiagnostics.readFileLogs(
        directory.path, const {'fileId': 'legacy.log'});
    expect(legacy['lines'], ['old']);
  });

  test('diagnostics.file_logs reads the newest file by default', () async {
    final directory =
        await Directory.systemTemp.createTemp('nipaplay-file-logs-newest-');
    addTearDown(() => directory.delete(recursive: true));
    // Named by their epochs; the legacy name sorts above both as text but
    // was last written before either.
    await File(p.join(directory.path, '1600000000000.txt'))
        .writeAsString('older\n');
    await File(p.join(directory.path, '1700000000000.txt'))
        .writeAsString('newest\n');
    final legacy = File(p.join(directory.path, 'legacy.log'));
    await legacy.writeAsString('legacy\n');
    await legacy.setLastModified(DateTime.utc(2020));
    // A shorter epoch is older even though it sorts above as text.
    await File(p.join(directory.path, '999.txt')).writeAsString('ancient\n');

    final result =
        await SystemDiagnostics.readFileLogs(directory.path, const {});
    expect(result['fileId'], '1700000000000.txt');
    expect(result['lines'], ['newest']);
    expect([for (final f in (result['files'] as List).cast<Map>()) f['fileId']],
        ['1700000000000.txt', '1600000000000.txt', 'legacy.log', '999.txt']);

    // A legacy file written after the newest epoch is the newest.
    await legacy.setLastModified(DateTime.utc(2030));
    final later =
        await SystemDiagnostics.readFileLogs(directory.path, const {});
    expect(later['fileId'], 'legacy.log');
  });

  test('isFileLogPath accepts current and legacy extensions', () {
    expect(isFileLogPath('/logs/1.txt'), isTrue);
    expect(isFileLogPath('/logs/1.TXT'), isTrue);
    expect(isFileLogPath('/logs/1.log'), isTrue);
    expect(isFileLogPath('/logs/1.json'), isFalse);
  });
}
