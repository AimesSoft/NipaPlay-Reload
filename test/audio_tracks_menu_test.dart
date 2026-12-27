import 'package:flutter/cupertino.dart' show CupertinoIcons;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/player_abstraction/player_abstraction.dart';
import 'package:nipaplay/themes/cupertino/widgets/player_menu/cupertino_audio_tracks_pane.dart';
import 'package:nipaplay/themes/nipaplay/widgets/audio_tracks_menu.dart';
import 'package:nipaplay/utils/video_player_state.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Player extends Fake implements AbstractPlayer, ExternalAudioPlayer {
  @override
  PlayerMediaInfo mediaInfo = PlayerMediaInfo(duration: 30000);
  @override
  List<int> activeAudioTracks = [0];
  @override
  final ValueNotifier<int> audioTrackChanges = ValueNotifier<int>(0);
  @override
  void dispose() => audioTrackChanges.dispose();
  @override
  bool get supportsExternalSubtitles => false;
  @override
  List<int> get activeSubtitleTracks => [];
  @override
  void setDecoders(PlayerMediaType type, List<String> decoders) {}
  @override
  void setProperty(String key, String value) {}
}

PlayerAudioStreamInfo _audio(String title, String? language) =>
    PlayerAudioStreamInfo(
      codec:
          PlayerAudioCodecParams(name: 'aac', channels: 2, sampleRate: 44100),
      title: title,
      language: language,
      isExternal: true,
      rawRepresentation: title,
    );

void main() {
  for (final phone in [false, true]) {
    testWidgets('暂停时没有音轨也能打开菜单，随后显示和切换外挂音轨 phone=$phone', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final delegate = _Player();
      final player = VideoPlayerState.forSettings(
        Player.withDelegate(delegate),
        initialStatus: PlayerStatus.paused,
      );
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: player,
          child: MaterialApp(
              home: Scaffold(
                  body: Stack(children: [
            if (phone)
              CupertinoAudioTracksPane(videoState: player)
            else
              AudioTracksMenu(onClose: () {}),
          ]))),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('未检测到可切换的音频轨道'), findsOneWidget);
      delegate.mediaInfo = PlayerMediaInfo(duration: 30000, audio: [
        _audio('主声道', 'zho'),
        _audio('日本語', ''),
      ]);
      delegate.audioTrackChanges.value++;
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.textContaining('[外挂] 主声道'), findsOneWidget);
      expect(find.textContaining('中文'), findsOneWidget);
      expect(find.textContaining('日语'), findsOneWidget);
      final selected = find.byIcon(
          phone ? CupertinoIcons.check_mark_circled_solid : Icons.check_circle);
      expect(selected, findsOneWidget);
      final start = tester.getCenter(selected);
      await tester.tap(find.textContaining('[外挂] 日本語'));
      await tester.pumpAndSettle();
      expect(delegate.activeAudioTracks, [1]);
      expect(tester.getCenter(selected).dy, greaterThan(start.dy));
      expect(player.status, PlayerStatus.paused);
      await tester.pumpWidget(const SizedBox.shrink());
      player.dispose();
    });
  }
}
