import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nipaplay/constants/settings_keys.dart';
import 'package:nipaplay/l10n/app_localizations.dart';
import 'package:nipaplay/next/system/alpha_updates.dart';
import 'package:nipaplay/providers/appearance_settings_provider.dart';
import 'package:nipaplay/services/update_service.dart';
import 'package:nipaplay/settings/pages/about_settings_content.dart';
import 'package:nipaplay/widgets/about_version_banner_text.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _metadata = 'assets/build_info.json';
const _releasePage =
    'https://github.com/AimesSoft/NipaPlay-Reload/releases/tag/v1.11.12';

void _install(String version, {String? source}) {
  PackageInfo.setMockInitialValues(
    appName: 'NipaPlay',
    packageName: 'nipaplay',
    version: version,
    buildNumber: '20261111',
    buildSignature: '',
  );
  rootBundle.evict(_metadata);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMessageHandler('flutter/assets', (message) async {
    if (message == null ||
        utf8.decode(message.buffer.asUint8List()) != _metadata) {
      return messenger.delegate.send('flutter/assets', message);
    }
    return ByteData.sublistView(utf8.encode(jsonEncode({
      if (source != null) 'app_version': source,
    })));
  });
}

http.Response _json(Object body) =>
    http.Response.bytes(utf8.encode(jsonEncode(body)), 200);

Future<UpdateInfo> _stable(String tag,
        [Map<String, Object?> fields = const {}]) =>
    http.runWithClient(
      UpdateService.checkForUpdates,
      () => MockClient((_) async => _json({
            'tag_name': tag,
            'html_url': _releasePage,
            ...fields,
          })),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    rootBundle.evict(_metadata);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler('flutter/assets', null);
  });

  for (final success in [true, false]) {
    testWidgets('classic manual update dialog with success=$success',
        (tester) async {
      _install('1.11.1', source: '1.11.12');
      SharedPreferences.setMockInitialValues({
        SettingsKeys.autoCheckUpdatesInBackground: false,
      });
      var calls = 0;
      await http.runWithClient(() async {
        await tester.pumpWidget(ChangeNotifierProvider(
          create: (_) => AppearanceSettingsProvider(),
          child: const MaterialApp(
            locale: Locale('zh'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(body: AboutSettingsContent()),
          ),
        ));
        await tester.pumpAndSettle();
        expect(calls, 0);
        expect(
            tester
                .widget<AboutVersionBannerText>(
                    find.byType(AboutVersionBannerText))
                .text,
            contains('1.11.12'));
        await tester.tap(find.text('检测更新'));
        await tester.pumpAndSettle();
        expect(calls, 1);
        expect(find.text('NEW'), findsNothing);
        expect(find.text('当前已是最新版本'), success ? findsOneWidget : findsNothing);
        expect(find.text('检查更新失败'), success ? findsNothing : findsOneWidget);
      },
          () => MockClient((_) async {
                calls++;
                return success
                    ? _json({'tag_name': 'v1.11.12'})
                    : http.Response('', 503);
              }));
    });
  }

  test('the same stable release ignores a build suffix and a tag prefix',
      () async {
    for (final current in ['1.11.12+20261111', 'v1.11.12', '1.11.12']) {
      _install(current);
      final update = await _stable('v1.11.12');
      expect(update.error, isNull);
      expect(update.hasUpdate, isFalse, reason: current);
      expect(update.latestVersion, '1.11.12');
    }
  });

  test('source metadata supplies the version a numeric package lost', () async {
    _install('1.11.1', source: '1.11.12');
    final update = await _stable('v1.11.12');
    expect(update.currentVersion, '1.11.12');
    expect(update.hasUpdate, isFalse);
  });

  test('stable comparison orders numbers and reads UTF-8 release notes',
      () async {
    _install('1.11.9+17');
    final newer = await _stable('v1.11.12', {
      'name': '稳定版',
      'body': '修复播放 🎬',
    });
    expect(newer.hasUpdate, isTrue);
    expect(newer.releaseName, '稳定版');
    expect(newer.releaseNotes, '修复播放 🎬');
    expect(newer.releaseUrl, _releasePage);
    _install('1.11.13+1');
    expect((await _stable('v1.11.12')).hasUpdate, isFalse);
  });

  test('invalid versions and unpublished releases cannot report a result',
      () async {
    _install('unknown');
    expect((await _stable('v1.11.12')).error, isNotNull);
    _install('1.11.12');
    for (final update in [
      await _stable('latest'),
      await _stable('v2.0.0-beta.1'),
      await _stable('v1.11.13', {'draft': true}),
      await _stable('v1.11.13', {'prerelease': true}),
    ]) {
      expect(update.hasUpdate, isFalse);
      expect(update.error, isNotNull);
      expect(update.releaseUrl, isEmpty);
    }
  });

  test('manual and background checks share only the current request', () async {
    _install('1.11.12');
    final started = Completer<void>();
    final reply = Completer<http.Response>();
    var requests = 0;
    await http.runWithClient(() async {
      final both = Future.wait([
        UpdateService.checkForUpdates(),
        UpdateService.checkForUpdates(),
      ]);
      await started.future;
      reply.complete(http.Response('', 503));
      for (final update in await both) {
        expect(update.error, isNotNull);
      }
      expect(requests, 1);
      expect((await UpdateService.checkForUpdates()).hasUpdate, isTrue);
      expect(requests, 2);
    },
        () => MockClient((request) async {
              expect(request.url.path, endsWith('/releases/latest'));
              requests++;
              if (!started.isCompleted) started.complete();
              return reply.isCompleted
                  ? _json({'tag_name': 'v1.11.13'})
                  : reply.future;
            }));
  });

  test('Next selects its own channel and preserves localized release names',
      () async {
    _install('2.0.0.8', source: '2.0.0-alpha.8');
    final update = await http.runWithClient(
        checkNextUpdate,
        () => MockClient((_) async => _json([
              {'tag_name': 'v1.11.12'},
              {'tag_name': 'v2.0.0-alpha.10', 'name': '预览版'},
              {'tag_name': 'v2.0.0', 'draft': true},
            ])));
    expect(update.currentVersion, '2.0.0-alpha.8');
    expect(update.hasUpdate, isTrue);
    expect(update.latestVersion, '2.0.0-alpha.10');
    expect(update.releaseName, '预览版');
  });

  test('the large release list reader keeps selection and failure semantics',
      () async {
    _install('2.0.0-alpha.8+12');
    final padding = 'a' * (300 * 1024);
    Future<UpdateInfo> check(http.Response response) => http.runWithClient(
        checkNextUpdate, () => MockClient((_) async => response));
    final latest = await check(_json([
      {'tag_name': 'v2.0.0-alpha.5', 'body': padding},
      {'tag_name': 'v2.0.0-alpha.8+14', 'body': '发布记录'},
    ]));
    expect(latest.hasUpdate, isFalse);
    expect(latest.releaseNotes, '发布记录');
    expect(latest.error, isNull);
    final invalid = await check(http.Response(padding, 200));
    expect(invalid.error, isNotNull);
    expect(invalid.releaseUrl, isEmpty);
  });

  test('the About banner only opens NipaPlay release pages', () async {
    _install('1.11.11');
    for (final url in [
      'https://example.invalid/releases/tag/v1.11.12',
      'https://github.com/some/other/releases/tag/v1.11.12',
      'http://github.com/AimesSoft/NipaPlay-Reload/releases/tag/v1.11.12',
      '$_releasePage?param=1',
    ]) {
      final info = await _stable('v1.11.12', {'html_url': url});
      expect(info.hasUpdate, isTrue);
      expect(info.releaseUrl, isEmpty);
    }
  });
}
