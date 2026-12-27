import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:provider/provider.dart';
import 'package:nipaplay/utils/video_player_state.dart';
import 'base_settings_menu.dart';
import 'player_menu_theme.dart';
import 'dart:async';
import 'dart:math' as math;
import 'package:nipaplay/services/subtitle_service.dart';
import 'package:nipaplay/utils/subtitle_parser.dart';
import 'package:nipaplay/utils/globals.dart' as globals;

class SubtitleListMenu extends StatefulWidget {
  final VoidCallback onClose;
  final ValueChanged<bool>? onHoverChanged;

  const SubtitleListMenu({
    super.key,
    required this.onClose,
    this.onHoverChanged,
  });

  @override
  State<SubtitleListMenu> createState() => _SubtitleListMenuState();
}

class _SubtitleListMenuState extends State<SubtitleListMenu> {
  final ScrollController _scrollController = ScrollController();
  List<SubtitleEntry> _allSubtitleEntries = []; // 所有字幕条目
  List<SubtitleEntry> _visibleEntries = []; // 当前可见的字幕条目
  bool _isLoading = true;
  String _errorMessage = '';
  Timer? _refreshTimer;
  int _currentSubtitleIndex = -1;
  int _currentTimeMs = 0;

  // 窗口滚动相关参数
  final int _windowSize = 100; // 可见窗口大小
  final int _bufferSize = 50; // 上下缓冲区大小
  int _windowStartIndex = 0; // 当前窗口起始索引
  bool _isLoadingWindow = false;

  // 用于计算位置的参数
  double _estimatedItemHeight = 80.0; // 预估每项高度（首次定位后按真实布局校准）
  // 当前高亮条目的 Key，用于基于真实 RenderBox 精确定位（估算高度存在偏差）
  final GlobalKey _currentItemKey = GlobalKey();
  bool _locatingUnbuiltItem = false;
  // 程序化滚动（点击定位/自动校正的 ensureVisible）进行中：抑制滚动监听
  // 的窗口更新，否则动画滚入绝对阈值区（500px）会反复触发窗口滑动+
  // jumpTo 回跳，列表在视口边缘来回跳动。
  int _programmaticScrollDepth = 0;

  bool get _isProgrammaticScroll => _programmaticScrollDepth > 0;

  Future<void> _scrollProgrammatic(Future<void> Function() scrollAction) async {
    _programmaticScrollDepth++;
    try {
      await scrollAction();
    } finally {
      _programmaticScrollDepth--;
    }
  }

  @override
  void initState() {
    super.initState();

    unawaited(_loadSubtitles());

    // 设置定时刷新，跟踪当前播放位置相关的字幕
    _refreshTimer = Timer.periodic(const Duration(milliseconds: 500), (timer) {
      _updateCurrentSubtitle();
    });

    _scrollController.addListener(_handleScroll);
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    _scrollController.dispose();
    super.dispose();
  }

  // 处理滚动事件
  void _handleScroll() {
    if (_isLoadingWindow ||
        _locatingUnbuiltItem ||
        _isProgrammaticScroll ||
        _allSubtitleEntries.isEmpty) {
      return;
    }

    // 计算当前滚动位置对应的索引
    final scrollPosition = _scrollController.position.pixels;

    // 计算滚动到底部或顶部的阈值
    final isNearTop = scrollPosition < 500; // 接近顶部
    final isNearBottom =
        _scrollController.position.maxScrollExtent - scrollPosition <
            500; // 接近底部

    // 如果接近顶部或底部，更新窗口
    if (isNearTop && _windowStartIndex > 0) {
      // 向上滚动，显示更多顶部的字幕
      int newStartIndex = (_windowStartIndex - _bufferSize)
          .clamp(0, _allSubtitleEntries.length - 1);
      _updateVisibleWindow(newStartIndex);
    } else if (isNearBottom &&
        _windowStartIndex + _visibleEntries.length <
            _allSubtitleEntries.length) {
      // 向下滚动，显示更多底部的字幕
      int newStartIndex = _windowStartIndex;
      // 确保添加新内容但保持部分已有内容
      if (_visibleEntries.length >= _windowSize) {
        // 如果当前显示的条目已经达到或超过窗口大小，向下移动窗口
        newStartIndex = _windowStartIndex + (_bufferSize ~/ 2);
      }
      _updateVisibleWindow(newStartIndex);
    }
  }

  // 加载字幕内容
  Future<void> _loadSubtitles() async {
    try {
      final videoState = Provider.of<VideoPlayerState>(context, listen: false);
      _currentTimeMs = videoState.position.inMilliseconds;

      // 检查是否有活跃的字幕（外部字幕在 media_kit 内核下可能不会体现在 activeSubtitleTracks 中）
      final activeExternalSubtitlePath =
          videoState.getActiveExternalSubtitlePath();
      if (videoState.player.activeSubtitleTracks.isEmpty &&
          (activeExternalSubtitlePath == null ||
              activeExternalSubtitlePath.isEmpty)) {
        debugPrint('SubtitleListMenu: 没有活跃的字幕轨道');
        setState(() {
          _isLoading = false;
          _errorMessage = '没有激活的字幕轨道';
        });
        return;
      }

      String? subtitlePath = activeExternalSubtitlePath;
      final videoPath = videoState.currentVideoPath;
      if ((subtitlePath == null || subtitlePath.isEmpty) && videoPath != null) {
        subtitlePath =
            await SubtitleService().findDefaultSubtitleFile(videoPath);
        if (!mounted) return;
      }

      if (subtitlePath != null && subtitlePath.isNotEmpty) {
        final extension = subtitlePath.toLowerCase();
        if (extension.endsWith('.sup') || extension.endsWith('.idx')) {
          setState(() {
            _isLoading = false;
            _errorMessage = '图像字幕暂不支持内容预览';
          });
          return;
        }
        final entries =
            await videoState.subtitleManager.loadSubtitleEntries(subtitlePath);
        if (!mounted) return;
        setState(() {
          _isLoading = false;
          if (entries == null || entries.isEmpty) {
            _errorMessage = entries == null ? '字幕文件不存在或无法访问' : '字幕文件为空或解析失败';
            return;
          }
          _allSubtitleEntries = entries;
          _initializeVisibleWindow(_findNearestSubtitleIndex(_currentTimeMs));
        });
      } else {
        // 处理内嵌字幕
        debugPrint('SubtitleListMenu: 没有找到外部字幕文件，尝试处理内嵌字幕');

        // 尝试获取当前字幕文本
        final subtitleText = videoState.getCurrentSubtitleText();
        debugPrint('SubtitleListMenu: 当前字幕文本: $subtitleText');

        if (subtitleText.isNotEmpty) {
          final currentEntry = SubtitleEntry(
            startTimeMs: _currentTimeMs - 1000,
            endTimeMs: _currentTimeMs + 4000,
            content: subtitleText,
          );

          setState(() {
            _allSubtitleEntries = [currentEntry];
            _visibleEntries = [currentEntry];
            _currentSubtitleIndex = 0;
            _isLoading = false;
          });
          return;
        }

        // 如果完全无法获取字幕内容
        setState(() {
          _isLoading = false;
          _errorMessage = '无法解析字幕内容，请确保已正确加载字幕文件';
        });
      }
    } catch (e) {
      debugPrint('SubtitleListMenu: 加载字幕失败: $e');
      if (mounted) {
        setState(() {
          _isLoading = false;
          _errorMessage = '加载字幕失败: $e';
        });
      }
    }
  }

  // 初始化可见窗口
  void _initializeVisibleWindow(int centerIndex) {
    final length = _allSubtitleEntries.length;
    final count = math.min(length, _windowSize);
    _windowStartIndex = (centerIndex - count ~/ 2).clamp(0, length - count);
    _visibleEntries = _allSubtitleEntries.sublist(
      _windowStartIndex,
      _windowStartIndex + count,
    );

    // 设置初始高亮局部索引（否则首次打开无高亮；cupertino 版同此）
    _currentSubtitleIndex = centerIndex - _windowStartIndex;

    // 设置滚动位置到当前时间对应的字幕
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollToCurrentItem(centerIndex, animated: false);
    });
  }

  // 精确定位到当前高亮条目。
  // 根因：条目真实高度随台词行数变化（估算 80px，两/三行台词约 81~101px），
  // 初始窗口以当前条目为中心（局部索引约 50），估算偏移误差被线性放大
  // （50 条 × ±10~20px ≈ ±500~1000px，约 5~10 条），高亮会落到可视区
  // （约 9 条）之外，需要再手动滑动才能看到（用户反馈）。
  // 策略：先用估算高度粗定位（让目标条目进入构建范围），等真实布局完成
  // 后用 Scrollable.ensureVisible 基于实际 RenderBox 校正到视口 30% 处；
  // 若目标条目仍未被构建，则先用实测内容高度校准估算值再重跳一次。
  void _scrollToCurrentItem(int globalIndex, {required bool animated}) {
    final localIndex = globalIndex - _windowStartIndex;
    if (localIndex < 0 || localIndex >= _visibleEntries.length) return;

    // 1) 粗定位：按当前估算高度跳转
    if (_scrollController.hasClients) {
      final target = (localIndex * _estimatedItemHeight)
          .clamp(0.0, _scrollController.position.maxScrollExtent);
      if ((_scrollController.offset - target).abs() > 1) {
        _scrollController.jumpTo(target);
      }
    }

    // 2) 下一帧基于真实布局精确校正
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _calibrateItemHeight();
      final itemContext = _currentItemKey.currentContext;
      if (itemContext != null) {
        _scrollProgrammatic(() => Scrollable.ensureVisible(
              itemContext,
              alignment: 0.3,
              duration:
                  animated ? const Duration(milliseconds: 250) : Duration.zero,
              curve: Curves.easeInOut,
            ));
        return;
      }

      // 3) 目标条目仍未构建（估算偏差超出预渲染范围）：用校准后的高度重跳，
      //    再等一帧做最终校正。
      if (!_scrollController.hasClients) return;
      final target = (localIndex * _estimatedItemHeight)
          .clamp(0.0, _scrollController.position.maxScrollExtent);
      _scrollProgrammatic(() async {
        _scrollController.jumpTo(target);
        await WidgetsBinding.instance.endOfFrame;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final ctx = _currentItemKey.currentContext;
        if (ctx != null) {
          _scrollProgrammatic(() => Scrollable.ensureVisible(
                ctx,
                alignment: 0.3,
                duration: animated
                    ? const Duration(milliseconds: 250)
                    : Duration.zero,
                curve: Curves.easeInOut,
              ));
        } else {
          _locateUnbuiltItem(globalIndex);
        }
      });
    });
  }

  // Variable-height rows can defeat both estimated jumps. Put the target at
  // the start of a new window so SliverList must build it, then reveal it.
  void _locateUnbuiltItem(int globalIndex) {
    if (_locatingUnbuiltItem || !_scrollController.hasClients) return;
    _locatingUnbuiltItem = true;
    _updateVisibleWindow(globalIndex);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) {
        _locatingUnbuiltItem = false;
        return;
      }
      _scrollController.jumpTo(0);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          final itemContext = _currentItemKey.currentContext;
          if (itemContext != null) {
            Scrollable.ensureVisible(itemContext, alignment: 0.3);
          }
        }
        _locatingUnbuiltItem = false;
      });
    });
  }

  void _keepCurrentItemVisible(int globalIndex) {
    if (!_scrollController.hasClients) return;
    final itemContext = _currentItemKey.currentContext;
    if (itemContext == null) {
      _locateUnbuiltItem(globalIndex);
      return;
    }
    final item = itemContext.findRenderObject();
    final viewport = RenderAbstractViewport.maybeOf(item);
    if (item == null || viewport == null) return;
    final pixels = _scrollController.position.pixels;
    final leading = viewport.getOffsetToReveal(item, 0).offset;
    final trailing = viewport.getOffsetToReveal(item, 1).offset;
    if (leading >= pixels - 1 && trailing <= pixels + 1) return;
    _scrollProgrammatic(() => Scrollable.ensureVisible(
          itemContext,
          alignment: 0.3,
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeInOut,
        ));
  }

  // 用列表实际内容高度校准估算条目高度：
  // 内容高度 = maxScrollExtent + 视口高度，平均条目高度 = 内容高度 / 条目数。
  // ListView 的 maxScrollExtent 基于已构建条目的实测平均高度推算，
  // 因此该值是接近真实的样本，可显著收敛估算偏差。
  void _calibrateItemHeight() {
    if (!_scrollController.hasClients || _visibleEntries.isEmpty) return;
    final position = _scrollController.position;
    if (position.viewportDimension <= 0 || position.maxScrollExtent <= 0) {
      return;
    }
    final contentHeight = position.maxScrollExtent + position.viewportDimension;
    final measured = contentHeight / _visibleEntries.length;
    if (measured > 0 &&
        (measured - _estimatedItemHeight).abs() / _estimatedItemHeight > 0.05) {
      _estimatedItemHeight = measured;
    }
  }

  // 更新可见窗口（与 cupertino_subtitle_list_pane 行为对齐）：
  // 完全替换窗口内容并同步重算高亮局部索引。不做"相对滚动位置恢复"的
  // jumpTo——那次程序化滚动会再次触发监听、把高亮推回视口之外，形成
  // "视口 9 条来回跳动"；定位交给 _scrollToCurrentItem 的 ensureVisible。
  void _updateVisibleWindow(int newStartIndex) {
    if (_isLoadingWindow || _allSubtitleEntries.isEmpty) return;

    setState(() {
      _isLoadingWindow = true;
    });

    final int maxStart = _allSubtitleEntries.length - 1;
    newStartIndex = newStartIndex.clamp(0, maxStart);
    final int newEndIndex =
        (newStartIndex + _windowSize).clamp(0, _allSubtitleEntries.length);

    setState(() {
      _windowStartIndex = newStartIndex;
      _visibleEntries = _allSubtitleEntries.sublist(newStartIndex, newEndIndex);
      _isLoadingWindow = false;
      _currentSubtitleIndex = _currentTimeMs == 0
          ? -1
          : _findNearestSubtitleIndex(_currentTimeMs) - _windowStartIndex;
    });
  }

  // 找到离当前时间最近的字幕索引
  int _findNearestSubtitleIndex(int currentTimeMs) {
    if (_allSubtitleEntries.isEmpty) return 0;

    // 首先查找当前时间在字幕时间范围内的索引
    for (int i = 0; i < _allSubtitleEntries.length; i++) {
      final entry = _allSubtitleEntries[i];
      if (currentTimeMs >= entry.startTimeMs &&
          currentTimeMs <= entry.endTimeMs) {
        return i;
      }
    }

    // 没有区间命中=台词间隙：取"已开始(start<=position)的最后一条"，
    // 与 cupertino_subtitle_list_pane 语义一致（iOS/Android 行为对齐）。
    // 旧实现按 |start-position| 绝对最近，间隙不对称时会漂到下一条台词。
    int lastIndex = 0;
    for (int i = 0; i < _allSubtitleEntries.length; i++) {
      final entry = _allSubtitleEntries[i];
      if (entry.startTimeMs <= currentTimeMs) {
        lastIndex = i;
      } else {
        return lastIndex;
      }
    }
    return lastIndex;
  }

  // 更新当前高亮的字幕索引
  void _updateCurrentSubtitle() {
    if (!mounted) return;

    final videoState = Provider.of<VideoPlayerState>(context, listen: false);
    final currentPositionMs = videoState.position.inMilliseconds;
    _currentTimeMs = currentPositionMs;

    // 如果是内嵌字幕且没有外部字幕文件
    final subtitlePath = videoState.getActiveExternalSubtitlePath();

    // 对于内嵌字幕，需要定期更新内容
    if (videoState.player.activeSubtitleTracks.isNotEmpty &&
        (subtitlePath == null || subtitlePath.isEmpty)) {
      final newSubtitleText = videoState.getCurrentSubtitleText();

      if (newSubtitleText.isNotEmpty) {
        final currentEntry = SubtitleEntry(
          startTimeMs: _currentTimeMs - 1000,
          endTimeMs: _currentTimeMs + 4000,
          content: newSubtitleText,
        );

        setState(() {
          _allSubtitleEntries = [currentEntry];
          _visibleEntries = [currentEntry];
          _currentSubtitleIndex = 0;
        });
        return;
      }
    }

    // 为外部字幕文件更新高亮索引
    if (_allSubtitleEntries.isEmpty) return;

    // 找到当前时间最接近的字幕全局索引
    final globalIndex = _findNearestSubtitleIndex(currentPositionMs);

    // 计算在可见列表中的局部索引
    final localIndex = globalIndex - _windowStartIndex;

    // 检查当前字幕是否在可见窗口中
    final isInVisibleWindow =
        localIndex >= 0 && localIndex < _visibleEntries.length;

    // 如果当前字幕不在可见窗口中，更新窗口并重新定位到该条目
    if (!isInVisibleWindow) {
      _updateVisibleWindow(globalIndex - (_windowSize ~/ 2));
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _scrollToCurrentItem(globalIndex, animated: true);
        }
      });
      return;
    }

    // 更新高亮索引
    if (localIndex != _currentSubtitleIndex) {
      setState(() {
        _currentSubtitleIndex = localIndex;
      });

      // 切句后只在高亮条目超出视口时滚动，避免每句都重新对齐。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _currentSubtitleIndex != localIndex) return;
        _keepCurrentItemVisible(globalIndex);
      });
    }
  }

  // 跳转到指定时间位置
  void _seekToTime(int timeMs) {
    final videoState = Provider.of<VideoPlayerState>(context, listen: false);
    videoState.seekTo(Duration(milliseconds: timeMs));
  }

  @override
  Widget build(BuildContext context) {
    final hasActiveSubtitles = context.select<VideoPlayerState, bool>(
      (state) =>
          state.player.activeSubtitleTracks.isNotEmpty ||
          (state.getActiveExternalSubtitlePath()?.isNotEmpty ?? false),
    );
    final colors = PlayerMenuTheme.colorsOf(context);
    final Widget content;
    if (_isLoading) {
      content = Padding(
        padding: const EdgeInsets.symmetric(vertical: 20),
        child: Center(
          child:
              CircularProgressIndicator(color: colors.accent, strokeWidth: 2),
        ),
      );
    } else if (!hasActiveSubtitles || _allSubtitleEntries.isEmpty) {
      content = Padding(
        padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 16),
        child: Center(
          child: Text(
            !hasActiveSubtitles
                ? '没有激活的字幕轨道\n请在字幕轨道设置中激活字幕'
                : _errorMessage.isEmpty
                    ? '当前字幕轨道没有可显示的字幕内容'
                    : _errorMessage,
            style: TextStyle(color: colors.secondaryForeground),
            textAlign: TextAlign.center,
          ),
        ),
      );
    } else {
      final list = ListView.builder(
        controller: _scrollController,
        padding: const EdgeInsets.only(top: 8, bottom: 16),
        itemCount: _visibleEntries.length,
        itemBuilder: (context, index) => _buildEntry(index, colors),
      );
      content = SizedBox(
        height: math.max(
          0.0,
          MediaQuery.sizeOf(context).height - (globals.isPhone ? 150 : 250),
        ),
        child: globals.isPhone
            ? list
            : Scrollbar(
                controller: _scrollController,
                thumbVisibility: true,
                child: list,
              ),
      );
    }
    return BaseSettingsMenu(
      title: _allSubtitleEntries.isEmpty
          ? '字幕列表'
          : '字幕列表 (${_allSubtitleEntries.length}条)',
      onClose: widget.onClose,
      onHoverChanged: widget.onHoverChanged,
      content: content,
    );
  }

  Widget _buildEntry(int index, PlayerMenuColors colors) {
    final entry = _visibleEntries[index];
    final current = index == _currentSubtitleIndex;
    final timestampStyle = TextStyle(
      color: colors.secondaryForeground,
      fontSize: 12,
      fontWeight:
          current && globals.isPhone ? FontWeight.bold : FontWeight.normal,
    );
    return Material(
      key: current ? _currentItemKey : null,
      color: current ? colors.selectedBackground : Colors.transparent,
      child: InkWell(
        onTap: () => _seekToTime(entry.startTimeMs),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          decoration: BoxDecoration(
            border:
                Border(bottom: BorderSide(color: colors.divider, width: 0.5)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Wrap(
                spacing: 10,
                children: [
                  Text(entry.formattedStartTime, style: timestampStyle),
                  Text(entry.formattedEndTime, style: timestampStyle),
                ],
              ),
              const SizedBox(height: 4),
              ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 20),
                child: Text(
                  entry.content,
                  locale: const Locale('zh-Hans', 'zh'),
                  style: TextStyle(
                    color:
                        current ? colors.selectedForeground : colors.foreground,
                    fontSize: 14,
                    fontWeight: current ? FontWeight.bold : FontWeight.normal,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
