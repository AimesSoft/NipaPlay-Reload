import 'dart:async';

import 'package:flutter/material.dart'
    show Material, MaterialApp, TextEditingController, TextField;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipa_harness/nipa_harness.dart' show Failure, FailureCode;
import 'package:nipaplay/next/ui/chat/chat_controls.dart';
import 'package:nipaplay/next/ui/chat/composer.dart';
import 'package:nipaplay/next/ui/conversation/chat_port.dart';
import 'package:nipaplay/next/ui/conversation/nipa_chat.dart';
import 'package:nipaplay/next/ui_data/host_settings.dart';
import 'package:nipaplay/next/ui/shell/shell_controller.dart';
import 'package:nipaplay/next/ui_data/ui_data.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'player_test_support.dart';

const _commands = [
  ChatCommand('compact', '压缩'),
  ChatCommand('context', '上下文'),
  ChatCommand('help', '帮助', own: true),
  ChatCommand('jobs', '后台任务', hint: '[kill <id>]'),
  ChatCommand('model', '模型', hint: '[名称]', own: true),
];

List<String> _names(List<ChatCommand>? list) =>
    [for (final c in list ?? const <ChatCommand>[]) c.name];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('menu', () {
    test('filters while a name is typed: exact, starting, then containing', () {
      expect(_names(commandMatches('/', _commands)),
          ['compact', 'context', 'help', 'jobs', 'model']);
      expect(_names(commandMatches('/co', _commands)), ['compact', 'context']);
      expect(_names(commandMatches('/CO', _commands)), ['compact', 'context']);
      expect(_names(commandMatches('/o', _commands)),
          ['compact', 'context', 'jobs', 'model']);
      expect(_names(commandMatches('/model', _commands)), ['model']);
      // Something follows the name, no slash, or a path: no menu.
      expect(commandMatches('/model deep', _commands), isNull);
      expect(commandMatches('hello /co', _commands), isNull);
      expect(commandMatches('/Users/me/a.mkv', _commands), isEmpty);
      expect(commandTyped('/model deep', _commands)?.name, 'model');
      expect(commandTyped('/nothing x', _commands), isNull);
    });

    test('arrows wrap, Tab takes, Enter takes then sends, Esc closes', () {
      final menu = CommandMenu()..update('/co', _commands);
      expect(menu.open, isTrue);
      expect(menu.selected?.name, 'compact');
      expect(menu.key(CommandMenuKey.down), '/co');
      expect(menu.selected?.name, 'context');
      menu.key(CommandMenuKey.down);
      expect(menu.selected?.name, 'compact', reason: 'wraps');
      menu.key(CommandMenuKey.up);
      expect(menu.selected?.name, 'context', reason: 'wraps back');
      expect(menu.key(CommandMenuKey.complete), '/context');

      // The line names the picked command: Enter is the input's (send).
      menu.update('/context', _commands);
      expect(menu.key(CommandMenuKey.enter), isNull);

      // A command that takes something gets a space after its name, and
      // the menu gives way to its hint.
      menu.update('/mo', _commands);
      expect(menu.key(CommandMenuKey.enter), '/model ');
      menu.update('/model ', _commands);
      expect(menu.open, isFalse);
      expect(menu.key(CommandMenuKey.enter), isNull);

      // Esc closes it for this line; typing on opens it again.
      menu.update('/j', _commands);
      expect(menu.key(CommandMenuKey.close), '/j');
      expect(menu.open, isFalse);
      menu.update('/j', _commands);
      expect(menu.open, isFalse);
      menu.update('/jo', _commands);
      expect(menu.selected?.name, 'jobs');

      // Commands cannot run now: no menu.
      menu.update('/jo', null);
      expect(menu.open, isFalse);
    });

    test('a pick stays when the runner\'s commands arrive under it', () {
      final own = [
        for (final c in _commands)
          if (c.own) c
      ];
      final menu = CommandMenu()..update('/', own);
      menu.key(CommandMenuKey.down);
      expect(menu.selected?.name, 'model');
      menu.update('/', _commands);
      expect(menu.selected?.name, 'model');
      // A new line picks its first match.
      menu.update('/c', _commands);
      expect(menu.selected?.name, 'compact');
    });

    test('the runner\'s list, merged under NipaPlay\'s own by name', () {
      final runner = runnerCommands({
        'commands': [
          {
            'name': 'compact',
            'description': 'Compact older conversation history'
          },
          {
            'name': 'jobs',
            'description': '后台任务',
            'input': {'hint': '[kill <id>]'}
          },
          {'name': 'help', 'description': 'the runner\'s help'},
          {'description': 'no name'},
        ]
      });
      expect(_names(runner), ['compact', 'jobs', 'help']);
      expect(runner[0].description, '立即压缩较早的对话历史');
      expect(runner[1].hint, '[kill <id>]');
      final merged = mergeCommands(ownCommands, runner);
      expect(_names(merged), [
        'compact',
        'effort',
        'help',
        'jobs',
        'model',
        'new',
        'restart',
        'stop'
      ]);
      expect(merged.singleWhere((c) => c.name == 'help').own, isTrue);
      expect(commandLine('/jobs  kill bash-1 '), ('jobs', 'kill bash-1'));
      expect(commandLine('/Users/me/a.mkv'), isNull);
      expect(commandsHelp(merged), contains('- `/jobs [kill <id>]` 后台任务（DSH）'));
      expect(commandsHelp(merged), contains('- `/new` 开一个新的对话\n'));
    });
  });

  group('conversation', () {
    late _Port port;
    late NipaChat chat;
    final calls = <String>[];

    Future<NipaChat> open({ChatControls? controls, ChatPort? using}) async {
      final opened = NipaChat(
          port: using ?? port,
          data: _EmptyData(),
          controls: controls ??
              ChatControls(
                model: (input) async {
                  calls.add('model:$input');
                  return const ChatCommandResult('model shown');
                },
                effort: (input) async {
                  calls.add('effort:$input');
                  return const ChatCommandResult.failed('effort refused');
                },
                restart: () async {
                  calls.add('restart');
                  return const ChatCommandResult('restarted');
                },
              ));
      addTearDown(opened.dispose);
      await pumpEventQueue();
      return opened;
    }

    setUp(() async {
      calls.clear();
      port = _Port();
      chat = await open();
      expect(chat.thread, 't1');
    });

    test('NipaPlay\'s own commands run here, never reach Nipa or the runner',
        () async {
      await chat.say('/model deepseek-pro');
      await chat.say('/effort max');
      await chat.say('/restart now');
      expect(calls, ['model:deepseek-pro', 'effort:max']);
      expect(chat.turns.every((t) => t.command), isTrue);
      expect(
          chat.turns.map((t) => t.status), ['completed', 'failed', 'failed']);
      expect((chat.turns[0].parts.last as ReplyPart).text, 'model shown');
      expect((chat.turns[2].parts.last as ReplyPart).text, '用法：/restart');
      await chat.say('/restart');
      expect(calls.last, 'restart');

      await chat.say('/help');
      final help = (chat.turns.last.parts.last as ReplyPart).text;
      expect(help, contains('`/context`'),
          reason: 'the runner\'s, read for it');
      expect(help, contains('`/model [名称]`'));
      expect(port.listed, ['t1']);
      expect(port.said, isEmpty);
      expect(port.executed, isEmpty);

      // The runner's own still go to the runner.
      await chat.say('/context');
      expect(port.executed, [('t1', '/context')]);
      expect(port.said, isEmpty);
    });

    test('/stop stops the turn under way; its line does not hide that turn',
        () async {
      await chat.say('/stop');
      expect((chat.turns.last.parts.last as ReplyPart).text, '现在没有进行中的回合。');
      await chat.say('找一部轻松的');
      final turn = chat.live!;
      expect(port.said, ['找一部轻松的']);
      await chat.say('/stop');
      expect(port.interrupts, 1);
      expect(chat.turns.last.command, isTrue);
      expect((chat.turns.last.parts.last as ReplyPart).text, '已请求停止当前回合。');
      expect(chat.live, same(turn));
      expect(chat.running, isTrue);
      port.emit('turn/completed', {
        'threadId': 't1',
        'turn': {'id': 'turn-1', 'status': 'interrupted'}
      });
      await pumpEventQueue();
      expect(turn.status, 'interrupted');
      expect(chat.running, isFalse);
    });

    test('/new opens a new conversation, created with what is said next',
        () async {
      await chat.say('/help');
      await chat.say('/new');
      expect(chat.fresh, isTrue);
      expect(chat.turns, isEmpty);
      expect(port.created, 0);
      await chat.say('/new 多余');
      expect(chat.turns.single.status, 'failed');
    });

    test('commands are read once per session and again when they change',
        () async {
      await chat.loadCommands();
      await chat.loadCommands();
      expect(port.listed, ['t1']);
      expect(_names(chat.commands), containsAll(['context', 'jobs', 'model']));
      port.emit('host/commandsChanged', const {});
      await pumpEventQueue();
      expect(port.listed, ['t1', 't1']);
      port.emit('host/error', const {});
      await pumpEventQueue();
      port.emit('host/available', const {});
      await pumpEventQueue();
      expect(port.listed.length, greaterThanOrEqualTo(3));
      // Not read when nothing asked for them.
      final quiet = await open();
      expect(quiet.commands.where((c) => !c.own), isEmpty);
    });

    test('no commands while Nipa asks, nor where she runs elsewhere', () async {
      expect(chat.commandsOn, isTrue);
      port.ask();
      await pumpEventQueue();
      expect(chat.question, isNotNull);
      expect(chat.commandsOn, isFalse);
      await chat.say('/help');
      expect(port.answers, [
        {
          'q': ['/help']
        }
      ]);
      expect(chat.turns.where((t) => t.command), isEmpty);

      final remote = await open(using: _PlainPort());
      expect(remote.commandsOn, isFalse);
      await remote.say('/model x');
      expect(calls, isEmpty, reason: 'said to Nipa over there');
    });

    test('a restart\'s result stays on its line when the session is read again',
        () async {
      final restarting = await open(controls: ChatControls(restart: () async {
        // The runner goes and comes back while the command runs.
        port.emit('host/error', const {});
        port.emit('host/available', const {});
        await pumpEventQueue();
        return const ChatCommandResult('已重启');
      }));
      final reads = port.reads;
      await restarting.say('/restart');
      await pumpEventQueue();
      // The session was read again under the command.
      expect(port.reads, greaterThan(reads));
      final line = restarting.turns.single;
      expect(line.command, isTrue);
      expect((line.parts.first as SaidPart).text, '/restart');
      expect((line.parts.last as ReplyPart).text, '已重启');
    });
  });

  group('composer', () {
    late _Port port;
    late NextShellController shell;
    late TextEditingController input;

    Future<void> pump(WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      port = _Port();
      shell =
          NextShellController(playerTestServices(chat: port), onLeave: () {});
      input = TextEditingController();
      final focus = FocusNode();
      addTearDown(focus.dispose);
      await tester.pumpWidget(MaterialApp(
        home: Material(
          child: NextShellScope(
            controller: shell,
            child: ListenableBuilder(
              listenable: shell.chat,
              builder: (context, _) => Align(
                alignment: Alignment.bottomCenter,
                child: ChatComposer(
                    chat: shell.chat, controller: input, focusNode: focus),
              ),
            ),
          ),
        ),
      ));
      await tester.pump();
    }

    Future<void> done(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox.shrink());
      shell.dispose();
      await tester.pump(const Duration(seconds: 1));
    }

    Finder row(String name) => find.byKey(ValueKey('chat.command.$name'));

    testWidgets('a / offers the commands; arrows, Tab and Enter take one',
        (tester) async {
      await pump(tester);
      await tester.enterText(find.byType(TextField), '/co');
      await tester.pump();
      await tester.pump();
      // NipaPlay's own and, once read, the runner's.
      expect(port.listed, ['t1']);
      expect(row('context'), findsOneWidget);
      expect(row('help'), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      expect(input.text, '/context');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(port.executed, [('t1', '/context')]);
      expect(input.text, isEmpty);
      expect(row('context'), findsNothing);

      // One that takes something: a space after it, and its hint.
      await tester.enterText(find.byType(TextField), '/mo');
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(input.text, '/model ');
      expect(row('model'), findsNothing);
      expect(find.text('显示当前模型；带名称时在已配置的模型之间切换'), findsOneWidget);

      // Esc closes it; a tap takes one.
      await tester.enterText(find.byType(TextField), '/');
      await tester.pump();
      expect(row('jobs'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(row('jobs'), findsNothing);
      await tester.enterText(find.byType(TextField), '/h');
      await tester.pump();
      await tester.tap(row('help'));
      await tester.pump();
      expect(input.text, '/help');
      expect(port.said, isEmpty);
      await done(tester);
    });
  });

  group('controls', () {
    test('/model shows the model without its key or path', () async {
      final host = _Settings();
      final shown = await modelCommand(host, '');
      expect(shown.failed, isFalse);
      expect(shown.text, contains('- 提供方：DeepSeek'));
      expect(shown.text, contains('- 模型：deepseek-flash'));
      expect(shown.text, contains('- 地址：api.deepseek.com'));
      expect(shown.text, contains('- 推理强度：低（low）'));
      expect(shown.text, isNot(contains('/v1')));
      expect(shown.text, isNot(contains('sk-')));
      host.setup =
          host.setup.copy(inUse: 'deepseek-flash', model: 'deepseek-pro');
      expect((await modelCommand(host, '')).text,
          contains('- 已选 deepseek-pro，下一轮对话生效'));
    });

    test('/model <名称> takes a configured model the way the menu does',
        () async {
      final host = _Settings();
      expect((await modelCommand(host, 'deepseek-flash')).text,
          '已经在用 deepseek-flash。');
      final switched = await modelCommand(host, 'deepseek-pro');
      expect(switched.failed, isFalse);
      expect(switched.text,
          startsWith('已切换到 deepseek-pro（DeepSeek · api.deepseek.com）'));
      // The service in use keeps its address, wire and thinking.
      final saved = host.saved.single;
      expect(saved.model, 'deepseek-pro');
      expect(saved.baseUrl, 'https://api.deepseek.com/v1');
      expect(saved.reasoning, 'low');

      // Another service, by what it lists.
      final other = await modelCommand(host, 'kimi-k3');
      expect(
          other.text, startsWith('已切换到 kimi-k3（Moonshot · api.moonshot.cn）'));
      expect(host.saved.last.provider, 'Moonshot');

      // Two services list it and neither is in use: the person picks.
      final both = await modelCommand(host, 'shared');
      expect(both.failed, isTrue);
      expect(both.text, contains('Moonshot · api.moonshot.cn'));
      expect(both.text, contains('Local · localhost:11434'));

      final missing = await modelCommand(host, 'gpt-9');
      expect(missing.failed, isTrue);
      expect(host.saved, hasLength(2));
    });

    test('/model picks a runtime catalog model for this conversation',
        () async {
      final host = _Settings();
      final picked = await modelCommand(host, 'catalog-model');
      expect(picked.text, startsWith('本对话改用 catalog-model'));
      expect(host.session.single.$1.model, 'catalog-model');
      expect(host.session.single.$2, isFalse, reason: 'not only once');
    });

    test('/effort shows and sets what the model takes', () async {
      final host = _Settings();
      final shown = await effortCommand(host, '');
      expect(shown.text, contains('推理强度：低（low）'));
      expect(shown.text, contains('可选：off、low、medium、high'));
      expect(
          (await effortCommand(host, 'HIGH')).text, '推理强度已设为高（high），下一轮对话生效。');
      expect(host.saved.last.reasoning, 'high');
      expect(host.saved.last.model, 'deepseek-flash');
      await effortCommand(host, 'off');
      expect(host.saved.last.reasoning, '');
      final refused = await effortCommand(host, 'max');
      expect(refused.failed, isTrue);
      expect(host.saved, hasLength(2));

      // A runtime catalog's model takes its own levels, for this conversation.
      host.setup = host.setup.copy(
          sessionChoice: const UiModelChoice(
              source: UiModelSource.nipaplay,
              catalog: UiAgentRuntimeKind.dsh,
              provider: 'plugin',
              model: 'catalog-model',
              reasoning: 'high',
              reasoningLevels: ['low', 'high', 'max']));
      expect((await effortCommand(host, '')).text, contains('可选：low、high、max'));
      await effortCommand(host, 'max');
      expect(host.session.last.$1.reasoning, 'max');
      expect(host.saved, hasLength(2));

      host.setup = const UiModelSetup(
          source: UiModelSource.codex, runtime: UiAgentRuntimeKind.dsh);
      expect((await effortCommand(host, 'low')).failed, isTrue);
    });

    test('/restart says what the store\'s restart came to', () async {
      final restarted = await restartCommand(
          () async => {'status': 'restarted', 'restarted': true});
      expect(restarted.failed, isFalse);
      expect(restarted.text, contains('结束了当时进行中的回合'));
      final published = await restartCommand(() async =>
          {'status': 'restarted', 'restarted': true, 'eventError': 'disk'});
      expect(published.text, contains('store.applied 没能发布：disk'));
      final notRun = await restartCommand(() async => {
            'status': 'notRun',
            'reason': 'The conversation host is not running.'
          });
      expect(notRun.failed, isTrue);
      expect(notRun.text, '没有重启：The conversation host is not running.');
      final failed = await restartCommand(
          () async => {'status': 'failed', 'error': 'did not start'});
      expect(failed.text, '重启失败：did not start');
      final refused = await restartCommand(
          () async => throw const Failure(FailureCode.unavailable, 'no store'));
      expect(refused.text, '没有重启：no store');
    });
  });
}

final class _Port implements ChatPort, SlashCommandPort {
  final _display = StreamController<ChatEvent>.broadcast();
  final _questions = StreamController<ChatEvent>.broadcast();
  final said = <String>[];
  final listed = <String>[];
  final executed = <(String, String)>[];
  final answers = <Map<String, List<String>>>[];
  int interrupts = 0, created = 0, reads = 0;
  bool _busy = false;

  void emit(String method, Map<String, Object?> params) =>
      _display.add({'method': method, 'params': params});

  void ask() => _questions.add({
        'id': 7,
        'method': 'item/tool/requestUserInput',
        'params': {
          'threadId': 't1',
          'turnId': 'turn-0',
          'questions': [
            {'id': 'q', 'question': '哪一部？'}
          ]
        }
      });

  @override
  bool get hasSlashCommands => true;
  @override
  Future<ChatEvent> listSlashCommands(String threadId) async {
    listed.add(threadId);
    return {
      'commands': [
        {'name': 'context', 'description': '上下文'},
        {
          'name': 'jobs',
          'description': '后台任务',
          'input': {'hint': '[kill <id>]'}
        },
      ]
    };
  }

  @override
  Future<ChatEvent> executeSlashCommand(String threadId, String line) async {
    executed.add((threadId, line));
    return {'kind': 'success', 'text': 'runner said'};
  }

  @override
  bool get available => true;
  @override
  bool get busy => _busy;
  @override
  bool busyOn(String threadId) => _busy;
  @override
  Stream<ChatEvent> get display => _display.stream;
  @override
  Stream<ChatEvent> get questions => _questions.stream;
  @override
  Future<String?> unavailableReason() async => null;
  @override
  Future<String?> mainThread() async => 't1';
  @override
  Future<String?> newThread() async {
    created++;
    return 't2';
  }

  @override
  Future<ChatEvent> listThreads({String? cursor}) async => {
        'data': [
          {'id': 't1', 'preview': '你好', 'updatedAt': 1}
        ],
        'mainThreadId': 't1',
        'nextCursor': null
      };
  @override
  Future<ChatEvent> readThread(String threadId) async {
    reads++;
    return {'turns': <Object?>[]};
  }

  @override
  Future<String?> switchThread(String threadId) async => threadId;
  @override
  Future<ChatEvent?> startTurn(String threadId, String text) async {
    said.add(text);
    _busy = true;
    return {
      'turn': {'id': 'turn-1', 'status': 'inProgress'}
    };
  }

  @override
  Future<void> steer(String text, {String? threadId}) async => said.add(text);
  @override
  Future<void> interrupt({String? threadId}) async => interrupts++;
  @override
  Future<void> answer(
          Object requestId, Map<String, List<String>> answers) async =>
      this.answers.add(answers);
  @override
  void dispose() {}
}

/// Nipa on another device: no command plane here.
final class _PlainPort implements ChatPort {
  @override
  bool get available => true;
  @override
  bool get busy => false;
  @override
  bool busyOn(String threadId) => false;
  @override
  Stream<ChatEvent> get display => const Stream.empty();
  @override
  Stream<ChatEvent> get questions => const Stream.empty();
  @override
  Future<String?> unavailableReason() async => null;
  @override
  Future<String?> mainThread() async => 'r1';
  @override
  Future<String?> newThread() async => 'r2';
  @override
  Future<ChatEvent> listThreads({String? cursor}) async =>
      const {'data': <Object?>[], 'nextCursor': null};
  @override
  Future<ChatEvent> readThread(String threadId) async => const {};
  @override
  Future<String?> switchThread(String threadId) async => threadId;
  @override
  Future<ChatEvent?> startTurn(String threadId, String text) async => {
        'turn': {'id': 'r-turn', 'status': 'inProgress'}
      };
  @override
  Future<void> steer(String text, {String? threadId}) async {}
  @override
  Future<void> interrupt({String? threadId}) async {}
  @override
  Future<void> answer(
      Object requestId, Map<String, List<String>> answers) async {}
  @override
  void dispose() {}
}

final class _EmptyData implements NextUiData {
  @override
  Stream<void> get changes => const Stream.empty();
  @override
  Stream<List<UiTask>> tasks() => const Stream.empty();
  @override
  Future<List<UiCard>> cards(
          {required String threadId, String? turnId}) async =>
      [];
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

extension on UiModelSetup {
  UiModelSetup copy(
          {String? inUse, String? model, UiModelChoice? sessionChoice}) =>
      UiModelSetup(
          source: source,
          runtime: runtime,
          provider: provider,
          baseUrl: baseUrl,
          model: model ?? this.model,
          api: api,
          reasoning: reasoning,
          hasKey: hasKey,
          inUse: inUse ?? this.inUse,
          recent: recent,
          sessionChoice: sessionChoice ?? this.sessionChoice);
}

final class _Settings
    implements NextHostSettings, NextModelServices, NextSessionModelSettings {
  static const _deepseek = UiModelChoice(
      source: UiModelSource.nipaplay,
      provider: 'DeepSeek',
      baseUrl: 'https://api.deepseek.com/v1',
      model: 'deepseek-flash',
      api: UiModelApi.chat,
      reasoning: 'low');
  static const _moonshot = UiModelChoice(
      source: UiModelSource.nipaplay,
      provider: 'Moonshot',
      baseUrl: 'https://api.moonshot.cn/v1',
      model: 'kimi-k2',
      api: UiModelApi.chat,
      reasoning: 'medium');
  static const _local = UiModelChoice(
      source: UiModelSource.nipaplay,
      provider: 'Local',
      baseUrl: 'http://localhost:11434/v1',
      model: 'qwen',
      api: UiModelApi.chat,
      reasoning: '');

  UiModelSetup setup = const UiModelSetup(
      source: UiModelSource.nipaplay,
      runtime: UiAgentRuntimeKind.dsh,
      provider: 'DeepSeek',
      baseUrl: 'https://api.deepseek.com/v1',
      model: 'deepseek-flash',
      api: UiModelApi.chat,
      reasoning: 'low',
      hasKey: true,
      inUse: 'deepseek-flash',
      recent: [
        _deepseek,
        UiModelChoice(
            source: UiModelSource.nipaplay,
            provider: 'DeepSeek',
            baseUrl: 'https://api.deepseek.com/v1',
            model: 'deepseek-pro',
            api: UiModelApi.chat,
            reasoning: 'high'),
      ]);
  final saved = <UiModelChoice>[];
  final session = <(UiModelChoice, bool)>[];

  @override
  Future<UiModelSetup> model() async => setup;
  @override
  Future<void> setModel(UiModelChoice choice) async => saved.add(choice);
  @override
  Future<void> setModelReasoning(String reasoning) async =>
      throw StateError('the menu sets it through setModel');
  @override
  Future<void> setSessionModel(UiModelChoice choice,
          {bool once = false}) async =>
      session.add((choice, once));
  @override
  Future<UiModelCandidates> providerModels() async =>
      const UiModelCandidates(UiModelQueryStatus.succeeded, choices: [
        UiModelChoice(
            source: UiModelSource.nipaplay,
            catalog: UiAgentRuntimeKind.dsh,
            provider: 'plugin',
            model: 'catalog-model',
            reasoningLevels: ['low', 'high']),
      ]);
  @override
  Future<List<UiModelService>> services() async => const [
        UiModelService(choice: _deepseek, hasKey: true, current: true),
        UiModelService(choice: _moonshot, hasKey: true, current: false),
        UiModelService(choice: _local, hasKey: true, current: false),
      ];
  @override
  Future<UiModelCandidates> modelsOf(UiModelChoice service) async =>
      UiModelCandidates(UiModelQueryStatus.succeeded, choices: [
        if (service.provider == 'Moonshot') ...[
          const UiModelChoice(
              source: UiModelSource.nipaplay,
              provider: 'Moonshot',
              baseUrl: 'https://api.moonshot.cn/v1',
              model: 'kimi-k3',
              api: UiModelApi.chat),
          const UiModelChoice(
              source: UiModelSource.nipaplay,
              provider: 'Moonshot',
              baseUrl: 'https://api.moonshot.cn/v1',
              model: 'shared',
              api: UiModelApi.chat),
        ],
        if (service.provider == 'Local')
          const UiModelChoice(
              source: UiModelSource.nipaplay,
              provider: 'Local',
              baseUrl: 'http://localhost:11434/v1',
              model: 'shared',
              api: UiModelApi.chat),
      ]);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
