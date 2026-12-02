import 'dart:ui';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/services/desktop_player_window_service.dart';

class _FakeSecondaryView extends TestFlutterView {
  _FakeSecondaryView(FlutterView view)
      : super(
          view: view,
          platformDispatcher: view.platformDispatcher as TestPlatformDispatcher,
          display: view.display as TestDisplay,
        );

  @override
  int get viewId => 706;

  @override
  void render(Scene scene, {Size? size}) {}

  @override
  void updateSemantics(SemanticsUpdate update) {}
}

class _StatefulPlayerSurface extends StatefulWidget {
  const _StatefulPlayerSurface({super.key});

  @override
  State<_StatefulPlayerSurface> createState() => _StatefulPlayerSurfaceState();
}

class _StatefulPlayerSurfaceState extends State<_StatefulPlayerSurface> {
  int transientControlState = 7;

  @override
  Widget build(BuildContext context) => ColoredBox(
        color: Colors.black,
        child: Text('$transientControlState'),
      );
}

void main() {
  group('desktop player window mode', () {
    testWidgets('reparents the same State subtree across FlutterViews',
        (tester) async {
      final key = GlobalKey<_StatefulPlayerSurfaceState>();
      var detached = false;
      late StateSetter setHostState;
      final secondary = _FakeSecondaryView(tester.view);

      await tester.pumpWidget(
        StatefulBuilder(
          builder: (context, setState) {
            setHostState = setState;
            return Directionality(
              textDirection: TextDirection.ltr,
              child: ViewAnchor(
                view: detached
                    ? View(
                        view: secondary,
                        child: Directionality(
                          textDirection: TextDirection.ltr,
                          child: _StatefulPlayerSurface(key: key),
                        ),
                      )
                    : null,
                child: detached
                    ? const SizedBox()
                    : _StatefulPlayerSurface(key: key),
              ),
            );
          },
        ),
      );
      final originalState = key.currentState;
      setHostState(() => detached = true);
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(key.currentState, same(originalState));
      expect(key.currentState?.transientControlState, 7);
    });

    testWidgets('hosts transient popup views beside regular windows',
        (tester) async {
      final secondary = _FakeSecondaryView(tester.view);
      final owner = Object();
      late BuildContext popupSourceContext;

      await tester.pumpWidget(
        DesktopMultiWindowHost(
          child: MaterialApp(
            home: Builder(
              builder: (context) {
                popupSourceContext = context;
                return const Text('main view');
              },
            ),
          ),
        ),
      );

      DesktopMultiWindow.attachTransientView(
        owner,
        View(
          view: secondary,
          child: DesktopMultiWindow.inheritTransientViewContext(
            popupSourceContext,
            const Icon(Icons.play_arrow, semanticLabel: 'popup view'),
          ),
        ),
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(find.byIcon(Icons.play_arrow), findsOneWidget);

      DesktopMultiWindow.detachTransientView(owner);
      await tester.pump();
      expect(find.byIcon(Icons.play_arrow), findsNothing);
    });

    test('normalizes invalid and extreme aspect ratios', () {
      expect(
          DesktopPlayerWindowService.normalizeAspectRatio(double.nan), 16 / 9);
      expect(DesktopPlayerWindowService.normalizeAspectRatio(0), 16 / 9);
      expect(DesktopPlayerWindowService.normalizeAspectRatio(0.1), 0.5);
      expect(DesktopPlayerWindowService.normalizeAspectRatio(8), 3);
    });

    test('keeps a video-shaped preferred window inside desktop bounds', () {
      expect(
        DesktopPlayerWindowService.preferredWindowSizeForAspect(16 / 9),
        const Size(960, 540),
      );
      expect(
        DesktopPlayerWindowService.minimumWindowSizeForAspect(16 / 9),
        const Size(640, 360),
      );
      expect(
        DesktopPlayerWindowService.preferredWindowSizeForAspect(9 / 16),
        const Size(540, 960),
      );
    });
  });
}
