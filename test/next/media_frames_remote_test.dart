import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/next/capabilities/media_frames.dart';
import 'package:path/path.dart' as ppath;

/// media.frames on a library file of an SMB or WebDAV source: the stable
/// locator is read through the local proxy, and the result names the
/// locator, never the proxy address.
void main() {
  late Directory root;
  late _Engine engine;
  late List<String> asked;
  const proxy =
      'http://127.0.0.1:33221/smb/stream?conn=NAS&path=%2Fanime%2Fa.mkv';

  setUp(() async {
    root = await Directory.systemTemp.createTemp('media-frames-remote');
    engine = _Engine();
    asked = [];
  });
  tearDown(() => root.delete(recursive: true));

  Harness harness(
          {Future<String?> Function(String)? remote,
          Future<String?> Function(int, int)? episode}) =>
      Harness([
        MediaFramesCapability(
            engine: engine,
            outputRoot: () async =>
                Directory(ppath.join(root.path, 'media-frames')),
            episodePath: episode,
            remoteUrl: (locator) async {
              asked.add(locator);
              return remote == null ? null : remote(locator);
            })
      ]);

  Future<Outcome> call(Harness h, JsonMap input) =>
      h.invokeJson('media.frames', input, Invocation(origin: 'test'));

  test('an smb:// locator opens its proxy address', () async {
    final h = harness(
        remote: (l) async => l == 'smb://conn-1/anime/a.mkv' ? proxy : null);
    final outcome = await call(h, {
      'path': 'smb://conn-1/anime/a.mkv',
      'atMs': [1000],
      'format': 'png',
    });
    expect(outcome, isA<Completed>(),
        reason: '${outcome.toEnvelope()}');
    final result = (outcome as Completed).value.toJson();
    expect(engine.opened, [proxy]);
    expect(asked, ['smb://conn-1/anime/a.mkv']);
    // The locator as given; the proxy address does not leave.
    expect(result['source'], 'smb://conn-1/anime/a.mkv');
    expect(result['taken'], 1);
  });

  test('a webdav:// locator does too', () async {
    final h = harness(remote: (_) async => 'http://127.0.0.1:1/dav/a.mkv');
    final outcome = await call(h, {
      'path': 'webdav://conn-2/a.mkv',
      'atMs': [0],
      'format': 'png',
    });
    expect(outcome, isA<Completed>(),
        reason: '${outcome.toEnvelope()}');
    expect(engine.opened, ['http://127.0.0.1:1/dav/a.mkv']);
    expect((outcome as Completed).value.toJson()['source'],
        'webdav://conn-2/a.mkv');
  });

  test('an episode on an SMB source is found and read the same way',
      () async {
    final h = harness(
        remote: (_) async => proxy,
        episode: (anime, episode) async =>
            anime == 7 && episode == 8 ? 'smb://conn-1/anime/a.mkv' : null);
    final outcome = await call(h, {
      'animeId': 7,
      'episodeId': 8,
      'atMs': [5],
      'format': 'png',
    });
    expect(outcome, isA<Completed>(),
        reason: '${outcome.toEnvelope()}');
    expect(engine.opened, [proxy]);
  });

  test('a locator whose connection is not on this device is not found',
      () async {
    final h = harness();
    final outcome = await call(h, {
      'path': 'smb://gone/anime/a.mkv',
      'atMs': [1],
    });
    expect(outcome, isA<Failed>());
    expect('${outcome.toEnvelope()}', contains('No SMB or WebDAV connection'));
    expect(asked, ['smb://gone/anime/a.mkv']);
    expect(engine.opened, isEmpty);
  });

  test('a resolver that fails says why without the locator', () async {
    final h = harness(
        remote: (_) async => throw const FormatException('user:secret@nas'));
    final outcome = await call(h, {
      'path': 'smb://conn-1/anime/a.mkv',
      'atMs': [1],
    });
    expect(outcome, isA<Failed>());
    final text = '${outcome.toEnvelope()}';
    expect(text, contains('FormatException'));
    expect(text, isNot(contains('secret')));
    expect(engine.opened, isEmpty);
  });

  test('what the decoder says of the address names the locator instead',
      () async {
    const direct = 'https://user:pw@dav.example/media/a.mkv';
    engine.openError = StateError('cannot open $direct: 401');
    final h = harness(remote: (_) async => direct);
    final outcome = await call(h, {
      'path': 'webdav://conn-2/a.mkv',
      'atMs': [1],
    });
    expect(outcome, isA<Failed>());
    final text = '${outcome.toEnvelope()}';
    expect(text, contains('webdav://conn-2/a.mkv'));
    expect(text, isNot(contains('pw@')));
    expect(text, isNot(contains('dav.example')));
    expect(
        mediaFramesScrub('at http://u:p@h/x', 'http://other', 'smb://c/x'),
        'at http://h/x');
    expect(mediaFramesScrub('same $direct', direct, direct), 'same $direct');
  });

  test('other schemes are still refused without asking the resolver',
      () async {
    final h = harness(remote: (_) async => proxy);
    for (final path in ['ftp://x/y.mkv', 'mesh://peer/file']) {
      expect(await call(h, {'path': path, 'atMs': [1]}), isA<Failed>(),
          reason: path);
    }
    expect(asked, isEmpty);
    expect(engine.opened, isEmpty);
  });
}

class _Engine implements FrameEngine {
  final opened = <String>[];
  Object? openError;

  @override
  String get name => 'fake';

  @override
  Future<FrameSource> open(String source,
      {int? width,
      int? maxEdge,
      String format = 'jpeg',
      required Duration timeout}) async {
    opened.add(source);
    if (openError case final error?) throw error;
    return _Source();
  }
}

class _Source implements FrameSource {
  @override
  String get engine => 'fake';
  @override
  int? get durationMs => 600000;
  @override
  int? get videoWidth => 64;
  @override
  int? get videoHeight => 36;

  @override
  Future<RawFrame> frameAt(int atMs) async => RawFrame(
      width: 64,
      height: 36,
      rgba: Uint8List(0),
      timestampMs: atMs,
      png: Uint8List.fromList(const [0x89, 0x50, 0x4E, 0x47]));

  @override
  Future<void> close() async {}
}
