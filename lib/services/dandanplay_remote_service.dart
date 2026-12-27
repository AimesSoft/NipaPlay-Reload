import 'package:nipaplay/security/credential_store.dart';
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'classic_mode_policy.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:nipaplay/models/dandanplay_remote_model.dart';

class DandanplayRemoteService {
  DandanplayRemoteService._internal();

  static final DandanplayRemoteService instance =
      DandanplayRemoteService._internal();

  static const _baseUrlKey = 'dandanplay_remote_base_url';
  static const _tokenKey = 'dandanplay_remote_api_token';
  static const _tokenRequiredKey = 'dandanplay_remote_token_required';

  final List<ValueChanged<bool>> _connectionListeners = [];
  http.Client? _client;

  bool _isConnected = false;
  String? _baseUrl;
  String? _apiToken;
  bool _tokenRequired = false;
  DateTime? _lastSyncedAt;
  String? _lastError;
  List<DandanplayRemoteEpisode> _cachedEpisodes = [];
  bool _isRefreshing = false;

  bool get isConnected => _isConnected;
  Future<Map<String, Object?>> probeUrl(String baseUrl) async {
    final welcome = await _fetchWelcome(_normalizeBaseUrl(baseUrl));
    return {
      'connected': true,
      'tokenRequired': welcome.tokenRequired,
      'version': welcome.version,
    };
  }
  Future<void> configureAddress(String baseUrl) async {
    final normalized = _normalizeBaseUrl(baseUrl);
    if (normalized != _baseUrl) {
      _apiToken = null;
      _cachedEpisodes = [];
      _lastSyncedAt = null;
      _lastError = null;
      _tokenRequired = false;
      _isConnected = false;
      _baseUrl = normalized;
      await _persistSettings();
      _notifyConnectionState(false);
    }
  }
  String? get serverUrl => _baseUrl;
  String get subtitleCacheScope => sha256
      .convert(utf8.encode(jsonEncode([_baseUrl, _apiToken ?? ''])))
      .toString();
  bool get tokenRequired => _tokenRequired;
  String? get lastError => _lastError;
  DateTime? get lastSyncedAt => _lastSyncedAt;
  List<DandanplayRemoteEpisode> get cachedEpisodes =>
      List.unmodifiable(_cachedEpisodes);

  bool isDandanplayStreamUrl(String videoPath) {
    if (videoPath.trim().isEmpty) return false;
    if (videoPath.startsWith('dandanplay://')) return true;
    if (_baseUrl == null || _baseUrl!.isEmpty) return false;
    final uri = Uri.tryParse(videoPath);
    if (uri == null) return false;

    final baseUri = Uri.parse(_baseUrl!);
    final sameHost = uri.scheme == baseUri.scheme &&
        uri.host == baseUri.host &&
        (uri.port == baseUri.port);
    if (!sameHost) return false;

    return uri.path.contains('/api/v1/stream/');
  }

  Future<void> loadSavedSettings(
      {bool backgroundRefresh = false, bool loadCredentials = true}) async {
    final prefs = await SharedPreferences.getInstance();
    final savedBase = prefs.getString(_baseUrlKey);
    final savedTokenRequired = prefs.getBool(_tokenRequiredKey) ?? false;

    if (savedBase == null || savedBase.isEmpty) {
      _baseUrl = null;
      _apiToken = null;
      _tokenRequired = false;
      _isConnected = false;
      return;
    }

    _baseUrl = savedBase;
    _tokenRequired = savedTokenRequired;
    if (!loadCredentials || !await ClassicModePolicy.allowsImplicitWork()) {
      return;
    }
    _apiToken = await CredentialStore.instance.read(prefs, _tokenKey);

    Future<void> refreshTask() async {
      try {
        await refreshLibrary(force: true);
        _isConnected = true;
        _lastError = null;
        _notifyConnectionState(true);
      } catch (e) {
        _isConnected = false;
        _lastError = e.toString();
      }
    }

    if (backgroundRefresh) {
      unawaited(refreshTask());
    } else {
      await refreshTask();
    }
  }

  Future<bool> connect(String baseUrl, {String? token}) async {
    final normalizedUrl = _normalizeBaseUrl(baseUrl);
    final trimmedToken = token?.trim();

    final welcome = await _fetchWelcome(normalizedUrl);
    if (welcome.tokenRequired &&
        (trimmedToken == null || trimmedToken.isEmpty)) {
      throw Exception('该服务器已启用API密钥验证，请输入API密钥');
    }

    _baseUrl = normalizedUrl;
    _apiToken = (trimmedToken?.isEmpty ?? true) ? null : trimmedToken;
    _tokenRequired = welcome.tokenRequired;

    await _persistSettings();

    try {
      await refreshLibrary(force: true);
      _isConnected = true;
      _lastError = null;
      _notifyConnectionState(true);
      return true;
    } catch (e) {
      _isConnected = false;
      _lastError = e.toString();
      rethrow;
    }
  }

  Future<void> disconnect() async {
    _isConnected = false;
    _cachedEpisodes = [];
    _lastSyncedAt = null;
    _baseUrl = null;
    _apiToken = null;
    _tokenRequired = false;
    _lastError = null;
    _client?.close();
    _client = null;

    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_baseUrlKey);
    await CredentialStore.instance.delete(prefs, _tokenKey);
    await prefs.remove(_tokenRequiredKey);

    _notifyConnectionState(false);
  }

  Future<List<DandanplayRemoteEpisode>> refreshLibrary(
      {bool force = false}) async {
    if (_baseUrl == null || _baseUrl!.isEmpty) {
      throw Exception('尚未配置弹弹play远程访问地址');
    }
    if (_isRefreshing && !force) {
      return _cachedEpisodes;
    }

    if (!force && _cachedEpisodes.isNotEmpty && _lastSyncedAt != null) {
      final diff = DateTime.now().difference(_lastSyncedAt!);
      if (diff.inSeconds < 10) {
        return _cachedEpisodes;
      }
    }

    _isRefreshing = true;
    try {
      final response = await _getClient()
          .get(
            _buildUri('/api/v1/library'),
            headers: _buildHeaders(),
          )
          .timeout(const Duration(seconds: 15));

      if (response.statusCode == 401) {
        throw Exception('API密钥无效或缺失，无法访问该服务器');
      }

      if (response.statusCode != 200) {
        throw Exception('访问远程媒体库失败: HTTP ${response.statusCode}');
      }

      final decoded = json.decode(utf8.decode(response.bodyBytes));
      if (decoded is! List) {
        throw Exception('服务器返回了未知的数据结构');
      }

      _cachedEpisodes = decoded
          .whereType<Map<String, dynamic>>()
          .map(DandanplayRemoteEpisode.fromJson)
          .toList()
        ..sort((a, b) {
          final aTime =
              a.lastPlay ?? a.created ?? DateTime.fromMillisecondsSinceEpoch(0);
          final bTime =
              b.lastPlay ?? b.created ?? DateTime.fromMillisecondsSinceEpoch(0);
          return bTime.compareTo(aTime);
        });
      _lastSyncedAt = DateTime.now();
      _lastError = null;
      return _cachedEpisodes;
    } catch (e) {
      _lastError = e.toString();
      rethrow;
    } finally {
      _isRefreshing = false;
    }
  }

  void addConnectionStateListener(ValueChanged<bool> listener) {
    if (_connectionListeners.contains(listener)) return;
    _connectionListeners.add(listener);
  }

  void removeConnectionStateListener(ValueChanged<bool> listener) {
    _connectionListeners.remove(listener);
  }

  String? buildImageUrl(String hash) {
    if (_baseUrl == null || hash.isEmpty) return null;
    return _appendToken('$_baseUrl/api/v1/image/$hash');
  }

  Future<List<int>?> imageBytes(String hash) async {
    final url = buildImageUrl(hash);
    if (url == null) return null;
    final response = await _getClient().get(Uri.parse(url)).timeout(const Duration(seconds: 15));
    if (response.statusCode == 404) return null;
    if (response.statusCode != 200) throw StateError('Dandanplay image returned HTTP ${response.statusCode}.');
    return response.bodyBytes;
  }

  String? buildEpisodeStreamUrl({String? hash, String? entryId}) {
    if (_baseUrl == null) return null;
    if (hash != null && hash.isNotEmpty) {
      return _appendToken('$_baseUrl/api/v1/stream/$hash');
    }
    if (entryId != null && entryId.isNotEmpty) {
      return _appendToken('$_baseUrl/api/v1/stream/id/$entryId');
    }
    return null;
  }

  Future<String?> resolveEntryIdForStreamUrl(String videoPath) async {
    final identifier = _extractDandanplayIdentifier(videoPath);
    if (identifier.entryId?.isNotEmpty == true) {
      return identifier.entryId;
    }

    final hash = identifier.hash;
    if (hash == null || hash.isEmpty) return null;

    String? match = _findEntryIdByHash(hash, _cachedEpisodes);
    if (match != null && match.isNotEmpty) return match;

    try {
      final refreshed = await refreshLibrary(force: true);
      match = _findEntryIdByHash(hash, refreshed);
      if (match != null && match.isNotEmpty) return match;
    } catch (_) {
      // ignore refresh error and fall through
    }
    return null;
  }

  Future<List<DandanplayRemoteSubtitleItem>> getSubtitleList(
      String entryId) async {
    if (_baseUrl == null || _baseUrl!.isEmpty) {
      throw Exception('尚未配置弹弹play远程访问地址');
    }
    if (entryId.trim().isEmpty) return const [];

    final response = await _getClient()
        .get(
          _buildUri('/api/v1/subtitle/info/$entryId'),
          headers: _buildHeaders(),
        )
        .timeout(const Duration(seconds: 15));

    if (response.statusCode == 401) {
      throw Exception('API密钥无效或缺失，无法访问该服务器');
    }
    if (response.statusCode != 200) {
      throw Exception('获取远程字幕列表失败: HTTP ${response.statusCode}');
    }

    final decoded = json.decode(utf8.decode(response.bodyBytes));
    if (decoded is! Map<String, dynamic>) return const [];
    final list = decoded['subtitles'];
    if (list is! List) return const [];

    return list
        .whereType<Map>()
        .map((item) => DandanplayRemoteSubtitleItem.fromJson(
            item.cast<String, dynamic>()))
        .toList();
  }

  Future<List<int>> downloadSubtitleFileBytes(
      String entryId, String fileName) async {
    if (_baseUrl == null || _baseUrl!.isEmpty) {
      throw Exception('尚未配置弹弹play远程访问地址');
    }
    if (entryId.trim().isEmpty || fileName.trim().isEmpty) {
      throw Exception('字幕参数为空');
    }

    final response = await _getClient()
        .get(
          _buildUri('/api/v1/subtitle/file/$entryId',
              queryParameters: {'fileName': fileName}),
          headers: _buildHeaders(),
        )
        .timeout(const Duration(seconds: 20));

    if (response.statusCode == 401) {
      throw Exception('API密钥无效或缺失，无法访问该服务器');
    }
    if (response.statusCode != 200) {
      throw Exception('下载字幕失败: HTTP ${response.statusCode}');
    }

    return response.bodyBytes;
  }

  Uri _buildUri(String path, {Map<String, String>? queryParameters}) {
    final resolved = _baseUrl!;
    final uri = Uri.parse('$resolved$path');
    if (queryParameters == null || queryParameters.isEmpty) {
      return uri;
    }
    return uri.replace(queryParameters: {
      ...uri.queryParameters,
      ...queryParameters,
    });
  }

  Map<String, String> _buildHeaders() {
    final headers = <String, String>{
      'Accept': 'application/json',
      'User-Agent': 'NipaPlay/1.0',
    };

    if (_apiToken?.isNotEmpty == true) {
      headers['Authorization'] = 'Bearer ${_apiToken!}';
    }

    return headers;
  }

  http.Client _getClient() {
    if (!ClassicModePolicy.classicActive) {
      throw StateError('Classic 远程媒体请求在 Next 中暂停。');
    }
    _client ??= http.Client();
    return _client!;
  }

  Future<_WelcomeInfo> _fetchWelcome(String baseUrl) async {
    final response = await _getClient()
        .get(Uri.parse('$baseUrl/api/v1/welcome'))
        .timeout(const Duration(seconds: 10));

    if (response.statusCode != 200) {
      throw Exception('无法连接到弹弹play远程服务 (HTTP ${response.statusCode})');
    }

    final decoded = json.decode(utf8.decode(response.bodyBytes));
    if (decoded is! Map<String, dynamic>) {
      throw Exception('远程服务返回了无效的欢迎信息');
    }

    final tokenRequired = decoded['tokenRequired'] as bool? ?? false;
    final version = decoded['version']?.toString() ?? 'unknown';
    return _WelcomeInfo(version: version, tokenRequired: tokenRequired);
  }

  String _normalizeBaseUrl(String raw) {
    var value = raw.trim();
    if (!value.startsWith('http://') && !value.startsWith('https://')) {
      value = 'http://$value';
    }
    if (value.endsWith('/')) {
      value = value.substring(0, value.length - 1);
    }
    return value;
  }

  Future<void> _persistSettings() async {
    final prefs = await SharedPreferences.getInstance();
    if (_baseUrl?.isNotEmpty == true) {
      await prefs.setString(_baseUrlKey, _baseUrl!);
    }
    if (_apiToken?.isNotEmpty == true) {
      await CredentialStore.instance.write(prefs, _tokenKey, _apiToken!);
    } else {
      await CredentialStore.instance.delete(prefs, _tokenKey);
    }
    await prefs.setBool(_tokenRequiredKey, _tokenRequired);
  }

  String _appendToken(String url) {
    if (_apiToken?.isEmpty ?? true) {
      return url;
    }
    final separator = url.contains('?') ? '&' : '?';
    return '$url${separator}token=${Uri.encodeQueryComponent(_apiToken!)}';
  }

  void _notifyConnectionState(bool connected) {
    for (final listener
        in List<ValueChanged<bool>>.from(_connectionListeners)) {
      try {
        listener(connected);
      } catch (_) {}
    }
  }

  _DandanplayStreamIdentifier _extractDandanplayIdentifier(String filePath) {
    String normalized = filePath.trim();
    String? hash;
    String? entryId;

    if (normalized.startsWith('dandanplay://')) {
      normalized = normalized.substring('dandanplay://'.length);
      if (normalized.startsWith('id/')) {
        entryId = normalized.substring(3);
      } else if (normalized.startsWith('stream/')) {
        final parts = normalized.split('/');
        if (parts.length >= 3 && parts[1] == 'id') {
          entryId = parts[2];
        } else if (parts.length >= 2) {
          hash = parts[1];
        }
      } else {
        hash = normalized;
      }

      return _DandanplayStreamIdentifier(
        hash: _normalizeRemoteKey(hash),
        entryId: _normalizeRemoteKey(entryId),
      );
    }

    final uri = Uri.tryParse(normalized);
    final segments = (uri?.pathSegments ?? normalized.split('/'))
        .where((segment) => segment.isNotEmpty)
        .toList();

    final streamIndex = segments.indexOf('stream');
    if (streamIndex != -1 && streamIndex + 1 < segments.length) {
      final nextSegment = segments[streamIndex + 1];
      if (nextSegment == 'id' && streamIndex + 2 < segments.length) {
        entryId = Uri.decodeComponent(segments[streamIndex + 2]);
      } else if (nextSegment != 'id') {
        hash = Uri.decodeComponent(nextSegment);
      }
    }

    return _DandanplayStreamIdentifier(
      hash: _normalizeRemoteKey(hash),
      entryId: _normalizeRemoteKey(entryId),
    );
  }

  String? _normalizeRemoteKey(String? value) {
    if (value == null) return null;
    final trimmed = value.trim();
    if (trimmed.isEmpty) return null;
    return trimmed;
  }

  String? _findEntryIdByHash(
      String hash, List<DandanplayRemoteEpisode> source) {
    final target = hash.toLowerCase();
    for (final episode in source) {
      if (episode.hash.toLowerCase() == target) {
        return episode.entryId;
      }
    }
    return null;
  }
}

class _WelcomeInfo {
  const _WelcomeInfo({required this.version, required this.tokenRequired});

  final String version;
  final bool tokenRequired;
}

class _DandanplayStreamIdentifier {
  const _DandanplayStreamIdentifier({this.hash, this.entryId});

  final String? hash;
  final String? entryId;
}

class DandanplayRemoteSubtitleItem {
  const DandanplayRemoteSubtitleItem({required this.fileName, this.fileSize});

  final String fileName;
  final int? fileSize;

  factory DandanplayRemoteSubtitleItem.fromJson(Map<String, dynamic> json) {
    return DandanplayRemoteSubtitleItem(
      fileName: json['fileName']?.toString() ?? '',
      fileSize: json['fileSize'] is int
          ? json['fileSize'] as int
          : int.tryParse(json['fileSize']?.toString() ?? ''),
    );
  }
}
