import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/constants/settings_keys.dart';
import 'package:nipaplay/models/emby_model.dart';
import 'package:nipaplay/models/jellyfin_model.dart';
import 'package:nipaplay/player_abstraction/player_factory.dart';
import 'package:nipaplay/services/emby_dandanplay_matcher.dart';
import 'package:nipaplay/services/emby_service.dart';
import 'package:nipaplay/services/jellyfin_dandanplay_matcher.dart';
import 'package:nipaplay/services/jellyfin_service.dart';
import 'package:nipaplay/services/media_server_service_base.dart';
import 'package:nipaplay/services/media_server_video_probe.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({
      SettingsKeys.customPlayerUA: 'VideoProbe/1',
    });
    await PlayerFactory.initialize();
  });

  for (final emby in [true, false]) {
    group(emby ? 'Emby' : 'Jellyfin', () {
      late MediaServerServiceBase service;
      late HttpServer server;
      late String body;
      late int reads;
      Completer<void>? started;
      Completer<void>? release;
      String? disposition;
      int status = 200;

      Future<HttpServer> startServer() async {
        final host = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        host.listen((req) async {
          final data = body.codeUnits;
          final response = req.response..contentLength = data.length;
          if (req.method != 'HEAD') {
            reads++;
            if (started != null && !started!.isCompleted) {
              started!.complete();
              await release!.future;
            }
            response.statusCode = status;
            if (disposition != null) {
              response.headers.set('content-disposition', disposition!);
            }
            response.add(data);
          }
          await response.close();
        });
        addTearDown(() async {
          if (release != null && !release!.isCompleted) release!.complete();
          await host.close(force: true);
        });
        return host;
      }

      void connect(HttpServer host) {
        service
          ..serverUrl = 'http://127.0.0.1:${host.port}'
          ..userId = 'user'
          ..accessToken = 'fixture'
          ..currentProfile = null
          ..isConnected = true;
      }

      setUp(() async {
        service = emby ? EmbyService.instance : JellyfinService.instance;
        body = 'abcdef';
        status = 200;
        disposition = null;
        started = null;
        release = null;
        reads = 0;
        server = await startServer();
        connect(server);
      });

      tearDown(() {
        service
          ..isConnected = false
          ..serverUrl = null
          ..userId = null
          ..accessToken = null;
      });

      Future<Map<String, dynamic>> probe(String id,
          {String title = 'Episode', int? ticks}) {
        final fields = {
          'Id': id,
          'Name': title,
          'SeriesName': 'Series',
          'RunTimeTicks': ticks,
          'DateCreated': '2026-01-01T00:00:00Z',
        };
        return emby
            ? EmbyDandanplayMatcher.instance
                .calculateVideoHash(EmbyEpisodeInfo.fromJson(fields))
            : JellyfinDandanplayMatcher.instance
                .calculateVideoHash(JellyfinEpisodeInfo.fromJson(fields));
      }

      test('two servers with the same item ID stay separate', () async {
        final first = await probe('same-id');
        expect(first['fileSize'], 6);
        connect(await startServer());
        body = 'different';
        final second = await probe('same-id');
        expect(second['fileSize'], 9);
        expect(second['hash'], isNot(first['hash']));
        expect(reads, 2);
      });

      test('switching servers while a GET is pending isolates both results',
          () async {
        final other = await startServer();
        started = Completer<void>();
        release = Completer<void>();
        final old = probe('pending');
        await started!.future.timeout(const Duration(seconds: 3));
        body = 'xyz';
        connect(other);
        final current = probe('pending');
        release!.complete();
        expect((await current)['fileSize'], 3);
        expect((await old)['fileSize'], 6);
        expect((await probe('pending'))['fileSize'], 3);
        expect(reads, 2);
      });

      test('changing user or episode duration refreshes the sample', () async {
        expect((await probe('edited', ticks: 1))['fileSize'], 6);
        service.userId = 'another';
        body = '123';
        expect((await probe('edited', ticks: 1))['fileSize'], 3);
        body = 'updated';
        expect((await probe('edited', ticks: 2))['fileSize'], 7);
        expect(reads, 3);
      });

      test('concurrent callers share bytes but keep independent metadata',
          () async {
        final results = await Future.wait([
          probe('coalesce'),
          probe('coalesce', title: 'Other'),
        ]);
        expect(reads, 1);
        expect(results.first['fileName'], 'Series - Episode.mp4');
        expect(results.last['fileName'], 'Series - Other.mp4');
        results.first['fileSize'] = 1;
        expect((await probe('coalesce'))['fileSize'], 6);
        expect(reads, 1);
      });

      test('a failed sample is retryable and a real filename wins', () async {
        status = 503;
        expect((await probe('retry'))['hash'], isEmpty);
        status = 200;
        disposition = 'attachment; filename="show.mkv"';
        expect((await probe('retry'))['fileName'], 'show.mkv');
        expect(reads, 2);
      });

      test('only the least recently used sample is evicted', () async {
        final cache = MediaServerVideoProbe(capacity: 2);
        Future<void> load(String item) async {
          final result = await cache.probe(
            service: service,
            itemId: item,
            runTimeTicks: null,
            seriesName: null,
            episodeName: item,
            getPlayUrl: () async => '${service.serverUrl}/$item',
          );
          expect(result['fileSize'], 6);
        }

        await load('a');
        await load('b');
        await load('a');
        await load('c');
        await load('a');
        expect(reads, 3);
        await load('b');
        expect(reads, 4);
      });

      test('disconnecting cannot return the previous cached result', () async {
        expect((await probe('disconnect'))['fileSize'], 6);
        service.isConnected = false;
        expect((await probe('disconnect'))['hash'], isEmpty);
        expect(reads, 1);
      });
    });
  }
}
