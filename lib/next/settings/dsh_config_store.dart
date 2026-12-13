import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:nipa_harness/nipa_harness.dart';

import '../chat/dsh_config.dart';
import '../ui_data/host_settings.dart';
import 'registry.dart';

/// User-owned source; dsh/nipa-patch.json remains generated and disposable.
final class DshConfigStore {
  DshConfigStore(this.root);
  final Directory root;
  File get file => File('${root.path}/dsh-config.json');
  String _revision(String text) => sha256.convert(utf8.encode(text)).toString();

  Future<String> _text() async =>
      await file.exists() ? file.readAsString() : DshConfig.starter;

  Future<DshConfig> load() async => DshConfig.parse(await _text());

  Future<UiDshConfig> read({String? activeFingerprint}) async {
    final text = await _text();
    String? fingerprint, error;
    try {
      fingerprint = DshConfig.parse(text).fingerprint;
    } on FormatException catch (e) {
      error = e.message;
    }
    return UiDshConfig(
        path: file.absolute.path,
        text: text,
        revision: _revision(text),
        fingerprint: fingerprint,
        activeFingerprint: activeFingerprint,
        error: error);
  }

  Future<void> save(String text, {required String expectedRevision}) async {
    DshConfig.parse(text);
    if (_revision(await _text()) != expectedRevision) {
      throw StateError('配置文件已在外部修改，请先重新读取再保存');
    }
    await root.create(recursive: true);
    final pending = File('${file.path}.pending');
    await pending.writeAsString(text, flush: true);
    // Check again after IO; an external editor is not governed by our queue.
    if (_revision(await _text()) != expectedRevision) {
      await pending.delete();
      throw StateError('配置文件已在外部修改，请先重新读取再保存');
    }
    await pending.rename(file.path);
  }

  Future<void> open() async {
    if (!await file.exists()) {
      await root.create(recursive: true);
      // Exclusive creation leaves a concurrently created user file untouched.
      try {
        await file.create(exclusive: true);
        await file.writeAsString(DshConfig.starter, flush: true);
      } on FileSystemException {
        if (!await file.exists()) rethrow;
      }
    }
    if (Platform.isWindows) {
      await Process.start('notepad.exe', [file.absolute.path],
          mode: ProcessStartMode.detached);
    } else {
      final result = await Process.run(Platform.isMacOS ? 'open' : 'xdg-open',
          [if (Platform.isMacOS) '-t', file.absolute.path]);
      if (result.exitCode != 0) throw StateError('无法打开配置文件：${result.stderr}');
    }
  }
}

/// The DSH model's context capacity as a setting, so Nipa and the settings
/// page change the same `model.contextWindow` in dsh-config.json.
SettingEntry dshContextWindowSetting(Directory root) {
  final store = DshConfigStore(root);
  return SettingEntry(
    key: 'agent.contextWindow',
    title: '上下文容量（token）',
    description: 'DSH 运行器使用的模型上下文容量，写入 dsh-config.json 的 '
        'model.contextWindow；0 沿用 DSH 默认值。下一轮对话生效。',
    schema: const IntegerSchema(minimum: 0),
    defaultValue: 0,
    scope: 'device',
    storageKey: 'dsh-config.json#model.contextWindow',
    reader: 'DshConfigStore.load',
    writer: 'DshConfigStore.save',
    read: () async {
      try {
        return (await store.load()).model['contextWindow'] as int? ?? 0;
      } on FormatException {
        return 0;
      }
    },
    write: (value) async {
      final current = await store.read();
      final json = jsonDecode(current.text) as Map<String, dynamic>;
      final model =
          Map<String, dynamic>.from(json['model'] as Map? ?? const {});
      if (value == 0) {
        model.remove('contextWindow');
      } else {
        model['contextWindow'] = value;
      }
      json['model'] = model;
      await store.save(const JsonEncoder.withIndent('  ').convert(json),
          expectedRevision: current.revision);
    },
    decodeStorage: (value) => value ?? 0,
  );
}
