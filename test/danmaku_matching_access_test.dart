import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/services/danmaku_matching_service.dart';
import 'package:nipaplay/utils/network_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('danmaku matching access', () {
    test('private remote paths use the resolved playback URL for probing', () {
      expect(
        resolveDanmakuProbePath(
          'webdav://connection/anime/episode.mkv',
          probePath: 'https://example.test/dav/anime/episode.mkv',
        ),
        'https://example.test/dav/anime/episode.mkv',
      );
      expect(
        resolveDanmakuProbePath(
          'smb://connection/anime/episode.mkv',
          probePath: 'http://127.0.0.1:33221/smb/stream?id=episode',
        ),
        'http://127.0.0.1:33221/smb/stream?id=episode',
      );
    });

    test('regular paths remain unchanged for probing', () {
      expect(
        resolveDanmakuProbePath('/videos/episode.mkv'),
        '/videos/episode.mkv',
      );
      expect(
        resolveDanmakuProbePath('https://example.test/episode.mkv'),
        'https://example.test/episode.mkv',
      );
    });

    test('remote probing gets enough time to hash the first 16MB', () {
      expect(
        danmakuVideoInfoTimeout(
          'webdav://connection/anime/episode.mkv',
          probePath: 'https://example.test/dav/anime/episode.mkv',
        ),
        const Duration(seconds: 60),
      );
      expect(
        danmakuVideoInfoTimeout('smb://connection/anime/episode.mkv'),
        const Duration(seconds: 60),
      );
      expect(
        danmakuVideoInfoTimeout('/videos/episode.mkv'),
        const Duration(seconds: 15),
      );
    });

    test('logged-out users are rejected before a match request is created',
        () async {
      SharedPreferences.setMockInitialValues({});
      await expectLater(
        DanmakuMatchingService.instance.matchVideo(
          fileName: 'episode.mkv',
          fileHash: '00000000000000000000000000000000',
          fileSize: 1024,
        ),
        throwsA(isA<StateError>()),
      );
    });

    test('third-party matching is accessible without a Dandanplay account',
        () async {
      SharedPreferences.setMockInitialValues({
        'dandanplay_server_url': 'https://third-party.example/danmaku',
      });
      await DanmakuMatchingService.instance.ensureAccess();
      expect(await DanmakuMatchingService.instance.canAccess(), isTrue);
    });
  });

  group('Dandanplay gateway migration', () {
    test('both official gateways are offered as built-in servers', () {
      expect(
        NetworkSettings.getAvailableServers().map((server) => server['url']),
        [
          NetworkSettings.hongKongServer,
          NetworkSettings.chinaServer,
        ],
      );
    });

    test('defaults to automatic selection resolving to the Hong Kong gateway',
        () async {
      SharedPreferences.setMockInitialValues({});
      expect(
        await NetworkSettings.getDandanplayServerMode(),
        DandanplayServerMode.auto,
      );
      expect(
        await NetworkSettings.getDandanplayServer(),
        NetworkSettings.primaryServer,
      );
    });

    for (final legacyUrl in [
      'https://api.dandanplay.net',
      'https://api.dandanplay.net/',
      'http://139.224.252.88:16001',
      'http://139.224.252.88:16001/',
    ]) {
      test('migrates legacy server $legacyUrl to the gateway', () async {
        SharedPreferences.setMockInitialValues({
          'dandanplay_server_url': legacyUrl,
        });
        expect(
          await NetworkSettings.getDandanplayServer(),
          NetworkSettings.primaryServer,
        );
      });
    }
  });
}
