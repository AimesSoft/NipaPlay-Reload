import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yaml/yaml.dart';

void main() {
  test('shared pubspec does not force platform-specific dependency forks', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();

    expect(pubspec, isNot(contains('gitcode.com/openharmony')));
    expect(pubspec, isNot(contains('gitee.com/openharmony')));
    expect(pubspec, isNot(contains('path: packages/fvp-0.37.3')));
    expect(pubspec, isNot(contains('path: packages/fluent_ui-4.15.1')));
  });

  test('HarmonyOS mode retains every shared dependency override', () {
    final sharedKeys = _dependencyOverrideKeys(
      File('pubspec.yaml').readAsStringSync(),
    );
    final harmonyKeys = _dependencyOverrideKeys(
      File('pubspec_overrides.ohos.yaml').readAsStringSync(),
    );

    // HarmonyOS and tvOS keep the published Erika while next pins liberika
    // ahead of a release for the desktop Next (see pubspec.yaml).
    expect(harmonyKeys, containsAll(sharedKeys.difference({'erika_flutter'})));
    final harmonyOverrides =
        File('pubspec_overrides.ohos.yaml').readAsStringSync();
    expect(
      harmonyOverrides,
      contains('package_info_plus_platform_interface: 3.2.1'),
      reason: 'tvOS native registrants must not raise the HarmonyOS 3.35 '
          'Dart/Flutter floor.',
    );
    expect(
      harmonyOverrides,
      contains('wakelock_plus_platform_interface: 1.3.0'),
      reason: 'tvOS native registrants must not raise the HarmonyOS 3.35 '
          'Dart/Flutter floor.',
    );
  });

  test('Linux mode retains every shared dependency override', () {
    final sharedKeys = _dependencyOverrideKeys(
      File('pubspec.yaml').readAsStringSync(),
    );
    final linuxKeys = _dependencyOverrideKeys(
      File('pubspec_overrides.linux.yaml').readAsStringSync(),
    );

    expect(linuxKeys, containsAll(sharedKeys));
    expect(linuxKeys, containsAll(['desktop_multi_window', 'fvp']));
  });

  test('tvOS mode uses a hosted Erika package and preserves shared overrides', () {
    final sharedKeys = _dependencyOverrideKeys(
      File('pubspec.yaml').readAsStringSync(),
    );
    final tvOSOverrides = File(
      'pubspec_overrides.tvos.yaml',
    ).readAsStringSync();
    final tvOSKeys = _dependencyOverrideKeys(tvOSOverrides);

    expect(tvOSKeys, containsAll(sharedKeys.difference({'erika_flutter'})));
    expect(tvOSOverrides, isNot(contains('package_info_plus:')));
    expect(tvOSOverrides, isNot(contains('wakelock_plus:')));
    final tvOSDependencies = loadYaml(tvOSOverrides)['dependency_overrides'] as YamlMap;
    final sharedDependencies = loadYaml(File('pubspec.yaml').readAsStringSync())['dependencies'] as YamlMap;
    final erika = tvOSDependencies['erika_flutter'] ?? sharedDependencies['erika_flutter'];
    expect(erika, isA<String>(), reason: 'Erika must resolve from the hosted registry.');
    expect(erika, isNotEmpty);
  });

  test('desktop multi-window downgrade is isolated to HarmonyOS mode', () {
    final harmonyOverrides =
        File('pubspec_overrides.ohos.yaml').readAsStringSync();

    expect(
      harmonyOverrides,
      contains('path: packages/desktop_multi_window_ohos'),
    );
  });

  test('HarmonyOS project does not commit local signing material', () {
    final buildProfile = File('ohos/build-profile.json5').readAsStringSync();
    const forbiddenSigningFields = <String>[
      '"signingConfigs"',
      '"signingConfig"',
      '"certpath"',
      '"keyAlias"',
      '"keyPassword"',
      '"storeFile"',
      '"storePassword"',
    ];
    const forbiddenLocalPaths = <String>[
      '/Users/',
      '/home/',
      '.ohos/config',
      r':\Users\',
    ];

    for (final field in forbiddenSigningFields) {
      expect(
        buildProfile,
        isNot(contains(field)),
        reason: '$field belongs in a developer-local signing configuration.',
      );
    }
    for (final path in forbiddenLocalPaths) {
      expect(
        buildProfile,
        isNot(contains(path)),
        reason: 'HarmonyOS build configuration must not contain $path.',
      );
    }
  });

  test('App Store publishing includes localized Apple TV privacy policies', () {
    final zhPolicy = File(
      '.github/app-store-metadata/apple-tv-privacy-policy.zh-Hans.txt',
    ).readAsStringSync();
    final enPolicy = File(
      '.github/app-store-metadata/apple-tv-privacy-policy.en-US.txt',
    ).readAsStringSync();

    for (final policy in [zhPolicy, enPolicy]) {
      expect(policy.trim(), isNotEmpty);
      expect(policy.length, lessThanOrEqualTo(4000));
    }
  });

  test('application source avoids scroll APIs newer than HarmonyOS Flutter',
      () {
    final source = File(
      'lib/themes/nipaplay/widgets/network_media_library_view.dart',
    ).readAsStringSync();

    expect(source, isNot(contains('ScrollCacheExtent')));
    expect(source, isNot(contains('scrollCacheExtent:')));
  });

  test('application source avoids TickerMode APIs newer than HarmonyOS Flutter',
      () {
    final users = Directory('lib')
        .listSync(recursive: true)
        .whereType<File>()
        .where((file) => file.path.endsWith('.dart'))
        .where((file) => file.readAsStringSync().contains('TickerMode.valuesOf'))
        .map((file) => file.path);

    expect(users, isEmpty,
        reason: 'HarmonyOS builds on Flutter 3.35, which has no '
            'TickerMode.valuesOf.');
  });
}

Set<String> _dependencyOverrideKeys(String yaml) {
  final keys = <String>{};
  var insideOverrides = false;

  for (final line in yaml.split('\n')) {
    if (line == 'dependency_overrides:') {
      insideOverrides = true;
      continue;
    }
    if (!insideOverrides) {
      continue;
    }
    if (line.isNotEmpty && !line.startsWith(' ') && !line.startsWith('#')) {
      break;
    }
    final match = RegExp(r'^  ([a-zA-Z0-9_]+):$').firstMatch(line);
    if (match != null) {
      keys.add(match.group(1)!);
    }
  }

  return keys;
}
