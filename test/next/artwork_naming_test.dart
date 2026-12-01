import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as image;
import 'package:nipaplay/next/harness_hooks.dart';
import 'package:nipaplay/next/headless/ports.dart';
import 'package:nipaplay/next/media/identity_store.dart';
import 'package:nipaplay/next/media/media_service.dart';
import 'package:nipaplay/next/system/storage.dart';
import 'package:nipaplay/next/tasks/sqlite_job_store.dart';
import 'package:nipaplay/next/ui_data/artwork.dart';
import 'package:nipaplay/utils/storage_service.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../security/memory_vault.dart';

List<int> _jpeg() => image.encodeJpg(image.Image(width: 2, height: 2));
List<int> _png() => image.encodePng(image.Image(width: 2, height: 2));
String _hash(List<int> bytes) => sha256.convert(bytes).toString();
String _urlHash(String url) => sha256.convert(utf8.encode(url)).toString();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('sniffArtworkExtension', () {
    test('names formats by their magic bytes', () {
      expect(sniffArtworkExtension(_png()), '.png');
      expect(sniffArtworkExtension(_jpeg()), '.jpg');
      expect(sniffArtworkExtension(const [0xFF, 0xD8, 0xFF, 0xE0]), '.jpg');
      expect(
          sniffArtworkExtension([
            ...ascii.encode('RIFF'),
            0x24, 0, 0, 0, // chunk size
            ...ascii.encode('WEBPVP8 ')
          ]),
          '.webp');
      expect(sniffArtworkExtension(ascii.encode('GIF89a')), '.gif');
      expect(sniffArtworkExtension(ascii.encode('GIF87a')), '.gif');
    });

    test('returns null for unknown, truncated or empty input', () {
      expect(sniffArtworkExtension(const []), isNull);
      expect(sniffArtworkExtension(const [0x89, 0x50]), isNull);
      expect(sniffArtworkExtension(ascii.encode('RIFF....WAVE')), isNull);
      expect(sniffArtworkExtension(ascii.encode('BM')), isNull);
    });

    test('legacy URL rule is kept for unknown downloads', () {
      expect(legacyArtworkUrlExtension('https://x.invalid/a.png'), '.png');
      expect(legacyArtworkUrlExtension('https://x.invalid/a.webp'), '.jpg');
    });
  });

  group('ArtworkCache naming', () {
    late Directory root;
    late SqliteJobStore jobs;
    late ArtworkCache cache;
    late List<Uri> requests;
    late Map<String, List<int>> served;
    setUp(() async {
      sqfliteFfiInit();
      root = await Directory.systemTemp.createTemp('artwork-naming-');
      jobs = await SqliteJobStore.open(root, factory: databaseFactoryFfi);
      final media = MediaService(
          store: IdentityStore(jobs.database, 'owner'),
          providers: const [],
          classic: NoClassic(),
          authorizedRoots: () => [root.path]);
      requests = [];
      served = {};
      cache = ArtworkCache(media, root, MemoryVault(),
          client: MockClient((request) async {
        requests.add(request.url);
        return http.Response.bytes(served['${request.url}'] ?? _png(), 200);
      }));
    });
    tearDown(() async {
      cache.close();
      await jobs.database.close();
      await root.delete(recursive: true);
    });

    test('a local JPEG is published as .jpg and a PNG as .png', () async {
      final jpeg = _jpeg(), png = _png();
      final jpegFile = File(p.join(root.path, 'cover.png'))
        ..writeAsBytesSync(jpeg);
      final pngFile = File(p.join(root.path, 'cover.jpg'))
        ..writeAsBytesSync(png);
      final fromJpeg = await cache.prepare(file: jpegFile.path);
      final fromPng = await cache.prepare(file: pngFile.path);
      expect(p.basename(fromJpeg['file'] as String), '${_hash(jpeg)}.jpg');
      expect(p.basename(fromPng['file'] as String), '${_hash(png)}.png');
      expect(File(fromJpeg['file'] as String).readAsBytesSync(), jpeg);
    });

    test('an older .png reference to JPEG bytes still resolves', () async {
      final jpeg = _jpeg();
      // What an earlier build wrote and an override may still name.
      final legacy = File(p.join(root.path, 'artwork', '${_hash(jpeg)}.png'))
        ..createSync(recursive: true)
        ..writeAsBytesSync(jpeg);
      final source = File(p.join(root.path, 'source.jpg'))
        ..writeAsBytesSync(jpeg);
      final prepared = await cache.prepare(file: source.path);
      expect(p.basename(prepared['file'] as String), '${_hash(jpeg)}.jpg');
      expect(legacy.existsSync(), isTrue);
      expect(legacy.readAsBytesSync(), jpeg);
    });

    test('a URL download is named by URL hash and sniffed content', () async {
      const url = 'https://artwork.invalid/poster.png';
      served[url] = _jpeg();
      final prepared = await cache.prepare(url: url);
      expect(p.basename(prepared['cachedPath'] as String),
          '${_urlHash(url)}.jpg');
      expect(requests, [Uri.parse(url)]);
      // Cached: the second call reads the published file.
      await cache.prepare(url: url);
      expect(requests, hasLength(1));
    });

    test('a download cached by an older build under another extension is reused',
        () async {
      const url = 'https://artwork.invalid/poster';
      final legacy = File(p.join(root.path, 'artwork', '${_urlHash(url)}.jpg'))
        ..createSync(recursive: true)
        ..writeAsBytesSync(_png());
      final prepared = await cache.prepare(url: url);
      expect(prepared['cachedPath'], legacy.path);
      expect(requests, isEmpty);
    });
  });

  group('storage plan', () {
    late Directory root;
    late Database db;
    setUp(() async {
      sqfliteFfiInit();
      SharedPreferences.setMockInitialValues({});
      root = await Directory.systemTemp.createTemp('artwork-gc-');
      final store =
          await SqliteJobStore.open(Directory('${root.path}/next'),
              factory: databaseFactoryFfi);
      db = store.database;
      StorageService.debugAppStorageDirectoryOverride = root;
    });
    tearDown(() async {
      StorageService.debugAppStorageDirectoryOverride = null;
      if (db.isOpen) await db.close();
      await root.delete(recursive: true);
    });

    test(
        'recognises URL downloads by hash whatever their extension and retains the rest',
        () async {
      const sniffed = 'https://artwork.invalid/a.png',
          legacy = 'https://artwork.invalid/b.png',
          referenced = 'https://artwork.invalid/c.jpg';
      final artwork =
          await Directory(p.join(root.path, 'next', 'artwork')).create();
      File named(String name) =>
          File(p.join(artwork.path, name))..writeAsBytesSync(const [1, 2, 3]);
      final sniffedFile = named('${_urlHash(sniffed)}.webp');
      final legacyFile = named('${_urlHash(legacy)}.png');
      final referencedFile = named('${_urlHash(referenced)}.jpg');
      final pending = named('${_urlHash(sniffed)}.jpg.pending');
      final imported = named('${_hash(const [9])}.jpg');
      final unknown = named('unknown.png');
      await db.insert('media_entities',
          {'id': 'w', 'kind': 'work', 'revision': 0, 'attributes': '{}'});
      for (final (field, value) in [
        (
          'artworkUrls',
          {'poster': sniffed, 'logo': legacy}
        ),
        // A path named directly is protected even though its hash matches.
        (
          'artwork.backdrop',
          {'url': referenced, 'cachedPath': referencedFile.path}
        ),
        ('artwork.poster', {'file': imported.path}),
      ]) {
        await db.insert('media_overrides', {
          'entity_id': 'w',
          'field': field,
          'value': jsonEncode(value),
          'invocation_id': 'fixture'
        });
      }
      final storage =
          SystemStorage(Directory(p.join(root.path, 'next')), db, HarnessHooks());
      final plan = await storage.plan({
        'kinds': ['nextArtwork']
      });
      Set<String> names(String key) => {
            for (final entry in (plan[key] as List).cast<Map>())
              p.basename(entry['path'] as String)
          };
      expect(names('entries'), {
        p.basename(sniffedFile.path),
        p.basename(legacyFile.path),
      });
      expect(
          names('retained'),
          containsAll([
            p.basename(referencedFile.path),
            p.basename(pending.path),
            p.basename(imported.path),
            p.basename(unknown.path),
          ]));
    });
  });
}
