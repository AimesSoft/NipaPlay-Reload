import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/pages/media_server_detail_page.dart';

void main() {
  testWidgets('starting Emby playback closes the original detail route',
      (tester) async {
    final playback = Completer<void>();

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showDialog<void>(
              context: context,
              builder: (dialogContext) => AlertDialog(
                content: const Text('episode-detail'),
                actions: [
                  TextButton(
                    onPressed: () {
                      unawaited(startEmbyPlaybackAndCloseDetail(
                        detailNavigator: Navigator.of(dialogContext),
                        startPlayback: () => playback.future,
                      ));
                    },
                    child: const Text('play'),
                  ),
                ],
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('play'));
    await tester.pumpAndSettle();
    expect(find.text('episode-detail'), findsNothing);

    playback.complete();
    await tester.pumpAndSettle();
  });

  testWidgets('failed Emby playback still closes the detail route',
      (tester) async {
    Object? caughtError;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showDialog<void>(
              context: context,
              builder: (dialogContext) => AlertDialog(
                content: const Text('episode-detail'),
                actions: [
                  TextButton(
                    onPressed: () async {
                      try {
                        await startEmbyPlaybackAndCloseDetail(
                          detailNavigator: Navigator.of(dialogContext),
                          startPlayback: () async => throw StateError('failed'),
                        );
                      } on StateError catch (error) {
                        caughtError = error;
                      }
                    },
                    child: const Text('play'),
                  ),
                ],
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('play'));
    await tester.pumpAndSettle();

    expect(find.text('episode-detail'), findsNothing);
    expect(caughtError, isA<StateError>());
  });
}
