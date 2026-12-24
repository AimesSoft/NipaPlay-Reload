import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/player_abstraction/player_abstraction.dart';
import 'package:nipaplay/themes/cupertino/widgets/player_menu/cupertino_subtitle_list_pane.dart';
import 'package:nipaplay/themes/nipaplay/widgets/subtitle_list_menu.dart';
import 'package:nipaplay/utils/video_player_state.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Player extends Fake implements AbstractPlayer {
  @override
  bool get supportsExternalSubtitles => false;
  @override
  List<int> get activeSubtitleTracks => [];
  @override
  void setDecoders(PlayerMediaType type, List<String> decoders) {}
  @override
  void setProperty(String key, String value) {}
  @override
  void dispose() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late File file;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('subtitle-list-');
    file = await File('${root.path}/Episode.01.vtt').writeAsString(
      'WEBVTT\n\n00:00.000 --> 00:01.500\nFirst cue\n\n'
      '00:02.000 --> 00:04.000\nSecond cue\n',
    );
  });
  tearDownAll(() => root.delete(recursive: true));

  for (final phone in [false, true]) {
    testWidgets('short subtitle list uses the loaded track (phone $phone)',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      final player =
          VideoPlayerState.forSettings(Player.withDelegate(_Player()));
      final manager = player.subtitleManager;
      await tester.runAsync(() async {
        manager.setExternalSubtitle(file.path);
        await manager.preloadSubtitleFile(file.path);
      });
      final initial = manager.getCachedSubtitle(file.path);
      expect(initial, hasLength(2));
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: player,
          child: MaterialApp(
            home: Scaffold(
              body: phone
                  ? CupertinoSubtitleListPane(videoState: player)
                  : SubtitleListMenu(onClose: () {}),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 550));
      for (var i = 0;
          i < 20 && find.text('First cue').evaluate().isEmpty;
          i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(tester.takeException(), isNull);
      expect(find.text('First cue'), findsOneWidget);
      expect(find.text('Second cue'), findsOneWidget);
      expect(manager.getCachedSubtitle(file.path), same(initial));
      await tester.pumpWidget(const SizedBox.shrink());
      player.dispose();
      await tester.pump(const Duration(seconds: 1));
    });
  }
}
