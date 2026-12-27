import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:nipaplay/player_abstraction/player_abstraction.dart';
import 'package:nipaplay/utils/timeline_preview_session.dart';

class _PreviewPlayer extends Fake implements AbstractPlayer, AsyncSeekPlayer {
  @override
  String media = '';
  @override
  double volume = 1;
  @override
  PlayerPlaybackState state = PlayerPlaybackState.stopped;
  @override
  PlayerMediaInfo get mediaInfo => PlayerMediaInfo(duration: 26000);
  final prepared = Completer<void>();
  final seeking = Completer<void>();
  final seeks = <int>[];
  Completer<void>? holdPrepare;
  Completer<void>? holdSeek;
  int disposals = 0;
  int captures = 0;
  int textures = 0;
  bool fail = false;

  @override
  Future<void> prepare() async {
    prepared.complete();
    await holdPrepare?.future;
  }

  @override
  Future<int?> updateTexture() async => ++textures;

  @override
  Future<void> seekAndWait({required int position}) async {
    seeks.add(position);
    if (!seeking.isCompleted) seeking.complete();
    await holdSeek?.future;
  }

  @override
  Future<PlayerFrame?> snapshot({int width = 0, int height = 0}) async {
    captures++;
    if (fail) throw StateError('lost texture');
    final bytes = Uint8List(8 * 4 * 4 + 8);
    for (var i = 8; i < bytes.length; i += 4) {
      bytes[i] = 220;
      bytes[i + 3] = 255;
    }
    return PlayerFrame(
        width: 8, height: 4, bytes: Uint8List.sublistView(bytes, 8));
  }

  @override
  void dispose() => disposals++;
}

void main() {
  const source = 'http://127.0.0.1:1/webdav/stream?conn=test&path=test.mp4';
  late Directory root;
  late List<_PreviewPlayer> players;
  late TimelinePreviewSession session;
  late _PreviewPlayer player;

  TimelinePreviewSession start() => TimelinePreviewSession(
      directory: root,
      source: source,
      createPlayer: () {
        players.add(player);
        return player;
      });
  setUp(() async {
    root = await Directory.systemTemp.createTemp('np-preview-');
    players = [];
    player = _PreviewPlayer();
    session = start();
  });
  tearDown(() async {
    session.dispose();
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('prefetch never generates duplicate, unreachable or EOF thumbnails', () {
    for (final ms in [0, 1, 1500, 26000, 1199999, 3600000, 86400000]) {
      final duration = Duration(milliseconds: ms);
      final buckets = TimelinePreviewSession.prefetchBuckets(duration).toList();
      expect(buckets, hasLength(buckets.toSet().length));
      expect(buckets.length, lessThanOrEqualTo(80));
      if (ms == 0) {
        expect(buckets, isEmpty);
        expect(
            TimelinePreviewSession.bucketFor(Duration.zero, duration), isNull);
      } else {
        expect(buckets, contains(0));
        expect(buckets,
            contains(TimelinePreviewSession.bucketFor(duration, duration)));
      }
      for (final bucket in buckets) {
        expect(bucket, inInclusiveRange(0, ms - 1));
        expect(
            TimelinePreviewSession.bucketFor(
                Duration(milliseconds: bucket), duration),
            bucket);
      }
    }
    expect(TimelinePreviewSession.prefetchBuckets(const Duration(seconds: 26)),
        [0, 5000, 10000, 25000, 15000, 20000]);
  });

  test(
      'coalesces equal positions, serves only the latest wait and reuses disk cache',
      () async {
    player.holdSeek = Completer();
    final first = session.at(0);
    await player.seeking.future;
    expect(player.volume, 0);
    expect(player.media, source);
    expect(session.at(0), same(first));
    final superseded = session.at(5000);
    final wanted = session.at(10000);
    expect(session.at(10000), same(wanted));
    expect(await superseded, isNull);
    player.holdSeek!.complete();
    expect(await first, endsWith('thumb_0ms.jpg'));
    final path = await wanted;
    expect(path, endsWith('thumb_10000ms.jpg'));
    expect(player.seeks, [0, 10000]);
    expect(player.captures, 2);
    expect(player.textures, 1);
    expect(player.state, PlayerPlaybackState.paused);
    final image = img.decodeJpg(await File(path!).readAsBytes())!;
    expect(image.getPixel(0, 0).r, greaterThan(170));
    expect(image.getPixel(0, 0).b, lessThan(30));
    session.dispose();
    session = start();
    expect(await session.at(10000), path);
    expect(players, hasLength(1));
    await session.clear();
    expect(await root.exists(), isFalse);
  });

  for (final opening in [true, false]) {
    test(
        'closing during ${opening ? "prepare" : "seek"} cancels pending results and releases once',
        () async {
      final gate = Completer<void>();
      if (opening) {
        player.holdPrepare = gate;
      } else {
        player.holdSeek = gate;
      }
      final current = session.at(5000);
      await (opening ? player.prepared : player.seeking).future;
      final queued = session.at(15000);
      session.dispose();
      session.dispose();
      expect(await current, isNull);
      expect(await queued, isNull);
      expect(await session.at(15000), isNull);
      gate.complete();
      await Future<void>.delayed(Duration.zero);
      expect(player.disposals, 1);
      expect(player.captures, 0);
      expect(player.textures, opening ? 0 : 1);
      expect(await root.list().toList(), isEmpty);
    });
  }

  test('a new hover can recover from a lost native texture', () async {
    player.fail = true;
    expect(await session.at(5000), isNull);
    expect(player.disposals, 1);
    player = _PreviewPlayer();
    expect(await session.at(5000), endsWith('thumb_5000ms.jpg'));
    expect(players, hasLength(2));
  });
}
