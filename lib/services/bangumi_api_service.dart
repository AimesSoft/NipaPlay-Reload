import 'package:nipaplay/security/credential_store.dart';
import 'dart:convert';
import '../next/state/change_history.dart';
import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:nipaplay/services/dandanplay_http_client.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:nipaplay/services/web_remote_access_service.dart';
import 'package:nipaplay/services/dandanplay_service.dart';
import 'package:nipaplay/services/quarterly_review_cache.dart';
import 'package:nipaplay/utils/network_settings.dart';

/// Bangumi API服务
///
/// 提供与Bangumi API的集成功能，包括：
/// - Bearer Token认证管理
/// - 用户收藏状态获取和更新
/// - 剧集收藏状态获取和更新
///
/// 遵循DandanplayService的设计模式，使用静态方法
class BangumiApiService {
  static const String _defaultBaseUrl = 'https://api.bgm.tv';
  static const String _defaultNextBaseUrl = 'https://next.bgm.tv';
  static const String _userAgent = 'NipaPlay/1.0';
  static const String _tokenKey = 'bangumi_access_token';
  static const String _userInfoKey = 'bangumi_user_info';
  static const String _isLoggedInKey = 'bangumi_logged_in';

  static Future<String> getBaseUrl() async {
    return await NetworkSettings.getBangumiServer();
  }

  static Future<String> getNextBaseUrl() async {
    final customServer = await NetworkSettings.getBangumiServer();
    if (customServer != _defaultBaseUrl) {
      return customServer;
    }
    return _defaultNextBaseUrl;
  }

  static Future<void>? _restoration;
  static Future<void>? _initialization;
  static String? _accessToken;
  static bool _isLoggedIn = false;
  static Map<String, dynamic>? _userInfo;

  /// 登录状态监听器
  static final ValueNotifier<bool> loginStatusNotifier = ValueNotifier<bool>(
    false,
  );

  /// Web端同步定时器
  static Timer? _syncTimer;

  // Next may query accounts before the first frame. Share the vault read
  // without making a local status query wait for (or trigger) /v0/me.
  static Future<void> restoreSession() => _restoration ??= _restoreSession();

  static Future<void> _restoreSession() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _accessToken = await CredentialStore.instance.read(prefs, _tokenKey);
      _isLoggedIn = (prefs.getBool(_isLoggedInKey) ?? false) &&
          (kIsWeb || (_accessToken?.isNotEmpty ?? false));

      final userInfoStr = prefs.getString(_userInfoKey);
      if (_isLoggedIn && userInfoStr != null) {
        try {
          _userInfo = json.decode(userInfoStr);
        } catch (e) {
          debugPrint('[Bangumi API] 解析用户信息失败: $e');
          _userInfo = null;
        }
      }

      if (!kIsWeb) {
        BodyChanges.seed('account:bangumi', [
          {'id': 'bangumi', 'loggedIn': _isLoggedIn, 'username': _userInfo?['username']}
        ]);
      }
      loginStatusNotifier.value = _isLoggedIn;
    } catch (_) {
      _restoration = null;
      rethrow;
    }
  }

  static Future<void> initialize() => _initialization ??= _initialize();

  static Future<void> _initialize() async {
    try {
      await restoreSession();
      if (kIsWeb) {
        WebRemoteAccessService.baseUrlNotifier.addListener(_onBaseUrlChanged);
        await _syncLoginStatusFromServer();
        _startSyncTimer();
        return;
      }

      if (_accessToken != null && _isLoggedIn) {
        // 验证Token有效性
        final isValid = await _validateToken();
        if (!isValid) {
          debugPrint('[Bangumi API] Token无效，清除登录信息');
          await clearAccessToken();
        } else {
          debugPrint('[Bangumi API] Token验证成功');
        }
      }

      debugPrint('[Bangumi API] 服务初始化完成，登录状态: $_isLoggedIn');
    } catch (e) {
      _initialization = null;
      debugPrint('[Bangumi API] 初始化失败: $e');
    }
  }

  /// 监听BaseURL变化
  static void _onBaseUrlChanged() {
    debugPrint('[Bangumi API] 检测到BaseURL变化，重新启动同步');
    // 无论当前定时器状态如何，都重置并立即开始同步
    _startSyncTimer();
    _syncLoginStatusFromServer();
  }

  /// 启动Web端同步定时器
  static void _startSyncTimer() {
    _syncTimer?.cancel(); // 先取消旧的，防止重复
    debugPrint('[Bangumi API] 启动Web端状态同步定时器');
    _syncTimer = Timer.periodic(const Duration(seconds: 5), (timer) {
      _syncLoginStatusFromServer();
    });
  }

  static Future<bool> _syncLoginStatusFromServer() async {
    try {
      final baseUrl = await WebRemoteAccessService.resolveCandidateBaseUrl();
      // 减少日志刷屏，仅在非localhost或明确配置时打印详细信息，或者降低频率
      // debugPrint('[Bangumi API] 同步登录状态，BaseURL: $baseUrl');

      if (baseUrl == null || baseUrl.isEmpty) {
        return false;
      }

      final uri = Uri.parse('$baseUrl/api/bangumi/login_status');

      final response = await http.get(uri).timeout(const Duration(seconds: 3));

      // debugPrint('[Bangumi API] 响应状态码: ${response.statusCode}');
      if (response.statusCode == 404) {
        debugPrint('[Bangumi API] 接口未找到 (404) - $baseUrl。请检查服务端版本或API路径配置。');
        // 不停止定时器，允许自动恢复
        return false;
      }

      if (response.statusCode != 200) {
        debugPrint('[Bangumi API] 请求失败 (${response.statusCode})');
        return false;
      }

      // debugPrint('[Bangumi API] 响应内容: ${response.body}');
      final data = json.decode(response.body);
      final newLoginStatus = data['isLoggedIn'] == true;

      // 只有状态改变时才更新
      if (_isLoggedIn != newLoginStatus) {
        debugPrint('[Bangumi API] Web端登录状态更新: $newLoginStatus');
        _isLoggedIn = newLoginStatus;
        loginStatusNotifier.value = _isLoggedIn;

        final userInfo = data['userInfo'];
        if (userInfo is Map<String, dynamic>) {
          _userInfo = Map<String, dynamic>.from(userInfo);
        } else {
          _userInfo = null;
        }

        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(_isLoggedInKey, _isLoggedIn);
        if (_userInfo != null) {
          await prefs.setString(_userInfoKey, json.encode(_userInfo));
        } else {
          await prefs.remove(_userInfoKey);
        }
      } else if (_isLoggedIn && _userInfo == null) {
        // 状态是已登录但没有用户信息，尝试补充信息
        final userInfo = data['userInfo'];
        if (userInfo is Map<String, dynamic>) {
          _userInfo = Map<String, dynamic>.from(userInfo);
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString(_userInfoKey, json.encode(_userInfo));
        }
      }

      return true;
    } catch (e) {
      // 这里的错误日志太多会刷屏，可以考虑降低频率或只在调试模式显示
      // debugPrint('[Bangumi API] 同步Web登录状态失败: $e');
      return false;
    }
  }

  /// 验证Token有效性
  static Future<bool> _validateToken() async {
    final token = _accessToken;
    if (token == null) return false;

    try {
      final baseUrl = await getBaseUrl();
      final response = await http.get(
        WebRemoteAccessService.proxyUri(Uri.parse('$baseUrl/v0/me')),
        headers: {
          'Authorization': 'Bearer $token',
          'User-Agent': _userAgent,
          'Accept': 'application/json',
        },
      ).timeout(const Duration(seconds: 10));

      // A delayed response must not revoke or overwrite a newer login.
      if (_accessToken != token) return true;
      if (response.statusCode == 200) {
        final userData = json.decode(response.body);
        _userInfo = userData;

        // 保存用户信息
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(_userInfoKey, json.encode(userData));

        debugPrint(
          '[Bangumi API] Token验证成功，用户: ${userData['username'] ?? 'unknown'}',
        );
        return true;
      } else if (response.statusCode == 401) {
        debugPrint('[Bangumi API] Token已失效 (401)，需要重新登录');
        return false;
      } else {
        debugPrint(
          '[Bangumi API] Token验证返回非200状态 (${response.statusCode})，暂时保留登录状态',
        );
        return true;
      }
    } catch (e) {
      debugPrint('[Bangumi API] Token验证过程中发生网络异常: $e，暂时保留登录状态');
      return true;
    }
  }

  /// 保存访问令牌
  static Future<Map<String, dynamic>> saveAccessToken(String token) async {
    try {
      // 验证Token有效性
      final baseUrl = await getBaseUrl();
      final response = await http.get(
        WebRemoteAccessService.proxyUri(Uri.parse('$baseUrl/v0/me')),
        headers: {
          'Authorization': 'Bearer $token',
          'User-Agent': _userAgent,
          'Accept': 'application/json',
        },
      );

      if (response.statusCode == 200) {
        final userData = json.decode(response.body);

        _accessToken = token;
        _userInfo = userData;
        _isLoggedIn = true;
        loginStatusNotifier.value = true;

        // 保存到SharedPreferences
        final prefs = await SharedPreferences.getInstance();
        await CredentialStore.instance.write(prefs, _tokenKey, token);
        await prefs.setString(_userInfoKey, json.encode(userData));
        await prefs.setBool(_isLoggedInKey, true);
        BodyChanges.observe('account:bangumi', [
          {'id': 'bangumi', 'loggedIn': true, 'username': userData['username']}
        ]);

        debugPrint(
          '[Bangumi API] Token保存成功，用户: ${userData['username'] ?? 'unknown'}',
        );

        return {
          'success': true,
          'message': '授权成功，已登录Bangumi账户',
          'user': userData,
        };
      } else if (response.statusCode == 401) {
        debugPrint('[Bangumi API] Token无效: ${response.statusCode}');
        return {'success': false, 'message': '访问令牌无效，请检查令牌是否正确'};
      } else {
        debugPrint('[Bangumi API] Token验证失败: ${response.statusCode}');
        return {
          'success': false,
          'message': 'Token验证失败，状态码: ${response.statusCode}',
        };
      }
    } catch (e) {
      debugPrint('[Bangumi API] 保存Token时发生异常: $e');
      return {'success': false, 'message': '网络错误，请检查网络连接: $e'};
    }
  }

  /// 清除访问令牌
  static Future<Map<String, dynamic>> clearAccessToken() async {
    try {
      _accessToken = null;
      _userInfo = null;
      _isLoggedIn = false;
      loginStatusNotifier.value = false;

      final prefs = await SharedPreferences.getInstance();
      await CredentialStore.instance.delete(prefs, _tokenKey);
      await prefs.remove(_userInfoKey);
      await prefs.remove(_isLoggedInKey);
      BodyChanges.observe('account:bangumi', [
        {'id': 'bangumi', 'loggedIn': false, 'username': null}
      ]);

      debugPrint('[Bangumi API] Token已清除');

      return {'success': true, 'message': '已清除Bangumi授权信息'};
    } catch (e) {
      debugPrint('[Bangumi API] 清除Token时发生异常: $e');
      return {'success': false, 'message': '清除失败: $e'};
    }
  }

  /// 检查是否已登录
  static bool get isLoggedIn => _isLoggedIn;

  /// 获取用户信息
  static Map<String, dynamic>? get userInfo => _userInfo;

  /// 获取访问令牌
  static String? get accessToken => _accessToken;

  /// 通用HTTP请求方法
  static Future<Map<String, dynamic>> _makeRequest(
    String method,
    String path, {
    dynamic body,
    Map<String, String>? queryParams,
  }) async {
    if (_accessToken == null) {
      return {'success': false, 'message': '未设置访问令牌，请先授权'};
    }

    try {
      final baseUrl = await getBaseUrl();
      Uri targetUri = Uri.parse('$baseUrl$path');
      if (queryParams != null && queryParams.isNotEmpty) {
        targetUri = targetUri.replace(queryParameters: queryParams);
      }
      final uri = WebRemoteAccessService.proxyUri(targetUri);

      final headers = {
        'Authorization': 'Bearer $_accessToken',
        'User-Agent': _userAgent,
        'Accept': 'application/json',
      };

      // Bangumi API 要求 POST/PUT/PATCH 请求必须包含 Content-Type header
      // 使用 utf8.encode 时，必须显式设置 Content-Type
      if (body != null) {
        headers['content-type'] = 'application/json';
      }

      http.Response response;

      // 对于有body的请求，使用 utf8 编码以确保 Content-Type 正确传递
      dynamic requestBody;
      if (body != null) {
        final jsonString = json.encode(body);
        requestBody = utf8.encode(jsonString);
        // debugPrint('[Bangumi API] 请求体 JSON: $jsonString');
      }

      switch (method.toUpperCase()) {
        case 'GET':
          response = await http.get(uri, headers: headers);
          break;
        case 'POST':
          response = await http.post(uri, headers: headers, body: requestBody);
          // debugPrint('[Bangumi API] POST 请求头：$headers');
          break;
        case 'PUT':
          response = await http.put(uri, headers: headers, body: requestBody);
          // debugPrint('[Bangumi API] PUT 请求头：$headers');
          break;
        case 'PATCH':
          response = await http.patch(uri, headers: headers, body: requestBody);
          // debugPrint('[Bangumi API] PATCH 请求头：$headers');
          break;
        case 'DELETE':
          response = await http.delete(uri, headers: headers);
          break;
        default:
          return {'success': false, 'message': '不支持的HTTP方法: $method'};
      }

      if (response.statusCode >= 200 && response.statusCode < 300) {
        dynamic responseData;
        if (response.body.isNotEmpty) {
          try {
            responseData = json.decode(response.body);
          } catch (e) {
            responseData = response.body;
          }
        }

        return {
          'success': true,
          'data': responseData,
          'statusCode': response.statusCode,
        };
      } else if (response.statusCode == 401) {
        debugPrint('[Bangumi API] 认证失败，可能Token已过期');
        await clearAccessToken();
        return {
          'success': false,
          'message': 'Token已过期，请重新授权',
          'statusCode': response.statusCode,
        };
      } else {
        debugPrint(
          '[Bangumi API] 请求失败: ${response.statusCode} - ${response.body}',
        );
        return {
          'success': false,
          'message': 'API请求失败，状态码: ${response.statusCode}',
          'statusCode': response.statusCode,
        };
      }
    } catch (e) {
      debugPrint('[Bangumi API] 请求异常: $e');
      return {'success': false, 'message': '网络错误: $e'};
    }
  }

  /// Paged anime collections through the same authenticated Classic client.
  static Future<Map<String, dynamic>> getUserCollections({
    int offset = 0, int limit = 100,
  }) => _makeRequest('GET', '/v0/users/${Uri.encodeComponent('${_userInfo?['username'] ?? _userInfo?['id'] ?? '-'}')}/collections', queryParams: {
    'subject_type': '2', 'offset': '$offset', 'limit': '$limit',
  });

  /// 获取用户收藏状态
  ///
  /// [subjectId] 条目ID
  /// [username] 用户名（如果为null则使用当前登录用户）
  /// 返回收藏信息或错误
  static Future<Map<String, dynamic>> getUserCollection(
    int subjectId, {
    String? username,
  }) async {
    debugPrint(
      '[Bangumi API] 获取收藏状态: subjectId=$subjectId, username=$username',
    );

    // 如果没有提供username且已登录，使用当前用户的username
    String actualUsername = '-';
    if (username != null && username.isNotEmpty) {
      actualUsername = username;
    } else if (_userInfo != null && _userInfo!['username'] != null) {
      actualUsername = _userInfo!['username'];
    }
    // UNDONE: 如果username不可用，使用uid查询

    debugPrint('[Bangumi API] 实际使用的用户名: $actualUsername');

    final result = await _makeRequest(
      'GET',
      '/v0/users/$actualUsername/collections/$subjectId',
    );

    if (result['success']) {
      debugPrint('[Bangumi API] 收藏状态获取成功');
      if (actualUsername != '-') {
        await QuarterlyReviewCache.instance
            .recordCollection(
              subjectId,
              actualUsername,
              result['data'] is Map
                  ? Map<String, dynamic>.from(result['data'] as Map)
                  : null,
            )
            .catchError((Object _) {});
      }
      return result;
    } else {
      // 404表示未收藏，这是正常情况
      if (result['statusCode'] == 404) {
        if (actualUsername != '-') {
          await QuarterlyReviewCache.instance
              .recordCollection(subjectId, actualUsername, null)
              .catchError((Object _) {});
        }
        return {
          'success': true,
          'data': null, // 表示未收藏
          'message': '该条目未收藏',
        };
      }
      return result;
    }
  }

  /// 添加用户收藏（仅当未收藏时）
  ///
  /// [subjectId] 条目ID
  /// [type] 收藏类型: 1=Wish, 2=Done, 3=Doing, 4=OnHold, 5=Dropped
  /// [comment] 评论（可选）
  /// [rate] 评分 1-10（可选）
  /// [private] 是否私密收藏（可选）
  static Future<Map<String, dynamic>> addUserCollection(
    int subjectId,
    int type, {
    String? comment,
    int? rate,
    bool? private,
  }) async {
    debugPrint('[Bangumi API] 添加收藏: subjectId=$subjectId, type=$type');

    final body = <String, dynamic>{'type': type};

    if (comment != null) body['comment'] = comment;
    if (rate != null && rate >= 1 && rate <= 10) body['rate'] = rate;
    if (private != null) body['private'] = private;

    final result = await _makeRequest(
      'POST',
      '/v0/users/-/collections/$subjectId',
      body: body,
    );

    if (result['success']) {
      debugPrint('[Bangumi API] 收藏添加成功');
      unawaited(QuarterlyReviewCache.instance.recordCollectionPatch(
        subjectId, _userInfo?['username']?.toString() ?? '',
        rating: rate, comment: comment,
      ).catchError((Object _) {}));
    } else {
      debugPrint('[Bangumi API] 收藏添加失败: ${result['message']}');
    }

    return result;
  }

  /// 更新用户收藏状态
  ///
  /// [subjectId] 条目ID
  /// [type] 收藏类型: 1=Wish, 2=Done, 3=Doing, 4=OnHold, 5=Dropped
  /// [comment] 评论（可选）
  /// [rate] 评分 1-10（可选）
  /// [private] 是否私密收藏（可选）
  static Future<Map<String, dynamic>> updateUserCollection(
    int subjectId, {
    int? type,
    String? comment,
    int? rate,
    bool? private,
  }) async {
    debugPrint('[Bangumi API] 更新收藏状态: subjectId=$subjectId, type=$type');
    final username = _userInfo?['username']?.toString() ?? '';

    final body = <String, dynamic>{};

    if (type != null && type >= 1 && type <= 5) body['type'] = type;
    if (comment != null) body['comment'] = comment;
    if (rate != null && rate >= 1 && rate <= 10) body['rate'] = rate;
    if (private != null) body['private'] = private;

    final result = await _makeRequest(
      'POST',
      '/v0/users/-/collections/$subjectId',
      body: body,
    );

    if (result['success']) {
      debugPrint('[Bangumi API] 收藏状态更新成功');
      await QuarterlyReviewCache.instance.recordCollectionPatch(
        subjectId, username,
        rating: rate, comment: comment,
      ).catchError((Object _) {});
    } else {
      debugPrint('[Bangumi API] 收藏状态更新失败: ${result['message']}');
    }

    return result;
  }

  /// 获取用户剧集收藏状态
  ///
  /// [subjectId] 条目ID
  /// 返回该条目下所有剧集的收藏状态
  static Future<Map<String, dynamic>> getUserEpisodeCollections(
    int subjectId,
  ) async {
    debugPrint('[Bangumi API] 获取剧集收藏状态: $subjectId');

    final result = await _makeRequest(
      'GET',
      '/v0/users/-/collections/$subjectId/episodes',
    );

    if (result['success']) {
      debugPrint('[Bangumi API] 剧集收藏状态获取成功');
    }

    return result;
  }

  /// 更新剧集收藏状态
  ///
  /// [episodeId] 剧集ID
  /// [type] 收藏类型: 0=Uncollected, 1=Wish, 2=Done, 3=Dropped
  static Future<Map<String, dynamic>> updateEpisodeCollection(
    int episodeId,
    int type,
  ) async {
    debugPrint('[Bangumi API] 更新剧集收藏状态: $episodeId, type=$type');

    final body = <String, dynamic>{'type': type};

    final result = await _makeRequest(
      'PUT',
      '/v0/users/-/collections/-/episodes/$episodeId',
      body: body,
    );

    if (result['success']) {
      debugPrint('[Bangumi API] 剧集收藏状态更新成功');
    } else {
      debugPrint('[Bangumi API] 剧集收藏状态更新失败: ${result['message']}');
    }

    return result;
  }

  /// 批量更新剧集收藏状态
  ///
  /// [subjectId] 条目ID
  /// [episodes] 剧集收藏状态列表，格式：[{"id": episodeId, "type": type}]
  static Future<Map<String, dynamic>> batchUpdateEpisodeCollections(
    int subjectId,
    List<Map<String, dynamic>> episodes,
  ) async {
    debugPrint('[Bangumi API] 批量更新剧集收藏状态: $subjectId, ${episodes.length}个剧集');

    // 根据Bangumi API文档，请求体格式为：
    // {"episode_id": [id1, id2, ...], "type": 收藏类型}
    // 我们按type分组，分别发送请求

    final Map<int, List<int>> typeGroups = {};
    for (final episode in episodes) {
      final int type = episode['type'] as int;
      final int id = episode['id'] as int;

      if (!typeGroups.containsKey(type)) {
        typeGroups[type] = [];
      }
      typeGroups[type]!.add(id);
    }

    // 发送每个type组的请求
    bool allSuccess = true;
    String lastError = '';

    for (final entry in typeGroups.entries) {
      final int type = entry.key;
      final List<int> episodeIds = entry.value;

      // 跳过未收藏状态(type=0)，因为不需要发送请求
      if (type == 0) continue;

      final body = {'episode_id': episodeIds, 'type': type};

      final result = await _makeRequest(
        'PATCH',
        '/v0/users/-/collections/$subjectId/episodes',
        body: body,
      );

      if (!result['success']) {
        allSuccess = false;
        lastError = result['message'] ?? '未知错误';
        debugPrint(
          '[Bangumi API] 批量更新剧集收藏状态失败 (type=$type): ${result['message']}',
        );
      } else {
        debugPrint(
          '[Bangumi API] 批量更新剧集收藏状态成功 (type=$type, ${episodeIds.length}个剧集)',
        );
      }
    }

    if (allSuccess) {
      debugPrint('[Bangumi API] 剧集收藏状态批量更新成功');
      return {'success': true};
    } else {
      debugPrint('[Bangumi API] 剧集收藏状态批量更新失败: $lastError');
      return {'success': false, 'message': lastError};
    }
  }

  /// 获取条目信息
  ///
  /// [subjectId] 条目ID
  /// 返回条目详细信息
  static Future<Map<String, dynamic>> getSubject(int subjectId) async {
    debugPrint('[Bangumi API] 获取条目信息: $subjectId');

    final result = await _makeRequest('GET', '/v0/subjects/$subjectId');

    if (result['success']) {
      debugPrint('[Bangumi API] 条目信息获取成功');
    }

    return result;
  }

  /// 获取条目的剧集列表
  ///
  /// [subjectId] 条目ID
  /// [type] 剧集类型过滤（可选）
  /// [limit] 限制数量（可选）
  /// [offset] 偏移量（可选）
  static Future<Map<String, dynamic>> getSubjectEpisodes(
    int subjectId, {
    int? type,
    int? limit,
    int? offset,
  }) async {
    debugPrint('[Bangumi API] 获取条目剧集列表: $subjectId');

    final queryParams = <String, String>{'subject_id': subjectId.toString()};

    if (type != null) queryParams['type'] = type.toString();
    if (limit != null) queryParams['limit'] = limit.toString();
    if (offset != null) queryParams['offset'] = offset.toString();

    final result = await _makeRequest(
      'GET',
      '/v0/episodes',
      queryParams: queryParams,
    );

    if (result['success']) {
      debugPrint('[Bangumi API] 条目剧集列表获取成功');
    }

    return result;
  }

  /// 获取公开的条目剧集列表，无需用户授权。
  static Future<List<Map<String, dynamic>>> getPublicSubjectEpisodes(
    int subjectId,
  ) async {
    const pageSize = 100;
    var offset = 0;
    final episodes = <Map<String, dynamic>>[];

    while (true) {
      final baseUrl = await getBaseUrl();
      final uri = WebRemoteAccessService.proxyUri(
        Uri.parse('$baseUrl/v0/episodes').replace(
          queryParameters: <String, String>{
            'subject_id': subjectId.toString(),
            'limit': pageSize.toString(),
            'offset': offset.toString(),
          },
        ),
      );
      final response = await http.get(
        uri,
        headers: <String, String>{
          'User-Agent': _userAgent,
          'Accept': 'application/json',
        },
      );
      if (response.statusCode != 200) {
        throw StateError(
          '获取 Bangumi 条目剧集失败: HTTP ${response.statusCode}',
        );
      }

      final payload = json.decode(response.body);
      if (payload is! Map || payload['data'] is! List) {
        throw const FormatException('Bangumi 条目剧集响应格式无效');
      }

      final page = (payload['data'] as List)
          .whereType<Map>()
          .map((episode) => Map<String, dynamic>.from(episode))
          .toList();
      episodes.addAll(page);

      final total = payload['total'] as int?;
      offset += page.length;
      if (page.isEmpty || page.length < pageSize || total == null || offset >= total) {
        return episodes;
      }
    }
  }

  /// 获取公开的条目详情，无需用户授权。
  static Future<Map<String, dynamic>> getPublicSubject(int subjectId) async {
    final baseUrl = await getBaseUrl();
    final response = await http.get(
      WebRemoteAccessService.proxyUri(
        Uri.parse('$baseUrl/v0/subjects/$subjectId'),
      ),
      headers: <String, String>{
        'User-Agent': _userAgent,
        'Accept': 'application/json',
      },
    );
    if (response.statusCode != 200) {
      throw StateError('获取 Bangumi 条目详情失败: HTTP ${response.statusCode}');
    }

    final payload = json.decode(response.body);
    if (payload is! Map) {
      throw const FormatException('Bangumi 条目详情响应格式无效');
    }
    return Map<String, dynamic>.from(payload);
  }

  /// 测试API连接
  ///
  /// 公共方法，用于测试当前Token是否有效
  static Future<Map<String, dynamic>> testConnection() async {
    return await _makeRequest('GET', '/v0/me');
  }

  /// 搜索条目
  ///
  /// [keyword] 搜索关键词
  /// [type] 条目类型过滤（可选）
  /// [tag] 标签过滤（可选）
  /// [sort] 排序方式（可选）
  /// [limit] 限制数量（可选）
  /// [offset] 偏移量（可选）
  static Future<Map<String, dynamic>> searchSubjects(
    String keyword, {
    int? type,
    List<String>? tag,
    String? sort,
    int? limit,
    int? offset,
  }) async {
    debugPrint('[Bangumi API] 搜索条目: $keyword');

    final body = <String, dynamic>{'keyword': keyword};

    if (type != null) {
      body['filter'] = {
        'type': [type],
      };
    }
    if (tag != null && tag.isNotEmpty) {
      body['filter'] = (body['filter'] as Map<String, dynamic>?) ?? {};
      body['filter']['tag'] = tag;
    }
    if (sort != null) body['sort'] = sort;
    if (limit != null) body['limit'] = limit;
    if (offset != null) body['offset'] = offset;

    final result = await _makeRequest(
      'POST',
      '/v0/search/subjects',
      body: body,
    );

    if (result['success']) {
      debugPrint('[Bangumi API] 条目搜索成功');
    }

    return result;
  }

  /// 获取条目的短评列表（公开接口，无需登录）
  static Future<Map<String, dynamic>> getSubjectComments(
    int subjectId, {
    int limit = 20,
    int offset = 0,
    Duration timeout = const Duration(seconds: 4),
  }) async {
    try {
      final nextBaseUrl = await getNextBaseUrl();
      final targetUri =
          Uri.parse('$nextBaseUrl/p1/subjects/$subjectId/comments').replace(
            queryParameters: {
              'limit': limit.toString(),
              'offset': offset.toString(),
            },
          );
      debugPrint(
        '[Bangumi Comments] 请求 subjectId=$subjectId, offset=$offset, timeout=${timeout.inSeconds}s',
      );
      debugPrint('[Bangumi Comments] 原始URI: $targetUri');
      final uri = WebRemoteAccessService.proxyUri(targetUri);
      debugPrint('[Bangumi Comments] 代理后URI: $uri');

      final response = await http
          .get(
            uri,
            headers: {'User-Agent': _userAgent, 'Accept': 'application/json'},
          )
          .timeout(timeout);
      debugPrint('[Bangumi Comments] 状态码: ${response.statusCode}');
      final preview = response.body.length > 300
          ? response.body.substring(0, 300)
          : response.body;
      debugPrint('[Bangumi Comments] 响应体前300字符: $preview');

      if (response.statusCode >= 200 && response.statusCode < 300) {
        final data = json.decode(response.body);
        debugPrint('[Bangumi Comments] 解析成功, data类型: ${data.runtimeType}');
        if (data is Map && data['data'] is List) {
          debugPrint(
            '[Bangumi Comments] data.data 列表长度: ${(data['data'] as List).length}, total: ${data['total']}',
          );
        }
        return {'success': true, 'data': data};
      } else {
        debugPrint('[Bangumi Comments] 请求失败: ${response.statusCode}');
        return {'success': false, 'message': '获取评论失败: ${response.statusCode}'};
      }
    } on TimeoutException {
      debugPrint(
        '[Bangumi Comments] 请求超时(${timeout.inSeconds}s)，subjectId=$subjectId',
      );
      return {'success': false, 'message': '请求超时', 'isTimeout': true};
    } catch (e) {
      debugPrint('[Bangumi Comments] 获取评论异常: $e');
      return {'success': false, 'message': '网络错误: $e'};
    }
  }

  /// Dandanplay 镜像回退接口
  /// 使用 page 分页，page 从 0 开始，每页固定 20 条
  /// 返回数据中包含 'source': 'dandanplay' 标记，调用方应使用 DandanplayComment.fromJson 解析
  static Future<Map<String, dynamic>> getSubjectCommentsFallback(
    int bangumiId, {
    int page = 1,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    try {
      final baseUrl = await DandanplayService.getApiBaseUrl();
      final targetUri = Uri.parse(
        '$baseUrl/api/v2/bangumi/$bangumiId/comments',
      ).replace(queryParameters: {'page': page.toString()});
      debugPrint('[Dandanplay Comments] 原始URI: $targetUri');
      final uri = WebRemoteAccessService.proxyUri(targetUri);
      debugPrint('[Dandanplay Comments] 代理后URI: $uri');

      final appSecret = await DandanplayService.getAppSecret();
      final timestamp = (DateTime.now().toUtc().millisecondsSinceEpoch / 1000)
          .round();
      final apiPath = '/api/v2/bangumi/$bangumiId/comments';

      final Map<String, String> headers = {
        'User-Agent': _userAgent,
        'Accept': 'application/json',
        'X-AppId': DandanplayService.appId,
        'X-Signature': DandanplayService.generateSignature(
          DandanplayService.appId,
          timestamp,
          apiPath,
          appSecret,
        ),
        'X-Timestamp': '$timestamp',
      };

      final response = await http.get(uri, headers: headers).timeout(timeout);
      debugPrint('[Dandanplay Comments] 状态码: ${response.statusCode}');
      final dandanPreview = response.body.length > 300
          ? response.body.substring(0, 300)
          : response.body;
      debugPrint('[Dandanplay Comments] 响应体前300字符: $dandanPreview');

      if (response.statusCode >= 200 && response.statusCode < 300) {
        final body = json.decode(response.body);
        debugPrint('[Dandanplay Comments] 响应类型: ${body.runtimeType}');

        if (body is Map<String, dynamic>) {
          List<dynamic>? commentList;
          int? total;

          if (body['comments'] is List) {
            commentList = body['comments'];
          }
          if (commentList == null && body['data'] is Map) {
            final inner = body['data'] as Map<String, dynamic>;
            if (inner['comments'] is List) {
              commentList = inner['comments'];
            }
          }

          total =
              body['count'] as int? ??
              body['total'] as int? ??
              commentList?.length ??
              0;
          final bool hasMore =
              body['hasMore'] as bool? ??
              (commentList != null && commentList.length >= 20);

          if (commentList != null) {
            debugPrint(
              '[Dandanplay Comments] 解析到 ${commentList.length} 条评论, count=$total, hasMore=$hasMore',
            );
            return {
              'success': true,
              'source': 'dandanplay',
              'data': {'data': commentList, 'total': total, 'hasMore': hasMore},
            };
          }

          if (body['data'] is List) {
            final list = body['data'] as List;
            debugPrint('[Dandanplay Comments] data是数组，解析到 ${list.length} 条评论');
            return {
              'success': true,
              'source': 'dandanplay',
              'data': {
                'data': list,
                'total': total ?? list.length,
                'hasMore': list.length >= 20,
              },
            };
          }
        }

        if (body is List) {
          debugPrint('[Dandanplay Comments] 响应体是数组，解析到 ${body.length} 条评论');
          return {
            'success': true,
            'source': 'dandanplay',
            'data': {
              'data': body,
              'total': body.length,
              'hasMore': body.length >= 20,
            },
          };
        }

        final preview = response.body.length > 300
            ? response.body.substring(0, 300)
            : response.body;
        debugPrint('[Dandanplay Comments] 无法解析响应，body预览: $preview');
        return {'success': false, 'message': 'Dandanplay 评论: 无法解析响应格式'};
      } else {
        return {
          'success': false,
          'message': 'Dandanplay 获取评论失败: ${response.statusCode}',
        };
      }
    } catch (e) {
      debugPrint('[Dandanplay Comments] 异常: $e');
      return {'success': false, 'message': 'Dandanplay 网络错误: $e'};
    }
  }
}
