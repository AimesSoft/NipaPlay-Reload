import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/constants/settings_keys.dart';
import 'package:nipaplay/providers/appearance_settings_provider.dart';
import 'package:nipaplay/providers/settings_provider.dart';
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

  test('diffused low-resolution posters default on and persist', () async {
    SharedPreferences.setMockInitialValues({});
    final provider = AppearanceSettingsProvider();
    await _waitForInitialLoad(provider);

    expect(provider.diffuseLowResolutionPosters, isTrue);

    await provider.setDiffuseLowResolutionPosters(false);
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getBool('diffuse_low_resolution_recommendation_posters'),
      isFalse,
    );
  });

  test('media library NEW badge defaults on and persists', () async {
    SharedPreferences.setMockInitialValues({});
    final provider = AppearanceSettingsProvider();
    await _waitForInitialLoad(provider);

    expect(provider.showMediaLibraryNewBadge, isTrue);
    await provider.setShowMediaLibraryNewBadge(false);

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(SettingsKeys.showMediaLibraryNewBadge), isFalse);

    final reloaded = AppearanceSettingsProvider();
    await _waitForInitialLoad(reloaded);
    expect(reloaded.showMediaLibraryNewBadge, isFalse);
  });

  test('fast playback setting loads and persists', () async {
    SharedPreferences.setMockInitialValues({
      SettingsKeys.fastPlaybackStartup: true,
    });
    final provider = SettingsProvider();
    await _waitForInitialLoad(provider);

    expect(provider.fastPlaybackStartup, isTrue);

    await provider.setFastPlaybackStartup(false);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(SettingsKeys.fastPlaybackStartup), isFalse);
  });
}
