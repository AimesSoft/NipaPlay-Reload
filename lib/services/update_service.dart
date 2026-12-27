import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:nipaplay/constants/settings_keys.dart';
import 'package:nipaplay/next/settings/registry.dart';
import 'package:nipaplay/services/web_remote_access_service.dart';
import 'package:nipaplay/utils/app_build_info.dart';
import 'package:pub_semver/pub_semver.dart';
import 'package:shared_preferences/shared_preferences.dart';

String _tagVersion(String value) =>
    value.trim().replaceFirst(RegExp(r'^[vV]'), '');

/// Build identifiers distinguish artifacts, not newer public versions.
Version? releaseVersion(String value) {
  try {
    final tag = _tagVersion(value);
    final version = Version.parse(tag);
    return version.build.isEmpty
        ? version
        : Version.parse(tag.split('+').first);
  } on FormatException {
    return null;
  }
}

class UpdateService {
  static Future<UpdateInfo>? _checking;
  static const bool _defaultAutoCheckEnabled = true;

  static Future<bool> isAutoCheckEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    final latest = prefs.getBool(SettingsKeys.autoCheckUpdatesInBackground);
    if (latest != null) return latest;

    final legacy =
        prefs.getBool(SettingsKeys.legacyAutoCheckUpdatesOnAboutPage);
    if (legacy != null) {
      await SettingsAccess.persist(
          SettingsKeys.autoCheckUpdatesInBackground,
          () =>
              prefs.setBool(SettingsKeys.autoCheckUpdatesInBackground, legacy));
      return legacy;
    }

    return _defaultAutoCheckEnabled;
  }

  static Future<void> setAutoCheckEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await SettingsAccess.persist(
        SettingsKeys.autoCheckUpdatesInBackground,
        () =>
            prefs.setBool(SettingsKeys.autoCheckUpdatesInBackground, enabled));
    await SettingsAccess.persist(SettingsKeys.legacyAutoCheckUpdatesOnAboutPage,
        () => prefs.remove(SettingsKeys.legacyAutoCheckUpdatesOnAboutPage));
    debugPrint('自动检测更新已${enabled ? "开启" : "关闭"}');
  }

  /// Manual and background checks can overlap while About is opening.
  static Future<UpdateInfo> checkForUpdates() =>
      _checking ??= _checkStable().whenComplete(() => _checking = null);

  static Future<UpdateInfo> _checkStable() async {
    var current = '';
    try {
      current = await loadAppVersion();
      final bytes = await fetchReleaseBytes(latestOnly: true);
      final data = jsonDecode(utf8.decode(bytes));
      if (data is! Map<String, Object?> ||
          data['draft'] == true ||
          data['prerelease'] == true) {
        throw const FormatException('Expected a published stable release');
      }
      return UpdateInfo.fromRelease(current, data, stableOnly: true);
    } catch (_) {
      return UpdateInfo.failed(current, '无法获取版本信息');
    }
  }

  static Future<Uint8List> fetchReleaseBytes({required bool latestOnly}) async {
    const releases =
        'https://api.github.com/repos/AimesSoft/NipaPlay-Reload/releases';
    final endpoint =
        Uri.parse(latestOnly ? '$releases/latest' : '$releases?per_page=100');
    final client = http.Client();
    try {
      final response = await client.get(
        WebRemoteAccessService.proxyUri(endpoint),
        headers: {'Accept': 'application/vnd.github+json'},
      ).timeout(Duration(seconds: latestOnly ? 10 : 15));
      if (response.statusCode != 200) {
        throw const FormatException('Release lookup failed');
      }
      return response.bodyBytes;
    } finally {
      client.close();
    }
  }
}

class UpdateInfo {
  final String currentVersion;
  final String latestVersion;
  final bool hasUpdate;
  final String releaseUrl;
  final String releaseName;
  final String releaseNotes;
  final String publishedAt;
  final String? error;

  const UpdateInfo({
    required this.currentVersion,
    required this.latestVersion,
    required this.hasUpdate,
    required this.releaseUrl,
    required this.releaseName,
    required this.releaseNotes,
    required this.publishedAt,
    this.error,
  });

  factory UpdateInfo.failed(String current, String message) => UpdateInfo(
        currentVersion: current,
        latestVersion: current,
        hasUpdate: false,
        releaseUrl: '',
        releaseName: '',
        releaseNotes: '',
        publishedAt: '',
        error: message,
      );

  factory UpdateInfo.fromRelease(String current, Map<String, Object?> data,
      {required bool stableOnly}) {
    final tag = data['tag_name'] as String;
    final installed = releaseVersion(current);
    final latest = releaseVersion(tag);
    if (installed == null ||
        latest == null ||
        (stableOnly && latest.isPreRelease)) {
      throw const FormatException('Invalid version for release channel');
    }
    return UpdateInfo(
      currentVersion: current,
      latestVersion: _tagVersion(tag),
      hasUpdate: latest > installed,
      releaseUrl: _releaseUrl(data['html_url']),
      releaseName: data['name'] as String? ?? '',
      releaseNotes: data['body'] as String? ?? '',
      publishedAt: data['published_at'] as String? ?? '',
    );
  }

  static String _releaseUrl(Object? value) {
    if (value is! String) return '';
    final url = Uri.tryParse(value);
    return url != null &&
            url.scheme == 'https' &&
            url.host == 'github.com' &&
            url.port == 443 &&
            url.userInfo.isEmpty &&
            url.path.startsWith('/AimesSoft/NipaPlay-Reload/releases/') &&
            !url.hasQuery &&
            !url.hasFragment
        ? value
        : '';
  }
}
