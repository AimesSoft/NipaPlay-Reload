import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:nipaplay/models/media_server_playback.dart';
import 'package:nipaplay/themes/cupertino/widgets/player_menu/cupertino_playback_info_pane.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/player_abstraction/mdk_player_adapter_io.dart';
import 'package:nipaplay/player_abstraction/player_abstraction.dart';
import 'package:nipaplay/themes/nipaplay/widgets/playback_info_menu.dart';
import 'package:nipaplay/utils/video_player_state.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Mdk extends Fake implements MdkPlayerAdapter {
  int views = 0;
  int synchronous = 0;
  int asynchronous = 0;
  @override
  final ValueNotifier<int> audioTrackChanges = ValueNotifier(0);
  @override
  final ValueNotifier<bool> buffering = ValueNotifier(false);
  @override
  List<int> activeAudioTracks = [1];
  @override
  List<int> get activeSubtitleTracks => [];
  @override
  bool get supportsExternalSubtitles => false;
  @override
  PlayerMediaInfo get mediaInfo {
    views++;
    return PlayerMediaInfo(duration: 30000, video: [
      PlayerVideoStreamInfo(
          codec: PlayerVideoCodecParams(
              width: 3840,
              height: 2160,
              name: 'hevc',
              bitRate: 5600000,
              frameRate: 23.976),
          codecName: 'hevc')
    ], audio: [
      PlayerAudioStreamInfo(
          codec: PlayerAudioCodecParams(
              name: 'aac', channels: 2, sampleRate: 44100),
          rawRepresentation: 'original'),
      PlayerAudioStreamInfo(
          codec: PlayerAudioCodecParams(
              name: 'flac', channels: 6, sampleRate: 48000, bitRate: 1400000),
          rawRepresentation: 'sidecar',
          isExternal: true,
          metadata: {
            'Authorization': 'Bearer sample-input',
            'record': 'https://media.example/track?api_key=should-hide'
          }),
    ]);
  }

  @override
  Map<String, dynamic> getDetailedMediaInfo() {
    synchronous++;
    return {'kernel': 'MDK'};
  }

  Completer<Map<String, dynamic>>? wait;
  @override
  Future<Map<String, dynamic>> getDetailedMediaInfoAsync() async {
    asynchronous++;
    if (wait != null) return wait!.future;
    return {
      'kernel': 'MDK',
      'note': 'https://user:pass@media.example/movie',
      'cookie': 'fake-cookie'
    };
  }

  @override
  void setProperty(String key, String value) {}
  @override
  void setDecoders(PlayerMediaType type, List<String> decoders) {}
  @override
  void dispose() {}
  @override
  Future<void> disposeAsync() async {}
}

class _SessionState extends VideoPlayerState {
  _SessionState(super.suppliedPlayer, String path, this.session)
      : super.forSettings(
            initialStatus: PlayerStatus.paused,
            initialVideoPath: path,
            initialDuration: const Duration(seconds: 30));
  final PlaybackSession? session;
  @override
  PlaybackSession? get currentPlaybackSession => session;
  @override
  String? get currentActualPlayUrl => session?.streamUrl;
}

void main() {
  const path = 'https://video.example/episode-1.mkv?sign=private-value';
  late _Mdk driver;
  late VideoPlayerState state;
  late String? copied;
  Future<void> open(WidgetTester tester,
      {String source = path,
      PlaybackSession? session,
      bool phone = false}) async {
    SharedPreferences.setMockInitialValues({'player_kernel': 'FVP'});
    driver = _Mdk();
    state = _SessionState(Player.withDelegate(driver), source, session);
    copied = null;
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'];
      }
      return null;
    });
    addTearDown(() {
      tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
      state.dispose();
    });
    await tester.pumpWidget(ChangeNotifierProvider.value(
        value: state,
        child: MaterialApp(
            home: Scaffold(
                body: Stack(children: [
          if (phone)
            CupertinoPlaybackInfoPane(videoState: state)
          else
            PlaybackInfoMenu(onClose: () {})
        ])))));
    await tester.pumpAndSettle();
  }

  testWidgets('使用实际内核和当前音轨参数，不报告未测量的网络延迟', (tester) async {
    await open(tester);
    expect(find.text('hevc'), findsOneWidget);
    expect(find.text('23.98 fps'), findsOneWidget);
    expect(find.text('5600 kbps'), findsOneWidget);
    expect(find.text('flac'), findsOneWidget);
    expect(find.text('48000 Hz'), findsOneWidget);
    expect(find.text('1400 kbps'), findsOneWidget);
    expect(find.text('aac'), findsNothing);
    expect(find.textContaining('50ms'), findsNothing);
    expect(find.text('良好'), findsNothing);
    driver.buffering.value = true;
    await tester.pump();
    expect(find.text('缓冲中'), findsOneWidget);
    await state.selectEmbeddedAudioTrack(0);
    await tester.pumpAndSettle();
    expect(find.text('aac'), findsOneWidget);
    expect(find.text('44100 Hz'), findsOneWidget);
    expect(find.text('flac'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('面板一次更新只读取一次媒体信息和至多一次详细信息', (tester) async {
    await open(tester);
    driver.views = driver.synchronous = driver.asynchronous = 0;
    driver.audioTrackChanges.value++;
    await tester.pump();
    expect(driver.views, lessThanOrEqualTo(1));
    expect(driver.synchronous, lessThanOrEqualTo(1));
    expect(driver.asynchronous, 0);
  });

  testWidgets('复制诊断保留编解码器和当前内核，过滤地址认证和嵌套凭据', (tester) async {
    await open(tester);
    await tester.tap(find.text('复制诊断'));
    await tester.pump();
    expect(copied, isNotNull);
    for (final hidden in [
      'sample-input',
      'should-hide',
      'private-value',
      'fake-cookie',
      'user:pass'
    ]) {
      expect(copied, isNot(contains(hidden)));
    }
    final json = jsonDecode(copied!) as Map;
    expect(json['kernel'], 'MDK');
    expect(json['mediaInfo']['video'][0]['codec'], 'hevc');
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
  });

  testWidgets('复制诊断时关闭面板，不改剪贴板', (tester) async {
    await open(tester);
    final wait = driver.wait = Completer<Map<String, dynamic>>();
    await tester.tap(find.text('复制诊断'));
    await tester.pumpWidget(const SizedBox.shrink());
    wait.complete({'kernel': 'old'});
    await tester.pump();
    expect(copied, isNull);
    expect(tester.takeException(), isNull);
  });
  for (final source in ['webdav://id/video.mkv', 'smb://host/episode.mp4']) {
    testWidgets('识别稳定远程来源 $source', (tester) async {
      await open(tester, source: source);
      expect(find.text('本地文件'), findsNothing);
      expect(find.textContaining(source.startsWith('smb') ? 'SMB' : 'WebDAV'),
          findsWidgets);
    });
  }

  for (final server in ['emby', 'jellyfin']) {
    for (final transcode in [true, false]) {
      testWidgets('$server 以真实会话为准，转码=$transcode', (tester) async {
        await open(tester,
            source: '$server://item-1',
            session: PlaybackSession(
              itemId: 'item-1',
              isTranscoding: transcode,
              streamUrl: transcode
                  ? 'https://example.test/current'
                  : 'https://example.test/stream.mkv',
              transcodingProtocol: transcode ? 'hls' : null,
            ));
        expect(find.text(transcode ? 'HLS 转码' : '直接播放'), findsOneWidget);
        expect(find.text('流转码'), findsNothing);
      });
    }
  }

  testWidgets('Cupertino 播放信息不暴露播放地址中的认证值', (tester) async {
    await open(tester, phone: true);
    expect(find.text('当前源'), findsOneWidget);
    expect(find.textContaining('private-value'), findsNothing);
  });
}
