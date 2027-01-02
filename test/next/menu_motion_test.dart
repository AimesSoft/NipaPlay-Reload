import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:nipaplay/next/ui/settings/section_accounts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/next/ui/shell/shell_controller.dart';
import 'package:nipaplay/next/ui/theme/tokens.dart';

class _Probe extends AlwaysStoppedAnimation<double> {
  _Probe() : super(0.5);
  int registrations = 0;

  @override
  void addStatusListener(AnimationStatusListener listener) {
    registrations++;
    super.addStatusListener(listener);
  }
}

void main() {
  testWidgets('hiding Account cancels an armed logout', (tester) async {
    var calls = 0;
    Widget view(bool show) => MaterialApp(
          home: Material(
            child: Center(
              child: Visibility(
                visible: show,
                maintainState: true,
                child: ConfirmPill(
                  label: 'Logout',
                  confirm: 'Confirm',
                  onConfirm: () => calls++,
                ),
              ),
            ),
          ),
        );
    await tester.pumpWidget(view(true));
    await tester.tap(find.text('Logout'));
    await tester.pump();
    expect(find.text('Confirm'), findsOneWidget);
    await tester.pumpWidget(view(false));
    await tester.pumpWidget(view(true));
    await tester.tap(find.text('Logout'));
    await tester.pump();
    expect(calls, 0);
    await tester.tap(find.text('Confirm'));
    expect(calls, 1);
    await tester.pumpWidget(const SizedBox());
  });

  test('Windows switches directly and other targets retain timing', () {
    final previous = debugDefaultTargetPlatformOverride;
    try {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      expect(NextMotion.tabDuration(220), Duration.zero);
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      expect(NextMotion.tabDuration(220), const Duration(milliseconds: 220));
    } finally {
      debugDefaultTargetPlatformOverride = previous;
    }
  });

  testWidgets('creating page transitions adds no parent status listeners',
      (tester) async {
    final parent = _Probe();
    await tester.pumpWidget(Builder(builder: (context) {
      for (var i = 0; i < 100; i++) {
        nextPageTransition(context, parent, const SizedBox());
      }
      return const SizedBox();
    }));
    expect(parent.registrations, 0);
  });
}
