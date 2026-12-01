import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/next/player/next_playback.dart';
import 'package:nipaplay/next/subtitles/library.dart';
import 'package:nipaplay/next/subtitles/locations.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'media_test_support.dart';

/// A video on an SMB or WebDAV source has no local path: its subtitles are
/// kept by its file id and applied from the library's local copies, and the
/// video itself is never read for them.
void main() {
  group('where a file is for its subtitles', () {
    const device = 'this-device';
    Map<String, Object?> row(String locator, String source,
            {String owner = device, int available = 1}) =>
        {
          'file_id': 'file-1',
          'locator': locator,
          'source': source,
          'owner_device_id': owner,
          'available': available,
        };

    test('its local path first', () {
      expect(
          subtitleTargetLocator([
            row('smb://conn/share/a.mkv', 'remote'),
            row(r'D:\anime\a.mkv', 'local'),
          ], device),
          (locator: r'D:\anime\a.mkv', local: true));
    });

    test('else its SMB or WebDAV locator', () {
      expect(
          subtitleTargetLocator([
            row('smb://conn/share/a.mkv', 'remote'),
          ], device),
          (locator: 'smb://conn/share/a.mkv', local: false));
      expect(
          subtitleTargetLocator([
            row('https://jf.example/items/1', 'jellyfin@server'),
            row('webdav://conn/a.mkv', 'webdav:conn'),
          ], device),
          (locator: 'webdav://conn/a.mkv', local: false));
      // One that is available before one that is not.
      expect(
          subtitleTargetLocator([
            row('smb://old/share/a.mkv', 'remote', available: 0),
            row('smb://conn/share/a.mkv', 'remote'),
          ], device)
              ?.locator,
          'smb://conn/share/a.mkv');
    });

    test("never another source's locator, whose subtitles never load", () {
      for (final other in [
        row('https://jf.example/items/1', 'jellyfin@server'),
        row('https://emby.example/items/1', 'emby@server'),
        row('mesh://peer/a.mkv', 'remote'),
      ]) {
        expect(subtitleTargetLocator([other], device), isNull,
            reason: other['locator'] as String);
      }
      // Even when the SMB one is unavailable and the other one is not.
      expect(
          subtitleTargetLocator([
            row('https://jf.example/items/1', 'jellyfin@server'),
            row('smb://conn/share/a.mkv', 'remote', available: 0),
          ], device)
              ?.locator,
          'smb://conn/share/a.mkv');
    });

    test('only on this device', () {
      expect(
          subtitleTargetLocator([
            row('/elsewhere/a.mkv', 'local', owner: 'other'),
            row('smb://conn/share/a.mkv', 'remote', owner: 'other'),
          ], device),
          isNull);
      expect(subtitleTargetLocator(const [], device), isNull);
    });

    test('SMB and WebDAV library locators are told apart', () {
      expect(isRemoteLibraryLocator('smb://conn/share/a.mkv'), isTrue);
      expect(isRemoteLibraryLocator('WebDAV://conn/a.mkv'), isTrue);
      expect(isRemoteLibraryLocator('http://127.0.0.1/smb/stream'), isFalse);
      expect(isRemoteLibraryLocator('mesh://peer/a'), isFalse);
      expect(isRemoteLibraryLocator(r'C:\a.mkv'), isFalse);
    });
  });

  group('a video on an SMB source', () {
    late MediaFixture f;
    late SubtitleLibrary library;
    var probes = 0;
    const video = 'smb://conn-1/anime/show01.mkv';

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      probes = 0;
      f = MediaFixture();
      await f.open();
      library = SubtitleLibrary(f.service, f.root, probe: (_) async {
        probes++;
        return {'subtitles': []};
      });
    });
    tearDown(() async {
      await library.close();
      await f.close();
    });

    Future<File> srt(String name) async =>
        File('${f.root.path}/$name').writeAsString(
            '1\n00:00:00,000 --> 00:00:04,000\n远程视频的字幕\n');

    test('takes an imported subtitle and chooses it', () async {
      final id = await f.identities.ensureFile(video);
      final source = await srt('incoming.srt');
      final result = await library.importSubtitle({
        'fileId': id,
        'filePath': source.path,
        'language': 'zh-Hans',
        'source': {'label': 'test'}
      }, Invocation(origin: 'mcp'));
      expect(result['saved'], isTrue);
      final track = result['track'] as Map;
      final facts = await library.facts(id);
      expect((facts['tracks'] as List).single['id'], track['id']);
      expect((facts['selection'] as Map)['trackId'], track['id']);
      expect(probes, 0);
    });

    test('a file with no location on this device is still refused', () async {
      final id = await f.identities.ensureFile(video);
      await f.identities.database.update(
          'media_locations', {'owner_device_id': 'another-device'},
          where: 'file_id=?', whereArgs: [id]);
      final source = await srt('incoming.srt');
      await expectLater(
          library.importSubtitle({
            'fileId': id,
            'filePath': source.path,
            'language': 'zh-Hans',
            'source': {'label': 'test'}
          }, Invocation(origin: 'mcp')),
          throwsA(isA<Failure>()
              .having((e) => e.code, 'code', FailureCode.unavailable)));
    });

    test('a file only on another kind of source is refused', () async {
      final id =
          await f.identities.ensureFile('https://jf.example/items/1/stream');
      final source = await srt('incoming.srt');
      await expectLater(
          library.importSubtitle({
            'fileId': id,
            'filePath': source.path,
            'language': 'zh-Hans',
            'source': {'label': 'test'}
          }, Invocation(origin: 'mcp')),
          throwsA(isA<Failure>()
              .having((e) => e.code, 'code', FailureCode.unavailable)));
      expect((await library.facts(id))['tracks'], isEmpty);
      expect(probes, 0);
    });

    test('gets its stored subtitle when it plays, without being probed',
        () async {
      final id = await f.identities.ensureFile(video);
      final source = await srt('incoming.srt');
      final imported = await library.importSubtitle({
        'fileId': id,
        'filePath': source.path,
        'language': 'zh-Hans',
        'title': '中文',
        'source': {'label': 'test'}
      }, Invocation(origin: 'mcp'));
      final saved = (imported['track'] as Map)['path'] as String;
      final player = _Player(video);
      expect(await library.loadForPlayback(player, video), isTrue);
      expect(player.log, ['offer $saved 中文', 'apply $saved 中文']);
      expect(probes, 0);
      // Nothing new was registered for the video.
      expect(await f.identities.registeredFileId(video), id);
    });

    test('a local copy that is gone is passed over', () async {
      final id = await f.identities.ensureFile(video);
      final imported = await library.importSubtitle({
        'fileId': id,
        'filePath': (await srt('incoming.srt')).path,
        'language': 'zh-Hans',
        'source': {'label': 'test'}
      }, Invocation(origin: 'mcp'));
      await File((imported['track'] as Map)['path'] as String).delete();
      final player = _Player(video);
      expect(await library.loadForPlayback(player, video), isTrue);
      expect(player.log, isEmpty);
    });

    test('one the library does not know, or another remote URL, is left',
        () async {
      final player = _Player('smb://conn-1/anime/unknown.mkv');
      expect(await library.loadForPlayback(player, player.path!), isFalse);
      expect(await f.identities.registeredFileId(player.path!), isNull);
      final http = _Player('https://example.com/a.mkv');
      expect(await library.loadForPlayback(http, http.path!), isFalse);
      expect(player.log, isEmpty);
      expect(http.log, isEmpty);
    });
  });
}

final class _Player implements SubtitleTarget {
  _Player(this.path);
  @override
  final String? path;
  final log = <String>[];

  @override
  Future<void> offer(String playbackPath, String title) async =>
      log.add('offer $playbackPath $title');
  @override
  Future<void> applyEmbedded(int index) async => log.add('embedded $index');
  @override
  Future<void> applyExternal(String playbackPath, String title) async =>
      log.add('apply $playbackPath $title');
  @override
  Future<void> clear() async => log.add('clear');
  @override
  Future<void> reapply(
          String fileId, List<JsonMap> tracks, JsonMap? selected) async =>
      log.add('reapply');
  @override
  set loader(Future<bool> Function(String path)? loader) {}
  @override
  set selection(
      Future<void> Function(String path, int? index, String? external)?
          selection) {}
}
