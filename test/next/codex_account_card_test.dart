import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/next/chat/chat_host.dart';
import 'package:nipaplay/next/ui/settings/codex_account_card.dart';
import 'package:nipaplay/next/ui_data/host_settings.dart';

class _Account implements NextCodexAccountSettings {
  final changes = StreamController<void>.broadcast();
  Map<String, Object?> status = {'status': 'signedOut'};
  bool canceled = false;
  Object? loginFailure;

  @override
  Stream<void> get codexAccountChanges => changes.stream;

  @override
  Future<Map<String, Object?>> codexAccount() async => status;

  @override
  Future<UiCodexLogin> startCodexLogin({required bool deviceCode}) async {
    if (loginFailure case final failure?) throw failure;
    return (
      url: Uri.https('auth.openai.com', '/fixture'),
      code: deviceCode ? 'FIXTURE' : null,
    );
  }

  @override
  Future<void> cancelCodexLogin() async => canceled = true;
}

void main() {
  test('projects only allowlisted account metrics and preserves unknown', () {
    final result = codexAccountMetrics({
      'rateLimits': {
        'primary': {'usedPercent': 0, 'token': 'fixture-secret'}
      }
    }, null);
    expect(result['usageAvailable'], false);
    expect(result['rateLimits'], [
      {
        'primary': {'usedPercent': 0}
      }
    ]);
    expect(result.toString(), isNot(contains('fixture-secret')));
  });

  testWidgets('login can be canceled and signed-in facts are displayed',
      (tester) async {
    final host = _Account();
    addTearDown(host.changes.close);
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: CodexAccountCard(host: host, canLogin: true))));
    await tester.pump();
    await tester.tap(find.text('用设备码'));
    await tester.pump();
    expect(find.text('FIXTURE'), findsOneWidget);
    expect(find.text('打开浏览器'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pump();
    expect(host.canceled, true);
    expect(find.text('FIXTURE'), findsNothing);

    host.status = {
      'status': 'signedIn',
      'email': 'test@example.invalid',
      'plan': 'plus',
      'usage': {'lifetimeTokens': 123},
      'rateLimits': [
        {
          'primary': {'windowDurationMins': 300, 'usedPercent': 42}
        }
      ],
    };
    host.changes.add(null);
    await tester.pumpAndSettle();
    expect(find.text('test@example.invalid'), findsOneWidget);
    expect(find.text('plus'), findsOneWidget);
    expect(find.text('累计用了 123 token'), findsOneWidget);
    expect(find.text('5 小时'), findsOneWidget);
    expect(find.textContaining('已用 42%'), findsOneWidget);
  });

  testWidgets('existing configuration has no login controls', (tester) async {
    final host = _Account();
    addTearDown(host.changes.close);
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: CodexAccountCard(host: host, canLogin: false))));
    await tester.pump();
    expect(find.text('还没有登录'), findsOneWidget);
    expect(find.text('登录'), findsNothing);
    expect(find.text('用设备码'), findsNothing);
  });

  Future<_Account> card(WidgetTester tester, Map<String, Object?> status,
      {required bool canLogin}) async {
    final host = _Account()..status = status;
    addTearDown(host.changes.close);
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: CodexAccountCard(host: host, canLogin: canLogin))));
    await tester.pump();
    return host;
  }

  for (final canLogin in [false, true]) {
    testWidgets(
        'a provider with its own key is not shown signed out (#1179, '
        'canLogin=$canLogin)', (tester) async {
      await card(tester, {'status': 'notRequired', 'readOnly': !canLogin},
          canLogin: canLogin);
      expect(find.text('无需登录'), findsOneWidget);
      expect(find.text('该服务无需 ChatGPT 登录'), findsOneWidget);
      expect(find.text('还没有登录'), findsNothing);
      expect(find.text('这台电脑的 Codex 配置没有登录 ChatGPT'), findsNothing);
      expect(find.text('登录'), findsNothing);
    });
  }

  testWidgets('the Codex home and program the account is read from are shown',
      (tester) async {
    await card(
        tester,
        {
          'status': 'signedOut',
          'home': '/fixture/next/codex-chatgpt',
          'executable': '/fixture/codex-runtime/codex',
        },
        canLogin: true);
    expect(find.textContaining('配置目录 /fixture/next/codex-chatgpt'),
        findsOneWidget);
    expect(find.textContaining('Codex 程序 /fixture/codex-runtime/codex'),
        findsOneWidget);
  });

  testWidgets('a login that cannot start says why', (tester) async {
    final host = await card(tester, {'status': 'signedOut'}, canLogin: true);
    host.loginFailure = StateError(
        'Codex 没能开始登录：failed to start login server: port 1455 is in use');
    await tester.tap(find.text('登录'));
    await tester.pump();
    expect(
        find.text(
            'Codex 没能开始登录：failed to start login server: port 1455 is in use'),
        findsOneWidget);
    // Anything else is still short.
    host.loginFailure = const FormatException('unexpected');
    await tester.tap(find.text('用设备码'));
    await tester.pump();
    expect(find.text('没能完成'), findsOneWidget);
  });

  testWidgets('a login Codex refused says why', (tester) async {
    await card(
        tester,
        {
          'status': 'signedOut',
          'loginState': 'failed',
          'loginError': 'access_denied',
        },
        canLogin: true);
    expect(find.text('没有完成授权：access_denied'), findsOneWidget);
  });

  testWidgets('signed out here but in on this computer points to 已有配置',
      (tester) async {
    await card(tester, {'status': 'signedOut', 'systemSignedIn': true},
        canLogin: true);
    expect(find.text('这台电脑的 Codex 已登录，改用「已有配置」就不用再登录'), findsOneWidget);
    expect(find.text('登录'), findsOneWidget);
  });
}
