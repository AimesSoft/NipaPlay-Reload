import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/settings/launch_at_login_setting.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('nipaplay/launch_at_login');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  late bool enabled;
  late bool failed;
  ValueChanged<bool>? change;
  final setting = LaunchAtLoginSetting(builder: (value, error, onChanged) {
    enabled = value;
    failed = error;
    change = onChanged;
    return const SizedBox();
  });

  testWidgets('opening only reads, then enabling and disabling use Windows',
      (tester) async {
    var shortcut = false;
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'setEnabled') shortcut = call.arguments as bool;
      return shortcut;
    });
    await tester.pumpWidget(setting);
    await tester.pumpAndSettle();
    expect(calls, ['isEnabled']);
    expect(enabled, isFalse);
    change!(true);
    await tester.pumpAndSettle();
    expect(enabled, isTrue);
    expect(shortcut, isTrue);
    change!(false);
    await tester.pumpAndSettle();
    expect(enabled, isFalse);
    expect(shortcut, isFalse);
    expect(failed, isFalse);
    expect(calls, ['isEnabled', 'setEnabled', 'setEnabled']);
  });

  testWidgets(
      'serializes changes and retains the last confirmed state on error',
      (tester) async {
    final pending = Completer<bool>();
    var writes = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'isEnabled') return true;
      writes++;
      return pending.future;
    });
    await tester.pumpWidget(setting);
    await tester.pumpAndSettle();
    expect(enabled, isTrue);
    change!(false);
    change!(false);
    await tester.pump();
    expect(writes, 1);
    expect(change, isNull);
    pending.completeError(PlatformException(code: 'startup_shortcut'));
    await tester.pumpAndSettle();
    expect(enabled, isTrue);
    expect(failed, isTrue);
    expect(change, isNotNull);
  });

  testWidgets('failed read disables editing until a successful resume',
      (tester) async {
    var readable = false;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (!readable) throw PlatformException(code: 'startup_shortcut');
      return true;
    });
    await tester.pumpWidget(setting);
    await tester.pumpAndSettle();
    expect(failed, isTrue);
    expect(change, isNull);
    readable = true;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(failed, isFalse);
    expect(enabled, isTrue);
    expect(change, isNotNull);
  });
}
