import 'dart:async';
import 'dart:convert';
import 'dart:collection';
import 'package:flutter/material.dart';
import 'package:nipaplay/services/dandanplay_http_client.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:nipaplay/models/bangumi_model.dart';
import 'package:nipaplay/next/state/calendar_material.dart';
import 'package:nipaplay/services/quarterly_review_cache.dart';
import './dandanplay_service.dart';
import 'package:nipaplay/services/web_remote_access_service.dart';
import 'package:nipaplay/utils/chinese_converter.dart';

class BangumiService {
  static final BangumiService instance = BangumiService._();
  static const String _basePath = '/api/v2';

  static const String _detailsCacheKeyPrefix = 'bangumi_detail_';
  static const String backupAnimeDetailKeyPrefix = 'animeDetail:';
  static const String _customBackgroundKeyPrefix = 'bangumi_custom_background_';
  static const Duration _defaultCacheDuration = Duration(hours: 3);
  static const int _oldAnimeThreshold = 18343; // 和弹幕缓存使用相同的判断标准
  static const Duration _oldAnimeCacheDuration = Duration(days: 7);
  static const Duration _newAnimeCacheDuration =
      Duration(hours: 6); // 新番缓存时间可以比弹幕长一些
  static const int _maxConcurrentRequests = 3;

  // 同时只有两种筛选模式和两种中文书写形式。旧缓存没有记录筛选条件，
  // 不能推断它属于哪一种模式。
  static String _calendarKey(bool filtered, bool traditional) =>
      'dandanplay_shin_cache_${filtered ? 'filtered' : 'all'}_${traditional ? 'zh_Hant' : 'zh'}';

  final _calendars = <String, _CalendarCache>{};
  final _calendarRequests = <String, Future<List<BangumiAnime>>>{};
  final LinkedHashMap<int, BangumiAnime> _detailsCache = LinkedHashMap();
  static const int _maxHotDetails = 100;
  final Map<(int, bool), Future<BangumiAnime>> _detailRequests = {};
  final Map<int, DateTime> _tagRefreshAttempts = {};
  final Map<int, Object> _pendingDetailEdits = {};
  Future<BangumiAnime> Function(BangumiAnime)? metadataView;

  final _calendarChanged = StreamController<void>.broadcast(sync: true);

  /// Told when the calendar or an anime's details held here changed.
  Stream<void> get calendarChanges => _calendarChanged.stream;
  void _calendarMoved() => _calendarChanged.add(null);

  void _rememberDetail(int id, BangumiAnime anime, DateTime time) {
    final previous = _detailsCache.remove(id);
    _detailsCache[id] = anime;
    _detailsCacheTime[id] = time;
    while (_detailsCache.length > _maxHotDetails) {
      final oldest = _detailsCache.keys.first;
      _detailsCache.remove(oldest);
      _detailsCacheTime.remove(oldest);
    }
    // A cache hit only updates recency. Nothing changed in the calendar.
    if (!identical(previous, anime)) _calendarMoved();
  }

  void _refreshMissingTags(int id) {
    if (id < 0) return;
    final lastAttempt = _tagRefreshAttempts[id];
    if (lastAttempt != null &&
        DateTime.now().difference(lastAttempt) < const Duration(hours: 6))
      return;
    _tagRefreshAttempts[id] = DateTime.now();
    if (_tagRefreshAttempts.length > 1000)
      _tagRefreshAttempts.remove(_tagRefreshAttempts.keys.first);
    unawaited(_refreshDetailQuietly(id));
  }

  Future<void> _refreshDetailQuietly(int id) async {
    try {
      await getAnimeDetails(id, forceRefresh: true);
    } catch (error) {
      debugPrint('详情标签更新失败: $error');
    }
  }

  final Map<int, DateTime> _detailsCacheTime = {};
  bool _isInitialized = false;
  late http.Client _client;
  final _calendarWaiters = Queue<Completer<void>>();
  final _detailWaiters = Queue<Completer<void>>();
  int _activeRequests = 0;

  @visibleForTesting
  BangumiService.forTesting(http.Client client) : _client = client;

  BangumiService._() {
    _client = http.DandanplayHttpClient();
  }

  // 根据番剧ID获取缓存时间
  Duration _getCacheDurationForAnime(int animeId) {
    return animeId < _oldAnimeThreshold
        ? _oldAnimeCacheDuration
        : _newAnimeCacheDuration;
  }

  // 检查缓存是否有效
  bool _isCacheValid(int animeId, DateTime cacheTime) {
    final cacheDuration = _getCacheDurationForAnime(animeId);
    return DateTime.now().difference(cacheTime) < cacheDuration;
  }

  Future<void> initialize() async {
    if (_isInitialized) return;
    _isInitialized = true;
    // Individual details are decoded on demand by _loadDetailFromCache.
  }

  BangumiAnime? getAnimeDetailsFromMemory(int animeId) {
    if (_detailsCache.containsKey(animeId)) {
      // 即使缓存过期也返回数据，优先保证显示
      return _detailsCache[animeId];
    }
    return null;
  }

  /// The calendar and its episode dates already fetched by discovery, as
  /// stored: nothing is parsed here (see [CalendarMaterial]).
  Future<CalendarMaterial> calendarMaterial() async {
    final prefs = await SharedPreferences.getInstance();
    final key = _calendarKey(
      prefs.getBool('global_filter_adult_content') ?? true,
      await ChineseConverter.isTraditionalChineseEnvironment(null),
    );
    final raw = prefs.getString(key);
    if (raw == null) return CalendarMaterial();

    final cached = _calendars[key];
    final memory = <BangumiAnime>[];
    final saved = <int, String>{};
    // A hot calendar already knows which details matter. A cold calendar stays
    // encoded on this isolate and is decoded by the library worker.
    final ids = cached != null && cached.raw == raw
        ? cached.animes.map((anime) => anime.id)
        : prefs
            .getKeys()
            .where((key) => key.startsWith(_detailsCacheKeyPrefix))
            .map((key) =>
                int.tryParse(key.substring(_detailsCacheKeyPrefix.length)))
            .whereType<int>()
            .followedBy(_detailsCache.keys);
    for (final id in ids.toSet()) {
      final detail = _detailsCache[id];
      if (detail != null) {
        memory.add(detail);
      } else {
        final text = prefs.getString('$_detailsCacheKeyPrefix$id');
        if (text != null) saved[id] = text;
      }
    }
    return CalendarMaterial(cache: raw, saved: saved, memory: memory);
  }

  String _customBackgroundKey(int animeId) =>
      '$_customBackgroundKeyPrefix$animeId';

  Future<void> _persistCustomBackground(BangumiAnime anime) async {
    final url = anime.backgroundImageUrl?.trim();
    if (url?.isNotEmpty != true) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_customBackgroundKey(anime.id), url!);
  }

  Future<BangumiAnime> _mergeCustomBackground(BangumiAnime anime) async {
    final prefs = await SharedPreferences.getInstance();
    final url = prefs.getString(_customBackgroundKey(anime.id))?.trim();
    if (url?.isNotEmpty != true) return anime;
    return anime.copyWith(backgroundImageUrl: url);
  }

  Future<void> loadData() async {
    await getCalendar();
  }

  Future<http.Response> _makeRequest(String url,
      {bool calendar = false}) async {
    if (_activeRequests < _maxConcurrentRequests) {
      _activeRequests++;
    } else {
      final slot = Completer<void>();
      (calendar ? _calendarWaiters : _detailWaiters).addLast(slot);
      await slot.future;
    }
    try {
      return await _executeRequest(Uri.parse(url));
    } finally {
      // 请求结束后把这一个空位交给下一个等待者，无需等待其他慢请求。
      final waiting =
          _calendarWaiters.isNotEmpty ? _calendarWaiters : _detailWaiters;
      if (waiting.isEmpty) {
        _activeRequests--;
      } else {
        waiting.removeFirst().complete();
      }
    }
  }

  Future<http.Response> _executeRequest(Uri uri) async {
    const maxAttempts = 3;
    for (var attempt = 1;; attempt++) {
      try {
        const String appId = DandanplayService.appId;
        final String appSecret = await DandanplayService.getAppSecret();
        final int timestamp =
            (DateTime.now().toUtc().millisecondsSinceEpoch / 1000).round();

        final String apiPath = uri.path;

        final String signature = DandanplayService.generateSignature(
            appId, timestamp, apiPath, appSecret);

        final response = await _client.get(
          WebRemoteAccessService.proxyUri(uri),
          headers: {
            'Accept': 'application/json',
            'User-Agent': 'NipaPlay/1.0',
            'X-AppId': appId,
            'X-Timestamp': timestamp.toString(),
            'X-Signature': signature,
          },
        ).timeout(Duration(seconds: 15 + (attempt - 1) * 5), onTimeout: () {
          throw TimeoutException('请求超时');
        });

        if (response.statusCode == 200 || response.statusCode == 404) {
          return response;
        }
        throw Exception('HTTP请求失败: ${response.statusCode}');
      } on http.DandanplayLoginRequired {
        rethrow;
      } catch (e) {
        if (attempt >= maxAttempts) {
          throw Exception('请求失败，已达到最大重试次数: $e');
        }
        await Future<void>.delayed(Duration(seconds: attempt * 2));
      }
    }
  }

  Future<List<BangumiAnime>> getCalendar({
    bool forceRefresh = false,
    bool filterAdultContent = true,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final traditional =
        await ChineseConverter.isTraditionalChineseEnvironment(null);
    final key = _calendarKey(filterAdultContent, traditional);
    final cached = _readCalendar(prefs, key);
    if (!forceRefresh && cached != null && cached.isFresh) {
      return List.of(cached.animes);
    }

    final request = _calendarRequests[key] ??= _fetchCalendar(
      prefs,
      key,
      filterAdultContent: filterAdultContent,
      traditional: traditional,
    );
    try {
      // 调用方会对列表排序、筛选，分别返回浅拷贝，避免互相改变结果。
      return List.of(await request);
    } catch (_) {
      if (cached == null || cached.animes.isEmpty) rethrow;
      return List.of(cached.animes);
    } finally {
      if (identical(_calendarRequests[key], request)) {
        _calendarRequests.remove(key);
      }
    }
  }

  Future<List<BangumiAnime>> _fetchCalendar(
    SharedPreferences prefs,
    String key, {
    required bool filterAdultContent,
    required bool traditional,
  }) async {
    final baseUrl = await DandanplayService.getApiBaseUrl();
    final response = await _makeRequest(
      '$baseUrl$_basePath/bangumi/shin?filterAdultContent=$filterAdultContent',
      calendar: true,
    );
    if (response.statusCode != 200) {
      throw Exception('新番日历请求失败: ${response.statusCode}');
    }
    final decoded = json.decode(utf8.decode(response.bodyBytes)) as Map;
    final data = decoded['bangumiList'];
    if (decoded['success'] != true || data is! List) {
      throw Exception(
          'Failed to load shin bangumi from API: ${decoded['errorMessage'] ?? 'Unknown API error'}');
    }
    final animes = <BangumiAnime>[];
    for (final row in data.whereType<Map<String, dynamic>>()) {
      try {
        final anime = BangumiAnime.fromDandanplayIntro(row);
        if (filterAdultContent && anime.isNSFW == true) continue;
        animes.add(traditional
            ? await ChineseConverter.convertAnime(anime, isTraditional: true)
            : anime);
      } catch (_) {
        // Ignore an individual malformed row without discarding the calendar.
      }
    }

    final now = DateTime.now().millisecondsSinceEpoch;
    try {
      final raw = jsonEncode({
        'timestamp': now,
        'animes': animes.map((anime) => anime.toJson()).toList(),
      });
      _calendars[key] = _CalendarCache(raw, now, animes);
      await prefs.setString(key, raw);
      _calendarMoved();
    } catch (error) {
      debugPrint('新番日历缓存写入失败: $error');
    }
    return animes;
  }

  _CalendarCache? _readCalendar(SharedPreferences prefs, String key) {
    try {
      final raw = prefs.getString(key);
      if (raw == null) return null;
      final memory = _calendars[key];
      if (memory != null && memory.raw == raw) return memory;
      final data = jsonDecode(raw) as Map;
      final rows = data['animes'] as List;
      final animes = rows
          .map((row) => BangumiAnime.fromJson(row as Map<String, dynamic>))
          .toList();
      return _calendars[key] =
          _CalendarCache(raw, data['timestamp'] as int, animes);
    } catch (_) {
      return null;
    }
  }

  Future<BangumiAnime> getAnimeDetails(int animeId,
      {bool forceRefresh = false}) async {
    final key = (animeId, forceRefresh);
    final pending = _detailRequests[key] ??=
        _getAnimeDetails(animeId, forceRefresh: forceRefresh);
    try {
      final anime = await pending;
      return metadataView == null ? anime : await metadataView!(anime);
    } finally {
      if (identical(_detailRequests[key], pending)) _detailRequests.remove(key);
    }
  }

  Future<BangumiAnime> _getAnimeDetails(int animeId,
      {required bool forceRefresh}) async {
    // 检查是否需要繁体中文
    final isTraditional =
        await ChineseConverter.isTraditionalChineseEnvironment(null);
    final expectedLanguage = isTraditional ? 'zh_Hant' : 'zh';

    final diskCachedDetail = _detailsCache[animeId] ??
        await _loadDetailFromCache(animeId, allowExpired: true);
    if (diskCachedDetail != null) {
      final cacheTime =
          _detailsCacheTime[animeId] ?? DateTime.fromMillisecondsSinceEpoch(0);
      _rememberDetail(animeId, diskCachedDetail, cacheTime);
      if (animeId < 0 ||
          (!forceRefresh &&
              _isCacheValid(animeId, cacheTime) &&
              diskCachedDetail.language == expectedLanguage)) {
        if (!forceRefresh && (diskCachedDetail.tags?.isEmpty ?? true))
          _refreshMissingTags(animeId);
        return diskCachedDetail;
      }
    }

    // 对于自定义媒体信息（animeId为负数），尝试从本地数据生成
    if (animeId < 0) {
      // 这里可以从WatchHistoryProvider获取相关数据生成BangumiAnime
      // 暂时返回一个基本的BangumiAnime对象
      final anime = BangumiAnime(
        id: animeId,
        name: '自定义媒体',
        nameCn: '自定义媒体',
        imageUrl: '',
        summary: '自定义媒体信息',
        bangumiUrl: '',
        airDate: DateTime.now().toIso8601String(),
        airWeekday: null,
        isOnAir: false,
        totalEpisodes: 0,
        rating: 0.0,
        ratingDetails: {},
        tags: [],
        metadata: [],
        typeDescription: '自定义',
        isNSFW: false,
        platform: '',
        isFavorited: false,
        titles: [],
        searchKeyword: '',
        language: expectedLanguage,
        episodeList: [],
      );

      // 保存到缓存
      _rememberDetail(animeId, anime, DateTime.now());
      _saveDetailToCache(animeId, anime);

      return anime;
    }

    final editToken = Object();
    _pendingDetailEdits[animeId] = editToken;
    // 从API获取
    try {
      final baseUrl = await DandanplayService.getApiBaseUrl();
      final detailUrl = '$baseUrl$_basePath/bangumi/$animeId';
      //debugPrint('[番剧服务] 从API获取番剧 $animeId 的详情: $detailUrl');
      final response = await _makeRequest(detailUrl);

      if (response.statusCode == 200) {
        final Map<String, dynamic> decodedResponse =
            json.decode(utf8.decode(response.bodyBytes));
        if (decodedResponse['success'] == true &&
            decodedResponse['bangumi'] != null) {
          var anime = BangumiAnime.fromDandanplayDetail(
              decodedResponse['bangumi'] as Map<String, dynamic>);

          // 验证获取的数据是否包含标签
          if (anime.tags != null && anime.tags!.isNotEmpty) {
            //debugPrint('[番剧服务] API获取的番剧 $animeId 包含 ${anime.tags!.length} 个标签');
          } else {
            //debugPrint('[番剧服务] 警告：API获取的番剧 $animeId 没有标签信息');
          }

          // 转换为繁体中文（如果需要）
          anime = await ChineseConverter.convertAnime(anime,
              isTraditional: isTraditional);
          // 用户背景是本地元数据，API 刷新不能覆盖它。
          anime = await _mergeCustomBackground(anime);

          if (!identical(_pendingDetailEdits[animeId], editToken)) {
            return _detailsCache[animeId] ??
                await _loadDetailFromCache(animeId, allowExpired: true) ??
                anime;
          }
          // 更新内存缓存
          _rememberDetail(animeId, anime, DateTime.now());

          // 异步保存到磁盘缓存
          _saveDetailToCache(animeId, anime).then((_) {
            //debugPrint('[番剧服务] 番剧 $animeId 详情已异步保存到磁盘缓存');
          });

          return anime;
        } else {
          //debugPrint('[番剧服务] 详情API请求成功但响应格式无效: ${decodedResponse['errorMessage']}');
          throw Exception(
              '获取番剧详情失败: ${decodedResponse['errorMessage'] ?? '未知API错误'}');
        }
      } else if (response.statusCode == 404) {
        //debugPrint('[番剧服务] 番剧 $animeId 未找到 (404)');
        throw Exception('未找到该番剧: $animeId');
      } else {
        //debugPrint('[番剧服务] 获取番剧 $animeId 详情失败: HTTP ${response.statusCode}');
        throw Exception('获取番剧 $animeId 详情失败: ${response.statusCode}');
      }
    } catch (e) {
      // A failed refresh must not destroy usable cached content.
      if (diskCachedDetail != null) return diskCachedDetail;
      rethrow;
    } finally {
      if (identical(_pendingDetailEdits[animeId], editToken))
        _pendingDetailEdits.remove(animeId);
    }
  }

  // 清理过期的番剧详情缓存
  Future<void> cleanExpiredDetailCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final keys = prefs.getKeys();
      final detailsKeys =
          keys.where((key) => key.startsWith(_detailsCacheKeyPrefix)).toList();
      final now = DateTime.now().millisecondsSinceEpoch;

      for (var key in detailsKeys) {
        try {
          final String? cachedString = prefs.getString(key);
          if (cachedString != null) {
            final data = json.decode(cachedString);
            final timestamp = data['timestamp'] as int;
            final animeId =
                int.parse(key.substring(_detailsCacheKeyPrefix.length));

            // 跳过自定义媒体信息（animeId为负数）
            if (animeId < 0) {
              continue;
            }

            final cacheDuration = _getCacheDurationForAnime(animeId);

            // 检查是否过期
            if (now - timestamp > cacheDuration.inMilliseconds) {
              final raw = data['animeDetail'];
              final anime = raw is Map
                  ? BangumiAnime.fromJson(Map<String, dynamic>.from(raw))
                  : null;
              await _persistCustomBackgroundIfPresent(anime);
              if (anime?.backgroundImageUrl?.trim().isNotEmpty != true) {
                await prefs.remove(key);
              }
            }
          }
        } catch (e) {
          //debugPrint('[番剧服务] 清理单个番剧详情缓存失败: $e');
          continue;
        }
      }

      // 同时清理内存缓存
      final expiredIds = <int>[];
      _detailsCacheTime.forEach((id, time) {
        // 跳过自定义媒体信息（animeId为负数）
        if (id < 0) {
          return;
        }
        if (!_isCacheValid(id, time)) {
          expiredIds.add(id);
        }
      });

      for (var id in expiredIds) {
        _detailsCache.remove(id);
        _detailsCacheTime.remove(id);
      }

      //debugPrint('[番剧服务] 清理了 ${expiredIds.length} 条过期的内存缓存');
    } catch (e) {
      //debugPrint('[番剧服务] 清理过期番剧详情缓存失败: $e');
    }
  }

  // 保存详情数据到磁盘缓存
  Future<void> _saveDetailToCache(int animeId, BangumiAnime animeDetail) async {
    try {
      unawaited(QuarterlyReviewCache.instance
          .recordAnime(animeDetail)
          .catchError((Object _) {}));
      final prefs = await SharedPreferences.getInstance();
      final data = {
        'timestamp': DateTime.now().millisecondsSinceEpoch,
        'animeDetail': animeDetail.toJson(),
      };

      final cacheKey = '$_detailsCacheKeyPrefix$animeId';
      await prefs.setString(cacheKey, json.encode(data));
      _calendarMoved();
    } catch (e) {
      //debugPrint('[番剧服务] 保存番剧详情到磁盘缓存失败: $e');
    }
  }

  Future<void> _persistCustomBackgroundIfPresent(BangumiAnime? anime) async {
    if (anime == null) return;
    await _persistCustomBackground(anime);
  }

  // 从磁盘缓存加载详情数据
  Future<BangumiAnime?> _loadDetailFromCache(int animeId,
      {bool allowExpired = false}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final cacheKey = '$_detailsCacheKeyPrefix$animeId';
      final String? cachedString = prefs.getString(cacheKey);

      if (cachedString != null) {
        final data = json.decode(cachedString);
        final timestamp = data['timestamp'] as int;
        final now = DateTime.now().millisecondsSinceEpoch;
        final cacheTime = DateTime.fromMillisecondsSinceEpoch(timestamp);

        //debugPrint('[番剧服务] 找到番剧 $animeId 的磁盘缓存，缓存时间: $cacheTime');

        // 使用动态缓存时间
        final cacheDuration = _getCacheDurationForAnime(animeId);

        // 检查是否过期
        bool isExpired = now - timestamp > cacheDuration.inMilliseconds;

        // 对于自定义媒体信息（animeId为负数），即使缓存过期也返回
        final Map<String, dynamic> animeData =
            Map<String, dynamic>.from(data['animeDetail'] as Map);
        final animeDetail = BangumiAnime.fromJson(animeData);
        unawaited(QuarterlyReviewCache.instance
            .recordAnime(animeDetail)
            .catchError((Object _) {}));
        await _persistCustomBackground(animeDetail);

        if (allowExpired || !isExpired || animeId < 0) {
          // 加载到内存缓存
          _rememberDetail(animeId, animeDetail,
              DateTime.fromMillisecondsSinceEpoch(timestamp));

          //debugPrint('[番剧服务] 从磁盘缓存成功加载番剧 $animeId 的详情 (缓存时间: ${cacheDuration.inHours}小时)');
          return animeDetail;
        } else if (animeDetail.backgroundImageUrl?.trim().isNotEmpty != true) {
          //debugPrint('[番剧服务] 番剧 $animeId 的磁盘缓存已过期，将从网络重新获取');
          await prefs.remove(cacheKey);
        }
      }
      return null;
    } catch (e) {
      //debugPrint('[番剧服务] 从磁盘加载番剧 $animeId 详情失败: $e');
      return null;
    }
  }

  // 预加载常用的番剧数据，用于页面预热
  Future<void> preloadCommonData() async {
    try {
      final calendar = await getCalendar();
      for (final anime in calendar.take(5)) {
        if (_detailsCache.containsKey(anime.id)) continue;
        // 预加载失败时由详情页按需重试。
        getAnimeDetails(anime.id).ignore();
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    } catch (_) {
      // 日历预加载不阻塞页面打开。
    }
  }

  Future<bool> hasCachedAnimeDetails(int animeId) async {
    // 检查内存缓存
    if (_detailsCache.containsKey(animeId)) {
      final cacheTime = _detailsCacheTime[animeId];
      if (cacheTime != null && _isCacheValid(animeId, cacheTime)) {
        return true;
      }
    }

    // 检查磁盘缓存
    try {
      final prefs = await SharedPreferences.getInstance();
      final cacheKey = '$_detailsCacheKeyPrefix$animeId';
      final String? cachedString = prefs.getString(cacheKey);

      if (cachedString != null) {
        final data = json.decode(cachedString);
        final timestamp = data['timestamp'] as int;
        final now = DateTime.now().millisecondsSinceEpoch;
        final cacheDuration = _getCacheDurationForAnime(animeId);

        // 检查是否过期
        if (now - timestamp <= cacheDuration.inMilliseconds) {
          return true;
        }
      }
    } catch (e) {
      // 出错时假设没有缓存
      //debugPrint('[番剧服务] 检查番剧 $animeId 缓存状态时出错: $e');
    }

    return false;
  }

  // 检查并刷新缺少标签的缓存数据
  Future<void> checkAndRefreshCacheWithoutTags() async {
    // Maintain only a bounded set of already requested details. Never scan and
    // delete all SharedPreferences detail payloads during application startup.
    for (final anime in _detailsCache.values
        .toList()
        .where((anime) => anime.id >= 0 && (anime.tags?.isEmpty ?? true))
        .take(5)) {
      _refreshMissingTags(anime.id);
    }
  }

  // 保存自定义媒体信息到缓存
  Future<void> saveCustomAnimeDetail(
      int animeId, BangumiAnime animeDetail) async {
    _pendingDetailEdits.remove(animeId);
    final resolved = await _mergeCustomBackground(animeDetail);
    _rememberDetail(animeId, resolved, DateTime.now());
    await _persistCustomBackground(resolved);
    await _saveDetailToCache(animeId, resolved);
  }

  /// 修改详情页背景。传入 null 会恢复为海报。
  Future<BangumiAnime> updateBackgroundImageUrl(
    int animeId,
    String? backgroundImageUrl, {
    BangumiAnime? fallbackAnime,
  }) async {
    var anime = _detailsCache[animeId] ?? fallbackAnime;
    anime ??= await _loadDetailFromCache(animeId);
    anime ??= await getAnimeDetails(animeId);

    final normalized = backgroundImageUrl?.trim();
    final updated = normalized?.isNotEmpty == true
        ? anime.copyWith(backgroundImageUrl: normalized)
        : anime.copyWith(clearBackgroundImageUrl: true);
    final prefs = await SharedPreferences.getInstance();
    if (normalized?.isNotEmpty == true) {
      await prefs.setString(_customBackgroundKey(animeId), normalized!);
    } else {
      await prefs.remove(_customBackgroundKey(animeId));
    }
    await saveCustomAnimeDetail(animeId, updated);
    return updated;
  }

  /// 以逐条记录形式导出番剧详情，便于增量同步按 animeId 合并。
  Future<Map<String, dynamic>> exportAnimeDetailsForBackup() async {
    final prefs = await SharedPreferences.getInstance();
    final result = <String, dynamic>{};
    for (final key in prefs
        .getKeys()
        .where((key) => key.startsWith(_detailsCacheKeyPrefix))) {
      try {
        final animeId = int.parse(key.substring(_detailsCacheKeyPrefix.length));
        final encoded = prefs.getString(key);
        if (encoded == null) continue;
        final wrapper = json.decode(encoded);
        if (wrapper is! Map || wrapper['animeDetail'] is! Map) continue;
        final anime = BangumiAnime.fromJson(
          Map<String, dynamic>.from(wrapper['animeDetail'] as Map),
        );
        result['$backupAnimeDetailKeyPrefix$animeId'] = anime.toJson();
      } catch (_) {
        // 单条旧缓存损坏不应阻断整个备份。
      }
    }
    return result;
  }

  Future<void> restoreAnimeDetailFromBackup(
    String backupKey,
    Map<String, dynamic> data,
  ) async {
    if (!backupKey.startsWith(backupAnimeDetailKeyPrefix)) return;
    final animeId = int.tryParse(
      backupKey.substring(backupAnimeDetailKeyPrefix.length),
    );
    if (animeId == null) return;
    final decoded = BangumiAnime.fromJson(data);
    final anime =
        decoded.id == animeId ? decoded : decoded.copyWith(id: animeId);
    if (anime.backgroundImageUrl?.trim().isNotEmpty != true) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_customBackgroundKey(animeId));
    }
    await saveCustomAnimeDetail(animeId, anime);
  }

  Future<void> deleteAnimeDetailFromBackupKey(String backupKey) async {
    if (!backupKey.startsWith(backupAnimeDetailKeyPrefix)) return;
    final animeId = int.tryParse(
      backupKey.substring(backupAnimeDetailKeyPrefix.length),
    );
    if (animeId == null) return;
    _detailsCache.remove(animeId);
    _detailsCacheTime.remove(animeId);
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('$_detailsCacheKeyPrefix$animeId');
    await prefs.remove(_customBackgroundKey(animeId));
    _calendarMoved();
  }
}

class _CalendarCache {
  const _CalendarCache(this.raw, this.timestamp, this.animes);

  final String raw;
  final int timestamp;
  final List<BangumiAnime> animes;

  bool get isFresh {
    final age = DateTime.now().millisecondsSinceEpoch - timestamp;
    return age >= 0 &&
        age <= BangumiService._defaultCacheDuration.inMilliseconds;
  }
}
