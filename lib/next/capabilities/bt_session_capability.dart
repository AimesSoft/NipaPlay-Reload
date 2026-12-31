import 'package:nipa_harness/nipa_harness.dart';

import '../downloads/download_backend.dart';
import 'classic_action.dart';
import 'user_authorization.dart';

/// Native session controls also cover torrents that predate the task engine.
/// Never fall back to another backend, or open the session to answer a read.
final class BtSessionCapability implements Capability {
  BtSessionCapability({
    required this.backend,
    required this.status,
    required this.allowed,
    required this.refresh,
    required this.disable,
  }) : assert(backend.reference.kind == 'builtin');

  final DownloadBackend backend;
  final JsonMap Function() status;
  final Future<bool> Function() allowed;
  final Future<void> Function() refresh;
  final Future<void> Function(Invocation) disable;

  static const _descriptions = {
    'status': '只读本机 BT 设置、底层开关与实际会话状态，绝不启动引擎。',
    'list': '只列已经运行的本机 BT 会话（含历史项），不恢复会话。',
    'inspect': '按完整 infoHash 读取已加载本机项的文件、进度、来源与连接健康。',
    'start': '明确启动本机 BT 会话，可能连接历史未暂停种子的 peers。不能越过 download.enabled。',
    'stop': '持久关闭 download.enabled 并停止本机 BT，会保留文件和进度；不影响 Seedbox 和 HTTP。',
    'stop_seeding':
        '暂停本机会话中已完成且仍在运行的种子，可指定完整 infoHash；省略时处理全部已完成项，逐项回读。未完成任务请用 download.pause。',
  };
  @override
  late final List<Action> actions = [
    for (final entry in _descriptions.entries) _action(entry.key, entry.value),
  ];

  Action _action(String op, String description) {
    final write = const {'start', 'stop', 'stop_seeding'}.contains(op);
    return ClassicAction(
        ActionSpec(
            id: 'download.bt.$op',
            title: '本机 BT · $op',
            description: description,
            effect: write ? Effect.write : Effect.read,
            input: ObjectSchema({
              if (write) 'userAuthorization': userAuthorizationSchema,
              if (op == 'inspect' || op == 'stop_seeding')
                'infoHash': const StringSchema(minLength: 40, maxLength: 40),
            }, required: [
              if (write) 'userAuthorization',
              if (op == 'inspect') 'infoHash'
            ]),
            output: const ObjectSchema({}, additionalProperties: true)),
        (input, invocation) async {
      if (write) requireUserAuthorization(input);
      if (op == 'stop') {
        await disable(invocation);
        if (await allowed() || status()['sessionInitialized'] == true) {
          throw const Failure(FailureCode.conflict, 'Local BT did not stop.');
        }
      }
      if (op == 'start') {
        if (!await allowed()) {
          throw const Failure(FailureCode.unavailable, 'Local BT is disabled.');
        }
        await backend.initialize();
        if (status()['sessionInitialized'] != true) {
          throw const Failure(
              FailureCode.unavailable, 'Local session is not running.');
        }
        await refresh();
      }
      final facts = {'allowed': await allowed(), ...status()};
      if (op == 'status' || op == 'stop' || op == 'start') return facts;
      final hash = (input['infoHash'] as String?)?.toLowerCase();
      if (hash != null && !RegExp(r'^[0-9a-f]{40}$').hasMatch(hash)) {
        throw const Failure(
            FailureCode.invalidInput, 'Expected one BT v1 info hash.');
      }
      if (facts['sessionInitialized'] != true || facts['stopping'] == true) {
        if (op == 'list') return {...facts, 'items': []};
        throw const Failure(
            FailureCode.unavailable, 'No active local BT session.');
      }
      final items = (await backend.list())
          .where((item) => hash == null || item.infoHash.toLowerCase() == hash)
          .toList();
      if (hash != null && items.length != 1) {
        throw const Failure(
            FailureCode.notFound, 'Not loaded in this session.');
      }
      if (op == 'list') {
        return {
          ...facts,
          'items': [
            for (final t in items)
              (t.toJson()
                ..remove('files')
                ..remove('error'))
          ]
        };
      }
      if (op == 'inspect') {
        final item = await backend.read(items.single.handle);
        if (item.infoHash.toLowerCase() != hash) {
          throw const Failure(FailureCode.conflict, 'Session changed.');
        }
        return {...facts, 'item': item.toJson()..remove('error')};
      }
      final results = <JsonMap>[];
      for (final item in items) {
        if (!item.finished || item.paused) {
          results.add({
            'infoHash': item.infoHash,
            'outcome': item.paused ? 'alreadyPaused' : 'unfinished'
          });
          continue;
        }
        try {
          final current = await backend.read(item.handle);
          if (current.infoHash != item.infoHash || !current.finished) {
            throw const Failure(FailureCode.conflict, 'Torrent changed.');
          }
          if (!current.paused) await backend.pause(item.handle);
          final after = await backend.read(item.handle);
          results.add({
            'infoHash': item.infoHash,
            'outcome': after.infoHash == item.infoHash && after.paused
                ? 'paused'
                : 'unverified'
          });
        } catch (_) {
          results.add({'infoHash': item.infoHash, 'outcome': 'unverified'});
        }
      }
      return {
        'results': results,
        'verified': !results.any((r) => r['outcome'] == 'unverified')
      };
    });
  }
}
