import 'package:nipaplay/security/credential_store.dart';
import 'package:nipaplay/security/stored_credential.dart';
import 'package:nipaplay/security/credential_vault.dart';
import 'package:nipaplay/security/credential_authority.dart';
import 'dart:collection';
import 'dart:convert';
import '../next/state/change_history.dart';
import 'address_probe.dart';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webdav_client/webdav_client.dart' as webdav;
import 'package:xml/xml.dart';
import 'package:uuid/uuid.dart';

import 'package:nipaplay/models/media_identity.dart';
import 'package:nipaplay/services/media_library_scan.dart';
import 'package:nipaplay/services/process_memory_cache.dart';
import 'package:nipaplay/utils/network_address_utils.dart';
import 'package:nipaplay/src/rust/api/webdav_multistatus.dart' as rust_webdav;
import 'package:nipaplay/src/rust/frb_generated.dart';

class WebDAVConnection {
  final String id;
  final String name;

  /// 内网地址（原 `url` 字段）。可为空——内网与公网至少填一个。
  final String url;

  /// 公网地址。可为空——内网与公网至少填一个。
  final String wanUrl;
  final String username;
  final String? credentialOrigin;
  String get credentialAuthority =>
      credentialAuthorityOf([originOf(url), originOf(wanUrl)]);
  final StoredCredential _password;
  String get password => _password.value ?? '';
  Future<bool> hasPassword() => _password.exists();
  bool get passwordMissing => _password.missing;
  bool get passwordIsResolved => _password.ref == null || _password.value != null;
  StoredCredential? retainPassword(String edited, {required String original}) =>
      edited == original ? _password : null;
  Future<void> resolvePassword() async {
    if (!credentialAuthorityCovers(credentialOrigin, credentialAuthority)) {
      throw StateError('credential_origin_changed');
    }
    await _password.resolve();
  }
  final bool isConnected;

  WebDAVConnection({
    String? id,
    required this.name,
    required this.url,
    this.wanUrl = '',
    required this.username,
    required String password,
    StoredCredential? storedPassword,
    this.credentialOrigin,
    this.isConnected = false,
  }) : _password = storedPassword ?? StoredCredential(password),
       id = id?.trim().isNotEmpty == true ? id!.trim() : const Uuid().v4();

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'name': name,
      'url': url,
      'wanUrl': wanUrl,
      'username': username,
      'password': _password.toJson(),
      'isConnected': isConnected,
      if (credentialOrigin != null) 'credentialOrigin': credentialOrigin,
    };
  }

  factory WebDAVConnection.fromJson(Map<String, dynamic> json) {
    final savedId = json['id']?.toString().trim();
    final rawUrl = (json['url'] ?? '').toString();
    final hasWanKey = json.containsKey('wanUrl');
    var url = rawUrl;
    var wanUrl = (json['wanUrl'] ?? '').toString();

    // 旧数据迁移：原本只有单一地址 `url`，未记录 `wanUrl`。
    // 按私有 IP 自动归类：私有地址保留为内网，其余迁移为公网。
    if (!hasWanKey && rawUrl.trim().isNotEmpty) {
      if (NetworkAddressUtils.isPrivateHost(rawUrl)) {
        url = rawUrl;
        wanUrl = '';
      } else {
        url = '';
        wanUrl = rawUrl;
      }
    }

    // 纯公网连接（url 为空）把公网地址纳入 id 种子，避免同用户名的不同
    // 公网连接派生出相同 id，导致按 id 解析媒体路径时错配到另一个连接。
    // 旧数据 url 恒非空，沿用原种子保证升级后 id 不变。
    final wanOnly = rawUrl.trim().isEmpty;

    return WebDAVConnection(
      id: savedId?.isNotEmpty == true
          ? savedId
          : credentialReference(json['password'])?.key ??
              _deriveLegacyConnectionId(
                wanOnly ? wanUrl : rawUrl,
                json['username'] ?? '',
                wanOnly: wanOnly,
              ),
      name: json['name'] ?? '',
      url: url,
      wanUrl: wanUrl,
      username: json['username'] ?? '',
      password: '',
      storedPassword: StoredCredential.fromJson(json['password'],
          CredentialStore.itemRef('webdav_connections', json)),
      isConnected: json['isConnected'] ?? false,
      credentialOrigin: json['credentialOrigin'] as String?,
    );
  }

  /// 历史版本对没有持久化 id 的连接按 url|username 派生确定性 v5 id。
  /// 连接删除重建后只剩新的随机 v4 id，而旧媒体库条目/观看记录仍引用
  /// 旧派生 id，因此解析失败时要按同一规则重绑回现有连接。
  static String _deriveLegacyConnectionId(String url, String username,
      {bool wanOnly = false}) {
    final prefix = wanOnly ? 'nipaplay:webdav:wan' : 'nipaplay:webdav';
    return const Uuid().v5(
      '6ba7b811-9dad-11d1-80b4-00c04fd430c8',
      '$prefix:$url|$username',
    );
  }

  WebDAVConnection copyWith({
    String? id,
    String? name,
    String? url,
    String? wanUrl,
    String? username,
    String? password,
    bool? isConnected,
    String? credentialOrigin,
  }) {
    return WebDAVConnection(
      id: id ?? this.id,
      name: name ?? this.name,
      url: url ?? this.url,
      wanUrl: wanUrl ?? this.wanUrl,
      username: username ?? this.username,
      password: password ?? this.password,
      storedPassword: password == null ? _password : null,
      isConnected: isConnected ?? this.isConnected,
      credentialOrigin: credentialOrigin ?? this.credentialOrigin,
    );
  }

  /// 是否同时配置了内网与公网地址。
  bool get hasLan => url.trim().isNotEmpty;

  /// 是否配置了公网地址。
  bool get hasWan => wanUrl.trim().isNotEmpty;
}

class WebDAVFile {
  final String name;
  final String path;
  final bool isDirectory;
  final int? size;
  final DateTime? lastModified;

  WebDAVFile({
    required this.name,
    required this.path,
    required this.isDirectory,
    this.size,
    this.lastModified,
  });
}

/// WebDAV 搜索结果
class WebDAVSearchResult {
  final WebDAVFile file;
  final String fullPath;
  final String relativePath;
  final WebDAVConnection connection;

  const WebDAVSearchResult({
    required this.file,
    required this.fullPath,
    required this.relativePath,
    required this.connection,
  });
}

class WebDAVResolvedFile {
  final WebDAVConnection connection;
  final String relativePath;

  const WebDAVResolvedFile({
    required this.connection,
    required this.relativePath,
  });
}

typedef WebDAVConnectionValidator = Future<WebDAVConnection?> Function(
  WebDAVConnection connection,
);

typedef _WebDAVDirectoryCacheKey = ({
  String name,
  String url,
  String username,
  String password,
  String path,
});

class WebDAVService {
  static const String _connectionsKey = 'webdav_connections';
  static const String _connectionTombstonesKey =
      'incremental_sync_webdav_connection_tombstones';
  static const String _userAgent = 'WebDAVFS/3.0 (NipaPlay)';
  static const int _defaultTimeoutMs = 15000;
  static const String _legacyPropfindRequestBody =
      '''<?xml version="1.0" encoding="utf-8" ?>
<D:propfind xmlns:D="DAV:">
  <D:prop>
    <D:resourcetype/>
  </D:prop>
</D:propfind>''';
  static const List<_PropfindVariant> _propfindVariants = [
    _PropfindVariant(
      depth: '1',
      contentType: 'text/xml; charset="utf-8"',
      includeBody: true,
    ),
    _PropfindVariant(
      depth: '0',
      contentType: 'text/xml; charset="utf-8"',
      includeBody: true,
    ),
    _PropfindVariant(
      depth: '1',
      contentType: 'text/xml; charset="utf-8"',
      includeBody: false,
    ),
    _PropfindVariant(
      depth: '1',
      contentType: 'application/xml',
      includeBody: true,
    ),
    _PropfindVariant(
      depth: '0',
      contentType: 'application/xml',
      includeBody: true,
    ),
  ];
  static const List<String> _commonDavPathSuffixes = [
    '/dav',
    '/dav/',
    '/webdav',
    '/webdav/',
  ];

  static WebDAVService? _instance;

  static WebDAVService get instance {
    _instance ??= WebDAVService._();
    return _instance!;
  }

  WebDAVService._({WebDAVConnectionValidator? connectionValidator})
      : _connectionValidator = connectionValidator;

  @visibleForTesting
  WebDAVService.forTesting({WebDAVConnectionValidator? connectionValidator})
      : this._(connectionValidator: connectionValidator);

  List<WebDAVConnection> _connections = [];
  Map<String, String> _connectionTombstones = {};

  /// 每个连接当前优先使用的地址。true 表示优先公网，false/缺省表示优先内网。
  /// 由启动阶段的后台可达性检测（或保存连接时的校验）写入。
  final Map<String, bool> _preferWanById = {};

  /// 每个连接最近一次内网/公网地址的连通性检测结果，供库管理界面展示。
  final Map<String, ({bool lan, bool wan})> _addressReachabilityById = {};
  final WebDAVConnectionValidator? _connectionValidator;
  final ProcessMemoryListCache<_WebDAVDirectoryCacheKey, WebDAVFile>
      _directoryCache =
      ProcessMemoryListCache<_WebDAVDirectoryCacheKey, WebDAVFile>();

  List<WebDAVConnection> get connections => List.unmodifiable(_connections);
  Map<String, String> get connectionTombstones =>
      Map.unmodifiable(_connectionTombstones);

  /// 记录（并供后续读取）某连接优先使用的地址；true 表示优先公网。
  void setPreferredAddress(String connectionId, {required bool useWan}) {
    if (connectionId.trim().isEmpty) return;
    _preferWanById[connectionId] = useWan;
  }

  /// 某连接最近一次内网/公网地址的连通性检测结果。
  ///
  /// 返回 `null` 表示尚未检测过；`lan`/`wan` 分别表示对应地址是否可达。
  ({bool lan, bool wan})? lastAddressReachability(String connectionId) {
    final id = connectionId.trim();
    if (id.isEmpty) return null;
    return _addressReachabilityById[id];
  }

  /// 未检测不算失败；仅在最近一次检测中两侧都失败时返回 true。
  bool allAddressesUnreachable(String connectionId) {
    final result = lastAddressReachability(connectionId);
    return result != null && !result.lan && !result.wan;
  }

  /// 返回该连接当前应使用的地址（内网/公网）。
  ///
  /// 规则：两个地址都配置时按优选结果选择（缺省优先内网）；只配置一个时
  /// 直接使用该地址；都没有则返回空串。
  String effectiveUrl(WebDAVConnection connection) {
    final normalized = _normalizeConnection(connection);
    final hasLan = normalized.url.trim().isNotEmpty;
    final hasWan = normalized.wanUrl.trim().isNotEmpty;
    if (hasLan && hasWan) {
      if (allAddressesUnreachable(normalized.id)) {
        return normalized.url;
      }
      return (_preferWanById[normalized.id] ?? false)
          ? normalized.wanUrl
          : normalized.url;
    }
    if (hasLan) return normalized.url;
    if (hasWan) return normalized.wanUrl;
    return '';
  }

  /// 返回一个 `url` 已被替换为当前优选地址的连接副本，供实际建连/取址使用。
  WebDAVConnection effectiveConnection(WebDAVConnection connection) {
    final normalized = _normalizeConnection(connection);
    final url = effectiveUrl(normalized);
    if (url.isEmpty || url == normalized.url) {
      return normalized;
    }
    return normalized.copyWith(url: url, wanUrl: '');
  }

  Future<void> initialize() async {
    await _loadConnections();
    observeChanges(initializing: true);
  }

  void observeChanges({bool initializing = false}) {
    final record = initializing ? BodyChanges.seed : BodyChanges.observe;
    record('source:webdav', [
      for (final c in _connections) {
        'id': 'webdav:${c.id}', 'type': 'webdav', 'name': c.name,
        'url': c.url, 'username': c.username, 'connected': c.isConnected,
      }
    ]);
  }

  Future<void> _loadConnections() async {
    final prefs = await SharedPreferences.getInstance();
    try {
      final connectionsJson = prefs.getString(_connectionsKey);
      if (connectionsJson != null) {
        final List<dynamic> decoded = json.decode(connectionsJson);
        _connections = decoded
            .map((e) {
              final connection =
                  _normalizeConnection(WebDAVConnection.fromJson(e));
              final result = lastAddressReachability(connection.id);
              return result == null
                  ? connection
                  : connection.copyWith(isConnected: result.lan || result.wan);
            })
            .toList();
      }
    } catch (e) {
      print('加载WebDAV连接失败: $e');
    }
    try {
      final tombstonesJson = prefs.getString(_connectionTombstonesKey);
      if (tombstonesJson == null || tombstonesJson.isEmpty) {
        _connectionTombstones = {};
      } else {
        final decoded = json.decode(tombstonesJson);
        _connectionTombstones = decoded is Map
            ? decoded.map(
                (key, value) => MapEntry(key.toString(), value.toString()),
              )
            : {};
      }
    } catch (e) {
      print('加载WebDAV连接删除记录失败: $e');
      _connectionTombstones = {};
    }
  }

  Future<void> _saveConnections() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final connectionsJson =
          json.encode(_connections.map((e) => e.toJson()).toList());
      await CredentialStore.instance.write(prefs, _connectionsKey, connectionsJson);
      observeChanges();
    } catch (e) {
      print('保存WebDAV连接失败: $e');
    }
  }

  Future<void> _saveConnectionTombstones() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _connectionTombstonesKey,
      json.encode(_connectionTombstones),
    );
  }

  Future<bool> addConnection(WebDAVConnection connection) async {
    return upsertConnection(connection);
  }

  /// Save configuration before the user supplies a login secret.
  Future<void> configureConnection(WebDAVConnection connection) async {
    final normalized = _normalizeConnection(connection);
    final index = _connections.indexWhere((item) => item.id == normalized.id);
    final replacement = [..._connections];
    if (index < 0) {
      replacement.add(normalized);
    } else {
      replacement[index] = normalized;
    }
    await CredentialStore.instance.write(
        await SharedPreferences.getInstance(),
        _connectionsKey,
        jsonEncode(replacement.map((e) => e.toJson()).toList()));
    _connections
      ..clear()
      ..addAll(replacement);
    observeChanges();
    _connectionTombstones.remove(normalized.id);
    await _saveConnectionTombstones();
    clearDirectoryCache();
  }

  Future<void> persistConnections() async {
    await CredentialStore.instance.write(
        await SharedPreferences.getInstance(),
        _connectionsKey,
        jsonEncode(_connections.map((c) => c.toJson()).toList()));
    observeChanges();
    await _saveConnectionTombstones();
  }

  /// Validates the replacement before mutating the currently saved connection.
  /// A transient network failure therefore leaves the last working
  /// configuration intact.
  Future<bool> upsertConnection(WebDAVConnection connection) async {
    final normalized = _normalizeConnection(connection);
    try {
      final result = await _validateAddresses(normalized);
      if (!result.lanSuccess && !result.wanSuccess) {
        return false;
      }
      // 内网可用则优先内网；仅公网可用时才优先公网。
      _preferWanById[normalized.id] =
          !result.lanSuccess && result.wanSuccess;
      final saved = result.connection.copyWith(isConnected: true);
      var index = _connections.indexWhere((item) => item.id == saved.id);
      if (index == -1) {
        index = _connections.indexWhere((item) => item.name == saved.name);
      }
      if (index == -1) {
        _connections.add(saved);
      } else {
        _connections[index] = saved;
      }
      _connectionTombstones.remove(saved.id);
      clearDirectoryCache(connectionName: saved.name);
      await _saveConnections();
      await _saveConnectionTombstones();
      return true;
    } catch (e) {
      print('添加WebDAV连接失败: $e');
      return false;
    }
  }

  Future<void> removeConnection(String name) async {
    final removed = _connections.where((conn) => conn.name == name).toList();
    _connections.removeWhere((conn) => conn.name == name);
    final deletedAt = DateTime.now().toUtc().toIso8601String();
    for (final connection in removed) {
      _connectionTombstones[connection.id] = deletedAt;
    }
    clearDirectoryCache(connectionName: name);
    await _saveConnections();
    if (removed.isNotEmpty) await _saveConnectionTombstones();
  }

  /// Applies an explicit deletion received from the sync repository without
  /// manufacturing a new local deletion timestamp.
  Future<void> applySyncTombstone({
    required String connectionId,
    required String deletedAt,
  }) async {
    final removedNames = _connections
        .where((connection) => connection.id == connectionId)
        .map((connection) => connection.name)
        .toList();
    _connections.removeWhere((connection) => connection.id == connectionId);
    _connectionTombstones[connectionId] = deletedAt;
    for (final name in removedNames) {
      clearDirectoryCache(connectionName: name);
    }
    await _saveConnections();
    await _saveConnectionTombstones();
  }

  Future<bool> testConnection(WebDAVConnection connection) async {
    final normalized = _normalizeConnection(connection);
    final result = await _validateAddresses(normalized);
    return result.lanSuccess || result.wanSuccess;
  }

  /// 分别校验内网地址与公网地址，返回各自可达情况与经修正后的地址。
  ///
  /// 只配置一个地址时只校验该地址；两个都配置时并行校验，避免一侧
  /// 不可达时还要等完它的超时与重试链才轮到另一侧。地址的常见子路径
  /// 与 HTTPS→HTTP 降级修正会各自写回对应的字段。
  Future<({WebDAVConnection connection, bool lanSuccess, bool wanSuccess})>
      _validateAddresses(WebDAVConnection connection) async {
    final normalized = _normalizeConnection(connection);
    final hasLan = normalized.url.trim().isNotEmpty;
    final hasWan = normalized.wanUrl.trim().isNotEmpty;

    Future<WebDAVConnection?> probe(String role, WebDAVConnection target) async {
      final note = _ProbeNote();
      final clock = Stopwatch()..start();
      WebDAVConnection? result;
      try {
        result = await _validateConnection(target, note);
      } finally {
        AddressProbes.report(AddressProbe(
          sourceId: 'webdav:${normalized.id}',
          role: role,
          address: role == 'wan' ? normalized.wanUrl : normalized.url,
          at: DateTime.now().toUtc(),
          reachable: result != null,
          latencyMs: clock.elapsedMilliseconds,
          errorCode: result != null ? null : classifyFailure(note.error),
        ));
      }
      return result;
    }

    final results = await Future.wait([
      hasLan
          ? probe('lan', normalized.copyWith(wanUrl: ''))
          : Future<WebDAVConnection?>.value(null),
      hasWan
          ? probe(
              'wan',
              normalized.copyWith(url: normalized.wanUrl, wanUrl: ''),
            )
          : Future<WebDAVConnection?>.value(null),
    ]);

    var url = normalized.url;
    var wanUrl = normalized.wanUrl;
    final lanSuccess = results[0] != null;
    final wanSuccess = results[1] != null;
    if (lanSuccess) url = results[0]!.url;
    if (wanSuccess) wanUrl = results[1]!.url;

    _addressReachabilityById[normalized.id] =
        (lan: lanSuccess, wan: wanSuccess);
    // A failed recheck must also clear an older WAN preference.
    _preferWanById[normalized.id] = !lanSuccess && wanSuccess;

    return (
      connection: normalized.copyWith(url: url, wanUrl: wanUrl),
      lanSuccess: lanSuccess,
      wanSuccess: wanSuccess,
    );
  }

  Future<WebDAVConnection?> _validateConnection(
    WebDAVConnection connection, [
    _ProbeNote? note,
  ]) async {
    try {
      await connection.resolvePassword();
    } catch (e) {
      note?.error = e;
      rethrow;
    }
    final override = _connectionValidator;
    if (override != null) return override(connection);
    final triedUrls = <String>{};
    final pending = <WebDAVConnection>[connection];

    while (pending.isNotEmpty) {
      var current = pending.removeAt(0);
      final trimmedUrl = current.url.trim();
      if (trimmedUrl.isEmpty) {
        continue;
      }

      if (!triedUrls.add(trimmedUrl)) {
        continue;
      }

      if (trimmedUrl != current.url) {
        current = current.copyWith(url: trimmedUrl);
      }

      try {
        final client = await _createClient(current);
        await _pingClient(client);
        await client.readDir('/');
        return current;
      } on DioException catch (e) {
        note?.error = e;
        if (_isAuthorizationFailure(e)) {
          final authMsg = _buildAuthorizationErrorMessage(current);
          print(authMsg);
          if (pending.isNotEmpty) {
            continue;
          }
          return null;
        }

        final downgraded = _maybeDowngradeToHttp(e, current);
        if (downgraded != null && !triedUrls.contains(downgraded.url)) {
          pending.add(downgraded);
          continue;
        }

        if (_shouldTryCommonDavPaths(e, current)) {
          final candidates = _buildCommonDavConnections(current)
              .where((candidate) => !triedUrls.contains(candidate.url))
              .toList();
          if (candidates.isNotEmpty) {
            print(
                '🔎 PROPFIND 405，尝试常见WebDAV子路径: ${candidates.map((c) => c.url).join(', ')}');
            pending.addAll(candidates);
            continue;
          }
        }

        if (_shouldFallbackOnDioException(e)) {
          print(
              '🔁 webdav_client 连接测试失败 (状态码: ${e.response?.statusCode ?? 'unknown'})，尝试兼容模式...');
          final fallbackConnection = await _legacyTestConnection(current);
          if (fallbackConnection != null) {
            return fallbackConnection;
          }
          return null;
        }

        print('❌ WebDAV连接测试失败: $e');
        print('📍 堆栈: ${e.stackTrace}');
        return null;
      } catch (e, stackTrace) {
        note?.error = e;
        print('❌ WebDAV连接测试失败: $e');
        print('📍 堆栈: $stackTrace');
        final fallbackConnection = await _legacyTestConnection(current);
        if (fallbackConnection != null) {
          return fallbackConnection;
        }
        return null;
      }
    }

    print('⚠️ WebDAV连接测试已尝试所有候选URL，但均失败');
    return null;
  }

  Future<List<WebDAVFile>> listDirectory(
    WebDAVConnection connection,
    String path, {
    bool forceRefresh = false,
  }) async {
    final files = await _listDirectoryAllCached(
      connection,
      path,
      forceRefresh: forceRefresh,
    );
    return files
        .where((file) => file.isDirectory || isVideoFile(file.name))
        .toList();
  }

  Future<List<WebDAVFile>> listDirectoryAll(
    WebDAVConnection connection,
    String path, {
    bool forceRefresh = false,
  }) {
    return _listDirectoryAllCached(
      connection,
      path,
      forceRefresh: forceRefresh,
    );
  }

  Future<List<WebDAVFile>> collectLibraryVideos(
    WebDAVConnection connection,
    String path,
  ) =>
      collectMediaLibraryVideos<WebDAVFile>(
        path,
        listDirectory: (path) => listDirectoryAll(connection, path),
        nameOf: (entry) => entry.name,
        pathOf: (entry) => entry.path,
        isDirectory: (entry) => entry.isDirectory,
        isVideoFile: isVideoFile,
        onListError: (error) => debugPrint('获取WebDAV视频文件失败: $error'),
      );

  Future<List<WebDAVFile>> _listDirectoryAllCached(
    WebDAVConnection connection,
    String path, {
    bool forceRefresh = false,
  }) async {
    await connection.resolvePassword();
    final normalizedConnection = effectiveConnection(connection);
    final normalizedPath = _normalizeDirectoryPath(path);
    final key = (
      name: normalizedConnection.name,
      url: normalizedConnection.url,
      username: normalizedConnection.username,
      password: normalizedConnection.password,
      path: normalizedPath,
    );
    return _directoryCache.getOrLoad(
      key,
      () => _fetchDirectoryAll(normalizedConnection, normalizedPath),
      forceRefresh: forceRefresh,
    );
  }

  Future<List<WebDAVFile>> _fetchDirectoryAll(
    WebDAVConnection normalizedConnection,
    String normalizedPath,
  ) async {
    final client = await _createClient(normalizedConnection);

    try {
      final remoteFiles = await client.readDir(normalizedPath);
      final result = <WebDAVFile>[];

      for (final remote in remoteFiles) {
        final converted = _toWebDAVFile(remote, normalizedPath);
        if (converted == null) {
          continue;
        }
        result.add(converted);
      }

      return result;
    } on DioException catch (e) {
      if (_shouldFallbackOnDioException(e)) {
        print(
            '🔁 webdav_client 列目录失败 (状态码: ${e.response?.statusCode ?? 'unknown'})，尝试兼容模式...');
        final files = await _legacyListDirectory(
          normalizedConnection,
          normalizedPath,
          includeAllFiles: true,
        );
        return _normalizeLegacyList(normalizedConnection, files);
      }
      print('❌ 获取WebDAV目录内容失败: $e');
      print('📍 堆栈: ${e.stackTrace}');
      rethrow;
    } catch (e, stackTrace) {
      print('❌ 获取WebDAV目录内容失败: $e');
      print('📍 堆栈: $stackTrace');
      final files = await _legacyListDirectory(
        normalizedConnection,
        normalizedPath,
        includeAllFiles: true,
      );
      return _normalizeLegacyList(normalizedConnection, files);
    }
  }

  List<WebDAVFile> _normalizeLegacyList(
    WebDAVConnection connection,
    List<WebDAVFile> files,
  ) {
    return files
        .map(
          (file) => WebDAVFile(
            name: file.name,
            path: toConnectionRelativePath(
              connection,
              file.path,
              isDirectory: file.isDirectory,
            ),
            isDirectory: file.isDirectory,
            size: file.size,
            lastModified: file.lastModified,
          ),
        )
        .toList();
  }

  void clearDirectoryCache({String? connectionName}) {
    final normalizedName = connectionName?.trim();
    if (normalizedName == null || normalizedName.isEmpty) {
      _directoryCache.clear();
      return;
    }
    _directoryCache.removeWhere((key) => key.name == normalizedName);
  }

  bool isVideoFile(String filename) {
    final lower = filename.toLowerCase();
    final dotIndex = lower.lastIndexOf('.');
    if (dotIndex == -1 || dotIndex == lower.length - 1) {
      return false;
    }
    final extension = lower.substring(dotIndex + 1);
    const supportedExtensions = {
      'mp4',
      'mkv',
      'avi',
      'mov',
      'wmv',
      'flv',
      'webm',
      'm4v',
    };
    if (supportedExtensions.contains(extension)) {
      return true;
    }

    // 某些网盘会使用“文件名+网址”作为文件名，导致扩展名类似.com/.cn 等
    const urlLikeExtensions = {
      'com',
      'cn',
      'org',
      'net',
      'me',
      'cc',
      'tv',
      'co',
      'xyz',
    };
    return urlLikeExtensions.contains(extension);
  }

  String getFileUrl(WebDAVConnection connection, String filePath) {
    final normalizedConnection = effectiveConnection(connection);
    if (_isFullyQualifiedUrl(filePath)) {
      return filePath;
    }
    if (normalizedConnection.url.trim().isEmpty) {
      return filePath;
    }
    if (!connection.passwordIsResolved) throw StateError('credential_not_loaded');

    final baseUri = Uri.parse(normalizedConnection.url);
    final combinedPath = _buildServerRelativePath(baseUri.path, filePath);
    final hasAuth = normalizedConnection.username.isNotEmpty ||
        normalizedConnection.password.isNotEmpty;

    final origin = Uri(
      scheme: baseUri.scheme,
      host: baseUri.host,
      port: baseUri.hasPort ? baseUri.port : null,
      userInfo: hasAuth
          ? '${Uri.encodeComponent(normalizedConnection.username)}:'
              '${Uri.encodeComponent(normalizedConnection.password)}'
          : null,
    );
    final encodedPath = OpaqueMediaPath.canonicalize(combinedPath);
    return '${origin.toString()}$encodedPath';
  }

  /// A loopback stream stores its opaque file path in the query. The
  /// listener port can change on every launch, so it is not a media ID.
  static ({String connectionName, String relativePath})? parseProxyPath(
      String value) {
    if (!value.contains('/webdav/stream?')) return null;
    final uri = Uri.tryParse(value);
    if (uri == null ||
        uri.scheme != 'http' ||
        uri.userInfo.isNotEmpty ||
        !const {'127.0.0.1', 'localhost', '::1'}.contains(uri.host) ||
        uri.path != '/webdav/stream') {
      return null;
    }
    final refs = uri.queryParametersAll['conn'];
    final files = uri.queryParametersAll['path'];
    if (refs == null || refs.length != 1 || files == null || files.length != 1) {
      return null;
    }
    final ref = refs.single.trim();
    final file = files.single;
    if (ref.isEmpty ||
        ref.contains('/') ||
        file.trim().isEmpty ||
        file.contains('://')) {
      return null;
    }
    return (connectionName: ref, relativePath: file);
  }

  WebDAVResolvedFile? resolveFileUrl(String fileUrl) {
    final trimmed = fileUrl.trim();
    if (trimmed.isEmpty) return null;
    final proxy = parseProxyPath(trimmed);
    if (proxy != null) {
      return _resolveReference(proxy.connectionName, proxy.relativePath);
    }

    final fileUri = Uri.tryParse(trimmed);
    if (fileUri == null || fileUri.scheme.isEmpty || fileUri.host.isEmpty) {
      return null;
    }

    final filePath = _collapseSlashes(fileUri.path.isEmpty ? '/' : fileUri.path);
    WebDAVConnection? bestConnection;
    int bestScore = -1;

    for (final conn in _connections) {
      final normalized = _normalizeConnection(conn);
      // 内网与公网地址都参与匹配，避免历史记录的任一地址失配。
      for (final base in [normalized.url, normalized.wanUrl]) {
        if (base.trim().isEmpty) continue;
        final baseUri = Uri.tryParse(base.trim());
        if (baseUri == null || baseUri.scheme.isEmpty || baseUri.host.isEmpty) {
          continue;
        }

        if (baseUri.scheme != fileUri.scheme) continue;
        if (baseUri.host != fileUri.host) continue;
        if (_effectivePort(baseUri) != _effectivePort(fileUri)) continue;

        final basePath = _ensureTrailingSlash(
            _collapseSlashes(baseUri.path.isEmpty ? '/' : baseUri.path));
        if (!filePath.startsWith(basePath)) continue;

        final score = basePath.length;
        if (score > bestScore) {
          bestScore = score;
          bestConnection = normalized;
        }
      }
    }

    if (bestConnection == null) return null;

    // Strip the base that matched this history URL. The preferred route
    // may have switched since then and can use a different server root.
    final normalizedPath =
        _normalizeFilePath(filePath.substring(bestScore), false);
    return WebDAVResolvedFile(
        connection: bestConnection, relativePath: normalizedPath);
  }

  /// Resolve either the stable WebDAV media path used by the library or a
  /// legacy fully-qualified WebDAV URL.
  WebDAVResolvedFile? resolveMediaPath(String mediaPath) {
    if (mediaPath.toLowerCase().startsWith('webdav://')) {
      return resolveConnectionByNamePath(mediaPath);
    }
    return resolveFileUrl(mediaPath);
  }

  Future<void> updateConnectionStatus(String name) async {
    final index = _connections.indexWhere((conn) => conn.name == name);
    if (index == -1) {
      return;
    }
    final normalized = _normalizeConnection(_connections[index]);
    final result = await _validateAddresses(normalized);
    final isConnected = result.lanSuccess || result.wanSuccess;
    final updatedConnection =
        result.connection.copyWith(isConnected: isConnected);
    _connections[index] = updatedConnection;
    clearDirectoryCache(connectionName: name);
    await _saveConnections();
  }

  WebDAVConnection? getConnection(String name) {
    try {
      return _connections.firstWhere((conn) => conn.name == name);
    } catch (_) {
      return null;
    }
  }

  WebDAVConnection? getConnectionByIdOrName(String reference) {
    WebDAVConnection? byName;
    for (final connection in _connections) {
      if (connection.id == reference) return connection;
      if (connection.name == reference) byName ??= connection;
    }
    return byName ?? _rebindConnectionByLegacyId(reference);
  }

  /// 连接被删除重建后 id 会换成新的随机 v4，旧条目引用的派生 id 直接
  /// 查不到连接。按 url|username 的派生规则把旧 id 重绑回现有连接；
  /// 同时检查内网/公网地址及末尾斜杠，兼容旧公网 url 迁移到 wanUrl。
  WebDAVConnection? _rebindConnectionByLegacyId(String reference) {
    if (reference.length != 36 || reference[14] != '5') return null;
    for (final connection in _connections) {
      final urlCandidates = <String>{};
      for (final url in [connection.url, connection.wanUrl]) {
        if (url.trim().isEmpty) continue;
        urlCandidates.add(url);
        if (url.endsWith('/')) {
          urlCandidates.add(url.substring(0, url.length - 1));
        } else {
          urlCandidates.add('$url/');
        }
      }
      for (final url in urlCandidates) {
        if (WebDAVConnection._deriveLegacyConnectionId(
                    url, connection.username) == reference ||
            WebDAVConnection._deriveLegacyConnectionId(
                    url, connection.username, wanOnly: true) == reference) {
          return connection;
        }
      }
    }
    return null;
  }

  /// 通过连接名称和相对路径解析文件信息
  /// 输入格式: webdav://connectionName/relativePath
  /// 返回解析后的连接和相对路径，如果找不到连接则返回 null
  WebDAVResolvedFile? resolveConnectionByNamePath(String namePath) {
    if (!namePath.toLowerCase().startsWith('webdav://')) return null;

    final pathWithoutScheme = namePath.substring(9);
    final firstSlashIndex = pathWithoutScheme.indexOf('/');
    if (firstSlashIndex == -1) return null;

    final connectionName = pathWithoutScheme.substring(0, firstSlashIndex);
    final relativePath = pathWithoutScheme.substring(firstSlashIndex);
    return _resolveReference(connectionName, relativePath);
  }

  WebDAVResolvedFile? _resolveReference(
      String connectionName, String relativePath) {
    final connection = getConnectionByIdOrName(connectionName);
    if (connection == null) return null;

    final normalizedConnection = effectiveConnection(connection);
    return WebDAVResolvedFile(
      connection: normalizedConnection,
      relativePath: toConnectionRelativePath(
        normalizedConnection,
        relativePath,
      ),
    );
  }

  /// Converts legacy server-root paths (for example `/dav/anime/01.mkv`)
  /// and current WebDAV-client paths to one connection-root-relative form.
  String toConnectionRelativePath(
    WebDAVConnection connection,
    String path, {
    bool isDirectory = false,
  }) {
    final normalizedConnection = effectiveConnection(connection);
    final baseUri = Uri.tryParse(normalizedConnection.url);
    var normalizedPath = _normalizeFilePath(path, isDirectory);
    if (baseUri == null) return normalizedPath;

    final normalizedBase = _ensureNoTrailingSlash(
      _collapseSlashes(baseUri.path.isEmpty ? '/' : baseUri.path),
    );
    if (normalizedBase != '/' &&
        (normalizedPath == normalizedBase ||
            normalizedPath.startsWith('$normalizedBase/'))) {
      normalizedPath = normalizedPath.substring(normalizedBase.length);
      if (normalizedPath.isEmpty) normalizedPath = '/';
      if (!normalizedPath.startsWith('/')) normalizedPath = '/$normalizedPath';
    }

    return isDirectory
        ? _ensureTrailingSlash(normalizedPath)
        : _ensureNoTrailingSlash(normalizedPath);
  }

  /// Builds the old server-root spelling used by historical records.
  String toLegacyServerPath(WebDAVConnection connection, String relativePath) {
    final baseUri = Uri.tryParse(effectiveConnection(connection).url);
    if (baseUri == null) return _normalizeFilePath(relativePath, false);
    return _buildServerRelativePath(baseUri.path, relativePath);
  }

  Future<webdav.Client> _createClient(WebDAVConnection connection) async {
    await connection.resolvePassword();
    final client = webdav.newClient(
      connection.url,
      user: connection.username,
      password: connection.password,
      debug: false,
    );
    client.setHeaders({
      'accept-charset': 'utf-8',
      'user-agent': _userAgent,
    });
    client.setConnectTimeout(_defaultTimeoutMs);
    client.setSendTimeout(_defaultTimeoutMs);
    client.setReceiveTimeout(_defaultTimeoutMs);
    return client;
  }

  Future<void> _pingClient(webdav.Client client) async {
    try {
      await client.ping();
    } on DioException catch (e) {
      final statusCode = e.response?.statusCode;
      if (statusCode == 405 || statusCode == 501) {
        print('⚠️ WebDAV服务器不支持OPTIONS (状态码: $statusCode)，跳过该错误');
        return;
      }
      rethrow;
    }
  }

  bool _shouldFallbackOnDioException(DioException e) {
    final statusCode = e.response?.statusCode;
    if (statusCode == 405 || statusCode == 501) {
      return true;
    }
    final message = (e.message ?? e.error?.toString() ?? '').toLowerCase();
    if (message.contains('method not allowed')) {
      return true;
    }
    final statusMessage = e.response?.statusMessage?.toLowerCase() ?? '';
    return statusMessage.contains('method not allowed');
  }

  bool _isAuthorizationFailure(DioException e) {
    final statusCode = e.response?.statusCode;
    return statusCode == 401 || statusCode == 403;
  }

  String _buildAuthorizationErrorMessage(WebDAVConnection connection) {
    final hasUsername = connection.username.trim().isNotEmpty;
    final hasPassword = connection.password.isNotEmpty;
    if (hasUsername || hasPassword) {
      return '❌ WebDAV服务器拒绝了提供的用户名或密码，请确认凭证正确后重试 (401/403)';
    }
    return '⚠️ WebDAV服务器要求身份验证，但当前连接未填写用户名或密码，请在连接设置中提供凭证';
  }

  WebDAVConnection? _maybeDowngradeToHttp(
    DioException e,
    WebDAVConnection connection,
  ) {
    if (!_looksLikeTlsProtocolMismatch(e)) {
      return null;
    }

    Uri? uri;
    try {
      uri = Uri.parse(connection.url);
    } catch (_) {
      return null;
    }

    if (uri.scheme.toLowerCase() != 'https') {
      return null;
    }

    final downgradedUri = uri.replace(scheme: 'http');
    final downgradedConnection =
        connection.copyWith(url: downgradedUri.toString());
    print(
        '⚙️ 检测到HTTPS握手失败 (${e.error ?? e.message})，自动降级为HTTP: ${downgradedConnection.url}');
    return downgradedConnection;
  }

  bool _looksLikeTlsProtocolMismatch(DioException e) {
    final buffer = StringBuffer();
    if (e.message != null) {
      buffer.write(e.message);
      buffer.write(' ');
    }
    if (e.error != null) {
      buffer.write(e.error.toString());
    }
    final lowered = buffer.toString().toLowerCase();
    if (lowered.isEmpty) {
      return false;
    }
    return lowered.contains('wrong version number');
  }

  bool _shouldTryCommonDavPaths(
    DioException e,
    WebDAVConnection connection,
  ) {
    if (e.response?.statusCode != 405) {
      return false;
    }
    final uri = Uri.tryParse(connection.url);
    if (uri == null) {
      return false;
    }
    final normalizedPath = uri.path.isEmpty ? '/' : uri.path;
    return normalizedPath == '/' || normalizedPath.isEmpty;
  }

  List<WebDAVConnection> _buildCommonDavConnections(
      WebDAVConnection connection) {
    final urls = _buildCommonDavUrls(connection.url);
    if (urls.isEmpty) {
      return const [];
    }
    return urls.map((url) => connection.copyWith(url: url)).toList();
  }

  List<String> _buildCommonDavUrls(String baseUrl) {
    final uri = Uri.tryParse(baseUrl);
    if (uri == null) {
      return const [];
    }
    final normalizedPath = uri.path.isEmpty ? '/' : uri.path;
    if (normalizedPath != '/') {
      return const [];
    }

    final result = <String>[];
    for (final suffix in _commonDavPathSuffixes) {
      final candidatePath = _ensureLeadingSlash(suffix);
      final candidateUri = uri.replace(path: candidatePath);
      final candidate = candidateUri.toString();
      if (!result.contains(candidate)) {
        result.add(candidate);
      }
    }
    return result;
  }

  String _ensureLeadingSlash(String value) {
    if (value.isEmpty) {
      return '/';
    }
    return value.startsWith('/') ? value : '/$value';
  }

  Future<WebDAVConnection?> _legacyTestConnection(
      WebDAVConnection connection) async {
    try {
      final trimmedUrl = connection.url.trim();
      final normalizedUrl = _normalizeUrl(trimmedUrl);

      final urlsToTry = <String>[];
      void addUrl(String value) {
        final trimmed = value.trim();
        if (trimmed.isEmpty) {
          return;
        }
        if (!urlsToTry.contains(trimmed)) {
          urlsToTry.add(trimmed);
        }
      }

      addUrl(trimmedUrl);
      if (normalizedUrl.isNotEmpty && normalizedUrl != trimmedUrl) {
        print('🔧 自动调整WebDAV地址为目录格式: $normalizedUrl');
      }
      addUrl(normalizedUrl);

      final heuristicsBase =
          normalizedUrl.isNotEmpty ? normalizedUrl : trimmedUrl;
      final heuristicUrls = _buildCommonDavUrls(heuristicsBase)
          .where((candidate) => !urlsToTry.contains(candidate))
          .toList();
      final heuristicSet = heuristicUrls.toSet();
      if (heuristicUrls.isNotEmpty) {
        print('🔎 已自动添加常见WebDAV子路径候选: ${heuristicUrls.join(', ')}');
        urlsToTry.addAll(heuristicUrls);
      }

      if (urlsToTry.isEmpty) {
        print('❌ URL格式错误: 地址为空');
        return null;
      }

      final username = connection.username.trim();
      final password = connection.password;

      for (var index = 0; index < urlsToTry.length; index++) {
        final currentUrl = urlsToTry[index];
        if (index == 0) {
          print('🔍 测试WebDAV连接: $currentUrl');
        } else if (heuristicSet.contains(currentUrl)) {
          print('🔁 尝试常见WebDAV路径: $currentUrl');
        } else {
          print('🔁 尝试使用规范化地址: $currentUrl');
        }

        final outcome = await _legacyAttemptConnection(
          baseConnection: connection,
          url: currentUrl,
          username: username,
          password: password,
        );

        if (outcome == _LegacyAttemptOutcome.success) {
          if (heuristicSet.contains(currentUrl)) {
            print('ℹ️ 常见WebDAV路径尝试成功');
          } else if (index > 0) {
            print('ℹ️ 使用规范化地址完成连接测试');
          }
          return connection.copyWith(url: currentUrl);
        }

        if (outcome == _LegacyAttemptOutcome.fatal) {
          print('❌ WebDAV连接失败 (已终止尝试)');
          return null;
        }
      }

      print('❌ WebDAV连接失败，所有尝试均未成功');
      return null;
    } catch (e, stackTrace) {
      print('❌ 兼容模式测试WebDAV连接异常: $e');
      print('📍 堆栈: $stackTrace');
      return null;
    }
  }

  Future<_LegacyAttemptOutcome> _legacyAttemptConnection({
    required WebDAVConnection baseConnection,
    required String url,
    required String username,
    required String password,
  }) async {
    Uri uri;
    try {
      uri = Uri.parse(url);
      print('✅ URL解析成功: ${uri.toString()}');
      print('  协议: ${uri.scheme}');
      print('  主机: ${uri.host}');
      print('  端口: ${uri.port}');
      print('  路径: ${uri.path}');
    } catch (e) {
      print('❌ URL格式错误: $e');
      return _LegacyAttemptOutcome.fatal;
    }

    if (uri.scheme != 'http' && uri.scheme != 'https') {
      print('❌ 不支持的协议: ${uri.scheme}，仅支持 http 和 https');
      return _LegacyAttemptOutcome.fatal;
    }

    String? credentials;
    if (username.isNotEmpty || password.isNotEmpty) {
      credentials = base64Encode(utf8.encode('$username:$password'));
      print('🔐 认证信息已准备 (用户名: $username)');
    } else {
      print('ℹ️ 未提供认证信息，尝试匿名访问');
    }

    for (final variant in _propfindVariants) {
      final variantDescription = [
        'Depth=${variant.depth}',
        variant.includeBody ? '带请求体' : '空请求体',
        if (variant.contentType != null && variant.contentType!.isNotEmpty)
          'Content-Type=${variant.contentType}'
      ].join(', ');
      print('🧪 使用PROPFIND变体: $variantDescription');

      final headers = <String, String>{
        'User-Agent': _userAgent,
        'Accept': '*/*',
        'Accept-Encoding': 'identity',
        'Depth': variant.depth,
      };

      final request = http.Request('PROPFIND', uri);
      request.persistentConnection = false;

      if (variant.contentType != null && variant.contentType!.isNotEmpty) {
        headers['Content-Type'] = variant.contentType!;
      }

      if (credentials != null) {
        headers['Authorization'] = 'Basic $credentials';
      }

      request.headers.addAll(headers);
      if (variant.includeBody) {
        request.bodyBytes = utf8.encode(_legacyPropfindRequestBody);
      }

      try {
        print('📡 发送WebDAV PROPFIND请求...');
        final response = await _sendRequest(
          request,
          timeout: const Duration(seconds: 15),
        );

        print('📥 收到响应: ${response.statusCode}');
        print('📄 响应头: ${response.headers}');

        final isSuccess = response.statusCode == 207 ||
            response.statusCode == 200 ||
            response.statusCode == 301 ||
            response.statusCode == 302;

        if (isSuccess) {
          print('✅ WebDAV连接成功! (变体: $variantDescription)');
          return _LegacyAttemptOutcome.success;
        }

        if (response.statusCode == 401) {
          print('❌ 认证失败 (401)，请检查用户名和密码');
          return _LegacyAttemptOutcome.fatal;
        }

        if (response.statusCode == 403) {
          print('❌ 访问被拒绝 (403)，请检查权限设置');
          return _LegacyAttemptOutcome.fatal;
        }

        if (response.statusCode == 404) {
          print('❌ 路径不存在 (404)，请检查WebDAV路径');
          return _LegacyAttemptOutcome.fatal;
        }

        if (response.statusCode == 405) {
          print('⚠️ 方法不被允许 (405)，服务器可能不支持PROPFIND，尝试OPTIONS...');
          final fallbackConnection = baseConnection.copyWith(url: url);
          final optionsSuccess =
              await _legacyTestWithOptions(fallbackConnection);
          return optionsSuccess
              ? _LegacyAttemptOutcome.success
              : _LegacyAttemptOutcome.retry;
        }

        if (response.statusCode >= 500) {
          print('❌ 服务器错误 (${response.statusCode})，尝试其它PROPFIND变体...');
          continue;
        }

        print('❌ WebDAV连接失败 (状态码: ${response.statusCode})，尝试其它PROPFIND变体...');
      } catch (e) {
        print('❌ 发送PROPFIND请求失败: $e');
        if (e.toString().contains('FormatException')) {
          return _LegacyAttemptOutcome.fatal;
        }
        if (e.toString().contains('HandshakeException')) {
          return _LegacyAttemptOutcome.fatal;
        }
        return _LegacyAttemptOutcome.retry;
      }
    }

    return _LegacyAttemptOutcome.retry;
  }

  Future<bool> _legacyTestWithOptions(WebDAVConnection connection) async {
    try {
      print('🔄 尝试OPTIONS方法测试连接...');
      final uri = Uri.parse(connection.url);

      final headers = <String, String>{
        'User-Agent': _userAgent,
        'Accept': '*/*',
        'Accept-Encoding': 'identity',
      };

      final username = connection.username.trim();
      final password = connection.password;
      if (username.isNotEmpty || password.isNotEmpty) {
        final credentials = base64Encode(utf8.encode('$username:$password'));
        headers['Authorization'] = 'Basic $credentials';
      }

      final request = http.Request('OPTIONS', uri);
      request.persistentConnection = false;
      request.headers.addAll(headers);

      final response = await _sendRequest(
        request,
        timeout: const Duration(seconds: 10),
      );

      print('📥 OPTIONS响应: ${response.statusCode}');
      print('📄 支持的方法: ${response.headers['allow'] ?? 'unknown'}');

      final isSuccess =
          response.statusCode == 200 || response.statusCode == 204;
      print(isSuccess ? '✅ OPTIONS连接成功!' : '❌ OPTIONS连接失败');

      return isSuccess;
    } catch (e) {
      print('❌ OPTIONS方法也失败: $e');
      return false;
    }
  }

  Future<List<WebDAVFile>> _legacyListDirectory(
      WebDAVConnection connection, String path,
      {bool includeAllFiles = false}) async {
    try {
      print('📂 使用兼容模式获取WebDAV目录内容: ${connection.name}:$path');

      Uri uri;
      if (path == '/' || path.isEmpty) {
        uri = Uri.parse(connection.url);
      } else if (path.startsWith('/')) {
        final baseUri = Uri.parse(connection.url);
        uri = Uri(
          scheme: baseUri.scheme,
          host: baseUri.host,
          port: baseUri.port,
          path: path,
        );
      } else {
        uri =
            Uri.parse('${connection.url.replaceAll(RegExp(r'/$'), '')}/$path');
      }

      print('🔗 兼容模式请求URL: $uri');

      final request = http.Request('PROPFIND', uri);
      request.persistentConnection = false;
      final headers = <String, String>{
        'User-Agent': _userAgent,
        'Accept': '*/*',
        'Accept-Encoding': 'identity',
        'Depth': '1',
        'Content-Type': 'text/xml; charset="utf-8"',
      };

      final username = connection.username.trim();
      final password = connection.password;
      if (username.isNotEmpty || password.isNotEmpty) {
        final credentials = base64Encode(utf8.encode('$username:$password'));
        headers['Authorization'] = 'Basic $credentials';
      }

      request.headers.addAll(headers);

      request.bodyBytes = utf8.encode('''<?xml version="1.0" encoding="utf-8" ?>
<D:propfind xmlns:D="DAV:">
  <D:prop>
    <D:displayname/>
    <D:getcontentlength/>
    <D:getlastmodified/>
    <D:resourcetype/>
  </D:prop>
</D:propfind>''');

      print('📡 兼容模式发送PROPFIND请求...');
      final response = await _sendRequest(
        request,
        timeout: const Duration(seconds: 30),
      );
      final responseBody = response.body;

      print('📥 兼容模式响应: ${response.statusCode}');
      print('📄 响应体长度: ${responseBody.length}');

      if (responseBody.length < 2000) {
        print('📄 响应体内容: $responseBody');
      }

      if (response.statusCode != 207 && response.statusCode != 200) {
        print('❌ PROPFIND失败: ${response.statusCode}');
        throw Exception('WebDAV PROPFIND failed: ${response.statusCode}');
      }

      final files = await _parseWebDAVResponse(
        responseBody,
        path,
        responseByteLength: response.bodyBytes.length,
        includeAllFiles: includeAllFiles,
      );
      print('📁 兼容模式解析到 ${files.length} 个项目');

      return files;
    } catch (e, stackTrace) {
      print('❌ 兼容模式获取WebDAV目录内容失败: $e');
      print('📍 堆栈: $stackTrace');
      rethrow;
    }
  }

  static const int _rustMultistatusThresholdBytes = 8 * 1024;

  Future<List<WebDAVFile>> _parseWebDAVResponse(
    String xmlResponse,
    String basePath, {
    int? responseByteLength,
    bool includeAllFiles = false,
  }) async {
    if (!kIsWeb &&
        (responseByteLength ?? xmlResponse.length) >=
            _rustMultistatusThresholdBytes &&
        RustLib.instance.initialized) {
      try {
        final entries = await rust_webdav.parseWebdavMultistatus(
          xml: xmlResponse,
          basePath: basePath,
          includeAllFiles: includeAllFiles,
        );
        return entries.map((entry) {
          DateTime? lastModified;
          final rawLastModified = entry.lastModified;
          if (rawLastModified != null && rawLastModified.isNotEmpty) {
            try {
              lastModified = HttpDate.parse(rawLastModified);
            } catch (_) {
              // 与原有 Dart 解析器一致：非法日期不影响其余目录项。
            }
          }
          return WebDAVFile(
            name: entry.name,
            path: entry.path,
            isDirectory: entry.isDirectory,
            size: entry.size?.toInt(),
            lastModified: lastModified,
          );
        }).toList(growable: false);
      } catch (error) {
        debugPrint('Rust WebDAV XML解析失败，回退 Dart: $error');
      }
    }

    return _parseWebDAVResponseDart(
      xmlResponse,
      basePath,
      includeAllFiles: includeAllFiles,
    );
  }

  List<WebDAVFile> _parseWebDAVResponseDart(
    String xmlResponse,
    String basePath, {
    bool includeAllFiles = false,
  }) {
    final List<WebDAVFile> files = [];

    try {
      print('🔍 开始解析WebDAV响应...');
      print(
        '📄 原始XML前500字符: ${xmlResponse.substring(0, xmlResponse.length > 500 ? 500 : xmlResponse.length)}',
      );

      final document = XmlDocument.parse(xmlResponse);

      var responses = document.findAllElements('response');
      if (responses.isEmpty) {
        responses = document.findAllElements('d:response');
      }
      if (responses.isEmpty) {
        responses = document.findAllElements('D:response');
      }
      if (responses.isEmpty) {
        responses = document.descendants
            .where(
              (node) =>
                  node is XmlElement &&
                  (node.name.local.toLowerCase() == 'response'),
            )
            .cast<XmlElement>();
      }

      print('📋 找到 ${responses.length} 个response元素');

      if (responses.isEmpty) {
        print('⚠️ 未找到任何response元素，打印完整XML结构：');
        print('📄 完整XML: $xmlResponse');
        return files;
      }

      for (final response in responses) {
        try {
          var hrefElements = response.findElements('href');
          if (hrefElements.isEmpty) {
            hrefElements = response.findElements('d:href');
          }
          if (hrefElements.isEmpty) {
            hrefElements = response.findElements('D:href');
          }
          if (hrefElements.isEmpty) {
            hrefElements = response.descendants
                .where(
                  (node) =>
                      node is XmlElement &&
                      node.name.local.toLowerCase() == 'href',
                )
                .cast<XmlElement>();
          }

          if (hrefElements.isEmpty) {
            print('⚠️ 跳过：没有href元素');
            continue;
          }

          final href = hrefElements.first.text;
          final normalizedHref =
              href.endsWith('/') ? href.substring(0, href.length - 1) : href;
          final normalizedBasePath = basePath.endsWith('/')
              ? basePath.substring(0, basePath.length - 1)
              : basePath;

          if (normalizedHref == normalizedBasePath ||
              href == basePath ||
              href == '$basePath/') {
            continue;
          }

          var propstatElements = response.findElements('propstat');
          if (propstatElements.isEmpty) {
            propstatElements = response.findElements('d:propstat');
          }
          if (propstatElements.isEmpty) {
            propstatElements = response.findElements('D:propstat');
          }
          if (propstatElements.isEmpty) {
            propstatElements = response.descendants
                .where(
                  (node) =>
                      node is XmlElement &&
                      node.name.local.toLowerCase() == 'propstat',
                )
                .cast<XmlElement>();
          }

          if (propstatElements.isEmpty) {
            print('⚠️ 跳过：没有propstat元素');
            continue;
          }

          final propstat = propstatElements.first;

          var propElements = propstat.findElements('prop');
          if (propElements.isEmpty) {
            propElements = propstat.findElements('d:prop');
          }
          if (propElements.isEmpty) {
            propElements = propstat.findElements('D:prop');
          }
          if (propElements.isEmpty) {
            propElements = propstat.descendants
                .where(
                  (node) =>
                      node is XmlElement &&
                      node.name.local.toLowerCase() == 'prop',
                )
                .cast<XmlElement>();
          }

          if (propElements.isEmpty) {
            print('⚠️ 跳过：没有prop元素');
            continue;
          }

          final prop = propElements.first;

          var displayNameElements = prop.findElements('displayname');
          if (displayNameElements.isEmpty) {
            displayNameElements = prop.findElements('d:displayname');
          }
          if (displayNameElements.isEmpty) {
            displayNameElements = prop.findElements('D:displayname');
          }
          if (displayNameElements.isEmpty) {
            displayNameElements = prop.descendants
                .where(
                  (node) =>
                      node is XmlElement &&
                      node.name.local.toLowerCase() == 'displayname',
                )
                .cast<XmlElement>();
          }

          String displayName = '';
          if (displayNameElements.isNotEmpty) {
            displayName = displayNameElements.first.text;
          }

          if (displayName.isEmpty) {
            displayName = Uri.decodeComponent(
              href.split('/').where((s) => s.isNotEmpty).last,
            );
            if (displayName.isEmpty) {
              displayName = href;
            }
          }

          var resourceTypeElements = prop.findElements('resourcetype');
          if (resourceTypeElements.isEmpty) {
            resourceTypeElements = prop.findElements('d:resourcetype');
          }
          if (resourceTypeElements.isEmpty) {
            resourceTypeElements = prop.findElements('D:resourcetype');
          }
          if (resourceTypeElements.isEmpty) {
            resourceTypeElements = prop.descendants
                .where(
                  (node) =>
                      node is XmlElement &&
                      node.name.local.toLowerCase() == 'resourcetype',
                )
                .cast<XmlElement>();
          }

          bool isDirectory = false;
          if (resourceTypeElements.isNotEmpty) {
            final resourceType = resourceTypeElements.first;
            var collectionElements = resourceType.findElements('collection');
            if (collectionElements.isEmpty) {
              collectionElements = resourceType.findElements('d:collection');
            }
            if (collectionElements.isEmpty) {
              collectionElements = resourceType.findElements('D:collection');
            }
            if (collectionElements.isEmpty) {
              collectionElements = resourceType.descendants
                  .where(
                    (node) =>
                        node is XmlElement &&
                        node.name.local.toLowerCase() == 'collection',
                  )
                  .cast<XmlElement>();
            }
            isDirectory = collectionElements.isNotEmpty;
          }

          int? size;
          if (!isDirectory) {
            var contentLengthElements = prop.findElements('getcontentlength');
            if (contentLengthElements.isEmpty) {
              contentLengthElements = prop.findElements('d:getcontentlength');
            }
            if (contentLengthElements.isEmpty) {
              contentLengthElements = prop.findElements('D:getcontentlength');
            }
            if (contentLengthElements.isEmpty) {
              contentLengthElements = prop.descendants
                  .where(
                    (node) =>
                        node is XmlElement &&
                        node.name.local.toLowerCase() == 'getcontentlength',
                  )
                  .cast<XmlElement>();
            }

            if (contentLengthElements.isNotEmpty) {
              size = int.tryParse(contentLengthElements.first.text);
            }
          }

          DateTime? lastModified;
          var lastModifiedElements = prop.findElements('getlastmodified');
          if (lastModifiedElements.isEmpty) {
            lastModifiedElements = prop.findElements('d:getlastmodified');
          }
          if (lastModifiedElements.isEmpty) {
            lastModifiedElements = prop.findElements('D:getlastmodified');
          }
          if (lastModifiedElements.isEmpty) {
            lastModifiedElements = prop.descendants
                .where(
                  (node) =>
                      node is XmlElement &&
                      node.name.local.toLowerCase() == 'getlastmodified',
                )
                .cast<XmlElement>();
          }

          if (lastModifiedElements.isNotEmpty) {
            try {
              lastModified = HttpDate.parse(lastModifiedElements.first.text);
            } catch (e) {
              print('⚠️ 解析修改时间失败: $e');
            }
          }

          final webDavFile = WebDAVFile(
            name: displayName,
            path: href,
            isDirectory: isDirectory,
            size: size,
            lastModified: lastModified,
          );

          if (isDirectory || includeAllFiles || isVideoFile(displayName)) {
            files.add(webDavFile);
          }
        } catch (e) {
          print('❌ 解析单个response失败: $e');
          continue;
        }
      }

      print('📊 解析完成，共 ${files.length} 个有效项目');
    } catch (e) {
      print('❌ 解析WebDAV响应失败: $e');
      print('📄 完整XML: $xmlResponse');
    }

    return files;
  }

  int _effectivePort(Uri uri) {
    if (uri.hasPort) return uri.port;
    if (uri.scheme == 'https') return 443;
    if (uri.scheme == 'http') return 80;
    return 0;
  }

  Future<http.Response> _sendRequest(
    http.BaseRequest request, {
    Duration? timeout,
  }) async {
    final uri = request.url;
    final client = IOClient(_createHttpClient(uri));
    try {
      final future = client.send(request);
      final streamed =
          timeout == null ? await future : await future.timeout(timeout);
      return await http.Response.fromStream(streamed);
    } finally {
      client.close();
    }
  }

  HttpClient _createHttpClient(Uri uri) {
    final httpClient = HttpClient();
    httpClient.userAgent = _userAgent;
    httpClient.autoUncompress = false;
    if (_shouldBypassProxy(uri)) {
      httpClient.findProxy = (_) => 'DIRECT';
    }
    return httpClient;
  }

  bool _shouldBypassProxy(Uri uri) {
    final host = uri.host;
    if (host.isEmpty) {
      return false;
    }

    if (host == 'localhost' || host == '127.0.0.1') {
      return true;
    }

    final ip = InternetAddress.tryParse(host);
    if (ip != null) {
      if (ip.type == InternetAddressType.IPv4) {
        final bytes = ip.rawAddress;
        if (bytes.length == 4) {
          final first = bytes[0];
          final second = bytes[1];
          if (first == 10) return true;
          if (first == 127) return true;
          if (first == 192 && second == 168) return true;
          if (first == 172 && second >= 16 && second <= 31) return true;
        }
      } else if (ip.type == InternetAddressType.IPv6) {
        if (ip.isLoopback) return true;
        final firstByte = ip.rawAddress.isNotEmpty ? ip.rawAddress[0] : 0;
        if (firstByte & 0xfe == 0xfc) {
          return true;
        }
      }
    } else {
      if (host.endsWith('.local')) {
        return true;
      }
    }

    return false;
  }

  WebDAVFile? _toWebDAVFile(webdav.File remoteFile, String fallbackBasePath) {
    final rawName = remoteFile.name?.trim() ?? '';
    final name =
        rawName.isNotEmpty ? rawName : _extractNameFromPath(remoteFile.path);
    if (name.isEmpty) {
      return null;
    }

    final isDirectory = remoteFile.isDir ?? false;
    var path = remoteFile.path?.trim() ?? '';
    if (path.isEmpty) {
      path = _buildChildPath(fallbackBasePath, name, isDirectory);
    } else {
      path = _normalizeFilePath(path, isDirectory);
    }

    return WebDAVFile(
      name: name,
      path: path,
      isDirectory: isDirectory,
      size: remoteFile.size,
      lastModified: remoteFile.mTime ?? remoteFile.cTime,
    );
  }

  String _buildChildPath(String parent, String childName, bool isDirectory) {
    final normalizedParent = _normalizeDirectoryPath(parent);
    final combined = '$normalizedParent$childName';
    return isDirectory
        ? _ensureTrailingSlash(combined)
        : _ensureNoTrailingSlash(combined);
  }

  String _normalizeDirectoryPath(String path) {
    var normalized = path;
    if (normalized.isEmpty) {
      return '/';
    }
    if (!normalized.startsWith('/')) {
      normalized = '/$normalized';
    }
    normalized = _collapseSlashes(normalized);
    return _ensureTrailingSlash(normalized);
  }

  String _normalizeFilePath(String path, bool isDirectory) {
    var normalized = path;
    if (normalized.isEmpty) {
      normalized = '/';
    }
    if (!normalized.startsWith('/')) {
      normalized = '/$normalized';
    }
    normalized = _collapseSlashes(normalized);
    return isDirectory
        ? _ensureTrailingSlash(normalized)
        : _ensureNoTrailingSlash(normalized);
  }

  String _ensureTrailingSlash(String value) {
    if (value == '/') {
      return value;
    }
    return value.endsWith('/') ? value : '$value/';
  }

  String _ensureNoTrailingSlash(String value) {
    if (value == '/') {
      return value;
    }
    return value.endsWith('/') ? value.substring(0, value.length - 1) : value;
  }

  String _collapseSlashes(String value) {
    return value.replaceAll(RegExp(r'//+'), '/');
  }

  String _extractNameFromPath(String? path) {
    if (path == null || path.isEmpty) {
      return '';
    }
    final sanitized = path.endsWith('/') && path.length > 1
        ? path.substring(0, path.length - 1)
        : path;
    final segments = sanitized.split('/');
    return segments.isNotEmpty ? segments.last : '';
  }

  String _buildServerRelativePath(String basePath, String relativePath) {
    final bool isDirectory = relativePath.endsWith('/');
    var normalizedRelative = _normalizeFilePath(relativePath, isDirectory);
    final normalizedBase = _ensureTrailingSlash(
        _collapseSlashes(basePath.isEmpty ? '/' : basePath));

    if (normalizedRelative.startsWith(normalizedBase)) {
      return normalizedRelative;
    }

    if (normalizedRelative.startsWith('/')) {
      normalizedRelative = normalizedRelative.substring(1);
    }

    final combined = '$normalizedBase$normalizedRelative';
    final collapsed = _collapseSlashes(combined);
    return collapsed.startsWith('/') ? collapsed : '/$collapsed';
  }

  bool _isFullyQualifiedUrl(String path) {
    final lower = path.toLowerCase();
    return lower.startsWith('http://') || lower.startsWith('https://');
  }

  WebDAVConnection _normalizeConnection(WebDAVConnection connection) {
    final normalizedUrl = _normalizeUrl(connection.url);
    final normalizedWanUrl = _normalizeUrl(connection.wanUrl);
    if (normalizedUrl == connection.url &&
        connection.url.trim() == connection.url &&
        normalizedWanUrl == connection.wanUrl &&
        connection.wanUrl.trim() == connection.wanUrl) {
      return connection;
    }
    return connection.copyWith(url: normalizedUrl, wanUrl: normalizedWanUrl);
  }

  String _normalizeUrl(String url) {
    final trimmed = url.trim();
    if (trimmed.isEmpty) {
      return trimmed;
    }

    try {
      final uri = Uri.parse(trimmed);
      if (uri.scheme.isEmpty || uri.host.isEmpty) {
        return trimmed;
      }

      var normalizedUri = uri;
      if (uri.path.isEmpty) {
        normalizedUri = uri.replace(path: '/');
      } else if (!uri.path.endsWith('/')) {
        final segments = uri.pathSegments;
        final lastSegment = segments.isNotEmpty ? segments.last : '';
        final looksLikeFile =
            lastSegment.contains('.') && !lastSegment.startsWith('.');
        if (!looksLikeFile) {
          normalizedUri = uri.replace(path: '${uri.path}/');
        }
      }

      return normalizedUri.toString();
    } catch (_) {
      return trimmed;
    }
  }

  // ==================== 搜索功能 ====================

  /// 搜索文件（递归遍历方式）
  ///
  /// 参数:
  /// - connection: WebDAV 连接
  /// - keyword: 搜索关键词
  /// - startPath: 搜索起点路径
  /// - scope: 搜索范围
  /// - depthLimit: 层级限制（对 currentWithDepth 和 global 都有效）
  /// - searchTargets: 搜索目标类型（文件夹、视频文件）
  /// - timeoutSeconds: 超时时间（秒，0 表示无限制）
  /// - requestIntervalMs: 请求间隔（毫秒），防止请求过快被服务器限制
  /// - onProgress: 进度回调（已搜索数量，已找到数量）
  /// - onResultFound: 实时结果回调，每找到一个结果立即通知
  /// - onStopRequested: 停止信号 getter，返回 true 时停止搜索
  ///
  /// 返回: 搜索结果列表
  Future<List<WebDAVSearchResult>> searchFiles({
    required WebDAVConnection connection,
    required String keyword,
    required String startPath,
    required String scope,
    int depthLimit = 3,
    Set<String>? searchTargets,
    int timeoutSeconds = 30,
    int requestIntervalMs = 100,
    int maxConcurrency = 3,
    void Function(int searched, int found)? onProgress,
    void Function(WebDAVSearchResult result)? onResultFound,
    bool Function()? onStopRequested,
  }) async {
    final targets = searchTargets ?? const {'folder', 'video'};
    final normalizedConnection = effectiveConnection(connection);
    final normalizedKeyword = keyword.trim().toLowerCase();

    if (normalizedKeyword.isEmpty) {
      return [];
    }

    final results = <WebDAVSearchResult>[];
    final startTime = DateTime.now();
    int searchedCount = 0;
    int foundCount = 0;

    // 根据搜索范围确定起点
    String actualStartPath;
    switch (scope) {
      case 'current_directory':
        actualStartPath = startPath;
        depthLimit = 0; // 仅当前目录
        break;
      case 'current_with_depth':
        actualStartPath = startPath;
        break;
      case 'global':
        actualStartPath = '/';
        break;
      default:
        actualStartPath = startPath;
    }

    // 有界并发遍历搜索：请求内容与串行版完全一致（逐目录 PROPFIND），
    // 仅通过少量并发重叠在途往返；全局速率仍受 requestIntervalMs 约束。
    await _searchBreadthFirst(
      connection: normalizedConnection,
      keyword: normalizedKeyword,
      startPath: actualStartPath,
      depthLimit: depthLimit,
      searchTargets: targets,
      results: results,
      startTime: startTime,
      timeoutSeconds: timeoutSeconds,
      requestIntervalMs: requestIntervalMs,
      maxConcurrency: maxConcurrency,
      onProgress: onProgress,
      onResultFound: onResultFound,
      onStopRequested: onStopRequested,
      getSearchedCount: () => searchedCount,
      getFoundCount: () => foundCount,
      updateSearchedCount: (count) {
        searchedCount = count;
      },
      updateFoundCount: (count) {
        foundCount = count;
      },
    );

    return results;
  }

  /// 有界并发广度优先搜索。
  ///
  /// 与旧版串行 DFS 的差异仅在调度：每个目录仍恰好请求一次（visited 去重），
  /// 相邻请求的发起间隔不小于 requestIntervalMs（旧版是“上一请求返回后再等
  /// requestIntervalMs”，因此请求速率会高于旧版，这正是提速来源），
  /// 并发数由 [maxConcurrency]（默认 3）限制。
  Future<void> _searchBreadthFirst({
    required WebDAVConnection connection,
    required String keyword,
    required String startPath,
    required int depthLimit,
    required Set<String> searchTargets,
    required List<WebDAVSearchResult> results,
    required DateTime startTime,
    required int timeoutSeconds,
    required int requestIntervalMs,
    required int maxConcurrency,
    required void Function(int, int)? onProgress,
    required void Function(WebDAVSearchResult)? onResultFound,
    required bool Function()? onStopRequested,
    required int Function() getSearchedCount,
    required int Function() getFoundCount,
    required void Function(int) updateSearchedCount,
    required void Function(int) updateFoundCount,
  }) async {
    final pending = ListQueue<MapEntry<String, int>>()..add(MapEntry(startPath, 0));
    final visited = <String>{startPath};
    var inFlight = 0;
    var nextAllowedRequestAt = DateTime.now();

    bool stopped() => onStopRequested != null && onStopRequested();
    bool timedOut() =>
        timeoutSeconds > 0 &&
        DateTime.now().difference(startTime).inSeconds >= timeoutSeconds;

    Future<void> worker() async {
      while (true) {
        if (stopped() || timedOut()) return;

        final job = pending.isNotEmpty ? pending.removeFirst() : null;
        if (job == null) {
          // 队列暂时为空：若还有在途请求，它们可能继续产出子目录，稍后重试
          if (inFlight == 0) return;
          await Future<void>.delayed(const Duration(milliseconds: 5));
          continue;
        }

        final path = job.key;
        final depth = job.value;
        if (depth > depthLimit) continue;

        // 出队即计入在途：等待限速期间，其他 worker 不能把“队列空且无在途”
        // 误判为搜索结束而提前退出。
        inFlight++;
        try {
          // 全局请求间隔：在 await 之前同步预留发起时间槽，多个 worker 拿到
          // 的槽互不重叠，相邻请求的发起间隔不小于 requestIntervalMs。
          // 首个请求的槽就是当前时刻，无需等待。
          if (requestIntervalMs > 0) {
            final now = DateTime.now();
            final slot = nextAllowedRequestAt.isAfter(now)
                ? nextAllowedRequestAt
                : now;
            nextAllowedRequestAt =
                slot.add(Duration(milliseconds: requestIntervalMs));
            final wait = slot.difference(now);
            if (wait > Duration.zero) {
              await Future<void>.delayed(wait);
            }
          }
          if (stopped() || timedOut()) return;

          final files = await listDirectoryAll(connection, path);
          // 网络调用返回后立即检查停止信号
          if (stopped()) return;
          updateSearchedCount(getSearchedCount() + files.length);

          for (final file in files) {
            if (stopped() || timedOut()) return;

            // 匹配搜索目标和关键词
            if (_matchesSearchTarget(file, searchTargets) &&
                file.name.toLowerCase().contains(keyword)) {
              final result = WebDAVSearchResult(
                file: file,
                fullPath: file.path,
                relativePath: _getRelativePath(file.path, startPath),
                connection: connection,
              );
              results.add(result);
              updateFoundCount(getFoundCount() + 1);
              // 实时通知找到的结果
              onResultFound?.call(result);
              onProgress?.call(getSearchedCount(), getFoundCount());
              // 结果通知后立即检查停止信号，UI 回调可能已设置 _maxResultsReached
              if (stopped()) return;
            }

            // 目录入队（visited 去重，深度限制与旧串行版一致）
            if (file.isDirectory && depth < depthLimit && visited.add(file.path)) {
              pending.add(MapEntry(file.path, depth + 1));
            }
          }

          onProgress?.call(getSearchedCount(), getFoundCount());
        } catch (e) {
          debugPrint('[WebDAV] 搜索目录失败: $path - $e');
        } finally {
          inFlight--;
        }
      }
    }

    final concurrency =
        maxConcurrency < 1 ? 1 : (maxConcurrency > 8 ? 8 : maxConcurrency);
    await Future.wait(
      List.generate(concurrency, (_) => worker(), growable: false),
    );
  }

  /// 检查文件是否匹配搜索目标
  bool _matchesSearchTarget(WebDAVFile file, Set<String> targets) {
    if (targets.contains('all')) return true;

    if (file.isDirectory) {
      return targets.contains('folder');
    }

    final extension = _getFileExtension(file.name);
    if (targets.contains('video') && _isVideoExtension(extension)) {
      return true;
    }

    return false;
  }

  /// 获取文件扩展名
  String _getFileExtension(String filename) {
    final lower = filename.toLowerCase();
    final dotIndex = lower.lastIndexOf('.');
    if (dotIndex == -1 || dotIndex == lower.length - 1) {
      return '';
    }
    return lower.substring(dotIndex + 1);
  }

  /// 检查是否为视频扩展名
  bool _isVideoExtension(String extension) {
    const videoExtensions = {
      'mp4',
      'mkv',
      'avi',
      'mov',
      'wmv',
      'flv',
      'webm',
      'm4v',
      'mpg',
      'mpeg',
      'rm',
      'rmvb',
      'ts',
      'mts',
      'm2ts',
    };
    return videoExtensions.contains(extension);
  }

  /// 获取相对路径
  String _getRelativePath(String fullPath, String basePath) {
    final normalizedBase = _ensureTrailingSlash(
      _collapseSlashes(basePath.isEmpty ? '/' : basePath),
    );
    if (fullPath.startsWith(normalizedBase)) {
      return fullPath.substring(normalizedBase.length);
    }
    return fullPath;
  }
}

enum _LegacyAttemptOutcome {
  success,
  retry,
  fatal,
}

class _PropfindVariant {
  final String depth;
  final String? contentType;
  final bool includeBody;

  const _PropfindVariant({
    required this.depth,
    this.contentType,
    this.includeBody = true,
  });
}

/// Carries the last failure of one address probe back to its caller.
class _ProbeNote {
  Object? error;
}
