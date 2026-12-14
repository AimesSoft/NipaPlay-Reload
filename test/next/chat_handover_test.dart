import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/next/chat/handover.dart';
import 'package:nipaplay/next/chat/session_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  test('最新一轮超出预算时交接用户目标、完整工具回执与回答片段', () {
    final task = ConversationTurn.message('user', '继续处理这部作品，保留原文件');
    final call = {
      'type': 'function_call',
      'name': 'nipa',
      'call_id': 'a',
      'arguments': '{}'
    };
    final result = {
      'type': 'function_call_output',
      'call_id': 'a',
      'output': '{"jobId":"job-42"}'
    };
    final reply = ConversationTurn.message('assistant', '开头${'文' * 4200}结尾');
    final turns = [
      ConversationTurn(
          'one', 'completed', [ConversationTurn.message('user', '旧请求')]),
      ConversationTurn('two', 'completed', [task, call, result, reply]),
    ];
    final payload = HandoverPayload.build(turns);
    expect(payload.wasTruncated, isTrue);
    expect(utf8.encode(jsonEncode(payload.context)).length,
        lessThanOrEqualTo(12000));
    expect(payload.context.last.take(3), [task, call, result]);
    expect(payload.context.last.last.toString(), contains('开头'));
    expect(payload.context.last.last.toString(), contains('结尾'));
    expect(payload.turns.last.items.last, reply);
    expect(jsonEncode(payload.context), isNot(contains('旧请求')));
  });

  test('输出超限的工具成对省略，其他任务的短回执仍保留', () {
    final request = ConversationTurn.message('user', '只检查进度，不要重复下载');
    final payload = HandoverPayload.build([
      ConversationTurn('a', 'completed', [
        request,
        {
          'type': 'function_call',
          'name': 'nipa',
          'call_id': 'a',
          'arguments': '{}'
        },
        {
          'type': 'function_call',
          'name': 'nipa',
          'call_id': 'c',
          'arguments': '{}'
        },
        {'type': 'function_call_output', 'call_id': 'c', 'output': 'x' * 20000},
        {'type': 'function_call_output', 'call_id': 'a', 'output': 'job-42'},
      ]),
      ConversationTurn(
          'b', 'completed', [ConversationTurn.message('assistant', '等待任务完成')]),
    ]);
    expect(payload.responses, contains(request));
    expect(payload.responses.map((item) => item['call_id']).whereType<String>(),
        ['a', 'a']);
    expect(payload.responses.toString(), contains('job-42'));
    expect(payload.responses.last.toString(), contains('等待任务完成'));
  });

  test('超长用户消息按转义后的字节裁剪并保留首尾和 Unicode 字符', () {
    final message =
        ConversationTurn.message('user', '开始${'🧭"\n' * 3000}最后不要删除');
    final payload = HandoverPayload.build([
      ConversationTurn('a', 'completed', [message]),
    ], byteLimit: 640);
    final encoded = jsonEncode(payload.context);
    expect(utf8.encode(encoded).length, lessThanOrEqualTo(640));
    expect(encoded, contains('开始'));
    expect(encoded, contains('最后不要删除'));
    expect(encoded, isNot(contains('�')));
    expect(payload.context.last.first['role'], 'user');
  });

  test('交接只保留白名单内容，工具调用及其结果不可分割', () {
    final user = ConversationTurn.capture({
      'type': 'userMessage',
      'content': [
        {'type': 'text', 'text': '用户'},
        {'type': 'image', 'url': 'private'}
      ],
    }, raw: false)!;
    final call = {
      'type': 'function_call',
      'call_id': 'call_test',
      'name': 'nipa',
      'arguments': '{ "action": "system.info" }'
    };
    final result = ConversationTurn.capture({
      'type': 'function_call_output',
      'call_id': 'call_test',
      'output': [
        {'type': 'input_text', 'text': '结果'},
        {'type': 'input_image', 'url': 'private'}
      ],
    }, raw: true)!;
    expect(
        ConversationTurn.capture({'type': 'message', 'role': 'developer'},
            raw: true),
        isNull);
    expect(
        ConversationTurn.capture({'type': 'reasoning', 'summary': 'secret'},
            raw: true),
        isNull);
    final turn = ConversationTurn('turn', 'completed', [
      user,
      call,
      result,
      {...call, 'call_id': 'unfinished'}
    ]);
    final payload = HandoverPayload.build([turn]);
    expect(payload.responses.map((item) => item['type']), [
      'message',
      'function_call',
      'function_call_output',
      'message',
    ]);
    expect(payload.responses.elementAt(1)['arguments'], call['arguments']);
    expect(payload.responses.toString(), contains(ConversationTurn.omitted));
    expect(payload.responses.toString(), contains(ConversationTurn.incomplete));
    expect(payload.responses.toString(), isNot(contains('private')));
    final truncated = HandoverPayload.build([turn], byteLimit: 1);
    expect(truncated.turns, [turn]);
    expect(truncated.wasTruncated, isTrue);
    expect(truncated.responses.single.toString(),
        contains(ConversationTurn.truncated));
  });

  test('实时轮次落盘，失败不替换主对话，成功后可重新投影', () async {
    sqfliteFfiInit();
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    await migrateSessions(db);
    await migrateHandover(db);
    final sessions = SessionStore(db);
    await sessions.select('target', 'prior');
    final history = ConversationHistory(db);
    history.observe('turn/started', 'source', {
      'turn': {'id': 'one'}
    });
    history.observe('item/completed', 'source', {
      'turnId': 'one',
      'item': {
        'type': 'userMessage',
        'content': [
          {'type': 'text', 'text': '原问题'}
        ],
      }
    });
    history.observe('rawResponseItem/completed', 'source', {
      'turnId': 'one',
      'item': ConversationTurn.message('assistant', '原回答'),
    });
    history.observe('turn/completed', 'source', {
      'turn': {'id': 'one', 'status': 'completed'}
    });
    final payload = await history.prepare('source', []);
    expect(payload.turns.single.items, hasLength(2));
    await expectLater(
        history.promote('target', 'new', payload, () async {
          throw StateError('拒绝提交');
        }),
        throwsStateError);
    expect(await sessions.main('target'), 'prior');
    expect(await history.prefix('new'), isEmpty);
    await history.promote('target', 'new', payload, () async {});
    expect(await sessions.main('target'), 'new');
    final prefix = await ConversationHistory(db).prefix('new');
    expect(prefix.single.project().toString(), contains('原回答'));
  });
}
