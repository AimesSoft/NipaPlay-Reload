part of video_player_state;

typedef _SkipTarget = ({
  int generation,
  String? path,
  int? animeId,
  int? episodeId,
  String? title,
  String? episodeTitle,
});

typedef _EpisodeHints = ({int? bangumiId, int? number});
typedef _SkipIdentity = ({int malId, int episode});

/// A single selection owns its pending metadata and ID resolution. An old
/// request only retains this object, never the next episode's state.
final class _SkipLookup {
  _SkipLookup(this.target);
  final _SkipTarget target;
  Future<_EpisodeHints>? details;
  Future<_SkipIdentity?>? identity;
  int request = 0;
  bool provisional = false;
}

const _introInlineLimit = 1024;
const _introScanBudget = Duration(milliseconds: 3);

typedef _IntroSkipDetectRequest = ({
  List<DanmakuTextEntry> entries,
  double? durationSeconds,
});

/// 日志用的中文标签。
String _kindLabel(SkipSegmentKind kind) =>
    kind == SkipSegmentKind.opening ? '片头' : '片尾';

SkipSegment? _detectIntro(_IntroSkipDetectRequest request) =>
    DanmakuIntroDetector.detect(
      request.entries,
      durationSeconds: request.durationSeconds,
    );

/// VideoPlayerState 的「跳过片头 / 片尾」能力。
///
/// 数据源目前有两路：
/// - 弹幕报点推导（[DanmakuIntroDetector]），只给片头；
/// - AniSkip 社区标注（[AniSkipService]），片头 + 片尾都给。
///
/// 区间按 [SkipSegmentKind] 分槽存放，槽内按 [SkipSegmentSourceRank] 合并——这样
/// 两路信号可以同时生效（弹幕给片头、AniSkip 给片尾），不会互相覆盖。
extension VideoPlayerStateSkipSegments on VideoPlayerState {
  List<SkipSegment> get detectedSkipSegments =>
      List.unmodifiable(_skipSegments.values);

  /// 跳过片头功能总开关。
  bool get introSkipEnabled => _introSkipEnabled;

  /// 当前播放位置是否落在某个可跳过区间内，返回那个区间（没有则 null）。
  ///
  /// 用单个 getter 而不是「片头」「片尾」两个：UI 只要问「现在该不该显示跳过
  /// 按钮」，至于是跳片头还是跳片尾由 [skipCurrentSegment] 按位置自行判断。
  SkipSegment? get activeSkipSegment {
    if (!_introSkipEnabled) return null;
    final seconds = position.inMilliseconds / 1000.0;
    for (final segment in _skipSegments.values) {
      if (segment.containsSeconds(seconds)) return segment;
    }
    return null;
  }

  /// 当前是否处于某个可跳过区间内（决定跳过按钮是否出现）。
  ///
  /// 命名不写死「片头」：片头、片尾共用这一个按钮，本 getter 对两者都返回 true，
  /// 具体是哪一种由 [activeSkipSegment] 的 `kind` 决定。
  bool get hasActiveSkipSegment => activeSkipSegment != null;

  /// 跳到当前所在区间的结束点。
  ///
  /// 目标位置会钳制在片长内——越界 seek 会让内核报 EOF 并可能引发错误风暴
  /// （OcPlayer 在 `performSkip` 上踩过同一个坑）。片尾区间天然靠近片长边界，
  /// 这个钳制对 ED 尤其必要。
  Future<void> skipCurrentSegment() async {
    final segment = activeSkipSegment;
    if (segment == null) return;

    var target = segment.end;
    if (duration > Duration.zero) {
      final limit = duration - const Duration(milliseconds: 500);
      if (target > limit) {
        target = limit.isNegative ? Duration.zero : limit;
      }
    }
    if (target <= position) return;
    debugPrint('[跳过片头] 跳转到 ${target.inMilliseconds / 1000}s（区间 $segment）');
    seekTo(target);
  }

  /// 只提取报点相关的时间和正文。分批让出主线程，密集报点才交给后台，
  /// 避免复制整份弹幕和不可跨 isolate 的插件数据。
  Future<void> detectIntroSkipFromDanmaku(List<dynamic>? danmakuList) async {
    final analysis = ++_introAnalysisRevision;
    if (_isDisposed || !_introSkipEnabled) return;
    if (danmakuList == null || danmakuList.isEmpty) return;
    final generation = _playbackGeneration;
    final videoPath = _currentVideoPath;
    bool current() =>
        !_isDisposed &&
        _introSkipEnabled &&
        analysis == _introAnalysisRevision &&
        generation == _playbackGeneration &&
        videoPath == _currentVideoPath;

    try {
      final large = danmakuList.length > _introInlineLimit;
      // The caller may reuse or clear its list before the next event turn.
      final rows =
          large ? List<dynamic>.of(danmakuList, growable: false) : danmakuList;
      final entries = <DanmakuTextEntry>[];
      final timer = Stopwatch()..start();
      for (var i = 0; i < rows.length; i++) {
        if (large && i % 256 == 0 && timer.elapsed >= _introScanBudget) {
          await Future<void>.delayed(Duration.zero);
          if (!current()) return;
          timer.reset();
        }
        final raw = rows[i];
        if (raw is! Map) continue;
        final entry = DanmakuIntroDetector.candidateFromMap(raw);
        if (entry != null) entries.add(entry);
      }
      if (entries.isEmpty || !current()) return;
      final seconds = duration.inMilliseconds / 1000.0;
      final request =
          (entries: entries, durationSeconds: seconds > 0 ? seconds : null);
      final segment = entries.length <= _introInlineLimit
          ? _detectIntro(request)
          : await compute(_detectIntro, request);
      if (current()) applySkipSegment(segment);
    } catch (error) {
      debugPrint('[跳过片头] 弹幕分析失败，已降级 (${error.runtimeType})');
    }
  }

  /// 合并一路区间信号。
  ///
  /// ## 优先级（高 → 低，数字见 [SkipSegmentSourceRank]）
  ///
  /// | 顺序 | 来源 | 说明 |
  /// |---|---|---|
  /// | 1 | `manual` (100) | 用户手动标记，永远最准 |
  /// | 2 | `mediaServer` (40) | Jellyfin / Emby 服务端智能识别 |
  /// | 3 | **`aniskip` (30)** | **AniSkip 社区标注，人工校准的精确区间** |
  /// | 4 | **`danmaku` (20)** | **弹幕报点推导，本地估算有误差** |
  /// | 5 | `chapterHeuristic` (10) | 章节名 / 位置启发式 |
  ///
  /// 策略：**AniSkip 有数据就用 AniSkip 的，没有才用弹幕分析的**。
  /// 两路互相独立，谁先到谁先写槽位；后到的若优先级更高就覆盖，更低就忽略。
  ///
  /// 时序上**两种顺序都出现过**（实测）：弹幕是纯本地计算但要等弹幕加载完，
  /// AniSkip 要走网络但不依赖弹幕。谁先到不影响正确性——rank 比较是双向的，
  /// 先到低优先级就后被覆盖，先到高优先级就挡住后来的。
  ///
  /// 只和**同 kind 的槽位**比较：片尾信号不会被片头信号挤掉（反之亦然）。
  /// 因此「AniSkip 只给了 ED、没给 OP」时，OP 仍保留弹幕推导的结果。
  void applySkipSegment(SkipSegment? candidate) {
    if (_isDisposed || candidate == null || !candidate.hasValidRange) return;
    // 开关可能在请求发出后、结果回来前被关掉：拒绝在途结果回填，
    // 否则再打开关时会瞬间显示上一轮残留的区间。
    if (!_introSkipEnabled) return;
    final existing = _skipSegments[candidate.kind];
    final merged = mergeSkipSegmentSlot(existing, candidate);
    if (!merged.accepted) {
      debugPrint('[跳过片头] 采纳 ${candidate.source.name}（优先级 '
          '${candidate.source.rank}）失败：槽位 ${existing!.kind.name} 已有更可信的 '
          '${existing.source.name}（优先级 ${existing.source.rank}），保留原值');
      return;
    }

    if (existing != null && existing.source != candidate.source) {
      // 覆盖是预期行为（弹幕先到 → AniSkip 后到改写），打出来方便事后核对
      debugPrint('[跳过片头] ${candidate.source.name}（优先级 '
          '${candidate.source.rank}）覆盖 ${existing.source.name}（优先级 '
          '${existing.source.rank}）的${_kindLabel(candidate.kind)}：'
          '${existing.startSeconds.toStringAsFixed(1)}-'
          '${existing.endSeconds.toStringAsFixed(1)}s → '
          '${candidate.startSeconds.toStringAsFixed(1)}-'
          '${candidate.endSeconds.toStringAsFixed(1)}s');
    } else {
      debugPrint('[跳过片头] 命中区间 $candidate');
    }

    _skipSegments[candidate.kind] = candidate;
    _notifyListeners();
  }

  /// 清空全部可跳过区间（切集 / 换源 / 关闭播放器时调用）。
  ///
  /// 清的是**所有**槽位（片头 + 片尾），所以叫复数。
  void clearSkipSegments() {
    _skipLookup = null;
    _introAnalysisRevision++;
    if (_skipSegments.isEmpty) return;
    _skipSegments.clear();
    _notifyListeners();
  }

  /// 设置跳过片头总开关（持久化）。
  Future<void> setIntroSkipEnabled(bool enabled) async {
    if (_introSkipEnabled == enabled) return;
    _introSkipEnabled = enabled;
    if (!enabled) {
      clearSkipSegments();
    }
    _notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await SettingsAccess.persist(_introSkipEnabledKey,
          () => prefs.setBool(_introSkipEnabledKey, enabled));
    } catch (e) {
      debugPrint('[跳过片头] 开关持久化失败: $e');
    }
  }

  /// 加载跳过片头总开关。
  Future<void> loadIntroSkipEnabled() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final enabled = prefs.getBool(_introSkipEnabledKey) ?? true;
      if (_introSkipEnabled != enabled) {
        _introSkipEnabled = enabled;
        _notifyListeners();
      }
    } catch (e) {
      debugPrint('[跳过片头] 开关读取失败，使用默认值: $e');
      _introSkipEnabled = true;
    }
  }

  // ---------------------------------------------------------------------------
  // AniSkip（社区标注库）数据源
  //
  // 与弹幕报点相比，AniSkip 是人工标注的精确区间，可信度更高（rank 30 > 20），
  // 因此结果是「喂给 applySkipSegment 参与合并」而不是直接覆盖——如果用户
  // 手动标过（rank 100）或媒体服务器给了 MediaSegments（rank 40），仍然以后者为准。
  //
  // 链路（每一跳都可能断，断了静默返回，只留弹幕那一路）：
  //   animeId →(弹弹play 详情) bangumiId
  //           →(Bangumi /v0/subjects) 日文原名 + 放送年份
  //           →(AniList GraphQL 搜索) idMal = MAL ID
  //           →(AniSkip) 片头 / 片尾区间
  //
  // 为什么不直接用 Bangumi 的 infobox 拿 MAL：实测动画条目的 infobox 里没有
  // 这个字段（详见 SkipIdResolver 的类注释）。必须借 AniList 转一道。
  // ---------------------------------------------------------------------------

  _SkipTarget get _skipTarget => (
        generation: _playbackGeneration,
        path: _currentVideoPath,
        animeId: _animeId,
        episodeId: _episodeId,
        title: _animeTitle,
        episodeTitle: _episodeTitle,
      );

  _SkipLookup _lookupForCurrentEpisode() {
    final target = _skipTarget;
    final previous = _skipLookup;
    if (previous != null && previous.target == target) return previous;
    return _skipLookup = _SkipLookup(target);
  }

  bool _currentLookup(_SkipLookup lookup) =>
      !_isDisposed &&
      identical(_skipLookup, lookup) &&
      lookup.target == _skipTarget;

  Future<void> ensureBangumiId() async {
    if (_isDisposed) return;
    final lookup = _lookupForCurrentEpisode();
    await (lookup.details ??= _readEpisodeHints(lookup.target));
  }

  Future<_EpisodeHints> _readEpisodeHints(_SkipTarget target) async {
    const unknown = (bangumiId: null, number: null);
    final animeId = target.animeId;
    if (animeId == null || animeId <= 0) return unknown;
    try {
      final details = await DandanplayService.getBangumiDetails(animeId);
      if (details['success'] != true) return unknown;
      final bangumiId = SkipIdResolver.extractBangumiIdFromDetails(details);
      final bangumi = details['bangumi'];
      final episodes =
          bangumi is Map ? bangumi['episodes'] : details['episodes'];
      final id = target.episodeId;
      if (episodes is List) {
        for (final entry in episodes) {
          if (entry is! Map) continue;
          if (id != null && id > 0) {
            if (entry['episodeId']?.toString() != '$id') continue;
          } else if (episodes.length != 1) {
            break;
          }
          final number = int.tryParse(entry['episodeNumber'].toString());
          if (number != null && number > 0) {
            return (bangumiId: bangumiId, number: number);
          }
        }
      }
      return (bangumiId: bangumiId, number: null);
    } catch (error) {
      debugPrint('[跳过片头] 获取番剧详情失败 (${error.runtimeType})');
      return unknown;
    }
  }

  Future<_SkipIdentity?> _resolveSkipIdentity(_SkipLookup lookup) async {
    final target = lookup.target;
    final hints = await (lookup.details ??= _readEpisodeHints(target));
    if (!_currentLookup(lookup)) return null;
    final episode = hints.number ??
        EpisodeNumberExtractor.extractFromAny([
          target.episodeTitle,
          target.path,
          target.title,
        ]);
    if (episode == null || episode <= 0) return null;

    final subjectId = hints.bangumiId;
    final subject =
        subjectId == null ? null : await _fetchBangumiSubject(subjectId);
    if (!_currentLookup(lookup)) return null;
    final malId = await SkipIdResolver.resolveMalIdFromTitles(
      [
        subject?['name']?.toString(),
        target.title,
        subject?['name_cn']?.toString()
      ],
      premiereYear: _yearFromDate(subject?['date']?.toString()),
    );
    if (malId == null || malId <= 0) return null;
    return (malId: malId, episode: episode);
  }

  // Some backends publish duration after preparation, even while paused.
  // Keep the resolved IDs, but expire intervals looked up without a length.
  void _refreshProvisionalSegments() {
    final lookup = _skipLookup;
    if (lookup == null || !lookup.provisional || !_currentLookup(lookup)) {
      return;
    }
    lookup.provisional = false;
    final opening = _skipSegments[SkipSegmentKind.opening];
    _skipSegments.removeWhere((_, s) => s.source == SkipSegmentSource.aniskip);
    if (opening?.source == SkipSegmentSource.aniskip) {
      unawaited(detectIntroSkipFromDanmaku(_danmakuList));
    }
    unawaited(fetchAniSkipSegments());
  }

  /// Playback startup and danmaku loading may overlap. Share the metadata
  /// chain but always prefer the newest duration-specific segment query.
  Future<void> fetchAniSkipSegments() async {
    if (!_introSkipEnabled || _isDisposed) return;
    final lookup = _lookupForCurrentEpisode();
    final request = ++lookup.request;
    bool isCurrent() =>
        _introSkipEnabled &&
        _currentLookup(lookup) &&
        request == lookup.request;
    try {
      final identity = await (lookup.identity ??= _resolveSkipIdentity(lookup));
      if (!isCurrent()) return;
      if (identity == null) {
        // A failed provider request can recover on a later explicit lookup.
        // The individual services cache definitive misses themselves.
        _skipLookup = null;
        return;
      }
      final length = duration.inMilliseconds / 1000;
      lookup.provisional = length <= 0;
      final segments = await AniSkipService.instance.fetchSkipTimes(
        malId: identity.malId,
        episodeNumber: identity.episode,
        episodeLengthSeconds: length > 0 ? length : null,
      );
      if (!isCurrent()) return;
      for (final segment in segments) {
        if (!isCurrent()) break;
        applySkipSegment(segment);
      }
    } catch (error) {
      if (isCurrent()) _skipLookup = null;
      debugPrint('[跳过片头] AniSkip 暂不可用 (${error.runtimeType})');
    }
  }

  Future<Map<String, dynamic>?> _fetchBangumiSubject(int subjectId) async {
    try {
      final baseUrl = await NetworkSettings.getBangumiServer();
      final uri = WebRemoteAccessService.proxyUri(
        Uri.parse('$baseUrl/v0/subjects/$subjectId'),
      );
      final response = await ddp_http.get(uri, headers: {
        'User-Agent': 'NipaPlay/1.0',
        'Accept': 'application/json',
      }).timeout(const Duration(seconds: 6));

      if (response.statusCode != 200) {
        debugPrint('[跳过片头] Bangumi 条目 $subjectId HTTP ${response.statusCode}');
        return null;
      }
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (e) {
      debugPrint('[跳过片头] 取 Bangumi 条目 $subjectId 失败: $e');
      return null;
    }
  }

  /// 从 `2026-07-06` 这样的日期串里取年份。
  static int? _yearFromDate(String? date) {
    if (date == null || date.isEmpty) return null;
    final match = RegExp(r'^(\d{4})').firstMatch(date);
    if (match == null) return null;
    return int.tryParse(match.group(1)!);
  }
}
