@Timeout(Duration(minutes: 4))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/next/agent_endpoint.dart';
import 'package:nipaplay/next/chat/chat_host.dart';
import 'package:nipaplay/next/chat/dsh_runtime.dart';
import 'package:nipaplay/next/chat/handover.dart';
import 'package:nipaplay/next/settings/dsh_config_store.dart';
import 'package:nipaplay/next/chat/helpers.dart';
import 'package:nipaplay/next/chat/memory_stale.dart';
import 'package:nipaplay/next/chat/model_launch.dart';
import 'package:nipaplay/next/chat/session_store.dart';
import 'package:nipaplay/next/followups/service.dart';
import 'package:nipaplay/next/repository_location.dart';
import 'package:nipaplay/next/tasks/sqlite_job_store.dart';
import 'package:nipaplay/security/credential_vault.dart';
import 'package:nipaplay/security/secret_redactor.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Real DeepSeek Harness processes against a local Responses fixture. DSH and
/// Node are not part of the repository: set NIPAPLAY_DSH_NODE plus
/// NIPAPLAY_DSH_ROOT (or NIPAPLAY_DSH_BIN), or keep the experiment installs in
/// ~/.nipa-next/dsh or ~/.nipa-next/y15. Without them these tests skip.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final (runtime, missing) = _locateDsh();

  test('the Codex config of a lab profile becomes a DSH route with no secret in the overlay', () {
    final route = DshRoute.fromCodexConfig('''
model = "deepseek-v4.1-flash" # chosen in the lab
model_provider = "cpa"
model_reasoning_effort = "high"
[model_providers.cpa]
name = "CPA"
base_url = "https://relay.example/v1/"
wire_api = "responses"
experimental_bearer_token = "fixture-bearer"
request_max_retries = 2
[projects."/tmp/a.b"]
trust_level = "trusted"
''');
    expect(route.baseUrl, 'https://relay.example/v1');
    expect(route.model, 'deepseek-v4.1-flash');
    expect(route.key, 'fixture-bearer');
    expect(route.reasoningEffort, 'high');
    expect(route.maxRetries, 2);
    final patch = jsonEncode(dshPatch(
        route: route,
        plugins: Directory('/plugins'),
        personaPrefix: 'You are 梨花.',
        personaSuffix: '# In NipaPlay',
        harness: '/harness',
        version: 'x'));
    expect(patch, isNot(contains('fixture-bearer')));
    expect(patch, contains(DshRoute.keyVariable));
    final env = DshRoute.fromCodexConfig(
        'model = "m"\nmodel_provider = "p"\n[model_providers.p]\n'
        'base_url = "http://127.0.0.1:1/v1"\nenv_key = "P_KEY"\n',
        environment: {'P_KEY': 'from-env'});
    expect(env.key, 'from-env');
    expect(() => DshRoute.fromCodexConfig('model = "m"\nmodel_provider = "openai"\n'),
        throwsStateError);
  });

  group('which runtime is fixed', () {
    late Directory dir;
    setUp(() async => dir = await Directory.systemTemp.createTemp('fixed-'));
    tearDown(() => dir.delete(recursive: true));

    test('nothing fixed leaves it to settings; codex and a bare dsh name only the kind', () {
      final none = AgentRuntimeFixed.read({});
      expect((none.kind, none.dsh), (null, null));
      expect(AgentRuntimeFixed.read({'NIPAPLAY_AGENT_RUNTIME': 'codex'}).kind,
          AgentRuntimeKind.codex);
      final bare = AgentRuntimeFixed.read({'NIPAPLAY_AGENT_RUNTIME': 'dsh'});
      expect((bare.kind, bare.dsh), (AgentRuntimeKind.dsh, null));
      expect(DshRuntime.select({'NIPAPLAY_AGENT_RUNTIME': 'dsh'}), isNull);
      expect(() => AgentRuntimeFixed.read({'NIPAPLAY_AGENT_RUNTIME': 'pi'}),
          throwsStateError);
    });

    test('paths name an installation of your own, checked to exist', () {
      final node = File('${dir.path}/node')..writeAsStringSync('');
      final bin = File('${dir.path}/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js')
        ..createSync(recursive: true);
      File('${dir.path}/dsh/node_modules/@deepseek-ai/dsh/package.json')
          .writeAsStringSync('{"version":"3.1.4"}');
      final env = {
        'NIPAPLAY_AGENT_RUNTIME': 'dsh',
        'NIPAPLAY_DSH_NODE': node.path,
        'NIPAPLAY_DSH_ROOT': '${dir.path}/dsh',
      };
      final fixed = AgentRuntimeFixed.read(env);
      expect(fixed.dsh!.bin, bin.path);
      expect(fixed.dsh!.version, '3.1.4');
      expect(() => AgentRuntimeFixed.read({...env, 'NIPAPLAY_DSH_NODE': '${dir.path}/none'}),
          throwsStateError);
      expect(() => AgentRuntimeFixed.read({'NIPAPLAY_AGENT_RUNTIME': 'dsh', 'NIPAPLAY_DSH_NODE': node.path}),
          throwsStateError);
    });

    test("a lab profile's agent-runtime.json counts, and the environment wins over it", () async {
      File('${dir.path}/agent-runtime.json')
          .writeAsStringSync('{"runtime":"codex"}');
      expect(AgentRuntimeFixed.read({}, labRoot: dir).kind, AgentRuntimeKind.codex);
      expect((await AgentRuntimeFixed.readAsync({}, labRoot: dir)).kind,
          AgentRuntimeKind.codex);
      expect(
          AgentRuntimeFixed.read({'NIPAPLAY_AGENT_RUNTIME': 'dsh'}, labRoot: dir)
              .kind,
          AgentRuntimeKind.dsh);
      expect(
          (await AgentRuntimeFixed.readAsync(
                  {'NIPAPLAY_AGENT_RUNTIME': 'dsh'}, labRoot: dir))
              .kind,
          AgentRuntimeKind.dsh);
      expect(AgentRuntimeFixed.read({}, labRoot: Directory('${dir.path}/none')).kind,
          isNull);
      expect(
          (await AgentRuntimeFixed.readAsync({},
                  labRoot: Directory('${dir.path}/none')))
              .kind,
          isNull);
    });
  });

  test('wire switches a template brought reach the model entry, and only then', () {
    const plain = DshRoute(baseUrl: 'https://x/v1', model: 'm', key: 'k');
    final bare = ((plain.piAiConfig['providers'] as Map)[DshRoute.provider]
        as Map)['models'] as List;
    expect((bare.single as Map).containsKey('compat'), false);
    const route = DshRoute(
        baseUrl: 'https://x',
        model: 'm',
        key: 'k',
        api: 'openai-completions',
        reasoningEffort: 'high',
        compat: {'thinkingFormat': 'deepseek'});
    final entry = (((route.piAiConfig['providers'] as Map)[DshRoute.provider]
            as Map)['models'] as List)
        .single as Map;
    expect(entry['compat'], {'thinkingFormat': 'deepseek'});
    expect(route.withImageInput(true).compat, {'thinkingFormat': 'deepseek'});
    expect(jsonEncode(route.piAiConfig), isNot(contains('"k"')));
  });

  test('custom image input is sent unless explicitly disabled', () {
    const route = DshRoute(
        baseUrl: 'https://models.example/v1', model: 'm', key: 'k');
    List input(DshRoute value) =>
        ((((value.piAiConfig['providers'] as Map)[DshRoute.provider] as Map)
            ['models'] as List).single as Map)['input'] as List;
    expect(input(route), ['text', 'image']);
    expect(input(route.withImageInput(false)), ['text']);
    expect(input(route.withImageInput(true)), ['text', 'image']);
  });

  group('memory stale notifier', () {
    test('sends the first change at once and merges a burst into one more send', () async {
      var sent = 0;
      final notifier = MemoryStaleNotifier(() => sent++, window: const Duration(milliseconds: 120));
      addTearDown(notifier.close);
      notifier.changed();
      expect(sent, 1);
      for (var i = 0; i < 5; i++) {
        notifier.changed();
      }
      expect(sent, 1, reason: 'inside the window nothing more is sent yet');
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(sent, 2, reason: 'the burst became one send when the window ended');
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(sent, 2, reason: 'no change, no send');
      notifier.changed();
      expect(sent, 3, reason: 'a change after a quiet window is sent at once');
    });

    test('a closed notifier sends nothing, even for a change still waiting', () async {
      var sent = 0;
      final notifier = MemoryStaleNotifier(() => sent++, window: const Duration(milliseconds: 60));
      notifier.changed();
      notifier.changed();
      notifier.close();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      notifier.changed();
      expect(sent, 1);
    });

    test('a host that does not run DSH never sends a stale notice', () async {
      final host = ChatHost(
          endpoint: AgentEndpoint(
              harness: Harness([]),
              seed: {},
              appVersion: 'codex',
              credentialFile: File('${Directory.systemTemp.path}/unused-endpoint.json'),
              seedRepository: Directory('${Directory.systemTemp.path}/unused-seed'),
              port: 0),
          repository: Directory.systemTemp,
          memoryStaleWindow: const Duration(milliseconds: 10));
      host.memoryChanged();
      host.memoryChanged();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(host.available, isFalse);
      await host.close();
    });
  });

  group('DSH runtime', () {
    late _Fake fake;
    late _Lab lab;

    Future<void> open(List<_Rule> rules, {int maxRetries = 0, Directory? plugins}) async {
      fake = await _Fake.start(rules);
      addTearDown(fake.close);
      lab = await _Lab.open(runtime!, fake, maxRetries: maxRetries);
      lab.plugins = plugins;
      addTearDown(lab.close);
    }

    test('a turn runs as 梨花 with AGENTS.md and memory, history and names readable',
        () async {
      await open([_Rule(when: ['你好'], reasoning: '想一想', text: '你好，我是梨花。')]);
      final host = await lab.start();
      expect(host.launchEnvironment['NIPAPLAY_AGENT_RUNTIME'], 'dsh');
      expect(jsonEncode(host.launchEnvironment), isNot(contains(_key)));
      await host.getMainSession();
      final thread = host.mainThreadId!;
      expect((await host.readThread(thread))['turns'], isEmpty);
      final started = await host.startTurn('你好');
      final turnId = started['turn']['id'] as String;
      final ended = await lab.next((e) => e['method'] == 'turn/completed');
      expect(ended['params']['turn']['id'], turnId);
      expect(ended['params']['turn']['status'], 'completed');
      expect(lab.events.any((e) => e['method'] == 'item/agentMessage/delta'), isTrue);
      expect(lab.events.any((e) => e['method'] == 'item/reasoning/textDelta'), isTrue);

      final request = fake.requests.first;
      final input = request['input'] as List;
      final system = (input.first as Map)['content'] as String;
      expect((input.first as Map)['role'], 'system');
      expect(system, contains('You are 梨花, the assistant inside NipaPlay'));
      expect(system, isNot(contains('coding agent')));
      final context = jsonEncode(input.skip(1).toList());
      expect(context, contains('AGENTS_FIXTURE_MARKER'));
      expect(context, contains('PREFERENCE_MARKER'));
      expect(context, contains('INDEX_MARKER'));
      expect(context, contains('RECENT_FIXTURE for $thread'));
      final tools = [for (final tool in request['tools'] as List) tool['name']];
      expect(tools, containsAll([Platform.isWindows ? 'pwsh' : 'bash', 'read', 'read_image', 'write', 'web_fetch', 'subagent', 'subagent_fork',
          'send_message', 'interrupt_agent', 'list_agents', 'job_output', 'job_list', 'job_kill', 'todo_write']));
      // A question that holds the turn open keeps NipaPlay's facts out; she
      // asks with NipaPlay's choices card instead.
      for (final removed in ['edit', 'glob', 'grep', 'workflow', 'skill', 'exit_plan_mode', 'working_directory',
          'create_goal', 'get_goal', 'update_goal', 'ask_user_question']) {
        expect(tools, isNot(contains(removed)));
      }
      // The hook ran as the main conversation's shell would.
      final hook = jsonDecode((await File('${lab.repository.path}/hook-calls.jsonl').readAsLines()).first) as Map;
      expect(hook['chat'], host.sessionId);

      final history = await host.readThread(thread);
      final turn = (history['turns'] as List).single as Map;
      expect(turn['id'], turnId);
      expect([for (final item in turn['items'] as List) item['type']],
          ['userMessage', 'reasoning', 'agentMessage']);
      expect((turn['items'] as List).last['text'], '你好，我是梨花。');
      final sessions = await host.listSessions();
      expect((sessions['data'] as List).single['name'], 'NipaPlay 主会话');
      expect((sessions['data'] as List).single['preview'], '你好');
      final patch = await File('${lab.root.path}/dsh/nipa-patch.json').readAsString();
      expect(patch, isNot(contains(_key)));
      expect(jsonEncode(lab.events), isNot(contains(_key)));
    });

    test("a change in NipaPlay's 动态 rebuilds the memory block for the next request, and only then", () async {
      await open([]);
      final host = await lab.start();
      await host.getMainSession();
      final extra = File('${lab.repository.path}/recent-extra.txt');
      Future<int> hookCalls() async =>
          (await File('${lab.repository.path}/hook-calls.jsonl').readAsLines()).length;
      Future<void> turn(String text) async {
        lab.events.clear();
        await host.startTurn(text);
        await lab.next((e) => e['method'] == 'turn/completed');
      }

      await turn('FIRST_QX');
      expect(await hookCalls(), 1);
      expect(jsonEncode(fake.requests.last['input']), isNot(contains('ACTIVITY_MARKER_B')));

      // The facts changed, but nobody said so: the block is not rebuilt, and
      // turns after turns add no snapshot.
      await extra.writeAsString('ACTIVITY_MARKER_B');
      await turn('SECOND_QX');
      await turn('THIRD_QX');
      expect(await hookCalls(), 1);
      expect(jsonEncode(fake.requests.last['input']), isNot(contains('ACTIVITY_MARKER_B')));

      host.memoryChanged();
      await turn('FOURTH_QX');
      expect(await hookCalls(), 2);
      final updated = jsonEncode(fake.requests.last['input']);
      expect(updated, contains('ACTIVITY_MARKER_B'));
      expect(updated, contains('RECENT_FIXTURE for ${host.mainThreadId}'));
      // The rebuilt block is a new snapshot; the older one is not edited.
      expect('RECENT_FIXTURE'.allMatches(updated).length, 2);

      await turn('FIFTH_QX');
      expect(await hookCalls(), 2, reason: 'one notice rebuilds once');
      expect('RECENT_FIXTURE'.allMatches(jsonEncode(fake.requests.last['input'])).length, 2);
      final sources = [
        for (final line in await File('${lab.repository.path}/hook-calls.jsonl').readAsLines())
          (jsonDecode(line) as Map)['action']
      ];
      expect(sources, hasLength(2));
    });

    test(
        'what a tool prints of a secret never reaches the model, and a call '
        'naming the vault is refused (#1119)', () async {
      // Known to NipaPlay (read from its vault in this run), and the model
      // key DSH was started with.
      final secret = 'vault-${DateTime.now().microsecondsSinceEpoch}-0f9e';
      SecretRedactor.remember(const CredentialRef('fixture', 'leak'), secret);
      final vault = await Directory('${Directory.systemTemp.path}/'
              'nipa-vault-${DateTime.now().microsecondsSinceEpoch}')
          .create();
      addTearDown(() => vault.delete(recursive: true));
      await File('${vault.path}/x.json').writeAsString('VAULT_FILE_BODY');
      await open([
        _Rule(when: ['LEAK_QX'], unless: ['call_'], calls: [
          _bash('echo PRINTED=$secret KEY=$_key'),
          _bash('cat ${vault.path}/x.json'),
        ]),
        _Rule(when: ['LEAK_QX', 'call_'], text: 'Done.'),
      ]);
      lab.protectedPaths = [vault.path];
      final host = await lab.start();
      await host.getMainSession();
      await host.startTurn('LEAK_QX');
      await lab.next((e) => e['method'] == 'turn/completed');
      // What the tools returned, as the model is sent it (the calls
      // themselves are the fixture model's own words).
      String outputs() => jsonEncode([
            for (final item in fake.requests.last['input'] as List)
              if (item is Map && item['type'] == 'function_call_output') item
          ]);
      final sent = outputs();
      expect(sent, contains('PRINTED=[已隐去的凭据] KEY=[已隐去的凭据]'));
      expect(sent, isNot(contains(secret)));
      expect(sent, isNot(contains(_key)));
      expect(sent, contains('This path is NipaPlay\'s own'));
      expect(jsonEncode(fake.requests.last['input']),
          isNot(contains('VAULT_FILE_BODY')));
      // A secret learned while it runs is hidden from then on.
      final later = 'later-${DateTime.now().microsecondsSinceEpoch}-77aa';
      SecretRedactor.remember(const CredentialRef('fixture', 'later'), later);
      lab.events.clear();
      // The history already has calls: what follows this one is its output.
      fake.rules.insert(0, _Rule(when: ['AGAIN_QX'], unless: ['AGAIN='],
          calls: [_bash('echo AGAIN=$later')]));
      fake.rules.insert(1, _Rule(when: ['AGAIN='], text: 'Done.'));
      await host.startTurn('AGAIN_QX');
      await lab.next((e) => e['method'] == 'turn/completed');
      final again = outputs();
      expect(again, contains('AGAIN=[已隐去的凭据]'));
      expect(again, isNot(contains(later)));
    });

    test('a change during a turn reaches the block at the next turn, not at the next step', () async {
      await open([
        _Rule(when: ['MIDTURN_QX'], unless: ['call_'], calls: [_bash('sleep 2; echo waited')]),
        _Rule(when: ['MIDTURN_QX', 'call_'], text: 'Done.'),
      ]);
      final host = await lab.start();
      await host.getMainSession();
      final extra = File('${lab.repository.path}/recent-extra.txt');
      Future<int> hookCalls() async =>
          (await File('${lab.repository.path}/hook-calls.jsonl').readAsLines()).length;

      await host.startTurn('MIDTURN_QX');
      await lab.next((e) => e['method'] == 'item/started' && e['params']['item']['type'] == 'commandExecution');
      await extra.writeAsString('ACTIVITY_MARKER_C');
      host.memoryChanged();
      await lab.next((e) => e['method'] == 'turn/completed');
      expect(await hookCalls(), 1, reason: 'her own turn goes on with the block it began with');
      expect(jsonEncode(fake.requests.last['input']), isNot(contains('ACTIVITY_MARKER_C')));

      lab.events.clear();
      await host.startTurn('NEXT_QX');
      await lab.next((e) => e['method'] == 'turn/completed');
      expect(await hookCalls(), 2);
      expect(jsonEncode(fake.requests.last['input']), contains('ACTIVITY_MARKER_C'));
    });

    test('user config is effective and external edits reload next turn without losing history', () async {
      await open([_Rule(when: ['CONFIG_QX'], text: 'configured')]);
      lab.userConfig = true;
      final store = DshConfigStore(lab.root);
      await store.file.writeAsString(jsonEncode({
        'schema': 1,
        'model': {'input': ['text'], 'contextWindow': 131072, 'maxTokens': 4096},
        'provider': {'retryPolicy': {'maxRetries': 0}},
        'compaction': {'headroomTokens': 16384},
        'plugins': {'tool-web': {'config': {'fetch': false}}},
      }));
      final host = await lab.start();
      await host.getMainSession();
      await host.startTurn('CONFIG_QX first');
      await lab.next((e) => e['method'] == 'turn/completed');
      expect(fake.requests.last['max_output_tokens'], 4096);
      expect(fake.probes, 0, reason: 'explicit input declaration skips probing');
      final before = host.activeDshConfigFingerprint;
      final doc = jsonDecode(await store.file.readAsString()) as Map;
      doc['request'] = {'maxTokens': 2048};
      await store.file.writeAsString(jsonEncode(doc));
      lab.events.clear();
      await host.startTurn('CONFIG_QX second');
      await lab.next((e) => e['method'] == 'turn/completed');
      expect(fake.requests.last['max_output_tokens'], 2048);
      expect(jsonEncode(fake.requests.last['input']), contains('CONFIG_QX first'));
      expect(host.activeDshConfigFingerprint, isNot(before));
      final active = host.activeDshConfigFingerprint;
      await store.file.writeAsString('{broken');
      await expectLater(host.startTurn('blocked'), throwsFormatException);
      expect(host.available, true);
      expect(host.activeDshConfigFingerprint, active);
    });

    test("the model gets DSH's own prompt and tool descriptions, with 梨花 as its persona", () async {
      await open([_Rule(when: ['你好'], text: '好。')]);
      final host = await lab.start();
      await host.getMainSession();
      await host.startTurn('你好');
      await lab.next((e) => e['method'] == 'turn/completed');
      final request = fake.requests.first;
      final system = ((request['input'] as List).first as Map)['content'] as String;
      final prefix = File('assets/next/agent/dsh/persona-prefix.md').readAsStringSync().trim();
      final suffix = File('assets/next/agent/dsh/persona-suffix.md').readAsStringSync().trim();
      expect(system, startsWith('You are an AI agent powered by DeepSeek Harness.'));
      for (final part in prefix.split('{{model}}')) {
        expect(system, contains(part));
      }
      expect(system, isNot(contains('You are a coding agent')));
      expect(system, contains('Start independent delegations with `subagent`'),
          reason: "DSH's own tool guidance stays");
      expect(system.trim(), endsWith(suffix));
      final tools = {
        for (final tool in request['tools'] as List) tool['name'] as String: tool as Map,
      };
      expect(tools['subagent']!['description'], startsWith('Delegate a self-contained task to a subagent'));
    });

    test("a profile's Codex main conversation stays Codex's; DSH keeps its own", () async {
      await open([]);
      final sessions = SessionStore(lab.store.database);
      await sessions.select(lab.repository.path, 'codex-main-thread');
      final host = await lab.start();
      await host.getMainSession();
      expect(host.mainThreadId, isNot('codex-main-thread'));
      expect(await sessions.main(lab.repository.path), 'codex-main-thread');
      expect(await sessions.main('dsh:${lab.repository.path}'), host.mainThreadId);
    });

    test('steering reaches the running turn; interrupting stops it and clears the queue', () async {
      await open([
        _Rule(when: ['first'], unless: ['call_'], calls: [_bash('sleep 2; echo waited')]),
        _Rule(when: ['first', 'STEER_MARKER'], text: 'Saw it.'),
        _Rule(when: ['second'], calls: [_bash('sleep 30; echo never')]),
      ]);
      final host = await lab.start();
      await host.getMainSession();
      final thread = host.mainThreadId!;
      final first = (await host.startTurn('first'))['turn']['id'] as String;
      await lab.next((e) => e['method'] == 'item/started' && e['params']['item']['type'] == 'commandExecution');
      expect((await host.steer('STEER_MARKER'))['turnId'], first);
      final ended = await lab.next((e) => e['method'] == 'turn/completed');
      expect(ended['params']['turn']['id'], first);
      expect(ended['params']['turn']['status'], 'completed');
      final steered = fake.requests.indexWhere((r) => jsonEncode(r['input']).contains('STEER_MARKER'));
      expect(steered, 1, reason: 'the step after the command carries the steer');
      expect(jsonEncode(fake.requests[1]['input']), contains('waited'));

      lab.events.clear();
      final second = (await host.startTurn('second'))['turn']['id'] as String;
      await lab.next((e) => e['method'] == 'item/started' && e['params']['item']['type'] == 'commandExecution');
      final clock = Stopwatch()..start();
      await host.interrupt();
      final stopped = await lab.next((e) => e['method'] == 'turn/completed');
      expect(clock.elapsed, lessThan(const Duration(seconds: 5)));
      expect(stopped['params']['turn']['id'], second);
      expect(stopped['params']['turn']['status'], 'interrupted');
      expect(host.liveness.status, 'interrupted');
      final turns = (await host.readThread(thread))['turns'] as List;
      expect([for (final t in turns) t['status']], ['completed', 'interrupted']);
      final command = ((turns.first as Map)['items'] as List).firstWhere((i) => i['type'] == 'commandExecution') as Map;
      expect(command['exitCode'], 0);
      expect(command['aggregatedOutput'], contains('waited'));
    });

    test('/context and /jobs answer on DSH\'s command plane, never as a turn', () async {
      await open([
        _Rule(when: ['JOBS_QX'], unless: ['call_'], calls: [_bash('sleep 30; echo never')]),
        _Rule(when: ['JOBS_QX'], text: 'JOB_ENDED'),
      ]);
      final host = await lab.start();
      await host.getMainSession();
      final thread = host.mainThreadId!;
      final listed = (await host.dshCommands(thread))['commands'] as List;
      expect([for (final c in listed) c['name']], containsAll(['compact', 'context', 'jobs']));
      final fresh = await host.runDshCommand(thread, '/context');
      expect(fresh['kind'], 'success', reason: '${fresh['text']}');
      expect(fresh['text'], contains('- 最近一次请求：未知'));
      expect(fresh['text'], contains('- 已压缩：0 次'));

      await host.startTurn('JOBS_QX');
      await lab.next((e) => e['method'] == 'item/started' && e['params']['item']['type'] == 'commandExecution');
      var jobs = '';
      for (var i = 0; i < 50 && !jobs.contains('`bash-'); i++) {
        jobs = (await host.runDshCommand(thread, '/jobs'))['text'] as String;
        if (!jobs.contains('`bash-')) await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(jobs, contains('本对话正在运行的后台任务（1）'));
      final id = RegExp(r'`(bash-[0-9a-f]+)`').firstMatch(jobs)![1]!;
      expect((await host.runDshCommand(thread, '/jobs kill $id'))['text'], '已请求结束 `$id`。');
      final ended = await lab.next((e) => e['method'] == 'turn/completed');
      expect(ended['params']['turn']['status'], 'completed');
      expect((await host.runDshCommand(thread, '/jobs'))['text'], '本对话没有正在运行的后台任务。');
      final after = await host.runDshCommand(thread, '/context');
      expect(after['text'], matches(RegExp(r'- 最近一次请求：\d[\d,]* token')));
      expect(after['text'], contains('- 自动压缩触发点：'));
      // The lines and what they showed never reached the model.
      expect(fake.requests, hasLength(2));
      for (final request in fake.requests) {
        expect(jsonEncode(request['input']), isNot(contains('/context')));
        expect(jsonEncode(request['input']), isNot(contains('/jobs')));
      }
      expect([for (final t in (await host.readThread(thread))['turns'] as List) t['status']], ['completed']);
    });

    test('a restarted host resumes the thread with its history, memory and AGENTS.md', () async {
      await open([
        _Rule(when: ['TURN_ONE_QX'], unless: ['TURN_TWO_QX'], text: 'ANSWER_ONE'),
        _Rule(when: ['TURN_TWO_QX'], unless: ['TURN_THREE_QX'], text: 'ANSWER_TWO'),
        _Rule(when: ['TURN_THREE_QX'], text: 'ANSWER_THREE'),
      ]);
      var host = await lab.start();
      await host.getMainSession();
      final thread = host.mainThreadId!;
      await host.startTurn('TURN_ONE_QX');
      await lab.next((e) => e['method'] == 'turn/completed');
      await lab.stop();

      host = await lab.start();
      await host.getMainSession();
      expect(host.mainThreadId, thread);
      final history = await host.readThread(thread);
      expect((history['turns'] as List).single['items'].last['text'], 'ANSWER_ONE');
      await File('${lab.repository.path}/memory/preferences.md').writeAsString('PREFERENCE_MARKER_2\n');
      await host.startTurn('TURN_TWO_QX');
      await lab.next((e) => e['method'] == 'turn/completed');
      final resumed = jsonEncode(fake.requests.last['input']);
      expect(resumed, contains('ANSWER_ONE'));
      expect(resumed, contains('AGENTS_FIXTURE_MARKER'));
      expect(resumed, contains('PREFERENCE_MARKER_2'));

      await host.compactThread(thread);
      final afterCompaction = await host.readThread(thread, withProcess: false);
      final savedReplies = [
        for (final turn in afterCompaction['turns'] as List)
          for (final item in turn['items'] as List)
            if (item['type'] == 'agentMessage') item['text'],
      ];
      expect(savedReplies, containsAll(['ANSWER_ONE', 'ANSWER_TWO']),
          reason: 'model compaction must not remove readable conversation history');
      lab.events.clear();
      await host.startTurn('TURN_THREE_QX');
      await lab.next((e) => e['method'] == 'turn/completed');
      final compacted = jsonEncode(fake.requests.last['input']);
      expect(compacted, contains('PREFERENCE_MARKER_2'));
      expect(compacted, contains('RECENT_FIXTURE'));
      final sources = [
        for (final line in await File('${lab.repository.path}/hook-calls.jsonl').readAsLines())
          (jsonDecode(line) as Map)['action']
      ];
      expect(sources.length, greaterThanOrEqualTo(3), reason: 'start, resume, compaction');
    });

    test('DSH receives the user goal from an oversized latest turn', () async {
      await open([_Rule(when: ['AFTER_BIG_HANDOVER'], text: 'OK')]);
      await migrateHandover(lab.store.database);
      final host = await lab.start();
      final payload = HandoverPayload.build([
        ConversationTurn('big', 'completed', [
          ConversationTurn.message('user', 'KEEP_MY_GOAL'),
          ConversationTurn.message('assistant', '开头${'文' * 4200}结尾'),
        ]),
      ]);
      await host.receiveHandover(payload, () async {});
      await host.startTurn('AFTER_BIG_HANDOVER');
      final ended = await lab.next((e) => e['method'] == 'turn/completed');
      expect(ended['params']['turn']['status'], 'completed');
      final input = jsonEncode(fake.requests.last['input']);
      expect(input, contains('KEEP_MY_GOAL'));
      expect(input, contains('结尾'));
    });

    test('a conversation handed over to DSH still opens after its first turn and a restart', () async {
      await open([_Rule(when: ['AFTER_HANDOVER_QX'], text: 'ANSWER_AFTER_HANDOVER')]);
      await migrateHandover(lab.store.database);
      var host = await lab.start();
      final payload = HandoverPayload.build([
        ConversationTurn('before', 'completed', [
          ConversationTurn.message('user', 'BEFORE_HANDOVER_QX'),
          ConversationTurn.message('assistant', 'ANSWER_BEFORE_HANDOVER'),
        ]),
      ]);
      await host.receiveHandover(payload, () async {});
      final thread = host.mainThreadId!;
      await host.startTurn('AFTER_HANDOVER_QX');
      final ended = await lab.next((e) => e['method'] == 'turn/completed');
      expect(ended['params']['turn']['status'], 'completed');
      // The model was given the conversation it continues, after its own
      // system prompt.
      final input = fake.requests.last['input'] as List;
      expect((input.first as Map)['role'], 'system');
      expect(jsonEncode(input), contains('ANSWER_BEFORE_HANDOVER'));
      await lab.stop();

      host = await lab.start();
      await host.getMainSession();
      expect(host.mainThreadId, thread);
      final replies = [
        for (final turn in (await host.readThread(thread, withProcess: false))['turns'] as List)
          for (final item in turn['items'] as List)
            if (item['type'] == 'agentMessage') item['text'],
      ];
      expect(replies, containsAll(['ANSWER_BEFORE_HANDOVER', 'ANSWER_AFTER_HANDOVER']));
    });

    test('a conversation an earlier build handed over without the system head opens again', () async {
      await open([
        _Rule(when: ['AFTER_HANDOVER_QX'], unless: ['LATER_QX'], text: 'ANSWER_AFTER_HANDOVER'),
        _Rule(when: ['LATER_QX'], text: 'ANSWER_LATER'),
      ]);
      await migrateHandover(lab.store.database);
      // The handover of an earlier build: the history without the head.
      final earlier = await Directory('${lab.dir.path}/earlier-dsh').create();
      for (final file in Directory('assets/next/agent/dsh').listSync().whereType<File>()) {
        await file.copy('${earlier.path}/${file.uri.pathSegments.last}');
      }
      final script = File('${earlier.path}/nipa-handover.mjs');
      const head = 'for (const [type, data, intent] of systemHead()) session.append(type, data, intent);';
      final source = await script.readAsString();
      expect(source, contains(head));
      await script.writeAsString(source.replaceFirst(head, '').replaceFirst('step = 1;', ''));
      lab.plugins = earlier;
      var host = await lab.start();
      await host.receiveHandover(HandoverPayload.build([
        ConversationTurn('before', 'completed', [
          ConversationTurn.message('user', 'BEFORE_HANDOVER_QX'),
          ConversationTurn.message('assistant', 'ANSWER_BEFORE_HANDOVER'),
        ]),
      ]), () async {});
      final thread = host.mainThreadId!;
      await host.startTurn('AFTER_HANDOVER_QX');
      await lab.next((e) => e['method'] == 'turn/completed');
      await lab.stop();

      lab.plugins = null;
      for (var restart = 0; restart < 2; restart++) {
        host = await lab.start();
        // Read first, as another device reading this one does; then resumed.
        await host.readThread(thread, withProcess: false);
        await host.getMainSession();
        expect(host.mainThreadId, thread);
        final replies = [
          for (final turn in (await host.readThread(thread, withProcess: false))['turns'] as List)
            for (final item in turn['items'] as List)
              if (item['type'] == 'agentMessage') item['text'],
        ];
        expect(replies, containsAll(['ANSWER_BEFORE_HANDOVER', 'ANSWER_AFTER_HANDOVER']));
        if (restart == 0) {
          await host.startTurn('LATER_QX');
          final ended = await lab.next((e) => e['method'] == 'turn/completed');
          expect(ended['params']['turn']['status'], 'completed');
          expect(jsonEncode(fake.requests.last['input']), contains('ANSWER_BEFORE_HANDOVER'));
        } else {
          expect(replies, contains('ANSWER_LATER'));
        }
        await lab.stop();
      }
    });

    test('a DSH subagent is a native helper task, uses its own origin and returns through DSH', () async {
      await open([
        _Rule(when: ['CHILD_TASK do it'], unless: ['started subagent', 'CHILDCHAT'],
            calls: [_bash(r'echo CHILDCHAT=$NIPAPLAY_CHAT; sleep 1')]),
        _Rule(when: ['CHILD_TASK do it', 'CHILDCHAT'], unless: ['started subagent'], text: 'CHILD_RESULT finished'),
        _Rule(when: ['请找帮手'], unless: ['started subagent'],
            calls: [{'name': 'subagent', 'args': {'description': 'child job', 'prompt': 'CHILD_TASK do it'}}]),
        _Rule(when: ['started subagent'], unless: ['CHILD_RESULT'], text: 'Parent waiting.'),
        _Rule(when: ['CHILD_RESULT'], text: 'Parent got result.'),
      ]);
      final host = await lab.start();
      await host.getMainSession();
      final parent = host.mainThreadId!;
      await lab.attachFollowups(host);
      await host.startTurn('请找帮手');
      final spawned = await lab.next((e) => e['method'] == 'item/completed' &&
          e['params']['item']['type'] == 'collabAgentToolCall' && e['params']['item']['tool'] == 'spawnAgent');
      final child = (spawned['params']['item']['receiverThreadIds'] as List).single as String;
      expect(host.threadOrigins[child], 'codex_native:$child');

      final job = await lab.until(() async => (await lab.engine.list(type: 'agent.helper'))
          .where((job) => job.input['threadId'] == child)
          .firstOrNull, what: 'helper job');
      expect(job.input['source'], 'codexNative');
      expect(job.input['parentThreadId'], parent);
      expect(job.title, 'child job', reason: 'named by what the helper is for');

      final command = await lab.next((e) => e['method'] == 'item/completed' &&
          e['params']['threadId'] == child && e['params']['item']['type'] == 'commandExecution');
      expect(command['params']['item']['aggregatedOutput'], contains('CHILDCHAT=native-$child'));

      await lab.next((e) => e['method'] == 'item/completed' && e['params']['item']['text'] == 'Parent got result.');
      final wait = lab.events.firstWhere((e) => e['method'] == 'item/completed' && e['params']['item']['tool'] == 'wait');
      expect(wait['params']['threadId'], parent);
      expect(wait['params']['item']['agentsStates'][child]['message'], 'CHILD_RESULT finished');
      final parentWoke = lab.events.indexWhere((e) => e['method'] == 'turn/started' &&
          e['params']['threadId'] == parent && e['params']['turn']['id'] == wait['params']['turnId']);
      final childEnd = lab.events.indexWhere((e) => e['method'] == 'turn/completed' && e['params']['threadId'] == child);
      expect(childEnd, greaterThan(parentWoke),
          reason: 'DSH hands the result over before the child is reported done');

      final finished = await lab.until(() async {
        final current = await lab.engine.get(job.jobId);
        return current.state.isTerminal ? current : null;
      }, what: 'helper job terminal');
      expect(finished.state, JobState.succeeded);
      expect(finished.receipt!.details['summary'], 'CHILD_RESULT finished');
      final row = await lab.until(() async {
        await lab.followups.sweep();
        final rows = await lab.followups.list();
        return rows.where((r) => (r['condition'] as Map)['jobId'] == job.jobId && r['state'] == 'cancelled').firstOrNull;
      }, what: 'helper followup consumed');
      expect(row['consumedBy'], isNotNull);
      await lab.followups.sweep();
      await Future<void>.delayed(const Duration(seconds: 1));
      final turns = (await host.readThread(parent))['turns'] as List;
      expect(turns, hasLength(2), reason: 'DSH delivered the result; no NipaPlay followup turn');
      final children = await host.listThreads(sourceKinds: ['subAgentThreadSpawn']);
      expect([for (final t in children['data'] as List) t['id']], [child]);
      expect((children['data'] as List).single['parentThreadId'], parent);
      final mine = await host.listSessions();
      expect([for (final t in mine['data'] as List) t['id']], [parent]);
    });

    test("a host-dispatched helper thread runs its shell as that helper", () async {
      await open([
        _Rule(when: ['HELPER_WORK'], unless: ['call_'], calls: [_bash(r'echo HELPERCHAT=$NIPAPLAY_CHAT')]),
        _Rule(when: ['HELPER_WORK', 'call_'], text: 'helper done'),
      ]);
      final host = await lab.start();
      await host.getMainSession();
      final helper = await host.helperThread('job-fixture', '补齐弹幕');
      expect(helper, isNot(host.mainThreadId));
      await host.startThreadTurn(helper, '[NipaPlay helper job-fixture]\nHELPER_WORK');
      final command = await lab.next((e) => e['method'] == 'item/completed' &&
          e['params']['threadId'] == helper && e['params']['item']['type'] == 'commandExecution');
      expect(command['params']['item']['aggregatedOutput'], contains('HELPERCHAT=helper-job-fixture'));
      await lab.next((e) => e['method'] == 'turn/completed' && e['params']['threadId'] == helper);
      expect(host.originFor(helper), 'harness_cli:helper:job-fixture');
      final named = (await host.listThreads())['data'] as List;
      expect(named.firstWhere((t) => t['id'] == helper)['name'], '补齐弹幕');
    });

    test('task.cancel stops a running DSH subagent', () async {
      await open([
        _Rule(when: ['CHILD_TASK long'], unless: ['started subagent'], calls: [_bash('sleep 30')]),
        _Rule(when: ['请找帮手'], unless: ['started subagent'],
            calls: [{'name': 'subagent', 'args': {'description': 'long job', 'prompt': 'CHILD_TASK long'}}]),
        _Rule(when: ['started subagent'], unless: ['Background subagent'], text: 'Parent waiting.'),
        _Rule(when: ['Background subagent'], text: 'Parent heard.', once: false),
      ]);
      final host = await lab.start();
      await host.getMainSession();
      await lab.attachFollowups(host);
      await host.startTurn('请找帮手');
      final running = await lab.next((e) => e['method'] == 'item/started' &&
          e['params']['item']['type'] == 'commandExecution');
      final child = running['params']['threadId'] as String;
      final job = await lab.until(() async => (await lab.engine.list(type: 'agent.helper'))
          .where((job) => job.input['threadId'] == child && job.state == JobState.running)
          .firstOrNull);
      await lab.engine.cancel(job.jobId);
      final stopped = await lab.next((e) => e['method'] == 'turn/completed' && e['params']['threadId'] == child);
      expect(stopped['params']['turn']['status'], 'interrupted');
      final cancelled = await lab.until(() async {
        final current = await lab.engine.get(job.jobId);
        return current.state.isTerminal ? current : null;
      });
      expect(cancelled.state, JobState.cancelled);
      final heard = await lab.next((e) => e['method'] == 'item/completed' && e['params']['item']['tool'] == 'wait');
      expect(heard['params']['item']['agentsStates'][child]['status'], 'interrupted');
    });

    List<_Rule> followupRules() => [
          _Rule(when: ['first'], unless: ['call_'], calls: [_bash('sleep 3; echo waited')]),
          _Rule(when: ['FACT_SEEN'], text: 'Saw the fact.'),
          _Rule(when: ['first', 'call_'], text: 'Done without it.'),
        ];

    Future<void> registerFact(Followups followups, String thread, String id) async {
      await followups.register({
        'when': {'event': 'library.file_added', 'objectId': '/fixture/$id.mp4'},
        'threadId': thread,
        'instruction': 'FACT_SEEN $id',
      }, Invocation(origin: 'harness_cli', id: id));
      await followups.hookEvent('library.file_added', '/fixture/$id.mp4',
          {'event': 'library.file_added', 'objectId': '/fixture/$id.mp4'});
    }

    test('a followup that arrives during a running turn is read at its next step, not sent again', () async {
      await open(followupRules());
      final host = await lab.start();
      await host.getMainSession();
      final thread = host.mainThreadId!;
      await lab.attachFollowups(host);
      final first = (await host.startTurn('first'))['turn']['id'] as String;
      await lab.next((e) => e['method'] == 'item/started' && e['params']['item']['type'] == 'commandExecution');
      await registerFact(lab.followups, thread, 'steered');
      await lab.followups.sweep();
      final started = (await lab.followups.list()).single;
      expect(started['state'], 'started', reason: 'taken into the running turn without waiting for it');
      expect(started['turnId'], first);
      final ended = await lab.next((e) => e['method'] == 'turn/completed');
      expect(ended['params']['turn']['id'], first);
      final seen = fake.requests.indexWhere((r) => jsonEncode(r['input']).contains('FACT_SEEN steered'));
      expect(seen, 1, reason: 'the step after the command carries the followup text');
      expect(jsonEncode(fake.requests[seen]['input']), contains('[NipaPlay followup ${started['id']}]'));
      final done = await lab.until(() async {
        await lab.followups.sweep();
        final row = (await lab.followups.list()).single;
        return row['state'] == 'completed' ? row : null;
      }, what: 'followup completed by the turn that took it');
      expect(done['turnId'], first);
      await lab.followups.sweep();
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(((await host.readThread(thread))['turns'] as List), hasLength(1),
          reason: 'no new turn is opened for what the running turn already read');
      expect(fake.requests.where((r) => jsonEncode(r['input']).contains('FACT_SEEN steered')), isNotEmpty);
      expect(lab.events.where((e) => e['method'] == 'turn/started'), hasLength(1));
    });

    test('an asynchronous inbox answer reaches the running DSH turn once', () async {
      await open(followupRules());
      final host = await lab.start();
      await host.getMainSession();
      final thread = host.mainThreadId!;
      await lab.attachFollowups(host);
      final first = (await host.startTurn('first'))['turn']['id'] as String;
      await lab.next((e) => e['method'] == 'item/started' && e['params']['item']['type'] == 'commandExecution');
      final question = await lab.followups.publishInbox({
        'requestId': 'disk', 'title': '目录', 'body': '整理文件吗？'
      }, Invocation(origin: host.originFor(thread)), question: true);
      expect(question['state'], 'pending');
      expect(host.busyFor(thread), true);
      await lab.followups.answerInbox(question['id'] as String, 'FACT_SEEN inbox-answer', Invocation(origin: 'gui'));
      await lab.followups.sweep();
      final delivery = (await lab.followups.list()).single;
      expect(delivery['turnId'], first);
      expect(delivery['state'], 'started');
      await lab.next((e) => e['method'] == 'turn/completed');
      expect(fake.requests.indexWhere((r) => jsonEncode(r['input']).contains('FACT_SEEN inbox-answer')), 1);
      await lab.followups.sweep();
      expect(lab.events.where((e) => e['method'] == 'turn/started'), hasLength(1));
    });

    test('a followup the runner refuses to steer waits for the turn to end and is sent then', () async {
      await open(followupRules());
      final host = await lab.start();
      await host.getMainSession();
      final thread = host.mainThreadId!;
      await lab.attachFollowups(host);
      final first = (await host.startTurn('first'))['turn']['id'] as String;
      await lab.next((e) => e['method'] == 'item/started' && e['params']['item']['type'] == 'commandExecution');
      // The host's idea of the running turn is stale, as when the turn just ended.
      host.livenessFor(thread).turnId = 'turn-that-ended';
      await registerFact(lab.followups, thread, 'refused');
      await lab.followups.sweep();
      final pending = (await lab.followups.list()).single;
      expect(pending['state'], 'ready');
      expect(pending['turnId'], isNull);
      expect(pending['reason'], contains('active turn'));
      expect(fake.requests.where((r) => jsonEncode(r['input']).contains('FACT_SEEN refused')), isEmpty);
      await lab.next((e) => e['method'] == 'turn/completed' && e['params']['turn']['id'] == first);
      final done = await lab.until(() async {
        await lab.followups.sweep();
        final row = (await lab.followups.list()).single;
        return row['state'] == 'completed' ? row : null;
      }, what: 'followup sent as its own turn');
      expect(done['turnId'], isNot(first));
      expect(((await host.readThread(thread))['turns'] as List), hasLength(2));
      expect(fake.requests.where((r) => jsonEncode(r['input']).contains('FACT_SEEN refused')), isNotEmpty);
    });

    test('a followup put into a turn that is interrupted before reading it is delivered again', () async {
      await open(followupRules());
      final host = await lab.start();
      await host.getMainSession();
      final thread = host.mainThreadId!;
      await lab.attachFollowups(host);
      final first = (await host.startTurn('first'))['turn']['id'] as String;
      await lab.next((e) => e['method'] == 'item/started' && e['params']['item']['type'] == 'commandExecution');
      await registerFact(lab.followups, thread, 'dropped');
      await lab.followups.sweep();
      expect((await lab.followups.list()).single['turnId'], first);
      // An interrupt clears what was waiting for the next step.
      await host.interrupt(onThread: thread);
      await lab.next((e) => e['method'] == 'turn/completed' && e['params']['turn']['id'] == first);
      final done = await lab.until(() async {
        await lab.followups.sweep();
        final row = (await lab.followups.list()).single;
        return row['state'] == 'completed' ? row : null;
      }, what: 'unread followup delivered again');
      expect(done['turnId'], isNot(first));
      expect(fake.requests.where((r) => jsonEncode(r['input']).contains('FACT_SEEN dropped')), isNotEmpty);
    });

    test('a followup that arrives while the conversation is idle opens its own turn', () async {
      await open(followupRules());
      final host = await lab.start();
      await host.getMainSession();
      final thread = host.mainThreadId!;
      await lab.attachFollowups(host);
      await registerFact(lab.followups, thread, 'idle');
      final done = await lab.until(() async {
        await lab.followups.sweep();
        final row = (await lab.followups.list()).single;
        return row['state'] == 'completed' ? row : null;
      }, what: 'idle followup completed');
      final turns = (await host.readThread(thread))['turns'] as List;
      expect(turns, hasLength(1));
      expect(done['turnId'], (turns.single as Map)['id']);
    });

    test('a provider 429 fails the turn and the followup is redelivered later', () async {
      await open([_Rule(when: ['Inspect these facts'], status: 429, once: false)]);
      final host = await lab.start();
      await host.getMainSession();
      final thread = host.mainThreadId!;
      lab.followups.start();
      await lab.followups.register({
        'when': {'event': 'library.file_added', 'objectId': '/fixture/video.mp4'},
        'threadId': thread,
        'instruction': 'Inspect these facts and reply OK.',
      }, Invocation(origin: 'harness_cli', id: 'dsh-429'));
      await lab.followups.hookEvent('library.file_added', '/fixture/video.mp4',
          {'event': 'library.file_added', 'objectId': '/fixture/video.mp4'});
      await lab.followups.attach(host);
      final ended = await lab.next((e) => e['method'] == 'turn/completed');
      expect(ended['params']['turn']['status'], 'failed');
      expect(jsonEncode(ended['params']['turn']['error']), contains('429'));
      final retry = await lab.until(() async {
        await lab.followups.sweep();
        final row = (await lab.followups.list()).single;
        return row['state'] == 'ready' && row['attempts'] == 1 ? row : null;
      });
      expect(retry['turnStatus'], 'failed');
      expect(retry['failedTurns'], [ended['params']['turn']['id']]);
      expect(retry['turnId'], isNull);
      expect(DateTime.parse(retry['retryAt'] as String).isAfter(DateTime.now().toUtc()), isTrue);
      final history = ((await host.readThread(thread))['turns'] as List).single as Map;
      expect(history['status'], 'failed');
      expect(jsonEncode(history['error']), contains('429'));
      // One reminder on this device, about that followup, in the turn's words.
      final reminders = (await lab.until(() async {
        final items = (await lab.followups.inboxList())['items'] as List;
        return items.isEmpty ? null : items;
      }));
      expect(reminders, hasLength(1));
      final reminder = reminders.single as Map;
      expect(reminder['severity'], 'error');
      expect(reminder['title'], endsWith('投递失败'));
      expect((reminder['request'] as Map)['followupId'], retry['id']);
      expect(reminder['body'], contains('429'));
      expect((reminder['target'] as Map)['threadId'], thread);
    });

    test("a failed turn is one reminder here; liveness repeating it adds none, and closed it stays closed", () async {
      await open([_Rule(when: ['OWN_TURN_FAILS_QX'], status: 429, once: false)]);
      final host = await lab.start();
      await lab.attachFollowups(host);
      await host.getMainSession();
      final thread = host.mainThreadId!;
      await host.startTurn('OWN_TURN_FAILS_QX');
      final ended = await lab.next((e) => e['method'] == 'turn/completed');
      expect(ended['params']['turn']['status'], 'failed');
      final reminder = (await lab.until(() async {
        final items = (await lab.followups.inboxList())['items'] as List;
        return items.isEmpty ? null : items.single as Map;
      }));
      expect(reminder['title'], '梨花运行失败');
      expect((reminder['request'] as Map).containsKey('followupId'), isFalse);
      expect(reminder['body'], contains('429'));
      expect((reminder['target'] as Map)['threadId'], thread);
      // The host repeats the failed turn in its liveness every second.
      await Future<void>.delayed(const Duration(milliseconds: 2500));
      expect((await lab.followups.inboxList())['items'], hasLength(1));
      await lab.followups.dismissInbox(reminder['id'] as String);
      await Future<void>.delayed(const Duration(milliseconds: 2500));
      expect((await lab.followups.inboxList())['items'], isEmpty);
      final all = (await lab.followups.inboxList(includeResolved: true))['items'] as List;
      expect(all, hasLength(1));
      expect((all.single as Map)['state'], 'read');
    });
  }, skip: missing);
}

const _key = 'dsh-fixture-bearer-7f3c';

/// The shell tool of the platform: DSH offers `bash` on macOS and Linux and
/// `pwsh` on Windows, where an environment variable reads `$env:NAME`.
Map<String, Object?> _bash(String command) => {
      'name': Platform.isWindows ? 'pwsh' : 'bash',
      'args': {
        'description': 'fixture',
        'command': Platform.isWindows
            ? command.replaceAll(r'$NIPAPLAY_CHAT', r'$env:NIPAPLAY_CHAT')
            : command
      }
    };

(DshRuntime?, String?) _locateDsh() {
  final home = Platform.environment['HOME'] ?? '';
  final candidates = <Map<String, String>>[
    Platform.environment,
    for (final base in ['$home/.nipa-next/dsh', '$home/.nipa-next/y15'])
      {
        'NIPAPLAY_AGENT_RUNTIME': 'dsh',
        'NIPAPLAY_DSH_NODE': '$base/node-install/node_modules/node/bin/node',
        'NIPAPLAY_DSH_ROOT': '$base/dsh-install',
      },
  ];
  for (final environment in candidates) {
    if (environment['NIPAPLAY_DSH_NODE'] == null) continue;
    try {
      final runtime = DshRuntime.select({...environment, 'NIPAPLAY_AGENT_RUNTIME': 'dsh'});
      if (runtime != null) return (runtime, null);
    } on StateError {
      continue;
    }
  }
  return (null, 'DeepSeek Harness and Node 24 are not installed on this machine '
      '(set NIPAPLAY_DSH_NODE and NIPAPLAY_DSH_ROOT).');
}

final class _Rule {
  _Rule({this.when = const [], this.unless = const [], this.once = true, this.text, this.reasoning,
      this.calls = const [], this.status});
  final List<String> when, unless;
  final bool once;
  final String? text, reasoning;
  final List<Map<String, Object?>> calls;
  final int? status;
  bool used = false;
}

/// An OpenAI Responses endpoint that answers by rule from the request input.
final class _Fake {
  _Fake(this.server, this.rules);
  final HttpServer server;
  final List<_Rule> rules;
  final requests = <Map<String, Object?>>[];
  var probes = 0;
  int get port => server.port;

  static Future<_Fake> start(List<_Rule> rules) async {
    final fake = _Fake(await HttpServer.bind(InternetAddress.loopbackIPv4, 0), rules);
    fake.server.listen(fake._handle);
    return fake;
  }

  Future<void> close() => server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    if (request.method != 'POST' || !request.uri.path.endsWith('/responses')) {
      request.response.statusCode = 404;
      await request.response.close();
      return;
    }
    final body = jsonDecode(await utf8.decodeStream(request)) as Map<String, Object?>;
    if (jsonEncode(body).contains('What colour is this image?')) {
      // NipaPlay's image-input probe at launch, not a turn.
      probes++;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'output': [
          {
            'content': [
              {'type': 'output_text', 'text': 'Red'}
            ]
          }
        ]
      }));
      await request.response.close();
      return;
    }
    final n = requests.length;
    requests.add(body);
    final blob = jsonEncode(body['input']);
    final rule = rules.where((r) => !r.used && r.when.every(blob.contains) && !r.unless.any(blob.contains)).firstOrNull;
    if (rule != null && rule.once) rule.used = true;
    final response = request.response;
    if (rule?.status case final status?) {
      response.statusCode = status;
      response.headers.contentType = ContentType.json;
      response.add(utf8.encode(jsonEncode({'error': {'message': 'fixture $status', 'type': 'rate_limit_error'}})));
      await response.close();
      return;
    }
    response.headers.set('content-type', 'text/event-stream');
    void send(String type, Map<String, Object?> data) => response
        .add(utf8.encode('event: $type\ndata: ${jsonEncode({'type': type, ...data})}\n\n'));
    final created = {'id': 'resp_$n', 'object': 'response', 'status': 'in_progress', 'model': 'fixture-model', 'output': []};
    send('response.created', {'response': created});
    final output = <Map<String, Object?>>[];
    void add(Map<String, Object?> item) {
      final index = output.length;
      send('response.output_item.added', {'output_index': index, 'item': item});
      output.add(item);
    }
    if (rule?.reasoning case final thought?) {
      final item = {'type': 'reasoning', 'id': 'rs_$n', 'summary': <Object>[]};
      add(item);
      final index = output.length - 1;
      send('response.reasoning_summary_part.added', {'item_id': 'rs_$n', 'output_index': index, 'summary_index': 0, 'part': {'type': 'summary_text', 'text': ''}});
      send('response.reasoning_summary_text.delta', {'item_id': 'rs_$n', 'output_index': index, 'summary_index': 0, 'delta': thought});
      send('response.reasoning_summary_text.done', {'item_id': 'rs_$n', 'output_index': index, 'summary_index': 0, 'text': thought});
      output[index] = {...item, 'summary': [{'type': 'summary_text', 'text': thought}]};
      send('response.output_item.done', {'output_index': index, 'item': output[index]});
    }
    final text = rule == null ? 'OK' : rule.text;
    if (text != null) {
      final done = {'type': 'message', 'id': 'msg_$n', 'role': 'assistant', 'status': 'completed',
        'content': [{'type': 'output_text', 'text': text, 'annotations': <Object>[]}]};
      add({...done, 'content': <Object>[], 'status': 'in_progress'});
      final index = output.length - 1;
      send('response.content_part.added', {'item_id': 'msg_$n', 'output_index': index, 'content_index': 0, 'part': {'type': 'output_text', 'text': '', 'annotations': <Object>[]}});
      final half = text.length ~/ 2;
      for (final delta in [text.substring(0, half), text.substring(half)]) {
        send('response.output_text.delta', {'item_id': 'msg_$n', 'output_index': index, 'content_index': 0, 'delta': delta});
      }
      send('response.output_text.done', {'item_id': 'msg_$n', 'output_index': index, 'content_index': 0, 'text': text});
      output[index] = done;
      send('response.output_item.done', {'output_index': index, 'item': done});
    }
    for (final (k, call) in (rule?.calls ?? const <Map<String, Object?>>[]).indexed) {
      final item = {'type': 'function_call', 'id': 'fc_${n}_$k', 'call_id': 'call_${n}_$k', 'name': call['name'],
        'arguments': jsonEncode(call['args']), 'status': 'completed'};
      add({...item, 'arguments': '', 'status': 'in_progress'});
      final index = output.length - 1;
      send('response.function_call_arguments.delta', {'item_id': item['id'], 'output_index': index, 'delta': item['arguments']});
      send('response.function_call_arguments.done', {'item_id': item['id'], 'output_index': index, 'arguments': item['arguments']});
      output[index] = item;
      send('response.output_item.done', {'output_index': index, 'item': item});
    }
    send('response.completed', {
      'response': {...created, 'status': 'completed', 'output': output,
        'usage': {'input_tokens': 10, 'output_tokens': 2, 'total_tokens': 12}}
    });
    await response.close();
  }
}

final class _Location implements RepositoryLocation {
  _Location(this.path);
  @override
  final String path;
  @override
  Future<void> get ready async {}
}

/// A disposable lab profile: harness repository, Next data, Codex-style model
/// configuration pointing at the fixture, and NipaPlay's task services.
final class _Lab {
  _Lab(this.runtime, this.dir);
  final DshRuntime runtime;
  final Directory dir;
  late final Directory root, repository;
  late final SqliteJobStore store;
  late final TaskEngine engine;
  late final Followups followups;
  late final Helpers helpers;
  late final AgentEndpoint endpoint;
  ChatHost? host;
  Directory? plugins;
  bool userConfig = false;
  List<String> protectedPaths = const [];
  StreamSubscription<ChatMessage>? _subscription;
  final events = <ChatMessage>[];
  HttpOverrides? _overrides;

  static Future<_Lab> open(DshRuntime runtime, _Fake fake, {int maxRetries = 0}) async {
    final lab = _Lab(runtime, await Directory.systemTemp.createTemp('dsh-runtime-'));
    lab._overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    lab.root = await Directory('${lab.dir.path}/next').create();
    lab.repository = await Directory('${lab.dir.path}/harness').create();
    final git = await Process.run('git', ['init', '--quiet', '--template=', '--initial-branch=main'],
        workingDirectory: lab.repository.path);
    expect(git.exitCode, 0, reason: git.stderr.toString());
    await File('${lab.repository.path}/AGENTS.md').writeAsString('# Harness fixture\n\nAGENTS_FIXTURE_MARKER\n');
    await Directory('${lab.repository.path}/memory').create();
    await File('${lab.repository.path}/memory/preferences.md').writeAsString('PREFERENCE_MARKER\n');
    await File('${lab.repository.path}/memory/MEMORY.md').writeAsString('INDEX_MARKER\n');
    await Directory('${lab.repository.path}/hooks').create();
    await File('assets/next/harness/hooks/session_start.py').copy('${lab.repository.path}/hooks/session_start.py');
    // The seed hook loads ./nipa for memory.context; this one answers offline.
    await File('${lab.repository.path}/nipa').writeAsString(r'''#!/usr/bin/env python3
import json, os
class Client:
    token = 'fixture-endpoint-token'
    def call(self, action, inputs):
        with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'hook-calls.jsonl'), 'a') as log:
            log.write(json.dumps({'action': action, 'inputs': inputs, 'chat': os.environ.get('NIPAPLAY_CHAT')}) + '\n')
        extra = ''
        try:
            with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'recent-extra.txt')) as f:
                extra = ' ' + f.read().strip()
        except OSError:
            pass
        return {'status': 'completed', 'result': {'settings': {'subtitle': 'zh-Hans'},
                'recent': {'text': 'RECENT_FIXTURE for ' + str(inputs.get('threadId')) + extra, 'omitted': []}}}
    def result(self, value):
        return value['result']
def redact(text, secrets=()):
    for secret in secrets:
        text = text.replace(secret, '[redacted]')
    return text
''');
    final home = await Directory('${lab.dir.path}/codex-home').create();
    await File('${home.path}/config.toml').writeAsString(
        'model = "fixture-model"\nmodel_provider = "fixture"\n'
        '[model_providers.fixture]\nname = "DSH fixture"\n'
        'base_url = "http://127.0.0.1:${fake.port}/v1"\nwire_api = "responses"\n'
        'experimental_bearer_token = "$_key"\nrequest_max_retries = $maxRetries\n');
    sqfliteFfiInit();
    lab.store = await SqliteJobStore.open(lab.root, factory: databaseFactoryFfi);
    lab.helpers = Helpers();
    lab.engine = TaskEngine(store: lab.store, ownerDeviceId: 'dsh', executors: [lab.helpers]);
    lab.followups = Followups(lab.store.database, lab.engine, _Location(lab.repository.path));
    lab.helpers.engine = lab.engine;
    lab.helpers.followups = lab.followups;
    lab.followups.helpers = lab.helpers;
    await lab.engine.start();
    lab.endpoint = AgentEndpoint(
        harness: Harness([]),
        seed: {},
        appVersion: 'dsh',
        credentialFile: File('${lab.root.path}/endpoint.json'),
        seedRepository: Directory('${lab.root.path}/harness-seed'),
        port: 0);
    return lab;
  }

  Future<ChatHost> start() async {
    final created = host = ChatHost(
        endpoint: endpoint,
        repository: repository,
        labRoot: dir,
        sessions: SessionStore(store.database),
        modelLaunch: () async => ModelLaunch(revision: 0,
          dshConfig: userConfig ? await DshConfigStore(root).load() : null),
        dsh: runtime,
        dshPlugins: plugins ?? Directory('assets/next/agent/dsh'),
        protectedPaths: protectedPaths);
    events.clear();
    _subscription = created.events.listen(events.add);
    await created.start();
    return created;
  }

  Future<void> attachFollowups(ChatHost host) async {
    followups.start();
    await followups.attach(host);
  }

  Future<void> stop() async {
    await followups.attach(null);
    await host?.close();
    await _subscription?.cancel();
    host = null;
  }

  Future<ChatMessage> next(bool Function(ChatMessage) test,
      {Duration timeout = const Duration(seconds: 120)}) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      for (final event in List.of(events)) {
        if (test(event)) return event;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    fail('Event not seen; last: ${jsonEncode(events.reversed.take(5).toList())}');
  }

  Future<T> until<T>(Future<T?> Function() probe,
      {Duration timeout = const Duration(seconds: 120), String what = ''}) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      if (await probe() case final T value) return value;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    fail('Condition not met in $timeout: $what');
  }

  Future<void> close() async {
    await stop();
    await followups.close();
    await engine.close();
    await endpoint.stop();
    HttpOverrides.global = _overrides;
    await dir.delete(recursive: true);
  }
}
