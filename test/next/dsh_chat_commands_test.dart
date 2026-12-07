import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// `/context` and `/jobs`, registered by NipaPlay's DSH bridge on DSH's
/// command plane: run against a stand-in for DSH's services.
Future<Map<String, Object?>> _bridge(String scenario) async {
  final script =
      File('assets/next/agent/dsh/nipa-app-server.mjs').absolute.uri.toString();
  final home = await Directory.systemTemp.createTemp('nipa-dsh-commands-');
  addTearDown(() => home.delete(recursive: true));
  final result = await Process.run('node', [
    '--input-type=module',
    '-e',
    '''
import { apply } from ${jsonEncode(script)};
const scenario = ${jsonEncode(scenario)};
const at = Date.UTC(2026, 5, 15, 12, 0);
const usage = (inputTokens, cacheReadTokens) => ({ inputTokens, outputTokens: 120, cacheReadTokens });
const header = { type: 'request/header', time: at, data: { reason: 'initial', header: { config: { provider: 'nipaplay', model: 'm1', maxTokens: 32768 } } } };
const uncapped = { type: 'request/header', time: at, data: { reason: 'initial', header: { config: { provider: 'nipaplay', model: 'm1' } } } };
const route = (contextWindow) => ({ type: 'request/context', time: at, data: { provider: 'nipaplay', model: 'm1', contextWindow } });
const answer = (time, u) => ({ type: 'assistant/message', time, data: { turn: 1, step: 1, message: {}, stream: [], usage: u } });
const streamed = (time, u) => ({ type: 'assistant/attempt', time, data: { turn: 2, step: 1, stream: [{ type: 'chunk', chunk: { type: 'usage', usage: u } }] } });
const compacted = (time, error) => ({ type: 'compaction/end', time, data: { compactionId: 'c', turn: null, ...(error ? { error } : {}) } });
const events = {
  full: [header, route(262144), compacted(at + 1000), compacted(at + 2000, 'summary failed'), answer(at + 3000, usage(40000, 8000))],
  later: [header, route(262144), answer(at + 1000, usage(40000, 0)), streamed(at + 2000, usage(50000, 0)), compacted(at + 3000)],
  policy: [header, route(262144), answer(at, usage(1000, 0))],
  fresh: [],
  unknown: [header, route(undefined), answer(at, usage(1000, 0))],
  off: [header, route(262144)],
  uncapped: [uncapped, route(262144)],
  jobs: [],
}[scenario] ?? [];
const compactions = {
  policy: { config: { thresholdRatio: 0.8, headroomTokens: 65536, auto: true, modelPolicies: [{ provider: 'nipaplay', model: 'm1', thresholdRatio: 0.5, headroomTokens: 1000 }] } },
  // No compaction service mounted.
  unknown: undefined,
  off: { config: { thresholdRatio: 0.8, headroomTokens: 65536, auto: false, modelPolicies: [] } },
};
const compaction = scenario in compactions ? compactions[scenario]
  : { config: { thresholdRatio: 0.8, headroomTokens: 65536, auto: true, modelPolicies: [] } };
const now = Date.now();
const jobs = [
  { id: 'bash-1', kind: 'bash', label: 'curl -H "Authorization: sk-live-0123456789abcdef" example.org', owner: 'thread', status: 'running', startedAt: now - 65000, progress: '3/10', output: { total: 0, earliest: 0 } },
  { id: 'bash-2', kind: 'bash', label: 'ls', owner: 'thread', status: 'completed', startedAt: now - 1000, output: { total: 0, earliest: 0 } },
  { id: 'bash-3', kind: 'bash', label: 'helper', owner: 'other', status: 'running', startedAt: now, output: { total: 0, earliest: 0 } },
  { id: 'bash-4', kind: 'bash', label: 'unowned', status: 'running', startedAt: now, output: { total: 0, earliest: 0 } },
];
const killed = [];
const registry = {
  list: (caller) => jobs.filter((job) => job.owner === undefined || job.owner === caller),
  kill: (id, caller) => {
    killed.push([id, caller]);
    return jobs.find((job) => job.id === id).status === 'running' ? 'requested' : 'already-finished';
  },
};
const session = { id: 'thread', header: { cwd: '/tmp' }, snapshotEvents: () => events };
const agent = { session };
const registered = new Map();
const listeners = new Map();
const ctx = {
  on: (name, fn) => listeners.set(name, fn),
  get: (name) => ({ compaction, jobs: registry })[name],
  effect: (fn, label) => (label === 'nipa-app-server.commands' ? fn() : undefined),
  inject: () => {},
  llm: {
    listProviders: () => [],
    listModels: async () => [],
    // The window the route's adapter declares now (none in 'unknown').
    resolveModelInfo: async () => ({
      ...(scenario === 'unknown' ? {} : { context: { contextWindow: scenario === 'fresh' ? 131072 : 262144 } }),
      defaultMaxTokens: 8192,
    }),
  },
  agents: { get: (id) => (id === 'thread' ? agent : undefined) },
  sessions: { get: (id) => (id === 'thread' ? session : undefined) },
  commands: { register: (definition) => { registered.set(definition.name, definition); return () => registered.delete(definition.name); } },
};
apply(ctx, { provider: 'nipaplay', model: 'm1', maxTokens: 32768 });
const run = (name, rawInput = '') => registered.get(name).handler({ agent, rawInput, attachments: [], signal: AbortSignal.timeout(1000) });
const out = {
  definitions: [...registered.values()].map(({ name, description, input }) => ({ name, description, hint: input?.hint ?? null })),
  watchesChanges: listeners.has('commands/change'),
};
if (scenario === 'jobs') {
  out.list = await run('jobs');
  out.kill = await run('jobs', ' kill bash-1');
  out.finished = await run('jobs', 'kill bash-2');
  out.other = await run('jobs', 'kill bash-3');
  out.usage = await run('jobs', 'stop bash-1');
  out.killed = killed;
  jobs.length = 0;
  out.none = await run('jobs');
} else {
  out.context = await run('context');
  out.usage = await run('context', 'now');
}
console.log(JSON.stringify(out));
'''
  ], environment: {
    'DSH_HOME': home.path,
    'NIPAPLAY_MODEL_API_KEY': 'sk-live-0123456789abcdef',
  });
  expect(result.exitCode, 0, reason: '${result.stderr}');
  return jsonDecode(result.stdout as String) as Map<String, Object?>;
}

String _text(Object? result) {
  final map = result as Map;
  expect(map['kind'], 'success', reason: '${map['text']}');
  return map['text'] as String;
}

void main() {
  final node = Process.runSync('node', ['--version']).exitCode == 0;

  test('/context and /jobs are registered on DSH\'s command plane', () async {
    final out = await _bridge('full');
    expect(out['definitions'], [
      {
        'name': 'context',
        'description': '本对话的上下文用量、容量、自动压缩触发点和压缩次数',
        'hint': null
      },
      {
        'name': 'jobs',
        'description': '本对话正在运行的后台任务；kill <id> 结束其中一个',
        'hint': '[kill <id>]'
      },
    ]);
    expect(out['watchesChanges'], isTrue);
    expect(out['usage'], {'kind': 'error', 'text': '用法：/context'});
  }, skip: !node);

  test(
      '/context: the latest request, the window and the trigger as DSH has them',
      () async {
    final text = _text((await _bridge('full'))['context']);
    // Prompt-side: input plus cache reads.
    expect(text, contains('- 最近一次请求：48,000 token，容量的 18%（2026-06-1'));
    expect(text, contains('服务商报告）'));
    expect(text, contains('- 上下文容量：262,144 token'));
    expect(
        text,
        contains('- 自动压缩触发点：163,840 token = '
            'min(262,144 × 0.8, 262,144 − 32,768 − 65,536)'));
    // A failed compaction is not one.
    expect(text, contains('- 已压缩：1 次，最近一次 2026-06-1'));
    expect(text, isNot(contains('下一次请求的上下文会比上面的数字小')));
  }, skip: !node);

  test('/context: a compaction after the latest request, an exact model policy',
      () async {
    final later = _text((await _bridge('later'))['context']);
    // The latest sample wins, from a settled attempt's stream too.
    expect(later, contains('- 最近一次请求：50,000 token'));
    expect(later, contains('下一次请求的上下文会比上面的数字小'));
    final policy = _text((await _bridge('policy'))['context']);
    expect(
        policy,
        contains('- 自动压缩触发点：131,072 token = '
            'min(262,144 × 0.5, 262,144 − 32,768 − 1,000)'));
  }, skip: !node);

  test('/context: before any request, and what is not known is said so',
      () async {
    final fresh = _text((await _bridge('fresh'))['context']);
    expect(fresh, contains('- 最近一次请求：未知'));
    // The route's capacity, from the adapter; the configured output cap.
    expect(fresh, contains('- 上下文容量：131,072 token'));
    expect(
        fresh,
        contains('- 自动压缩触发点：32,768 token = '
            'min(131,072 × 0.8, 131,072 − 32,768 − 65,536)'));
    expect(fresh, contains('- 已压缩：0 次'));

    final unknown = _text((await _bridge('unknown'))['context']);
    expect(unknown, contains('- 最近一次请求：1,000 token（'));
    expect(unknown, contains('- 上下文容量：未知'));
    expect(unknown, contains('- 自动压缩触发点：未知（压缩配置读不到）'));

    final off = _text((await _bridge('off'))['context']);
    expect(off, contains('- 自动压缩：已关闭，只在 /compact 时压缩'));

    // A request without its own output cap reserves the adapter's default.
    final uncapped = _text((await _bridge('uncapped'))['context']);
    expect(
        uncapped,
        contains('- 自动压缩触发点：188,416 token = '
            'min(262,144 × 0.8, 262,144 − 8,192 − 65,536)'));
  }, skip: !node);

  test('/jobs lists this conversation\'s running jobs and ends one', () async {
    final out = await _bridge('jobs');
    final list = _text(out['list']);
    expect(list, contains('本对话正在运行的后台任务（1）：'));
    expect(list, contains('- `bash-1` 运行中 · curl -H "Authorization: '));
    expect(list, contains('· 已运行 1 分 '));
    expect(list, contains('· 3/10'));
    expect(list, isNot(contains('sk-live-0123456789abcdef')));
    // Another conversation's, an unowned one, a finished one: not listed.
    expect(list, isNot(contains('bash-2')));
    expect(list, isNot(contains('bash-3')));
    expect(list, isNot(contains('bash-4')));
    expect(_text(out['kill']), '已请求结束 `bash-1`。');
    expect(_text(out['finished']), '`bash-2` 已经结束。');
    expect(out['other'], {'kind': 'error', 'text': '本对话没有这个后台任务：bash-3'});
    expect(
        out['usage'], {'kind': 'error', 'text': '用法：/jobs，或 /jobs kill <id>'});
    expect(out['killed'], [
      ['bash-1', 'thread'],
      ['bash-2', 'thread'],
    ]);
    expect(_text(out['none']), '本对话没有正在运行的后台任务。');
  }, skip: !node);
}
