import 'package:nipaplay/services/dandanplay_comment_loader.dart';
import 'package:nipaplay/security/credential_store.dart';
import 'dart:convert';
import '../next/state/change_history.dart';
import 'dart:async';
import 'dart:io' if (dart.library.io) 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:nipaplay/services/dandanplay_http_client.dart' as http;
import 'package:nipaplay/services/dandanplay_cache.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:nipaplay/constants/danmaku/mode.dart';
import 'package:nipaplay/utils/network_settings.dart';
import 'danmaku_cache_manager.dart';
import 'debug_log_service.dart';
import 'android_saf_service.dart';
import 'package:nipaplay/utils/remote_media_fetcher.dart';
import 'package:nipaplay/utils/media_filename_parser.dart';
import 'package:nipaplay/services/web_remote_access_service.dart';
import 'package:nipaplay/services/nipaplay_server_router.dart';
import 'package:nipaplay/utils/file_hash.dart' show computeFileHeadMd5;

class DandanplayService {
  static const String appId = "nipaplayv1";
  static const String userAgent = "NipaPlay/1.0";
  static const String _linkedBangumiAccountKey =
      'dandanplay_linked_bangumi_account';
  static const String _loginTimestampKey = 'dandanplay_login_timestamp';
  static String? _token;
  static String? _appSecret;
  static const Duration _bangumiDetailsCacheDuration = Duration(hours: 6);
  static const Duration _authorizedBangumiDetailsCacheDuration = Duration(
    minutes: 15,
  );
  static const String _lastTokenRenewKey = 'last_token_renew_time';
  static const int _tokenRenewInterval = 21 * 24 * 60 * 60 * 1000; // 21天（毫秒）
  static bool _isLoggedIn = false;
  static String? _userName;
  static String? _screenName;
  static Map<String, dynamic>? _linkedBangumiAccount;
  static int? _loginTimestamp;
  static const Duration _danmakuRequestTimeout = Duration(seconds: 10);
  static const int _danmakuRequestMaxAttempts = 2;
  static const Duration _danmakuRetryDelay = Duration(milliseconds: 600);
  static final _matchCache = DandanplayMatchCache();
  static final _details = DandanplayDetailsCache();
  static bool get isLoggedIn => _isLoggedIn;
  static String? get userName => _userName;
  static String? get screenName => _screenName;
  static Map<String, dynamic>? get linkedBangumiAccount {
    if (_linkedBangumiAccount == null) return null;
    return Map<String, dynamic>.from(_linkedBangumiAccount!);
  }

  static int? get loginTimestamp => _loginTimestamp;
  static DateTime? get linkedBangumiExpireTime {
    final raw = _linkedBangumiAccount?['expires']?.toString();
    if (raw == null || raw.isEmpty) return null;
    return DateTime.tryParse(raw);
  }

  /// Only the Dandanplay provider requires a Dandanplay account.
  static Future<bool> canAccessCurrentServer() async {
    return !NetworkSettings.isDandanplayServiceUri(
            Uri.parse(await getApiBaseUrl())) ||
        authorizationHeaders.isNotEmpty;
  }

  static Future<void> ensureLoggedInForMatching() async {
    if (!await canAccessCurrentServer()) {
      throw http.DandanplayLoginRequired();
    }
  }

  /// 供仍保留独立请求实现的匹配器复用当前登录凭据。
  static Map<String, String> get authorizationHeaders {
    if (!_isLoggedIn || _token == null || _token!.isEmpty) {
      return const {};
    }
    return {'Authorization': 'Bearer $_token'};
  }

  static bool _allowContainsMethod(String? allowHeader, String method) {
    if (allowHeader == null || allowHeader.trim().isEmpty) return false;
    final target = method.toUpperCase();
    return allowHeader
        .split(',')
        .map((item) => item.trim().toUpperCase())
        .contains(target);
  }

  static Map<String, String> _buildLoginRenewHeaders({
    required int timestamp,
    required String apiPath,
    required String appSecret,
  }) {
    return {
      'Content-Type': 'application/json',
      'Accept': 'application/json',
      'User-Agent': userAgent,
      'X-AppId': appId,
      'X-Signature': generateSignature(appId, timestamp, apiPath, appSecret),
      'X-Timestamp': '$timestamp',
      'Authorization': 'Bearer $_token',
    };
  }

  static Future<Map<String, dynamic>> _requestLoginRenewWithFallback({
    required Uri requestUri,
    required Map<String, String> headers,
    required String logTag,
  }) async {
    var methodUsed = 'POST';
    debugPrint(
      '[弹弹play服务][$logTag] 发起请求: method=$methodUsed /api/v2/login/renew',
    );
    var response = await http.post(requestUri, headers: headers);
    debugPrint(
      '[弹弹play服务][$logTag] 响应: status=${response.statusCode}',
    );

    final allowHeader = response.headers['allow'];
    if (response.statusCode == 405 &&
        _allowContainsMethod(allowHeader, 'GET')) {
      debugPrint('[弹弹play服务][$logTag] 发现405，改用GET重试');
      methodUsed = 'GET';
      final getHeaders = Map<String, String>.from(headers)
        ..remove('Content-Type');
      response = await http.get(requestUri, headers: getHeaders);
      debugPrint(
        '[弹弹play服务][$logTag] GET重试响应: status=${response.statusCode}',
      );
    }

    return {'response': response, 'requestMethod': methodUsed};
  }

  /// 启动时 Token 加载（含可能的续期请求）的最长等待时间。
  ///
  /// 这一步在首帧之前的关键路径上，慢网络下会让启动界面长时间不消失。
  static const Duration _tokenLoadTimeout = Duration(seconds: 5);

  static Future<void> initialize({bool renewToken = true}) async {
    final prefs = await SharedPreferences.getInstance();
    // 新版由服务端保管 AppSecret，清理旧版本曾缓存到本地的副本。
    if (!CredentialStore.instance.desktop) await prefs.remove('dandanplay_app_secret');
    _isLoggedIn = prefs.getBool('dandanplay_logged_in') ?? false;
    _userName = prefs.getString('dandanplay_username');
    _screenName = prefs.getString('dandanplay_screenname');
    _loadLinkedBangumiFromPrefs(prefs);
    BodyChanges.seed('account:dandanplay', [
      {'id': 'dandanplay', 'loggedIn': _isLoggedIn, 'username': _userName}
    ]);
    // loadToken 内部在距上次续期超过 21 天时会发起一次网络续期请求。
    // 加超时护栏：超时就沿用本地已缓存的 token 继续启动，
    // 续期交由后续请求自然重试，不阻塞首帧。
    try {
      _token = await CredentialStore.instance.read(prefs, 'dandanplay_token');
    } on StateError catch (error) {
      if (!const {'storage_access_denied', 'storage_authorization_cancelled', 'storage_interaction_required'}
          .contains(error.message)) rethrow;
      _token = null;
      _isLoggedIn = false;
      return;
    }
    if (!renewToken) return;
    await loadToken().timeout(
      _tokenLoadTimeout,
      onTimeout: () {
        debugPrint('[弹弹play服务] Token 加载超时，跳过本次续期');
      },
    );
  }

  static Future<void> refreshWebApiBaseUrl({bool syncLogin = true}) async {
    return;
  }

  /// 获取弹幕相关 API 基础 URL（包含用户自定义设置与主/备用自动选择）
  static Future<String> getApiBaseUrl() async {
    return await NipaplayServerRouter.instance.effectiveServer();
  }

  /// 获取账号相关 API 基础 URL。
  ///
  /// 网关是弹弹play上游的透明代理，账号接口同样受主/备自动选择影响，
  /// 否则国内用户登录仍会走不稳定的香港线路。
  static Future<String> getAccountApiBaseUrl() async {
    return await NipaplayServerRouter.instance.effectiveServer();
  }

  // 预加载最近更新的动画数据
  static Future<void> preloadRecentAnimes() async {
    try {
      debugPrint('[弹弹play服务] 开始预加载最近更新的番剧数据');

      final appSecret = await getAppSecret();
      final timestamp =
          (DateTime.now().toUtc().millisecondsSinceEpoch / 1000).round();
      const apiPath = '/api/v2/bangumi/recent';
      final baseUrl = await getApiBaseUrl();
      final apiUrl = '$baseUrl/api/v2/bangumi/recent?limit=20';

      final response = await http.get(
        Uri.parse(apiUrl),
        headers: {
          'Accept': 'application/json',
          'User-Agent': userAgent,
          'X-AppId': appId,
          'X-Signature': generateSignature(
            appId,
            timestamp,
            apiPath,
            appSecret,
          ),
          'X-Timestamp': '$timestamp',
          if (_token != null) 'Authorization': 'Bearer $_token',
        },
      );

      if (response.statusCode == 200) {
        // 数据已成功预加载，不需要进一步处理
        debugPrint('[弹弹play服务] 最近更新的番剧数据预加载成功');
      } else {
        debugPrint('[弹弹play服务] 预加载最近更新番剧失败: HTTP ${response.statusCode}');
      }
    } catch (e) {
      debugPrint('[弹弹play服务] 预加载最近更新番剧时出错: $e');
    }
  }

  static Future<void> loadToken() async {
    final prefs = await SharedPreferences.getInstance();
    _token = (await CredentialStore.instance.read(prefs, 'dandanplay_token'));

    // 检查是否需要刷新Token
    await _checkAndRenewToken();
  }

  static Future<void> saveLoginInfo(
    String token,
    String username,
    String screenName,
  ) async {
    _clearBangumiDetailsCache();
    _token = token;
    _userName = username;
    _screenName = screenName;
    _isLoggedIn = true;

    final prefs = await SharedPreferences.getInstance();
    await CredentialStore.instance.write(prefs, 'dandanplay_token', token);
    await prefs.setString('dandanplay_username', username);
    await prefs.setString('dandanplay_screenname', screenName);
    await prefs.setBool('dandanplay_logged_in', true);
    await prefs.setInt(
      _lastTokenRenewKey,
      DateTime.now().millisecondsSinceEpoch,
    );
    BodyChanges.observe('account:dandanplay', [
      {'id': 'dandanplay', 'loggedIn': true, 'username': username}
    ]);
  }

  static Future<void> clearLoginInfo() async {
    _clearBangumiDetailsCache();
    _token = null;
    _userName = null;
    _screenName = null;
    _isLoggedIn = false;
    _linkedBangumiAccount = null;
    _loginTimestamp = null;

    final prefs = await SharedPreferences.getInstance();
    await CredentialStore.instance.delete(prefs, 'dandanplay_token');
    await prefs.remove('dandanplay_username');
    await prefs.remove('dandanplay_screenname');
    await prefs.remove('dandanplay_logged_in');
    await prefs.remove(_lastTokenRenewKey);
    await prefs.remove(_linkedBangumiAccountKey);
    await prefs.remove(_loginTimestampKey);
    BodyChanges.observe('account:dandanplay', [
      {'id': 'dandanplay', 'loggedIn': false, 'username': null}
    ]);
  }

  // 检查并刷新Token
  static Future<void>? _renewingToken;
  static Future<void> _checkAndRenewToken() async {
    final pending = _renewingToken ??= _renewToken();
    try {
      await pending;
    } finally {
      if (identical(_renewingToken, pending)) _renewingToken = null;
    }
  }

  static Future<void> _renewToken() async {
    if (_token == null) return;
    final prefs = await SharedPreferences.getInstance();
    final lastRenewTime = prefs.getInt(_lastTokenRenewKey) ?? 0;
    final currentTime = DateTime.now().millisecondsSinceEpoch;

    // 如果距离上次刷新超过21天，则刷新Token
    if (currentTime - lastRenewTime >= _tokenRenewInterval) {
      await _renewOrExpire();
    }
  }

  /// 保存的登录被服务器作废时递增：显示账号的页面据此刷新，并请用户重新登录。
  static final ValueNotifier<int> loginExpired = ValueNotifier(0);

  static Future<bool>? _refusalCheck;

  /// 网关拒绝了带着当前登录凭据的请求（401）。先续期一次，成功则返回 true，
  /// 调用方可以带新凭据重试；续期也被拒，就清除登录并通知界面。
  /// 同时到达的多次拒绝只确认一次。
  static Future<bool> handleTokenRefused(String? authorization) {
    final token = _token;
    if (token == null || authorization != 'Bearer $token') {
      // 登录已经变了（重新登录或已续期）：带当前凭据再试即可。
      return Future.value(token != null);
    }
    return _refusalCheck ??=
        _renewOrExpire().whenComplete(() => _refusalCheck = null);
  }

  /// 续期一次；服务器明确拒绝（401/403）说明保存的登录已经失效。
  /// 网络或服务器故障不算失效，保持原样。
  static Future<bool> _renewOrExpire() async {
    final tokenAtStart = _token;
    final outcome = await _renewNow();
    if (_token != tokenAtStart) return _token != null;
    if (outcome == _RenewOutcome.refused) {
      debugPrint('[弹弹play服务][Token续期] 服务器拒绝续期，登录已失效');
      await clearLoginInfo();
      loginExpired.value++;
    }
    return outcome == _RenewOutcome.renewed;
  }

  static Future<_RenewOutcome> _renewNow() async {
    final tokenAtStart = _token;
    if (tokenAtStart == null) return _RenewOutcome.unavailable;
    try {
      const apiPath = '/api/v2/login/renew';
      final appSecret = await getAppSecret();
      final timestamp =
          (DateTime.now().toUtc().millisecondsSinceEpoch / 1000).round();

      final apiBaseUrl = await getAccountApiBaseUrl();
      final requestUri = Uri.parse('$apiBaseUrl$apiPath');
      final headers = _buildLoginRenewHeaders(
        timestamp: timestamp,
        apiPath: apiPath,
        appSecret: appSecret,
      );
      final requestResult = await _requestLoginRenewWithFallback(
        requestUri: requestUri,
        headers: headers,
        logTag: 'Token续期',
      );
      final response = requestResult['response'] as http.Response;
      final requestMethod =
          requestResult['requestMethod']?.toString() ?? 'POST';

      if (_token != tokenAtStart) return _RenewOutcome.unavailable;
      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (data['success'] == true && data['token'] != null) {
          // 更新Token和刷新时间（saveToken 记录刷新时间）
          _token = data['token'];
          await saveToken(_token!);
          if (data is Map<String, dynamic>) {
            final hasLinkedAccount = data.containsKey('linkedAccounts');
            final hasLoginTs = data.containsKey('ts');
            if (hasLinkedAccount || hasLoginTs) {
              await _saveLinkedBangumiAccount(
                _extractLinkedBangumiAccount(data),
                loginTimestamp: _parseLoginTimestamp(data['ts']),
              );
            }
          }
          return _RenewOutcome.renewed;
        }
        return _RenewOutcome.unavailable;
      }
      debugPrint(
        '[弹弹play服务][Token续期] 请求失败: method=$requestMethod '
        'status=${response.statusCode} allow=${response.headers['allow'] ?? '-'}',
      );
      return response.statusCode == 401 || response.statusCode == 403
          ? _RenewOutcome.refused
          : _RenewOutcome.unavailable;
    } catch (e) {
      debugPrint('[弹弹play服务][Token续期] 请求异常: ${e.runtimeType}');
      return _RenewOutcome.unavailable;
    }
  }

  static Future<void> saveToken(String token) async {
    if (_token != token) {
      _clearBangumiDetailsCache();
    }
    _token = token;
    final prefs = await SharedPreferences.getInstance();
    await CredentialStore.instance.write(prefs, 'dandanplay_token', token);
    // 保存Token刷新时间
    await prefs.setInt(
      _lastTokenRenewKey,
      DateTime.now().millisecondsSinceEpoch,
    );
  }

  static Future<void> clearToken() async {
    _clearBangumiDetailsCache();
    _token = null;
    final prefs = await SharedPreferences.getInstance();
    await CredentialStore.instance.delete(prefs, 'dandanplay_token');
    await prefs.remove(_lastTokenRenewKey);
  }

  // 获取缓存的视频信息
  static Future<Map<String, dynamic>?> getCachedVideoInfo(String fileHash) =>
      _matchCache.video(fileHash);

  static Future<void> saveVideoInfoToCache(
    String fileHash,
    Map<String, dynamic> videoInfo,
  ) =>
      _matchCache.saveVideo(fileHash, videoInfo);

  static Future<List<Map<String, dynamic>>> searchAnime(
    String keyword, {
    bool useCache = true,
  }) async {
    return await _searchAnimeByKeyword(keyword, useCache: useCache) ?? [];
  }

  static Future<List<Map<String, dynamic>>?> _searchAnimeByKeyword(
    String keyword, {
    bool useCache = true,
  }) async {
    final normalized = keyword.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (normalized.isEmpty) return [];
    final baseUrl = await getApiBaseUrl();
    return _matchCache.search(
      endpoint: baseUrl,
      keyword: normalized,
      useCache: useCache,
      load: () => _fetchAnimeSearchResults(normalized, baseUrl: baseUrl),
    );
  }

  // 获取appSecret
  static Future<String> getAppSecret() async {
    return _appSecret ??= 'server-managed';
  }

  static String generateSignature(
    String appId,
    int timestamp,
    String apiPath,
    String appSecret,
  ) {
    final signatureString = '$appId$timestamp$apiPath$appSecret';
    final hash = sha256.convert(utf8.encode(signatureString));
    return base64.encode(hash.bytes);
  }

  /// 所有精确弹幕匹配统一经过此入口，避免各媒体源重复实现鉴权与请求。
  static Future<Map<String, dynamic>> matchVideo({
    required String fileName,
    required String fileHash,
    required int fileSize,
  }) async {
    await ensureLoggedInForMatching();
    debugPrint(
      '[弹幕自动匹配] 发出精确匹配请求: fileName=$fileName, fileSize=$fileSize',
    );
    final appSecret = await getAppSecret();
    final timestamp =
        (DateTime.now().toUtc().millisecondsSinceEpoch / 1000).round();
    const apiPath = '/api/v2/match';
    final response = await http.post(
      Uri.parse('${await getApiBaseUrl()}$apiPath'),
      headers: {
        'Content-Type': 'application/json',
        'Accept': 'application/json',
        'User-Agent': userAgent,
        'X-AppId': appId,
        'X-Signature': generateSignature(
          appId,
          timestamp,
          apiPath,
          appSecret,
        ),
        'X-Timestamp': '$timestamp',
        ...authorizationHeaders,
      },
      body: json.encode({
        'fileName': fileName,
        'fileHash': fileHash,
        'fileSize': fileSize,
        'matchMode': 'hashAndFileName',
      }),
    );

    if (response.statusCode != 200) {
      final errorMessage =
          response.headers['x-error-message'] ?? _responseError(response.body);
      throw Exception('匹配弹幕失败: $errorMessage');
    }
    final decoded = json.decode(response.body);
    if (decoded is! Map) {
      throw const FormatException('弹幕匹配响应格式错误');
    }
    final result = Map<String, dynamic>.from(decoded);
    debugPrint(
      '[弹幕自动匹配] 精确匹配响应: status=${response.statusCode}, '
      'isMatched=${result['isMatched']}, '
      'matches=${result['matches'] is List ? (result['matches'] as List).length : 'invalid'}',
    );
    return result;
  }

  /// 服务器给出的原因：先看响应头，再看 JSON 正文；都没有时按状态码说明，
  /// 只有确实没有回应时才归到网络。
  static String _errorMessage(http.Response response) {
    final header = response.headers['x-error-message'];
    if (header != null && header.trim().isNotEmpty) return header;
    try {
      final decoded = json.decode(response.body);
      if (decoded is Map && decoded['errorMessage'] is String) {
        final message = (decoded['errorMessage'] as String).trim();
        if (message.isNotEmpty) return message;
      }
    } catch (_) {}
    if (response.statusCode == 401) return '弹弹play登录已失效，请重新登录';
    if (response.statusCode >= 500) {
      return '弹弹play服务暂时不可用（${response.statusCode}）';
    }
    return '请检查网络连接';
  }

  static String _responseError(String body) {
    try {
      final decoded = json.decode(body);
      if (decoded is Map && decoded['errorMessage'] != null) {
        return decoded['errorMessage'].toString();
      }
    } catch (_) {}
    return body.trim().isEmpty ? '请检查网络连接' : body;
  }

  static Future<Map<String, dynamic>> login(
    String username,
    String password,
  ) async {
    try {
      final appSecret = await getAppSecret();
      final now = DateTime.now();
      final utcNow = now.toUtc();
      final timestamp = (utcNow.millisecondsSinceEpoch / 1000).round();
      final hashString = '$appId$password$timestamp$username$appSecret';
      final hash = md5.convert(utf8.encode(hashString)).toString();

      final response = await http.post(
        Uri.parse('${await getAccountApiBaseUrl()}/api/v2/login'),
        headers: {
          'Content-Type': 'application/json',
          'Accept': 'application/json',
          'User-Agent': userAgent,
          'X-AppId': appId,
          'X-Signature': generateSignature(
            appId,
            timestamp,
            '/api/v2/login',
            appSecret,
          ),
          'X-Timestamp': '$timestamp',
        },
        body: json.encode({
          'userName': username,
          'password': password,
          'appId': appId,
          'unixTimestamp': timestamp,
          'hash': hash,
        }),
      );

      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (data['token'] != null) {
          // 保存完整的登录信息，包括状态
          final screenName = data['user']?['screenName'] ?? username;
          await saveLoginInfo(data['token'], username, screenName);
          if (data is Map<String, dynamic>) {
            await _saveLinkedBangumiAccount(
              _extractLinkedBangumiAccount(data),
              loginTimestamp: _parseLoginTimestamp(data['ts']),
            );
          } else {
            await _saveLinkedBangumiAccount(null);
          }
          return {
            'success': true,
            'message': '登录成功',
            if (_linkedBangumiAccount != null)
              'linkedBangumi': _linkedBangumiAccount,
            if (_loginTimestamp != null) 'ts': _loginTimestamp,
          };
        } else {
          return {
            'success': false,
            'message': data['errorMessage'] ?? '登录失败，请检查用户名和密码',
          };
        }
      } else {
        final errorMessage =
            response.headers['x-error-message'] ?? response.body;
        return {
          'success': false,
          'message': '网络请求失败 (${response.statusCode}): $errorMessage',
        };
      }
    } catch (e) {
      return {'success': false, 'message': '登录失败: ${e.toString()}'};
    }
  }

  static Future<Map<String, dynamic>> getBangumiOAuthLoginUrl({
    String? redirectUrl,
  }) async {
    if (!_isLoggedIn || _token == null || _token!.isEmpty) {
      return {'success': false, 'message': '请先登录弹弹play账号'};
    }

    try {
      final appSecret = await getAppSecret();
      final timestamp =
          (DateTime.now().toUtc().millisecondsSinceEpoch / 1000).round();
      const apiPath = '/api/v2/oauthprovider/bangumi/login';
      final baseUrl = await getAccountApiBaseUrl();
      final normalizedRedirect = redirectUrl?.trim();
      final query = <String, String>{};
      if (normalizedRedirect != null && normalizedRedirect.isNotEmpty) {
        query['redirectUrl'] = normalizedRedirect;
      }
      final uri = Uri.parse('$baseUrl$apiPath').replace(queryParameters: query);
      final response = await http.get(
        uri,
        headers: {
          'Accept': 'application/json',
          'User-Agent': userAgent,
          'X-AppId': appId,
          'X-Signature': generateSignature(
            appId,
            timestamp,
            apiPath,
            appSecret,
          ),
          'X-Timestamp': '$timestamp',
          'Authorization': 'Bearer $_token',
        },
      );

      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (data is Map<String, dynamic>) {
          final success = data['success'] == true;
          final url = data['url']?.toString();
          if (success && url != null && url.isNotEmpty) {
            return {
              'success': true,
              'url': url,
              if (data['state'] != null) 'state': data['state'],
            };
          }
          return {
            'success': false,
            'message': data['errorMessage']?.toString() ?? '获取Bangumi授权链接失败',
          };
        }
        return {'success': false, 'message': '授权接口返回数据格式错误'};
      }

      final errorMessage = response.headers['x-error-message'];
      return {
        'success': false,
        'message': errorMessage == null || errorMessage.isEmpty
            ? '获取Bangumi授权链接失败 (${response.statusCode})'
            : '获取Bangumi授权链接失败 (${response.statusCode}): $errorMessage',
      };
    } catch (e) {
      return {'success': false, 'message': '获取Bangumi授权链接失败: $e'};
    }
  }

  static Future<Map<String, dynamic>> refreshLinkedBangumiStatus() async {
    if (!_isLoggedIn || _token == null || _token!.isEmpty) {
      return {'success': false, 'message': '请先登录弹弹play账号'};
    }

    try {
      final apiBaseUrl = await getAccountApiBaseUrl();
      const apiPath = '/api/v2/login/renew';
      final appSecret = await getAppSecret();
      final timestamp =
          (DateTime.now().toUtc().millisecondsSinceEpoch / 1000).round();
      final requestUri = Uri.parse('$apiBaseUrl$apiPath');
      final headers = _buildLoginRenewHeaders(
        timestamp: timestamp,
        apiPath: apiPath,
        appSecret: appSecret,
      );
      final requestResult = await _requestLoginRenewWithFallback(
        requestUri: requestUri,
        headers: headers,
        logTag: 'Bangumi绑定刷新',
      );
      final response = requestResult['response'] as http.Response;
      final requestMethod =
          requestResult['requestMethod']?.toString() ?? 'POST';

      if (response.statusCode != 200) {
        final errorMessage =
            response.headers['x-error-message'] ?? response.body;
        return {
          'success': false,
          'statusCode': response.statusCode,
          'allow': response.headers['allow'],
          'requestUri': requestUri.toString(),
          'requestMethod': requestMethod,
          'message':
              '刷新绑定状态失败 (${response.statusCode}) [source=dandan-api method=$requestMethod path=$apiPath]'
                  ': $errorMessage',
        };
      }

      final data = json.decode(response.body);
      if (data is! Map<String, dynamic>) {
        return {'success': false, 'message': '刷新绑定状态失败：响应格式错误'};
      }

      if (data['success'] != true) {
        return {
          'success': false,
          'message': data['errorMessage']?.toString() ?? '刷新绑定状态失败',
        };
      }

      final token = data['token']?.toString();
      if (token != null && token.isNotEmpty) {
        _token = token;
        await saveToken(token);
      }

      await _saveLinkedBangumiAccount(
        _extractLinkedBangumiAccount(data),
        loginTimestamp: _parseLoginTimestamp(data['ts']),
      );

      return {
        'success': true,
        'message': '已刷新绑定状态',
        'linkedBangumi': linkedBangumiAccount,
        'linkedBangumiExpiresAt': linkedBangumiExpireTime?.toIso8601String(),
        'loginTs': _loginTimestamp,
        'requestUri': requestUri.toString(),
        'requestMethod': requestMethod,
      };
    } catch (e) {
      debugPrint('[弹弹play服务][Bangumi绑定刷新] 请求异常: ${e.runtimeType}');
      return {'success': false, 'message': '刷新绑定状态失败: $e'};
    }
  }

  /// 注册弹弹play账号
  static Future<Map<String, dynamic>> register({
    required String username,
    required String password,
    required String email,
    required String screenName,
  }) async {
    final logService = DebugLogService();
    logService.startCollecting();

    try {
      debugPrint('[弹弹play服务] 注册参数详情:');
      debugPrint('用户名: $username');
      debugPrint('邮箱: $email');
      debugPrint('昵称: $screenName');

      // 调试：打印当前的应用ID
      //print('[弹弹play服务] 当前应用ID: $appId');

      //logService.addLog('[弹弹play服务] 开始注册流程', level: 'INFO', tag: 'Register');
      //logService.addLog('[弹弹play服务] 用户名: $username, 邮箱: $email, 昵称: $screenName', level: 'INFO', tag: 'Register');

      // 验证参数（保持不变）
      if (username.length < 5 || username.length > 20) {
        logService.addError(
          '[弹弹play服务] 用户名长度不符合要求: ${username.length}',
          tag: 'Register',
        );
        return {'success': false, 'message': '用户名长度必须在5-20位之间'};
      }

      if (!RegExp(r'^[a-zA-Z][a-zA-Z0-9]*$').hasMatch(username)) {
        logService.addError(
          '[弹弹play服务] 用户名格式不符合要求: $username',
          tag: 'Register',
        );
        return {'success': false, 'message': '用户名只能包含英文或数字，且首位不能为数字'};
      }

      if (password.length < 5 || password.length > 20) {
        logService.addError(
          '[弹弹play服务] 密码长度不符合要求: ${password.length}',
          tag: 'Register',
        );
        return {'success': false, 'message': '密码长度必须在5-20位之间'};
      }

      if (email.isEmpty || email.length > 50) {
        logService.addError(
          '[弹弹play服务] 邮箱长度不符合要求: ${email.length}',
          tag: 'Register',
        );
        return {'success': false, 'message': '请输入有效的邮箱地址'};
      }

      if (!RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(email)) {
        logService.addError('[弹弹play服务] 邮箱格式不正确: $email', tag: 'Register');
        return {'success': false, 'message': '请输入有效的邮箱格式'};
      }

      if (screenName.isEmpty || screenName.length > 50) {
        logService.addError(
          '[弹弹play服务] 昵称长度不符合要求: ${screenName.length}',
          tag: 'Register',
        );
        return {'success': false, 'message': '昵称不能为空且长度不能超过50个字符'};
      }

      //logService.addLog('[弹弹play服务] 参数验证通过，开始获取AppSecret', level: 'INFO', tag: 'Register');

      final appSecret = await getAppSecret();

      // 调试：打印获取的AppSecret
      //print('[弹弹play服务] 获取的AppSecret: ${appSecret.substring(0, 8)}...');
      //logService.addLog('[弹弹play服务] AppSecret获取成功', level: 'INFO', tag: 'Register');

      final now = DateTime.now();
      final utcNow = now.toUtc();
      final timestamp = (utcNow.millisecondsSinceEpoch / 1000).round();

      // 计算hash：appId + password + unixTimestamp + userName + email + screenName + AppSecret
      final hashString =
          '$appId$email$password$screenName$timestamp$username$appSecret';
      final hash = md5.convert(utf8.encode(hashString)).toString();

      //logService.addLog('[弹弹play服务] Hash计算完成: ${hash.substring(0, 8)}...', level: 'INFO', tag: 'Register');
      //ogService.addLog('[弹弹play服务] 时间戳: $timestamp', level: 'INFO', tag: 'Register');

      final requestBody = {
        'appId': appId,
        'userName': username,
        'password': password,
        'email': email,
        'screenName': screenName,
        'unixTimestamp': timestamp,
        'hash': hash,
      };
      // 调试：打印签名生成细节
      final signature = generateSignature(
        appId,
        timestamp,
        '/api/v2/register',
        appSecret,
      );
      final response = await http.post(
        Uri.parse('${await getAccountApiBaseUrl()}/api/v2/register'),
        headers: {
          'Content-Type': 'application/json',
          'Accept': 'application/json',
          'User-Agent': userAgent,
          'X-AppId': appId,
          'X-Signature': signature,
          'X-Timestamp': '$timestamp',
        },
        body: json.encode(requestBody),
      );
      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        //logService.addLog('[弹弹play服务] 注册响应体: ${json.encode(data)}', level: 'INFO', tag: 'Register');

        if (data['success'] == true) {
          //logService.addLog('[弹弹play服务] 注册成功', level: 'INFO', tag: 'Register');
          // 注册成功，如果响应中包含token，则自动登录
          if (data['token'] != null) {
            await saveLoginInfo(data['token'], username, screenName);
            //logService.addLog('[弹弹play服务] 注册成功并自动登录', level: 'INFO', tag: 'Register');
            return {'success': true, 'message': '注册成功并已自动登录'};
          } else {
            //logService.addLog('[弹弹play服务] 注册成功，但未返回token', level: 'INFO', tag: 'Register');
            return {'success': true, 'message': '注册成功，请使用新账号登录'};
          }
        } else {
          final errorMsg = data['errorMessage'] ?? '注册失败，请检查填写信息';
          logService.addError('[弹弹play服务] 注册失败: $errorMsg', tag: 'Register');
          return {'success': false, 'message': errorMsg};
        }
      } else {
        final errorMessage =
            response.headers['x-error-message'] ?? response.body;
        logService.addError(
          '[弹弹play服务] 注册请求失败: HTTP ${response.statusCode}, $errorMessage',
          tag: 'Register',
        );
        return {
          'success': false,
          'message': '网络请求失败 (${response.statusCode}): $errorMessage',
        };
      }
    } catch (e, stackTrace) {
      logService.addError('[弹弹play服务] 注册时发生异常: $e', tag: 'Register');
      logService.addError('[弹弹play服务] 异常堆栈: $stackTrace', tag: 'Register');
      return {'success': false, 'message': '注册失败: ${e.toString()}'};
    }
  }

  static Future<void> updateEpisodeWatchStatus(
    int episodeId,
    bool isWatched,
  ) async {
    if (!_isLoggedIn || _token == null) {
      throw Exception('需要登录才能更新观看状态');
    }

    try {
      final appSecret = await getAppSecret();
      final timestamp =
          (DateTime.now().toUtc().millisecondsSinceEpoch / 1000).round();
      const apiPath = '/api/v2/playhistory';

      final response = await http.post(
        Uri.parse('${await getAccountApiBaseUrl()}$apiPath'),
        headers: {
          'Content-Type': 'application/json',
          'Accept': 'application/json',
          'User-Agent': userAgent,
          'X-AppId': appId,
          'X-Signature': generateSignature(
            appId,
            timestamp,
            apiPath,
            appSecret,
          ),
          'X-Timestamp': '$timestamp',
          'Authorization': 'Bearer $_token',
        },
        body: json.encode({
          "episodeIdList": [episodeId],
        }),
      );

      debugPrint('[弹弹play服务] 更新观看状态响应: ${response.statusCode}');

      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (data['success'] == true) {
          debugPrint('[弹弹play服务] 观看状态更新成功');
          _clearBangumiDetailsCache();
        } else {
          throw Exception(data['errorMessage'] ?? '更新观看状态失败');
        }
      } else {
        final errorMessage = _errorMessage(response);
        throw Exception('更新观看状态失败: $errorMessage');
      }
    } catch (e) {
      debugPrint('[弹弹play服务] 更新观看状态时出错: $e');
      rethrow;
    }
  }

  static Future<Map<String, dynamic>> getVideoInfo(
    String videoPath, {
    bool includeComments = true,
  }) async {
    await ensureLoggedInForMatching();
    if (kIsWeb) {
      throw Exception('Web版不支持从本地文件获取视频信息。');
    }

    try {
      final bool isRemotePath =
          videoPath.startsWith('http://') || videoPath.startsWith('https://');

      if (isRemotePath) {
        try {
          final remoteHead = await RemoteMediaFetcher.fetchHead(
            Uri.parse(videoPath),
            retainFallbackBytes: false,
          );
          return _getVideoInfoWithMetadata(
            includeComments: includeComments,
            fileName: remoteHead.fileName,
            fileHash: remoteHead.hash,
            fileSize: remoteHead.fileSize,
          );
        } catch (e) {
          debugPrint('DandanplayService: 获取远程媒体信息失败: $e');
          rethrow;
        }
      }

      if (AndroidSafService.isSafUri(videoPath)) {
        final metadata = await AndroidSafService.getFileMetadata(videoPath);
        return _getVideoInfoWithMetadata(
          includeComments: includeComments,
          fileName: metadata.name,
          fileHash: metadata.contentHash,
          fileSize: metadata.size,
        );
      }

      final file = File(videoPath);
      final fileName = file.uri.pathSegments.isNotEmpty
          ? file.uri.pathSegments.last
          : file.path.split('/').last;
      final stat = await file.stat();
      final fileHash = await computeFileHeadMd5(file.path, stat: stat);
      final fileSize = stat.size;

      return _getVideoInfoWithMetadata(
        includeComments: includeComments,
        fileName: fileName,
        fileHash: fileHash,
        fileSize: fileSize,
      );
    } catch (e) {
      throw Exception('获取视频信息失败: ${e.toString()}');
    }
  }

  static Future<Map<String, dynamic>> _getVideoInfoWithMetadata({
    required String fileName,
    required String fileHash,
    required int fileSize,
    required bool includeComments,
  }) =>
      _matchCache.recognize(
        fileName: fileName,
        fileHash: fileHash,
        fileSize: fileSize,
        includeComments: includeComments,
        endpoint: getApiBaseUrl,
        match: matchVideo,
        fallback: _tryMatchByFileNameFirstResult,
        comments: getDanmaku,
      );

  static int? _tryParsePositiveInt(dynamic value) {
    if (value is int) {
      return value > 0 ? value : null;
    }
    if (value is double) {
      final intValue = value.toInt();
      return intValue > 0 ? intValue : null;
    }
    if (value is String) {
      final parsed = int.tryParse(value);
      return parsed != null && parsed > 0 ? parsed : null;
    }
    return null;
  }

  static String _extractRawBaseNameFromFileName(String fileName) {
    return MediaFilenameParser.baseNameWithoutExtension(fileName);
  }

  static String _extractAnimeTitleKeywordFromFileName(String fileName) {
    final keyword = MediaFilenameParser.extractAnimeTitleKeyword(fileName);
    return keyword.isNotEmpty
        ? keyword
        : _extractRawBaseNameFromFileName(fileName);
  }

  static int? _tryExtractEpisodeNumberFromFileName(String fileName) {
    final baseName = _extractRawBaseNameFromFileName(fileName);
    if (baseName.isEmpty) return null;

    final patterns = <RegExp>[
      RegExp(r'第\s*(\d{1,3})\s*[话集]'),
      RegExp(r'\bS\d{1,2}E(\d{1,3})\b', caseSensitive: false),
      RegExp(r'\b(?:EP|Ep|ep)\s*(\d{1,3})\b'),
      RegExp(r'\bE(\d{1,3})\b', caseSensitive: false),
      RegExp(r'\[(\d{1,3})\]'),
    ];

    for (final pattern in patterns) {
      final match = pattern.firstMatch(baseName);
      if (match != null) {
        final parsed = int.tryParse(match.group(1) ?? '');
        if (parsed != null && parsed > 0 && parsed <= 300) {
          return parsed;
        }
      }
    }

    // 兜底：抓取所有 1~3 位数字，取最后一个合理值（过滤分辨率等常见干扰）
    final allNumbers = RegExp(r'(\d{1,4})').allMatches(baseName);
    int? candidate;
    for (final m in allNumbers) {
      final parsed = int.tryParse(m.group(1) ?? '');
      if (parsed == null) continue;
      if (parsed == 264 ||
          parsed == 265 ||
          parsed == 480 ||
          parsed == 720 ||
          parsed == 1080 ||
          parsed == 2160 ||
          parsed == 4) {
        continue;
      }
      if (parsed <= 0 || parsed > 300) continue;
      candidate = parsed;
    }
    return candidate;
  }

  static Future<List<Map<String, dynamic>>?> _fetchAnimeSearchResults(
    String keyword, {
    required String baseUrl,
  }) async {
    final appSecret = await getAppSecret();
    final timestamp =
        (DateTime.now().toUtc().millisecondsSinceEpoch / 1000).round();
    const apiPath = '/api/v2/search/anime';
    final url =
        '$baseUrl$apiPath?keyword=${Uri.encodeComponent(keyword.trim())}';

    final response = await http.get(
      WebRemoteAccessService.proxyUri(Uri.parse(url)),
      headers: {
        'Accept': 'application/json',
        'User-Agent': userAgent,
        'X-AppId': appId,
        'X-Signature': generateSignature(appId, timestamp, apiPath, appSecret),
        'X-Timestamp': '$timestamp',
        if (_token != null) 'Authorization': 'Bearer $_token',
      },
    );

    if (response.statusCode != 200) {
      return null;
    }

    final data = json.decode(response.body);
    if (data is! Map<String, dynamic> || data['success'] == false) return null;
    final animes = data['animes'];
    if (animes is! List) return null;

    return animes
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
  }

  static Future<List<Map<String, dynamic>>> _getBangumiEpisodes(
    int animeId,
  ) async {
    final data = await getBangumiDetails(animeId);

    final dynamic rawEpisodes = (data['bangumi'] is Map<String, dynamic>)
        ? (data['bangumi'] as Map<String, dynamic>)['episodes']
        : data['episodes'];
    if (data['success'] == false || rawEpisodes is! List) {
      throw const FormatException('番剧分集响应格式错误');
    }

    return rawEpisodes.whereType<Map>().map((episode) {
      final map = Map<String, dynamic>.from(episode);
      return {
        'episodeId': map['episodeId'],
        'episodeTitle': map['episodeTitle'],
        'episodeNumber': map['episodeNumber'],
      };
    }).toList();
  }

  static Future<Map<String, dynamic>?> _tryMatchByFileNameFirstResult({
    required String fileName,
    required String fileHash,
    required int fileSize,
  }) async {
    final episodeNumber = _tryExtractEpisodeNumberFromFileName(fileName);
    final extractedTitle = _extractAnimeTitleKeywordFromFileName(fileName);
    final keywordCandidates = <String>[
      MediaFilenameParser.extractAnimeSearchKeyword(
        fileName,
        episodeNumber: episodeNumber,
      ),
      extractedTitle,
      _extractRawBaseNameFromFileName(fileName),
    ].where((e) => e.trim().isNotEmpty).toSet().toList();

    List<Map<String, dynamic>> animes = const [];
    for (final keyword in keywordCandidates) {
      final result = await _searchAnimeByKeyword(keyword);
      if (result == null) throw StateError('番剧搜索暂不可用');
      if (result.isNotEmpty) {
        animes = result;
        break;
      }
    }
    if (animes.isEmpty) return null;

    Map<String, dynamic>? selectedAnime;
    Map<String, dynamic>? selectedEpisode;
    if (episodeNumber == null) {
      final firstAnime = animes.first;
      final animeId = _tryParsePositiveInt(firstAnime['animeId']);
      if (animeId == null) return null;
      final episodes = await _getBangumiEpisodes(animeId);
      final numberedEpisodes = episodes
          .where((ep) => _tryParsePositiveInt(ep['episodeNumber']) != null)
          .toList();
      if (numberedEpisodes.isEmpty) return null;
      selectedAnime = firstAnime;
      selectedEpisode = numberedEpisodes.first;
    } else {
      // 发布组常用跨季度连续编号（如 Medalist 22 = 第二季第 9 话）。
      // 按搜索结果的季度顺序累计扣除正片集数，避免错误回退到第一季第 1 话。
      var remainingEpisode = episodeNumber;
      for (final anime in animes) {
        final candidateAnimeId = _tryParsePositiveInt(anime['animeId']);
        if (candidateAnimeId == null) continue;
        final episodes = await _getBangumiEpisodes(candidateAnimeId);
        final numberedEpisodes = episodes
            .where((ep) => _tryParsePositiveInt(ep['episodeNumber']) != null)
            .toList();
        if (numberedEpisodes.isEmpty) continue;

        final match = numberedEpisodes.cast<Map<String, dynamic>>().firstWhere(
              (ep) =>
                  _tryParsePositiveInt(ep['episodeNumber']) == remainingEpisode,
              orElse: () => <String, dynamic>{},
            );
        if (match.isNotEmpty) {
          selectedAnime = anime;
          selectedEpisode = match;
          break;
        }

        final seasonEpisodeCount = numberedEpisodes
            .map((ep) => _tryParsePositiveInt(ep['episodeNumber']) ?? 0)
            .fold<int>(0, (max, value) => value > max ? value : max);
        if (seasonEpisodeCount <= 0 || remainingEpisode <= seasonEpisodeCount) {
          break;
        }
        remainingEpisode -= seasonEpisodeCount;
      }
    }
    if (selectedAnime == null || selectedEpisode == null) return null;

    final animeId = _tryParsePositiveInt(selectedAnime['animeId']);
    final animeTitle = selectedAnime['animeTitle']?.toString() ?? '';
    final episodeId = _tryParsePositiveInt(selectedEpisode['episodeId']);
    final episodeTitle = selectedEpisode['episodeTitle']?.toString() ?? '';
    if (animeId == null || animeTitle.trim().isEmpty || episodeId == null) {
      return null;
    }

    final match = <String, dynamic>{
      'animeId': animeId,
      'animeTitle': animeTitle,
      'episodeId': episodeId,
      'episodeTitle': episodeTitle,
      'shift': 0,
    };

    return <String, dynamic>{
      'isMatched': true,
      'animeId': animeId,
      'animeTitle': animeTitle,
      'episodeId': episodeId,
      'episodeTitle': episodeTitle,
      'matches': [match],
      'fileHash': fileHash,
      'fileName': fileName,
      'fileSize': fileSize,
      'matchMode': 'fileNameFirstResult',
    };
  }

  static final _commentRequests = DandanplayCommentRequests();

  static Future<Map<String, dynamic>> getDanmaku(
    String episodeId,
    int animeId,
  ) async {
    final scope = await DandanplayCommentScope.current();
    return _commentRequests.get(
      scope.key(episodeId),
      () => _loadDanmaku(episodeId, animeId, scope),
    );
  }

  static Future<Map<String, dynamic>> _loadDanmaku(
    String episodeId,
    int animeId,
    DandanplayCommentScope scope,
  ) async {
    final cached = await DanmakuCacheManager.getDanmakuFromCache(
      episodeId,
      scope: scope,
    );
    if (cached != null) {
      return {'comments': cached, 'fromCache': true, 'count': cached.length};
    }
    try {
      final batch = await _downloadDanmaku(episodeId, animeId, scope);
      final comments = batch.comments;
      unawaited(DanmakuCacheManager.savePrepared(episodeId, batch, scope));
      return {
        'comments': comments,
        'fromCache': false,
        'count': comments.length,
      };
    } on http.DandanplayLoginRequired {
      rethrow;
    } catch (_) {
      // Keep older episodes available for offline playback (#1024).
      final stale = await DanmakuCacheManager.getDanmakuFromCache(
        episodeId,
        scope: scope,
        allowExpired: true,
      );
      if (stale == null) rethrow;
      return {
        'comments': stale,
        'fromCache': true,
        'stale': true,
        'count': stale.length,
      };
    }
  }

  static Future<DandanplayCommentBatch> _downloadDanmaku(
    String episodeId,
    int animeId,
    DandanplayCommentScope scope,
  ) async {
    final appSecret = await getAppSecret();
    final apiPath = '/api/v2/comment/$episodeId';
    final chConvert = scope.convert ? 1 : 0;
    for (var attempt = 1; ; attempt++) {
      // Resolve the official gateway again if failover happened while waiting.
      final server = await getApiBaseUrl();
      if (dandanplayProviderKey(server) != scope.provider) {
        throw StateError('弹幕服务器已更改');
      }
      final uri = WebRemoteAccessService.proxyUri(Uri.parse(
        '$server$apiPath?withRelated=true&chConvert=$chConvert',
      ));
      final timestamp = (DateTime.now().millisecondsSinceEpoch / 1000).round();
      final last = attempt >= _danmakuRequestMaxAttempts;
      try {
        final response = await http.get(uri, headers: {
          'Accept': 'application/json',
          'User-Agent': userAgent,
          'X-AppId': appId,
          'X-Signature': generateSignature(appId, timestamp, apiPath, appSecret),
          'X-Timestamp': '$timestamp',
          ...authorizationHeaders,
        }).timeout(_danmakuRequestTimeout);
        if (response.statusCode == 200) {
          return DandanplayCommentBatch.parse(
            response.bodyBytes,
            cacheAnimeId: animeId,
          );
        }
        const transient = {408, 500, 502, 503, 504};
        if (last || !transient.contains(response.statusCode) ||
            response.headers.containsKey('retry-after')) {
          throw Exception('获取弹幕失败: ${_errorMessage(response)}');
        }
      } catch (error) {
        if (last || !(error is TimeoutException || error is SocketException ||
            error is HttpException || error is http.ClientException)) {
          rethrow;
        }
      }
      await Future<void>.delayed(_danmakuRetryDelay);
    }
  }

  // 获取用户播放历史
  static Future<Map<String, dynamic>> getUserPlayHistory({
    DateTime? fromDate,
    DateTime? toDate,
  }) async {
    if (!_isLoggedIn || _token == null) {
      throw Exception('需要登录才能获取播放历史');
    }

    try {
      final appSecret = await getAppSecret();
      final timestamp =
          (DateTime.now().toUtc().millisecondsSinceEpoch / 1000).round();
      const apiPath = '/api/v2/playhistory';

      // 构建查询参数
      final queryParams = <String, String>{};
      if (fromDate != null) {
        queryParams['fromDate'] = fromDate.toUtc().toIso8601String();
      }
      if (toDate != null) {
        queryParams['toDate'] = toDate.toUtc().toIso8601String();
      }

      final baseUrl = await getAccountApiBaseUrl();
      final uri = Uri.parse(
        '$baseUrl$apiPath${queryParams.isNotEmpty ? '?${Uri(queryParameters: queryParams).query}' : ''}',
      );

      debugPrint('[弹弹play服务] 获取播放历史: $uri');

      final response = await http.get(
        uri,
        headers: {
          'Accept': 'application/json',
          'User-Agent': userAgent,
          'X-AppId': appId,
          'X-Signature': generateSignature(
            appId,
            timestamp,
            apiPath,
            appSecret,
          ),
          'X-Timestamp': '$timestamp',
          'Authorization': 'Bearer $_token',
        },
      ).timeout(
        const Duration(seconds: 10),
        onTimeout: () => throw TimeoutException('获取播放历史超时'),
      );

      debugPrint('[弹弹play服务] 播放历史响应: ${response.statusCode}');

      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (data['success'] == true) {
          return data;
        } else {
          throw Exception(data['errorMessage'] ?? '获取播放历史失败');
        }
      } else {
        final errorMessage = _errorMessage(response);
        throw Exception('获取播放历史失败: $errorMessage');
      }
    } catch (e) {
      debugPrint('[弹弹play服务] 获取播放历史时出错: $e');
      rethrow;
    }
  }

  // 提交播放历史记录
  static Future<Map<String, dynamic>> addPlayHistory({
    required List<int> episodeIdList,
    bool addToFavorite = false,
    int rating = 0,
  }) async {
    if (!_isLoggedIn || _token == null) {
      throw Exception('需要登录才能提交播放历史');
    }

    if (episodeIdList.isEmpty) {
      throw Exception('集数ID列表不能为空');
    }

    if (episodeIdList.length > 100) {
      throw Exception('单次最多只能提交100条播放历史');
    }

    try {
      final appSecret = await getAppSecret();
      final timestamp =
          (DateTime.now().toUtc().millisecondsSinceEpoch / 1000).round();
      const apiPath = '/api/v2/playhistory';

      final requestBody = {
        'episodeIdList': episodeIdList,
        'addToFavorite': addToFavorite,
        'rating': rating,
      };

      debugPrint('[弹弹play服务] 提交播放历史: $episodeIdList');

      final response = await http.post(
        Uri.parse('${await getAccountApiBaseUrl()}$apiPath'),
        headers: {
          'Content-Type': 'application/json',
          'Accept': 'application/json',
          'User-Agent': userAgent,
          'X-AppId': appId,
          'X-Signature': generateSignature(
            appId,
            timestamp,
            apiPath,
            appSecret,
          ),
          'X-Timestamp': '$timestamp',
          'Authorization': 'Bearer $_token',
        },
        body: json.encode(requestBody),
      );

      debugPrint('[弹弹play服务] 提交播放历史响应: ${response.statusCode}');

      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (data['success'] == true) {
          debugPrint('[弹弹play服务] 播放历史提交成功');
          _clearBangumiDetailsCache();
          return data;
        } else {
          throw Exception(data['errorMessage'] ?? '提交播放历史失败');
        }
      } else {
        final errorMessage = _errorMessage(response);
        throw Exception('提交播放历史失败: $errorMessage');
      }
    } catch (e) {
      debugPrint('[弹弹play服务] 提交播放历史时出错: $e');
      rethrow;
    }
  }

  static Duration get _currentBangumiDetailsCacheDuration {
    return _isLoggedIn && _token != null
        ? _authorizedBangumiDetailsCacheDuration
        : _bangumiDetailsCacheDuration;
  }

  static void _clearBangumiDetailsCache([int? animeId]) =>
      _details.clear(animeId);

  static Future<Map<String, dynamic>> getBangumiDetails(
    int bangumiId, {
    bool useCache = true,
  }) async {
    final baseUrl = await getApiBaseUrl();
    return _details.get(
      endpoint: baseUrl,
      id: bangumiId,
      maxAge: _currentBangumiDetailsCacheDuration,
      useCache: useCache,
      load: () => _fetchBangumiDetailsFromApi(bangumiId, baseUrl),
    );
  }

  static Future<Map<String, dynamic>> _fetchBangumiDetailsFromApi(
    int bangumiId,
    String baseUrl,
  ) async {
    try {
      final appSecret = await getAppSecret();
      final timestamp =
          (DateTime.now().toUtc().millisecondsSinceEpoch / 1000).round();
      final apiPath = '/api/v2/bangumi/$bangumiId';

      final headers = {
        'Accept': 'application/json',
        'User-Agent': userAgent,
        'X-AppId': appId,
        'X-Signature': generateSignature(appId, timestamp, apiPath, appSecret),
        'X-Timestamp': '$timestamp',
      };

      // 如果已登录，添加认证头
      if (_isLoggedIn && _token != null) {
        headers['Authorization'] = 'Bearer $_token';
      }

      debugPrint('[弹弹play服务] 获取番剧详情: $bangumiId');

      final response = await http.get(
        Uri.parse('$baseUrl$apiPath'),
        headers: headers,
      );

      debugPrint('[弹弹play服务] 番剧详情响应: ${response.statusCode}');

      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        return data;
      } else {
        final errorMessage = _errorMessage(response);
        throw Exception('获取番剧详情失败: $errorMessage');
      }
    } catch (e) {
      debugPrint('[弹弹play服务] 获取番剧详情时出错: $e');
      rethrow;
    }
  }

  /// 通过 Bangumi.tv subjectId 获取番剧详情
  ///
  /// 调用 /api/v2/bangumi/bgmtv/{bgmtvSubjectId} 接口
  /// 返回包含 animeId、episodes 等信息的完整响应
  static Future<Map<String, dynamic>?> getBangumiByBgmId(
    int bgmtvSubjectId,
  ) async {
    try {
      final appSecret = await getAppSecret();
      final timestamp =
          (DateTime.now().toUtc().millisecondsSinceEpoch / 1000).round();
      final apiPath = '/api/v2/bangumi/bgmtv/$bgmtvSubjectId';

      final headers = {
        'Accept': 'application/json',
        'User-Agent': userAgent,
        'X-AppId': appId,
        'X-Signature': generateSignature(appId, timestamp, apiPath, appSecret),
        'X-Timestamp': '$timestamp',
      };

      if (_isLoggedIn && _token != null) {
        headers['Authorization'] = 'Bearer $_token';
      }

      debugPrint('[弹弹play服务] 通过 bgmid 获取番剧详情: $bgmtvSubjectId');

      final response = await http.get(
        Uri.parse('${await getApiBaseUrl()}$apiPath'),
        headers: headers,
      );

      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (data['success'] == true && data['bangumi'] != null) {
          return data;
        }
      }

      debugPrint('[弹弹play服务] bgmid 匹配失败: HTTP ${response.statusCode}');
      return null;
    } catch (e) {
      debugPrint('[弹弹play服务] 通过 bgmid 获取番剧详情出错: $e');
      return null;
    }
  }

  /// 通过 TMDB ID 获取番剧详情（两步调用）
  ///
  /// 1. /api/v2/search/episodes?tmdbId={tmdbId} → 获取正确的 animeId
  /// 2. /api/v2/bangumi/{animeId} → 获取含 episodeNumber 的剧集列表
  ///
  /// [seasonNumber] 可选，用于多 anime 结果时按季度选择（S1→第1个, S2→第2个）
  /// 返回与 bgmid API 结构一致的 bangumi 数据
  static Future<Map<String, dynamic>?> getBangumiByTmdbId(
    int tmdbId, {
    int? seasonNumber,
  }) async {
    try {
      final appSecret = await getAppSecret();
      final baseUrl = await getApiBaseUrl();

      // 第一步：通过 tmdbId 搜索正确的 animeId
      final timestamp1 =
          (DateTime.now().toUtc().millisecondsSinceEpoch / 1000).round();
      const searchApiPath = '/api/v2/search/episodes';
      final searchQuery = Uri(
        queryParameters: {'tmdbId': tmdbId.toString()},
      ).query;
      final searchUrl = '$baseUrl$searchApiPath?$searchQuery';

      debugPrint('[弹弹play服务] 通过 tmdbId 搜索剧集: $tmdbId');

      final searchResponse = await http.get(
        Uri.parse(searchUrl),
        headers: {
          'Accept': 'application/json',
          'User-Agent': userAgent,
          'X-AppId': appId,
          'X-Signature': generateSignature(
            appId,
            timestamp1,
            searchApiPath,
            appSecret,
          ),
          'X-Timestamp': '$timestamp1',
          if (_isLoggedIn && _token != null) 'Authorization': 'Bearer $_token',
        },
      ).timeout(const Duration(seconds: 10));

      if (searchResponse.statusCode != 200) {
        debugPrint('[弹弹play服务] tmdbId 搜索失败: HTTP ${searchResponse.statusCode}');
        return null;
      }

      final searchData = json.decode(searchResponse.body);
      if (searchData['success'] != true || searchData['animes'] == null) {
        debugPrint('[弹弹play服务] tmdbId 搜索未找到对应番剧');
        return null;
      }

      final animes = searchData['animes'] as List<dynamic>;
      if (animes.isEmpty) {
        debugPrint('[弹弹play服务] tmdbId 搜索结果为空');
        return null;
      }

      final candidates = animes.cast<Map<String, dynamic>>().toList();
      int selectedIndex = 0;
      if (candidates.length > 1) {
        candidates.sort(
          (a, b) => (a['animeId'] as int).compareTo(b['animeId'] as int),
        );
        selectedIndex = seasonNumber != null &&
                seasonNumber >= 1 &&
                seasonNumber <= candidates.length
            ? seasonNumber - 1
            : 0;
        debugPrint(
          '[弹弹play服务] tmdbId 搜索到 ${candidates.length} 个番剧，选择第 ${selectedIndex + 1} 个',
        );
      }

      final animeId = candidates[selectedIndex]['animeId'] as int?;
      if (animeId == null) {
        debugPrint('[弹弹play服务] tmdbId 搜索结果中缺少 animeId');
        return null;
      }

      debugPrint('[弹弹play服务] tmdbId 搜索到 animeId: $animeId');

      // 第二步：通过 animeId 获取完整番剧详情（含 episodeNumber）
      final timestamp2 =
          (DateTime.now().toUtc().millisecondsSinceEpoch / 1000).round();
      final detailApiPath = '/api/v2/bangumi/$animeId';

      final detailResponse = await http.get(
        Uri.parse('$baseUrl$detailApiPath'),
        headers: {
          'Accept': 'application/json',
          'User-Agent': userAgent,
          'X-AppId': appId,
          'X-Signature': generateSignature(
            appId,
            timestamp2,
            detailApiPath,
            appSecret,
          ),
          'X-Timestamp': '$timestamp2',
          if (_isLoggedIn && _token != null) 'Authorization': 'Bearer $_token',
        },
      ).timeout(const Duration(seconds: 10));

      if (detailResponse.statusCode == 200) {
        final data = json.decode(detailResponse.body);
        if (data['success'] == true && data['bangumi'] != null) {
          return data;
        }
      }

      debugPrint(
        '[弹弹play服务] tmdbId 获取番剧详情失败: HTTP ${detailResponse.statusCode}',
      );
      return null;
    } on TimeoutException {
      debugPrint('[弹弹play服务] tmdbId 匹配超时');
      return null;
    } catch (e) {
      debugPrint('[弹弹play服务] 通过 tmdbId 获取番剧详情出错: $e');
      return null;
    }
  }

  // 获取用户对特定剧集的观看状态
  static Future<Map<int, bool>> getEpisodesWatchStatus(
    List<int> episodeIds,
  ) async {
    final Map<int, bool> watchStatus = {};

    // 如果未登录，返回空状态
    if (!_isLoggedIn || _token == null) {
      debugPrint('[弹弹play服务] 未登录，无法获取观看状态');
      for (final episodeId in episodeIds) {
        watchStatus[episodeId] = false;
      }
      return watchStatus;
    }

    try {
      // 获取用户播放历史
      final historyData = await getUserPlayHistory();

      if (historyData['success'] == true &&
          historyData['playHistoryAnimes'] != null) {
        final List<dynamic> animes = historyData['playHistoryAnimes'];

        // 遍历所有动画的观看历史
        for (final anime in animes) {
          if (anime['episodes'] != null) {
            final List<dynamic> episodes = anime['episodes'];

            // 检查每个剧集的观看状态
            for (final episode in episodes) {
              final episodeId = episode['episodeId'] as int?;
              final lastWatched = episode['lastWatched'] as String?;

              if (episodeId != null && episodeIds.contains(episodeId)) {
                // 如果有lastWatched时间，说明已看过
                watchStatus[episodeId] =
                    lastWatched != null && lastWatched.isNotEmpty;
              }
            }
          }
        }
      }

      // 确保所有请求的episodeId都有状态
      for (final episodeId in episodeIds) {
        watchStatus.putIfAbsent(episodeId, () => false);
      }

      debugPrint('[弹弹play服务] 获取观看状态完成: ${watchStatus.length}个剧集');
      return watchStatus;
    } catch (e) {
      debugPrint('[弹弹play服务] 获取观看状态失败: $e');
      // 出错时返回默认状态（未看）
      for (final episodeId in episodeIds) {
        watchStatus[episodeId] = false;
      }
      return watchStatus;
    }
  }

  // 获取用户收藏列表
  static Future<Map<String, dynamic>> getUserFavorites({
    bool onlyOnAir = false,
  }) async {
    if (!_isLoggedIn || _token == null) {
      throw Exception('需要登录才能获取收藏列表');
    }

    try {
      final appSecret = await getAppSecret();
      final timestamp =
          (DateTime.now().toUtc().millisecondsSinceEpoch / 1000).round();
      const apiPath = '/api/v2/favorite';

      final queryParams = <String, String>{};
      if (onlyOnAir) {
        queryParams['onlyOnAir'] = 'true';
      }

      final baseUrl = await getAccountApiBaseUrl();
      final uri = Uri.parse(
        '$baseUrl$apiPath${queryParams.isNotEmpty ? '?${Uri(queryParameters: queryParams).query}' : ''}',
      );

      debugPrint('[弹弹play服务] 获取用户收藏列表: $uri');

      final response = await http.get(
        uri,
        headers: {
          'Accept': 'application/json',
          'User-Agent': userAgent,
          'X-AppId': appId,
          'X-Signature': generateSignature(
            appId,
            timestamp,
            apiPath,
            appSecret,
          ),
          'X-Timestamp': '$timestamp',
          'Authorization': 'Bearer $_token',
        },
      ).timeout(
        const Duration(seconds: 10),
        onTimeout: () => throw TimeoutException('获取收藏列表超时'),
      );

      debugPrint('[弹弹play服务] 收藏列表响应: ${response.statusCode}');

      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (data['success'] == true) {
          return data;
        } else {
          throw Exception(data['errorMessage'] ?? '获取收藏列表失败');
        }
      } else {
        final errorMessage = _errorMessage(response);
        throw Exception('获取收藏列表失败: $errorMessage');
      }
    } catch (e) {
      debugPrint('[弹弹play服务] 获取收藏列表时出错: $e');
      rethrow;
    }
  }

  // 添加收藏
  static Future<Map<String, dynamic>> addFavorite({
    required int animeId,
    String? favoriteStatus, // 'favorited', 'finished', 'abandoned'
    int rating = 0, // 1-10分，0代表不修改
    String? comment,
  }) async {
    if (!_isLoggedIn || _token == null) {
      throw Exception('需要登录才能添加收藏');
    }

    try {
      final appSecret = await getAppSecret();
      final timestamp =
          (DateTime.now().toUtc().millisecondsSinceEpoch / 1000).round();
      const apiPath = '/api/v2/favorite';

      final requestBody = {
        'animeId': animeId,
        if (favoriteStatus != null) 'favoriteStatus': favoriteStatus,
        'rating': rating,
        if (comment != null) 'comment': comment,
      };

      debugPrint('[弹弹play服务] 添加收藏: animeId=$animeId, status=$favoriteStatus');

      final response = await http.post(
        Uri.parse('${await getAccountApiBaseUrl()}$apiPath'),
        headers: {
          'Content-Type': 'application/json',
          'Accept': 'application/json',
          'User-Agent': userAgent,
          'X-AppId': appId,
          'X-Signature': generateSignature(
            appId,
            timestamp,
            apiPath,
            appSecret,
          ),
          'X-Timestamp': '$timestamp',
          'Authorization': 'Bearer $_token',
        },
        body: json.encode(requestBody),
      );

      debugPrint('[弹弹play服务] 添加收藏响应: ${response.statusCode}');

      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (data['success'] == true) {
          debugPrint('[弹弹play服务] 收藏添加成功');
          _clearBangumiDetailsCache(animeId);
          return data;
        } else {
          throw Exception(data['errorMessage'] ?? '添加收藏失败');
        }
      } else {
        final errorMessage = _errorMessage(response);
        throw Exception('添加收藏失败: $errorMessage');
      }
    } catch (e) {
      debugPrint('[弹弹play服务] 添加收藏时出错: $e');
      rethrow;
    }
  }

  // 取消收藏
  static Future<Map<String, dynamic>> removeFavorite(int animeId) async {
    if (!_isLoggedIn || _token == null) {
      throw Exception('需要登录才能取消收藏');
    }

    try {
      final appSecret = await getAppSecret();
      final timestamp =
          (DateTime.now().toUtc().millisecondsSinceEpoch / 1000).round();
      final apiPath = '/api/v2/favorite/$animeId';

      debugPrint('[弹弹play服务] 取消收藏: animeId=$animeId');

      final response = await http.delete(
        Uri.parse('${await getAccountApiBaseUrl()}$apiPath'),
        headers: {
          'Accept': 'application/json',
          'User-Agent': userAgent,
          'X-AppId': appId,
          'X-Signature': generateSignature(
            appId,
            timestamp,
            apiPath,
            appSecret,
          ),
          'X-Timestamp': '$timestamp',
          'Authorization': 'Bearer $_token',
        },
      );

      debugPrint('[弹弹play服务] 取消收藏响应: ${response.statusCode}');

      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (data['success'] == true) {
          debugPrint('[弹弹play服务] 收藏取消成功');
          _clearBangumiDetailsCache(animeId);
          return data;
        } else {
          throw Exception(data['errorMessage'] ?? '取消收藏失败');
        }
      } else {
        final errorMessage = _errorMessage(response);
        throw Exception('取消收藏失败: $errorMessage');
      }
    } catch (e) {
      debugPrint('[弹弹play服务] 取消收藏时出错: $e');
      rethrow;
    }
  }

  // 检查动画是否已收藏
  static Future<bool> isAnimeFavorited(int animeId) async {
    if (!_isLoggedIn || _token == null) {
      return false; // 未登录时返回false
    }

    try {
      final favoritesData = await getUserFavorites();

      if (favoritesData['success'] == true &&
          favoritesData['favorites'] != null) {
        final List<dynamic> favorites = favoritesData['favorites'];

        // 检查列表中是否包含指定的animeId
        for (final favorite in favorites) {
          if (favorite['animeId'] == animeId) {
            return true;
          }
        }
      }

      return false;
    } catch (e) {
      debugPrint('[弹弹play服务] 检查收藏状态失败: $e');
      return false; // 出错时返回false
    }
  }

  // 获取用户对番剧的评分
  static Future<int> getUserRatingForAnime(int animeId) async {
    if (!_isLoggedIn || _token == null) {
      return 0; // 未登录时返回0
    }

    try {
      final bangumiDetails = await getBangumiDetails(animeId);

      if (bangumiDetails['success'] == true &&
          bangumiDetails['bangumi'] != null) {
        final bangumi = bangumiDetails['bangumi'];
        return bangumi['userRating'] as int? ?? 0;
      }

      return 0;
    } catch (e) {
      debugPrint('[弹弹play服务] 获取用户评分失败: $e');
      return 0; // 出错时返回0
    }
  }

  // 提交用户评分（不影响收藏状态）
  static Future<Map<String, dynamic>> submitUserRating({
    required int animeId,
    required int rating, // 1-10分
  }) async {
    if (!_isLoggedIn || _token == null) {
      throw Exception('需要登录才能评分');
    }

    if (rating < 1 || rating > 10) {
      throw Exception('评分必须在1-10分之间');
    }

    try {
      // 使用addFavorite接口提交评分，但不修改收藏状态
      return await addFavorite(
        animeId: animeId,
        rating: rating,
        // 不传favoriteStatus参数，这样不会影响现有的收藏状态
      );
    } catch (e) {
      debugPrint('[弹弹play服务] 提交用户评分失败: $e');
      rethrow;
    }
  }

  // 发送弹幕
  static Future<Map<String, dynamic>> sendDanmaku({
    required int episodeId,
    required double time,
    required int mode,
    required int color,
    required String comment,
  }) async {
    if (!_isLoggedIn || _token == null) {
      throw Exception('需要登录才能发送弹幕');
    }

    try {
      final appSecret = await getAppSecret();
      final timestamp =
          (DateTime.now().toUtc().millisecondsSinceEpoch / 1000).round();
      final apiPath = '/api/v2/comment/$episodeId';

      final requestBody = {
        'time': time,
        'mode': mode,
        'color': color,
        'comment': comment,
      };

      debugPrint('[弹弹play服务] 发送弹幕到: $episodeId');

      final response = await http.post(
        Uri.parse('${await getApiBaseUrl()}$apiPath'),
        headers: {
          'Content-Type': 'application/json',
          'Accept': 'application/json',
          'User-Agent': userAgent,
          'X-AppId': appId,
          'X-Signature': generateSignature(
            appId,
            timestamp,
            apiPath,
            appSecret,
          ),
          'X-Timestamp': '$timestamp',
          'Authorization': 'Bearer $_token',
        },
        body: json.encode(requestBody),
      );

      debugPrint('[弹弹play服务] 发送弹幕响应: ${response.statusCode}');

      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (data['success'] == true) {
          debugPrint('[弹弹play服务] 弹幕发送成功: cid=${data['cid']}');

          // 将发送的弹幕格式化为与getDanmaku一致的格式
          final r = (color >> 16) & 0xFF;
          final g = (color >> 8) & 0xFF;
          final b = color & 0xFF;
          final colorValue = 'rgb($r,$g,$b)';

          final formattedDanmaku = {
            'time': time,
            'content': comment,
            'type': DanmakuMode.fromCode(mode).typeName,
            'color': colorValue,
            'isMe': true,
          };

          return {'success': true, 'danmaku': formattedDanmaku};
        } else {
          throw Exception(data['errorMessage'] ?? '发送弹幕失败');
        }
      } else {
        final errorMessage = _errorMessage(response);
        throw Exception('发送弹幕失败: $errorMessage');
      }
    } catch (e) {
      debugPrint('[弹弹play服务] 发送弹幕时出错: $e');
      rethrow;
    }
  }

  // 获取WebToken（用于账号注销等特殊场景）
  static Future<Map<String, dynamic>> getWebToken({
    required String business,
  }) async {
    if (!_isLoggedIn || _token == null) {
      throw Exception('需要登录才能获取WebToken');
    }

    try {
      debugPrint('[弹弹play服务] 获取WebToken /api/v2/oauth/webToken');

      final appSecret = await getAppSecret();
      final timestamp =
          (DateTime.now().toUtc().millisecondsSinceEpoch / 1000).round();
      const apiPath = '/api/v2/oauth/webToken';

      final response = await http.get(
        Uri.parse('${await getAccountApiBaseUrl()}$apiPath?business=$business'),
        headers: {
          'Accept': 'application/json',
          'User-Agent': userAgent,
          'X-AppId': appId,
          'X-Signature': generateSignature(
            appId,
            timestamp,
            apiPath,
            appSecret,
          ),
          'X-Timestamp': '$timestamp',
          'Authorization': 'Bearer $_token',
        },
      );

      debugPrint('[弹弹play服务] 获取WebToken响应: ${response.statusCode}');

      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        debugPrint('[弹弹play服务] WebToken获取成功');
        return data;
      } else {
        final errorMessage =
            response.headers['x-error-message'] ?? '获取WebToken失败';
        throw Exception('获取WebToken失败: $errorMessage');
      }
    } catch (e) {
      debugPrint('[弹弹play服务] 获取WebToken时出错: ${e.runtimeType}');
      rethrow;
    }
  }

  static void _loadLinkedBangumiFromPrefs(SharedPreferences prefs) {
    _linkedBangumiAccount = null;
    _loginTimestamp = prefs.getInt(_loginTimestampKey);
    final raw = prefs.getString(_linkedBangumiAccountKey);
    if (raw == null || raw.isEmpty) return;

    try {
      final decoded = json.decode(raw);
      if (decoded is Map<String, dynamic>) {
        _linkedBangumiAccount = Map<String, dynamic>.from(decoded);
      }
    } catch (_) {
      _linkedBangumiAccount = null;
    }
  }

  static Future<void> _saveLinkedBangumiAccount(
    Map<String, dynamic>? account, {
    int? loginTimestamp,
  }) async {
    _linkedBangumiAccount =
        account == null ? null : Map<String, dynamic>.from(account);
    _loginTimestamp = loginTimestamp;

    final prefs = await SharedPreferences.getInstance();
    if (_linkedBangumiAccount == null) {
      await prefs.remove(_linkedBangumiAccountKey);
    } else {
      await prefs.setString(
        _linkedBangumiAccountKey,
        json.encode(_linkedBangumiAccount),
      );
    }

    if (_loginTimestamp == null) {
      await prefs.remove(_loginTimestampKey);
    } else {
      await prefs.setInt(_loginTimestampKey, _loginTimestamp!);
    }
  }

  static Map<String, dynamic>? _extractLinkedBangumiAccount(
    Map<String, dynamic> data,
  ) {
    final linkedAccounts = data['linkedAccounts'];
    if (linkedAccounts is Map) {
      final bangumi = linkedAccounts['bangumi'];
      if (bangumi is Map) {
        return Map<String, dynamic>.from(bangumi);
      }
    }
    return null;
  }

  static int? _parseLoginTimestamp(dynamic value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value);
    return null;
  }

  // 开启账号注销流程
  static Future<String> startDeleteAccountProcess() async {
    if (!_isLoggedIn || _token == null) {
      throw Exception('需要登录才能注销账号');
    }

    try {
      debugPrint('[弹弹play服务] 开始账号注销流程');

      // 1. 获取用于账号注销的WebToken
      final webTokenData = await getWebToken(business: 'deleteAccount');

      // 检查数据结构和webToken字段
      final webToken = webTokenData['webToken'];

      if (webToken == null || webToken.toString().isEmpty) {
        debugPrint('[弹弹play服务] WebToken为空');
        throw Exception('获取账号注销WebToken失败：响应中没有webToken字段');
      }

      // 2. 构建注销页面URL
      final deleteAccountUrl =
          '${await getAccountApiBaseUrl()}/api/v2/oauth/deleteAccount?webToken=$webToken';


      return deleteAccountUrl;
    } catch (e) {
      debugPrint('[弹弹play服务] 启动账号注销流程时出错: ${e.runtimeType}');
      rethrow;
    }
  }

  // 打开Bangumi绑定管理页（播放历史同步开关/解绑）
  static Future<String> startBangumiManageProcess() async {
    if (!_isLoggedIn || _token == null) {
      throw Exception('需要登录才能管理Bangumi绑定');
    }

    try {
      debugPrint('[弹弹play服务] 开始打开Bangumi绑定管理页');

      // Bangumi管理页要求使用 oauth_bangumi 业务标识获取WebToken
      final webTokenData = await getWebToken(business: 'oauth_bangumi');
      final webToken = webTokenData['webToken']?.toString();

      if (webToken == null || webToken.isEmpty) {
        debugPrint('[弹弹play服务] Bangumi管理页WebToken为空');
        throw Exception('获取Bangumi管理页WebToken失败：响应中没有webToken字段');
      }

      final manageUri = Uri.parse(
        '${await getAccountApiBaseUrl()}/api/v2/oauthprovider/bangumi/manage',
      ).replace(queryParameters: {'webToken': webToken});
      final manageUrl = manageUri.toString();
      return manageUrl;
    } catch (e) {
      debugPrint('[弹弹play服务] 打开Bangumi管理页流程出错: ${e.runtimeType}');
      rethrow;
    }
  }

  // 完成账号注销后的清理工作
  static Future<void> completeAccountDeletion() async {
    debugPrint('[弹弹play服务] 执行账号注销后的清理工作');

    try {
      // 清除本地登录信息
      await clearLoginInfo();

      // 清除弹幕缓存
      await DanmakuCacheManager.clearExpiredCache();

      debugPrint('[弹弹play服务] 账号注销清理完成');
    } catch (e) {
      debugPrint('[弹弹play服务] 账号注销清理时出错: $e');
      // 即使清理出错，也不抛出异常，因为主要的注销操作已经完成
    }
  }
}

enum _RenewOutcome { renewed, refused, unavailable }
