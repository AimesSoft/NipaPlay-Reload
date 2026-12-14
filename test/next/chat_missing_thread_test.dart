import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipa_harness/nipa_harness.dart' show Harness;
import 'package:nipaplay/next/agent_endpoint.dart';
import 'package:nipaplay/next/chat/chat_host.dart';
import 'package:nipaplay/next/chat/handover.dart' show migrateHandover;
import 'package:nipaplay/next/chat/model_launch.dart';
import 'package:nipaplay/next/chat/session_store.dart';
import 'package:nipaplay/next/ui/conversation/chat_port.dart';
import 'package:nipaplay/next/ui/conversation/nipa_chat.dart';
import 'package:nipaplay/next/ui_data/ui_data.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// #1177: Codex forgets a thread whose rollout it never wrote when its
/// app-server restarts, and `thread/resume` then answers
/// `-32600 no rollout found for thread id …` for good.
void main() {
  group('host', () {
    late Directory temp;
    late AgentEndpoint endpoint;
    late SessionStore sessions;
    late File stub;
    late File calls;
    var revision = 0;

    setUp(() async {
      revision = 0;
      temp = await Directory.systemTemp.createTemp('missing-thread-');
      addTearDown(() => temp.delete(recursive: true));
      endpoint = AgentEndpoint(
          harness: Harness([]),
          seed: {},
          appVersion: 'test',
          port: 0,
          credentialFile: File('${temp.path}/endpoint.json'),
          seedRepository: Directory('${temp.path}/next/seed'));
      addTearDown(endpoint.stop);
      sqfliteFfiInit();
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      addTearDown(db.close);
      await migrateSessions(db);
      await migrateHandover(db);
      sessions = SessionStore(db);
      calls = File('${temp.path}/calls.jsonl');
      stub = File('${temp.path}/stub.py');
      // The lab's own Codex home, so nothing reads the user's.
      await File('${temp.path}/codex-home/config.toml').create(recursive: true);
    });

    Future<ChatHost> host({String resumeError = 'missing',
        Duration turnAckTimeout = const Duration(seconds: 30)}) async {
      await stub.writeAsString('#!/usr/bin/env python3\n'
          'log = ${jsonEncode(calls.path)}\n'
          'state = ${jsonEncode('${temp.path}/state.json')}\n'
          'resume_error = ${jsonEncode(resumeError)}\n'
          '$_server');
      expect((await Process.run('chmod', ['755', stub.path])).exitCode, 0);
      final host = ChatHost(
          endpoint: endpoint,
          repository: temp,
          labRoot: temp,
          sessions: sessions,
          turnAckTimeout: turnAckTimeout,
          codexExecutable: stub.path,
          modelLaunch: () async => ModelLaunch(revision: revision));
      addTearDown(host.close);
      await host.start();
      return host;
    }

    List<Map> requests(String method) => calls
        .readAsLinesSync()
        .map((line) => jsonDecode(line) as Map)
        .where((request) => request['method'] == method)
        .toList();

    test('a delayed turn acknowledgement only blocks its own thread',
        () async {
      final chat = await host();
      final first = (await chat.startThread())['thread']['id'] as String;
      final second = (await chat.startThread())['thread']['id'] as String;
      final held = chat.startThreadTurn(first, 'hold');
      try {
        final response = await chat.startTurn('foreground')
            .timeout(const Duration(seconds: 3));
        expect(response['turn']['id'], 'turn-$second');
        expect(chat.busyFor(first), isTrue);
        await expectLater(chat.startThreadTurn(first, 'again'),
            throwsA(isA<StateError>()));
        expect(await chat.startFollowup(first, 'later'), isNull);
        expect(requests('turn/start'), hasLength(2));
      } finally {
        await chat.listThreads(limit: 42);
        expect((await held)['turn']['id'], 'turn-$first');
      }
      expect(chat.threadId, second);
    }, skip: Platform.isWindows);

    for (final started in [false, true]) {
      test('lost ack keeps observed turn state, started=$started', () async {
        final chat = await host(turnAckTimeout: const Duration(milliseconds: 400));
        final id = (await chat.startThread())['thread']['id'] as String;
        final replies = <Map>[];
        final listener = chat.events.listen((m) {
          if (m['result']?['turn'] != null) replies.add(m);
        });
        addTearDown(listener.cancel);
        await expectLater(chat.startTurn(started ? 'hold-started' : 'hold'),
            throwsA(isA<TimeoutException>()));
        expect(chat.livenessFor(id).status,
            started ? 'inProgress' : 'startUnknown');
        await chat.listThreads(limit: 42);
        await pumpEventQueue();
        expect(replies, isEmpty, reason: 'late reply was already retired');
        expect(requests('turn/start'), hasLength(1));
        expect(chat.busyFor(id), started);
        if (!started) {
          await expectLater(chat.startTurn('after timeout'),
              throwsA(isA<StateError>()));
          expect(chat.livenessFor(id).turnId, 'turn-$id');
          expect(requests('turn/start'), hasLength(1));
        }
        await chat.startThread();
        expect((await chat.startTurn('next'))['turn']['id'], 'turn-thread-2');
      }, skip: Platform.isWindows);
    }

    test('a stored main thread the runner never wrote is replaced once',
        () async {
      await sessions.select(temp.path, 'stale-main');
      final chat = await host();
      final session = await chat.getMainSession();
      final id = session['thread']['id'] as String;
      expect(id, isNot('stale-main'));
      expect(chat.mainThreadId, id);
      expect(chat.threadId, id);
      expect(await sessions.main(temp.path), id);
      expect(requests('thread/resume').map((r) => r['params']['threadId']),
          ['stale-main']);
      expect(requests('thread/start'), hasLength(1));
      expect(requests('thread/name/set').single['params']['name'],
          'NipaPlay 主会话');
      expect((await chat.startTurn('hello'))['turn']['id'], 'turn-$id');
      expect(requests('thread/resume'), hasLength(1));
    }, skip: Platform.isWindows);

    test('a model change that restarts the runner loses an unwritten thread',
        () async {
      final chat = await host();
      final first = (await chat.getMainSession())['thread']['id'] as String;
      expect(await sessions.main(temp.path), first);
      revision++;
      final failure = await chat
          .startFollowup(first, 'hello')
          .then<Object?>((_) => null, onError: (Object error) => error);
      expect(failure, isA<ChatRpcError>());
      expect('$failure', contains('no rollout found for thread id $first'));
      expect(chat.threadId, isNull);
      // What the conversation does next: ask for the main thread again.
      final second = await chat.prepareFollowup(null);
      expect(second, isNot(first));
      expect(chat.mainThreadId, second);
      expect(await sessions.main(temp.path), second);
      expect((await chat.startFollowup(second!, 'hello'))!['turn']['id'],
          'turn-$second');
      expect(requests('thread/start'), hasLength(2));
      expect(requests('initialize'), hasLength(2));
    }, skip: Platform.isWindows);

    test('another resume failure is reported, and the main thread kept',
        () async {
      await sessions.select(temp.path, 'kept-main');
      final chat = await host(resumeError: 'other');
      await expectLater(chat.getMainSession(),
          throwsA(isA<ChatRpcError>()
              .having((e) => e.error['code'], 'code', -32603)));
      expect(await sessions.main(temp.path), 'kept-main');
      expect(requests('thread/start'), isEmpty);
    }, skip: Platform.isWindows);
  });

  group('conversation', () {
    test('says it again on a main thread the host begins anew', () async {
      final port = _Port(lost: {'lost-main'});
      final chat = NipaChat(port: port, data: _Data());
      addTearDown(() {
        chat.dispose();
        port.dispose();
      });
      await pumpEventQueue();
      expect(chat.main, 'lost-main');
      expect(chat.trouble, contains('找不到'));
      expect(chat.rawError.value!.message, isNot(contains('-32600')));
      await chat.say('hello');
      expect(port.started, ['lost-main', 'new-main']);
      expect(chat.main, 'new-main');
      expect(chat.thread, 'new-main');
      expect(chat.turns.last.status, isNot('failed'));
    });

    test('a lost conversation that is not the main one opens a new one',
        () async {
      final port = _Port(lost: {'lost-side'});
      final chat = NipaChat(port: port, data: _Data());
      addTearDown(() {
        chat.dispose();
        port.dispose();
      });
      await pumpEventQueue();
      await chat.select('lost-side');
      await chat.say('hello');
      expect(port.started, ['lost-side', 'new-thread']);
      expect(chat.main, 'main');
      expect(chat.thread, 'new-thread');
    });

    test('tries once, then says what happened in words', () async {
      final port = _Port(lost: {'lost-main', 'new-main'});
      final chat = NipaChat(port: port, data: _Data());
      addTearDown(() {
        chat.dispose();
        port.dispose();
      });
      await pumpEventQueue();
      await chat.say('hello');
      expect(port.started, ['lost-main', 'new-main']);
      expect(chat.turns.last.status, 'failed');
      final said = chat.rawError.value!.message;
      expect(said, isNot(contains('-32600')));
      expect(said, isNot(contains('rollout')));
      expect(said, contains('找不到'));
    });
  });
}

ChatRpcError _missing(String id) => ChatRpcError(
    {'code': -32600, 'message': 'no rollout found for thread id $id'});

/// Threads in [lost] are gone from the runner; the main one is `main`, or
/// `lost-main` when that is lost, and the host begins `new-main` in its place.
final class _Port implements ChatPort {
  _Port({required this.lost});
  final Set<String> lost;
  final _events = StreamController<ChatEvent>.broadcast();
  final started = <String>[];
  late String _main = lost.contains('lost-main') ? 'lost-main' : 'main';
  @override
  bool get available => true;
  @override
  bool get busy => false;
  @override
  bool busyOn(String threadId) => false;
  @override
  Stream<ChatEvent> get display => _events.stream;
  @override
  Stream<ChatEvent> get questions => const Stream.empty();
  @override
  Future<String?> unavailableReason() async => null;
  @override
  Future<String?> mainThread() async {
    if (lost.contains(_main)) _main = 'new-main';
    return _main;
  }

  @override
  Future<String?> newThread() async => 'new-thread';
  @override
  Future<String?> switchThread(String threadId) async => threadId;
  @override
  Future<ChatEvent> listThreads({String? cursor}) async => {
        'data': [
          {'id': _main}
        ],
        'mainThreadId': _main
      };
  @override
  Future<ChatEvent> readThread(String threadId) async {
    if (lost.contains(threadId)) throw _missing(threadId);
    return {'turns': []};
  }

  @override
  Future<ChatEvent?> startTurn(String threadId, String text) async {
    started.add(threadId);
    if (lost.contains(threadId)) throw _missing(threadId);
    return {
      'turn': {'id': 'turn-$threadId', 'status': 'inProgress'}
    };
  }

  @override
  Future<void> steer(String text, {String? threadId}) async {}
  @override
  Future<void> interrupt({String? threadId}) async {}
  @override
  Future<void> answer(
      Object requestId, Map<String, List<String>> answers) async {}
  @override
  void dispose() => _events.close();
}

final class _Data implements NextUiData {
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

/// A Codex app-server that, like Codex, writes a thread's rollout only once
/// it has content: a restarted server cannot resume a thread without a turn.
const _server = r'''
import json, os, sys
try:
    with open(state) as handle:
        known = json.load(handle)
except FileNotFoundError:
    known = {'next': 0, 'written': []}
def save():
    with open(state, 'w') as handle:
        json.dump(known, handle)
def thread(id):
    return {'thread': {'id': id, 'turns': []}, 'model': 'fake', 'modelProvider': 'fixture'}
for line in sys.stdin:
    request = json.loads(line)
    if 'method' not in request:
        continue
    with open(log, 'a') as handle:
        print(json.dumps(request), file=handle)
    if 'id' not in request:
        continue
    method, params = request['method'], request.get('params', {})
    error = None
    result = {}
    if method == 'config/read':
        result = {'config': {'model': 'fake', 'model_provider': 'fixture'}}
    elif method == 'hooks/list':
        result = {'data': []}
    elif method == 'thread/start':
        known['next'] += 1
        save()
        result = thread('thread-%d' % known['next'])
    elif method == 'thread/resume':
        id = params['threadId']
        if id in known['written']:
            result = thread(id)
        elif resume_error == 'missing':
            error = {'code': -32600, 'message': 'no rollout found for thread id ' + id}
        else:
            error = {'code': -32603, 'message': 'failed to load rollout'}
    elif method == 'thread/read':
        id = params['threadId']
        if id in known['written']:
            result = thread(id)
            if 'held' in globals():
                result['thread']['turns'] = [held['result']['turn']]
        else:
            error = {'code': -32600, 'message': 'thread not loaded: ' + id}
    elif method == 'turn/start':
        known['written'].append(params['threadId'])
        save()
        result = {'turn': {'id': 'turn-' + params['threadId'], 'status': 'inProgress'}}
        text = params['input'][0]['text']
        if text in ('hold', 'hold-started'):
            held = {'id': request['id'], 'result': result}
            if text == 'hold-started':
                print(json.dumps({'method': 'turn/started', 'params': {
                    'threadId': params['threadId'], 'turn': result['turn']}}), flush=True)
            continue
    elif method == 'thread/list' and params['limit'] == 42:
        print(json.dumps(held), flush=True)
        result = {'data': []}
    reply = {'id': request['id']}
    if error is None:
        reply['result'] = result
    else:
        reply['error'] = error
    print(json.dumps(reply), flush=True)
''';
