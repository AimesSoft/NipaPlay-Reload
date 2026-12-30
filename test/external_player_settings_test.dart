import 'dart:async';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/constants/media_extensions.dart';
import 'package:nipaplay/constants/settings_keys.dart';
import 'package:nipaplay/providers/settings_provider.dart';
import 'package:nipaplay/services/desktop_player_window_service.dart';
import 'package:nipaplay/services/external_player_console_window_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _waitForInitialLoad(ChangeNotifier provider) async {
  final completer = Completer<void>();
  void listener() {
    if (!completer.isCompleted) completer.complete();
  }

  provider.addListener(listener);
  await completer.future.timeout(const Duration(seconds: 2));
  provider.removeListener(listener);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('external playback window resize defaults off and persists', () async {
    SharedPreferences.setMockInitialValues(const {});
    final provider = SettingsProvider();
    await _waitForInitialLoad(provider);

    expect(provider.externalPlayerShrinkWindow, isFalse);

    await provider.setExternalPlayerShrinkWindow(true);
    final prefs = await SharedPreferences.getInstance();
    expect(provider.externalPlayerShrinkWindow, isTrue);
    expect(prefs.getBool(SettingsKeys.externalPlayerShrinkWindow), isTrue);
  });

  test('external player type loads and persists', () async {
    SharedPreferences.setMockInitialValues({
      SettingsKeys.externalPlayerType: ExternalPlayerType.vlc.name,
    });
    final provider = SettingsProvider();
    await _waitForInitialLoad(provider);

    expect(provider.externalPlayerType, ExternalPlayerType.vlc);

    await provider.setExternalPlayerType(ExternalPlayerType.mpvNet);
    final prefs = await SharedPreferences.getInstance();
    expect(provider.externalPlayerType, ExternalPlayerType.mpvNet);
    expect(
      prefs.getString(SettingsKeys.externalPlayerType),
      ExternalPlayerType.mpvNet.name,
    );
  });

  test('Windows keeps the console in its tab despite a saved window mode',
      () async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    SharedPreferences.setMockInitialValues({
      SettingsKeys.externalPlayerConsoleWindowMode: true,
    });
    final provider = SettingsProvider();
    await _waitForInitialLoad(provider);

    // Creating a secondary window there blocks the whole app (#1236).
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    expect(DesktopMultiWindow.isSupported, isFalse);
    expect(ExternalPlayerConsoleWindowService.isSupported, isFalse);
    expect(DesktopPlayerWindowService.isFeatureEnabled, isFalse);
    expect(provider.externalPlayerConsoleWindowMode, isFalse);

    for (final platform in [TargetPlatform.macOS, TargetPlatform.linux]) {
      debugDefaultTargetPlatformOverride = platform;
      expect(DesktopMultiWindow.isSupported, isTrue);
      expect(provider.externalPlayerConsoleWindowMode, isTrue);
    }

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(SettingsKeys.externalPlayerConsoleWindowMode), isTrue);
  });
}
