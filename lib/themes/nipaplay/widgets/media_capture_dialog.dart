import 'dart:async';
import 'dart:io';

import 'package:adaptive_platform_ui/adaptive_platform_ui.dart'
    show PlatformInfo;
import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nipaplay/app/app_display_surface.dart';
import 'package:nipaplay/app/app_display_surface_scope.dart';
import 'package:nipaplay/player_abstraction/player_abstraction.dart';
import 'package:nipaplay/services/clipboard_image_service.dart';
import 'package:nipaplay/services/system_share_service.dart';
import 'package:nipaplay/services/photo_library_service.dart';
import 'package:nipaplay/themes/nipaplay/widgets/blur_dialog.dart';
import 'package:nipaplay/themes/nipaplay/widgets/blur_snackbar.dart';
import 'package:nipaplay/utils/app_accent_color.dart';
import 'package:nipaplay/utils/video_player_state.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

Future<void> showMediaCaptureDialog({
  required BuildContext context,
  required VideoPlayerState videoState,
  required Future<void> Function(
    ScreenshotSaveTarget target, {
    required bool includeDanmaku,
    required bool includeSubtitles,
  }) onCaptureImage,
  bool barrierDismissible = true,
}) {
  return BlurDialog.show<void>(
    context: context,
    title: '',
    desktopMaxWidth: 1120,
    desktopMaxHeightFactor: 0.9,
    phoneHeightRatio: MediaQuery.orientationOf(context) == Orientation.landscape
        ? 0.98
        : 0.86,
    barrierDismissible: barrierDismissible,
    contentWidget: MediaCaptureDialogContent(
      videoState: videoState,
      onCaptureImage: onCaptureImage,
    ),
  );
}

class MediaCaptureDialogContent extends StatefulWidget {
  const MediaCaptureDialogContent({
    super.key,
    required this.videoState,
    required this.onCaptureImage,
  });

  final VideoPlayerState videoState;
  final Future<void> Function(
    ScreenshotSaveTarget target, {
    required bool includeDanmaku,
    required bool includeSubtitles,
  }) onCaptureImage;

  @override
  State<MediaCaptureDialogContent> createState() =>
      _MediaCaptureDialogContentState();
}

class _MediaCaptureDialogContentState extends State<MediaCaptureDialogContent>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController;
  late final TextEditingController _widthController;
  late final TextEditingController _heightController;
  late final List<TextEditingController> _startTimeControllers;
  late final List<TextEditingController> _endTimeControllers;
  late final FocusNode _widthFocusNode;
  late final FocusNode _heightFocusNode;
  late final List<FocusNode> _startTimeFocusNodes;
  late final List<FocusNode> _endTimeFocusNodes;
  final ScrollController _imageControlsScrollController = ScrollController();
  late double _startMillis;
  late double _endMillis;
  late final String? _sourceAtOpen;
  late final double _maximumMillis;
  late final ValueNotifier<(double, double)> _timeRange;
  final _framesPerSecond = ValueNotifier<int>(15);
  final _quality = ValueNotifier<GifExportQuality>(GifExportQuality.normal);
  String? _previewPath;
  Record? _previewSettings;

  Record get _currentSettings => (
        widget.videoState.currentResolvedMediaSource,
        _parseTimeParts(true),
        _parseTimeParts(false),
        _widthController.text,
        _heightController.text,
        _framesPerSecond.value,
        _quality.value,
      );

  String? get _currentPreview =>
      _previewSettings == _currentSettings && _validateSource() == null
          ? _previewPath
          : null;
  Uint8List? _imagePreviewBytes;
  bool _includeDanmaku = true;
  bool _includeSubtitles = true;
  bool _isRefreshingImagePreview = false;
  bool _isWorking = false;
  String? _workingLabel;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
    _sourceAtOpen = widget.videoState.currentResolvedMediaSource;
    final duration = widget.videoState.duration.inMilliseconds;
    // The form represents tenths, so labels and validation must agree at EOF.
    _maximumMillis = duration > 0 ? _floorToTenth(duration) : 0.0;
    _startMillis = _currentTime;
    _endMillis = (_startMillis + 5000).clamp(0, _maximumMillis).toDouble();
    if (_endMillis <= _startMillis) {
      _startMillis = (_maximumMillis - 5000).clamp(0, _maximumMillis);
      _endMillis = _maximumMillis;
    }
    _timeRange = ValueNotifier((_startMillis, _endMillis));
    _startTimeControllers = _timeControllersFor(_startMillis);
    _endTimeControllers = _timeControllersFor(_endMillis);
    _startTimeFocusNodes = List<FocusNode>.generate(
      3,
      (index) => FocusNode(debugLabel: 'gif-start-time-$index'),
    );
    _endTimeFocusNodes = List<FocusNode>.generate(
      3,
      (index) => FocusNode(debugLabel: 'gif-end-time-$index'),
    );
    _widthFocusNode = FocusNode(debugLabel: 'gif-width');
    _heightFocusNode = FocusNode(debugLabel: 'gif-height');
    final size = _recommendedSize();
    _widthController = TextEditingController(text: '${size.$1}');
    _heightController = TextEditingController(text: '${size.$2}');
    final supportsCompositedScreenshot =
        widget.videoState.player.getPlayerKernelName() != 'Erika';
    // 初值来自截图设置页(而非每次弹窗都重置);同时受内核合成截图能力约束
    _includeDanmaku = supportsCompositedScreenshot &&
        widget.videoState.screenshotCaptureIncludesDanmaku &&
        widget.videoState.danmakuVisible;
    _includeSubtitles = supportsCompositedScreenshot &&
        widget.videoState.screenshotCaptureIncludesSubtitles;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      // 等弹窗打开动画完成后再生成预览：全分辨率 toImage+JPEG 编码
      // 是 100-500ms 的重活，立即执行会阻塞动画线程导致打开掉帧。
      await Future<void>.delayed(const Duration(milliseconds: 350));
      if (mounted) unawaited(_refreshImagePreview());
    });
  }

  @override
  void dispose() {
    _tabController.dispose();
    _timeRange.dispose();
    _framesPerSecond.dispose();
    _quality.dispose();
    _widthController.dispose();
    _heightController.dispose();
    for (final controller in _startTimeControllers) {
      controller.dispose();
    }
    for (final controller in _endTimeControllers) {
      controller.dispose();
    }
    _widthFocusNode.dispose();
    _heightFocusNode.dispose();
    for (final focusNode in _startTimeFocusNodes) {
      focusNode.dispose();
    }
    for (final focusNode in _endTimeFocusNodes) {
      focusNode.dispose();
    }
    _imageControlsScrollController.dispose();
    final previewPath = _previewPath;
    if (previewPath != null) {
      unawaited(
          File(previewPath).delete().catchError((_) => File(previewPath)));
    }
    super.dispose();
  }

  (int, int) _sourceSize() {
    final video = widget.videoState.player.mediaInfo.video;
    if (video != null && video.isNotEmpty) {
      final codec = video.first.codec;
      if (codec.width > 0 && codec.height > 0) {
        return (codec.width, codec.height);
      }
    }
    final aspect = widget.videoState.aspectRatio > 0
        ? widget.videoState.aspectRatio
        : 16 / 9;
    return (1920, _even(1920 / aspect));
  }

  (int, int) _recommendedSize() {
    final source = _sourceSize();
    if (source.$1 <= 640) return source;
    return (640, _even(640 * source.$2 / source.$1));
  }

  int _even(num value) {
    final rounded = value.round().clamp(2, 8192);
    return rounded.isEven ? rounded : rounded - 1;
  }

  void _setOutputSize((int, int) size) {
    _widthController.text = '${size.$1}';
    _heightController.text = '${size.$2}';
  }

  static const int _minuteMillis = 60 * 1000;
  static const int _secondMillis = 1000;
  static const int _tenthMillis = 100;
  static double _floorToTenth(int value) =>
      (value ~/ _tenthMillis * _tenthMillis).toDouble();
  double get _currentTime =>
      _floorToTenth(widget.videoState.position.inMilliseconds)
          .clamp(0.0, _maximumMillis)
          .toDouble();

  (int, int, int) _timeParts(double milliseconds) {
    final totalTenths =
        (milliseconds.clamp(0, double.infinity) / _tenthMillis).floor();
    return (totalTenths ~/ 600, (totalTenths ~/ 10) % 60, totalTenths % 10);
  }

  List<TextEditingController> _timeControllersFor(double milliseconds) {
    final (minutes, seconds, tenths) = _timeParts(milliseconds);
    return [
      TextEditingController(text: minutes.toString().padLeft(2, '0')),
      TextEditingController(text: seconds.toString().padLeft(2, '0')),
      TextEditingController(text: tenths.toString()),
    ];
  }

  void _writeTimeControllers(bool start, double milliseconds) {
    final clamped = milliseconds.clamp(0, _maximumMillis).toDouble();
    final (minutes, seconds, tenths) = _timeParts(clamped);
    final controllers = start ? _startTimeControllers : _endTimeControllers;
    final parts = [
      minutes.toString().padLeft(2, '0'),
      seconds.toString().padLeft(2, '0'),
      tenths.toString(),
    ];
    for (var i = 0; i < parts.length; i++) {
      controllers[i].value = TextEditingValue(
        text: parts[i],
        selection: TextSelection.collapsed(offset: parts[i].length),
      );
    }
  }

  /// Reads the minutes / seconds / tenths boxes as one millisecond value.
  double? _parseTimeParts(bool start) {
    final controllers = start ? _startTimeControllers : _endTimeControllers;
    // An empty segment represents the zero shown by its hint. Keep an
    // entirely empty row invalid until the user supplies a new time.
    if (controllers.every((field) => field.text.isEmpty)) return null;
    int? part(int index) {
      final text = controllers[index].text.trim();
      return text.isEmpty ? 0 : int.tryParse(text);
    }

    final minutes = part(0);
    final seconds = part(1);
    final tenths = part(2);
    if (minutes == null || seconds == null || tenths == null) return null;
    if (minutes < 0 || seconds < 0 || tenths < 0) return null;
    return (minutes * _minuteMillis +
            seconds * _secondMillis +
            tenths * _tenthMillis)
        .toDouble();
  }

  String _formatTime(double milliseconds) {
    final (minutes, seconds, tenths) = _timeParts(milliseconds);
    return '${minutes.toString().padLeft(2, '0')}:'
        '${seconds.toString().padLeft(2, '0')}.$tenths';
  }

  void _publishTimeRange() {
    final valid =
        _parseTimeParts(true) != null && _parseTimeParts(false) != null;
    _timeRange.value = valid ? (_startMillis, _endMillis) : (0.0, 0.0);
  }

  void _handleTimeFieldsChanged({required bool start}) {
    final parsed = _parseTimeParts(start);
    if (parsed == null) {
      _publishTimeRange();
      return;
    }
    if (start) {
      _startMillis = parsed;
    } else {
      _endMillis = parsed;
    }
    // Editing text only changes these two labels, not the preview or form tree.
    _publishTimeRange();
  }

  void _normalizeTimeFields({required bool start}) {
    final parsed = _parseTimeParts(start);
    if (parsed == null) {
      _publishTimeRange();
      return;
    }
    final value = parsed.clamp(0, _maximumMillis).toDouble();
    if (start) {
      _startMillis = value;
    } else {
      _endMillis = value;
    }
    _writeTimeControllers(start, value);
    _publishTimeRange();
  }

  void _stepTimeSegment({
    required bool start,
    required int segment,
    required int delta,
  }) {
    final current = _parseTimeParts(start) ?? 0.0;
    final step = switch (segment) {
      0 => _minuteMillis,
      1 => _secondMillis,
      _ => _tenthMillis,
    };
    final next = (current + delta * step).clamp(0, _maximumMillis).toDouble();
    if (start) {
      _startMillis = next;
    } else {
      _endMillis = next;
    }
    _writeTimeControllers(start, next);
    _publishTimeRange();
  }

  TextInputType _numericFieldKeyboardType() {
    // Flutter's numeric keyboard can fail to appear on iOS 26 / iPadOS 26.
    // Use a text keyboard with digits-only formatters as a workaround
    // (flutter/flutter#181474, #181993).
    if (!kIsWeb &&
        defaultTargetPlatform == TargetPlatform.iOS &&
        PlatformInfo.isIOS26OrHigher()) {
      return TextInputType.text;
    }
    return TextInputType.number;
  }

  void _focusGifField(FocusNode focusNode) {
    if (_isWorking) return;
    focusNode.requestFocus();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !focusNode.hasFocus) return;
      final fieldContext = focusNode.context;
      if (fieldContext != null) {
        unawaited(Scrollable.ensureVisible(
          fieldContext,
          duration: const Duration(milliseconds: 180),
          alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
        ));
      }
      if (!kIsWeb &&
          (defaultTargetPlatform == TargetPlatform.iOS ||
              defaultTargetPlatform == TargetPlatform.android)) {
        unawaited(
            SystemChannels.textInput.invokeMethod<void>('TextInput.show'));
      }
    });
  }

  void _fillCurrentTime() {
    final current = _currentTime;
    final complete =
        _parseTimeParts(true) != null && _parseTimeParts(false) != null;
    final previousDuration =
        (complete ? _endMillis - _startMillis : 5000.0).clamp(500, 30000);
    _startMillis = current;
    _endMillis = (current + previousDuration).clamp(0, _maximumMillis);
    if (_endMillis <= _startMillis) {
      _startMillis = (_maximumMillis - 500).clamp(0, _maximumMillis);
      _endMillis = _maximumMillis;
    }
    _writeTimeControllers(true, _startMillis);
    _writeTimeControllers(false, _endMillis);
    _publishTimeRange();
  }

  String? _validateSource() {
    if (!widget.videoState.player.supportsGifExport) {
      return '当前平台暂不支持 Erika GIF 导出工具。';
    }
    final source = widget.videoState.currentResolvedMediaSource;
    if (source == null || source.trim().isEmpty) {
      return '没有可导出的媒体地址。';
    }
    if (source != _sourceAtOpen) return '媒体已切换，请重新打开截取窗口。';
    final start = _parseTimeParts(true);
    final end = _parseTimeParts(false);
    if (start == null || end == null) return '请输入有效的开始和结束时间。';
    if (start < 0 || end > _maximumMillis) return '时间范围不能超出视频时长。';
    if (end <= start) return '结束时间必须晚于开始时间。';
    if (end - start > 30000) return '单次 GIF 最长支持 30 秒。';
    final width = int.tryParse(_widthController.text);
    final height = int.tryParse(_heightController.text);
    if (width == null || height == null || width < 2 || height < 2) {
      return '请输入有效的输出尺寸。';
    }
    if (width > 4096 || height > 4096) return '输出尺寸不能超过 4096 × 4096。';
    return null;
  }

  Future<GifExportResult?> _exportTo(String outputPath, String label) async {
    final validation = _validateSource();
    if (validation != null) {
      BlurSnackBar.show(context, validation);
      return null;
    }
    final source = widget.videoState.currentResolvedMediaSource!;
    final start = _parseTimeParts(true)!;
    final end = _parseTimeParts(false)!;
    setState(() {
      _isWorking = true;
      _workingLabel = label;
    });
    try {
      final result = await widget.videoState.player.exportGif(
        GifExportRequest(
          inputUri: source,
          outputPath: outputPath,
          start: Duration(milliseconds: start.round()),
          end: Duration(milliseconds: end.round()),
          framesPerSecond: _framesPerSecond.value,
          outputWidth: int.parse(_widthController.text),
          outputHeight: int.parse(_heightController.text),
          quality: _quality.value,
        ),
      );
      return result;
    } catch (error) {
      if (mounted) BlurSnackBar.show(context, 'GIF 导出或保存失败：$error');
      return null;
    } finally {
      if (mounted) {
        setState(() {
          _isWorking = false;
          _workingLabel = null;
        });
      }
    }
  }

  Future<String?> _refreshPreview() async {
    final directory = await getTemporaryDirectory();
    final outputPath = p.join(
      directory.path,
      'nipaplay_gif_preview_${DateTime.now().microsecondsSinceEpoch}.gif',
    );
    if (!mounted) return null;
    final settings = _currentSettings;
    final result = await _exportTo(outputPath, '正在生成预览…');
    if (result == null || !mounted) return null;
    final previous = _previewPath;
    setState(() {
      _previewPath = result.outputPath;
      _previewSettings = settings;
    });
    if (previous != null && previous != result.outputPath) {
      unawaited(File(previous).delete().catchError((_) => File(previous)));
    }
    final current = _currentPreview;
    if (current == null) {
      BlurSnackBar.show(context, '媒体或导出参数已变化，请重试');
    }
    return current;
  }

  Future<void> _copyPreview() async {
    // 桌面端优先把文件本体写入剪贴板：粘贴到聊天软件即为动图附件，
    // 而不是一段需要手动打开的文件路径。
    if (ClipboardImageService.isSupported) {
      final path = await _persistPreviewForClipboard();
      if (!mounted || path == null) return;
      final copied = await ClipboardImageService.copyImageFile(
        path,
        mimeType: 'image/gif',
      );
      if (copied) {
        if (mounted) BlurSnackBar.show(context, 'GIF 已复制到剪贴板，可直接粘贴');
        return;
      }
      // 原生写入失败时回退为复制文件地址（旧行为）。
      await Clipboard.setData(ClipboardData(text: Uri.file(path).toString()));
      if (mounted) BlurSnackBar.show(context, 'GIF 文件地址已复制到剪贴板');
      return;
    }
    final path = _currentPreview ?? await _refreshPreview();
    if (path == null || !mounted) return;
    await Clipboard.setData(ClipboardData(text: Uri.file(path).toString()));
    if (mounted) BlurSnackBar.show(context, 'GIF 文件地址已复制到剪贴板');
  }

  /// 生成一份不会被弹窗销毁的 GIF 副本，供剪贴板粘贴使用。
  ///
  /// 预览文件位于系统临时目录且随弹窗关闭被删除，直接写入剪贴板会失效；
  /// 这里只做一次文件复制，避免重复执行昂贵的 GIF 编码。
  Future<String?> _persistPreviewForClipboard() async {
    var source = _currentPreview;
    if (source == null) {
      source = await _refreshPreview();
      if (source == null) return null;
    }
    try {
      final directory = Directory(
        p.join(
          (await getApplicationSupportDirectory()).path,
          'clipboard_gif_cache',
        ),
      );
      await directory.create(recursive: true);
      unawaited(_pruneClipboardCache(directory));
      final target = p.join(
        directory.path,
        'nipaplay_gif_${DateTime.now().microsecondsSinceEpoch}.gif',
      );
      return (await File(source).copy(target)).path;
    } catch (_) {
      return null;
    }
  }

  /// 清理过期的剪贴板缓存，避免其无限增长。
  Future<void> _pruneClipboardCache(Directory directory) async {
    final threshold = DateTime.now().subtract(const Duration(days: 7));
    try {
      await for (final entity in directory.list()) {
        if (entity is! File) continue;
        final stat = await entity.stat();
        if (stat.modified.isBefore(threshold)) {
          await entity.delete();
        }
      }
    } catch (_) {
      // 清理失败不影响复制流程。
    }
  }

  Future<void> _exportFile() async {
    final fileName = 'nipaplay_${DateTime.now().millisecondsSinceEpoch}.gif';
    try {
      if (!kIsWeb &&
          (defaultTargetPlatform == TargetPlatform.iOS ||
              defaultTargetPlatform == TargetPlatform.android)) {
        final directory = await getTemporaryDirectory();
        final result = await _exportTo(
          p.join(directory.path, fileName),
          '正在导出 GIF…',
        );
        if (result == null || !mounted) return;
        if (defaultTargetPlatform == TargetPlatform.android) {
          await PhotoLibraryService.saveTemporaryFileToPhotos(
            result.outputPath,
            mimeType: 'image/gif',
          );
          if (mounted) BlurSnackBar.show(context, 'GIF 已保存到相册');
        } else {
          await SystemShareService.share(
            filePath: result.outputPath,
            mimeType: 'image/gif',
            subject: 'NipaPlay GIF 动图',
          );
        }
        return;
      }

      final location = await getSaveLocation(
        suggestedName: fileName,
        acceptedTypeGroups: const [
          XTypeGroup(label: 'GIF 动图', extensions: ['gif']),
        ],
      );
      if (location == null || !mounted) return;
      final result = await _exportTo(location.path, '正在导出 GIF…');
      if (result != null && mounted) {
        BlurSnackBar.show(
          context,
          'GIF 已导出：${result.width}×${result.height}，${result.frameCount} 帧',
        );
      }
    } catch (error) {
      if (mounted) BlurSnackBar.show(context, 'GIF 导出失败：$error');
    }
  }

  bool get _supportsCompositedScreenshot =>
      widget.videoState.player.getPlayerKernelName() != 'Erika';

  Future<void> _refreshImagePreview() async {
    if (_isRefreshingImagePreview) return;
    setState(() => _isRefreshingImagePreview = true);
    final bytes = await widget.videoState.captureScreenshotPreview(
      includeDanmaku: _includeDanmaku,
      includeSubtitles: _includeSubtitles,
    );
    if (!mounted) return;
    setState(() {
      _imagePreviewBytes = bytes;
      _isRefreshingImagePreview = false;
    });
    if (bytes == null || bytes.isEmpty) {
      BlurSnackBar.show(context, '当前画面预览生成失败');
    }
  }

  Future<void> _captureImage(ScreenshotSaveTarget target) async {
    setState(() {
      _isWorking = true;
      _workingLabel =
          target == ScreenshotSaveTarget.photos ? '正在保存到相册…' : '正在保存截图…';
    });
    try {
      await widget.onCaptureImage(
        target,
        includeDanmaku: _includeDanmaku,
        includeSubtitles: _includeSubtitles,
      );
    } finally {
      if (mounted) {
        setState(() {
          _isWorking = false;
          _workingLabel = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final phoneLayout =
        AppDisplaySurfaceScope.of(context) == AppDisplaySurface.phone;
    final phoneLandscape = phoneLayout &&
        MediaQuery.orientationOf(context) == Orientation.landscape;
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 520),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('画面截取',
                        style: Theme.of(context).textTheme.titleLarge?.copyWith(
                              fontWeight: FontWeight.w700,
                            )),
                    if (!phoneLandscape)
                      Text('保存当前画面，或从正在播放的媒体生成 GIF 动图',
                          style: TextStyle(
                            color: colors.onSurface.withValues(alpha: 0.62),
                            fontSize: 13,
                          )),
                  ],
                ),
              ),
              if (!phoneLandscape)
                IconButton(
                  tooltip: '关闭',
                  onPressed:
                      _isWorking ? null : () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded),
                ),
            ],
          ),
          SizedBox(height: phoneLandscape ? 8 : 18),
          Container(
            decoration: BoxDecoration(
              color: colors.onSurface.withValues(alpha: 0.055),
              borderRadius: BorderRadius.circular(12),
            ),
            child: TabBar(
              controller: _tabController,
              onTap: phoneLayout ? (_) => setState(() {}) : null,
              dividerColor: Colors.transparent,
              indicatorSize: TabBarIndicatorSize.tab,
              tabs: phoneLandscape
                  ? const [Tab(text: '图片截取'), Tab(text: 'GIF 截取')]
                  : const [
                      Tab(text: '图片截取', icon: Icon(Icons.image_outlined)),
                      Tab(text: 'GIF 截取', icon: Icon(Icons.gif_box_outlined)),
                    ],
            ),
          ),
          SizedBox(height: phoneLandscape ? 8 : 18),
          if (phoneLayout)
            _tabController.index == 0
                ? _buildImageTab(colors,
                    phoneLayout: true, phoneLandscape: phoneLandscape)
                : _buildGifTab(colors,
                    phoneLayout: true, phoneLandscape: phoneLandscape)
          else
            SizedBox(
              height: 430,
              child: TabBarView(
                controller: _tabController,
                children: [_buildImageTab(colors), _buildGifTab(colors)],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildImageTab(ColorScheme colors,
      {bool phoneLayout = false, bool phoneLandscape = false}) {
    return LayoutBuilder(builder: (context, constraints) {
      final wide = constraints.maxWidth >= 760;
      final preview = _Panel(
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (_imagePreviewBytes != null)
              Padding(
                padding: const EdgeInsets.all(12),
                child: Image.memory(
                  _imagePreviewBytes!,
                  fit: BoxFit.contain,
                  gaplessPlayback: true,
                ),
              )
            else
              Center(
                child: Icon(
                  Icons.image_outlined,
                  size: 72,
                  color: colors.onSurface.withValues(alpha: 0.22),
                ),
              ),
            if (_isRefreshingImagePreview)
              ColoredBox(
                color: colors.surface.withValues(alpha: 0.7),
                child: const Center(child: CircularProgressIndicator()),
              ),
          ],
        ),
      );
      final actionButtons = <Widget>[
        OutlinedButton.icon(
          onPressed: _isWorking ? null : _refreshImagePreview,
          icon: const Icon(Icons.refresh_rounded),
          label: const Text('刷新预览'),
        ),
        const SizedBox(height: 10),
        if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) ...[
          FilledButton.icon(
            onPressed: _isWorking
                ? null
                : () => unawaited(_captureImage(ScreenshotSaveTarget.photos)),
            icon: const Icon(Icons.photo_library_outlined),
            label: const Text('保存到相册'),
          ),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: _isWorking
                ? null
                : () => unawaited(_captureImage(ScreenshotSaveTarget.file)),
            icon: const Icon(Icons.folder_outlined),
            label: const Text('保存到文件'),
          ),
        ] else
          FilledButton.icon(
            onPressed: _isWorking
                ? null
                : () => unawaited(
                      _captureImage(!kIsWeb &&
                              defaultTargetPlatform == TargetPlatform.android
                          ? ScreenshotSaveTarget.photos
                          : ScreenshotSaveTarget.file),
                    ),
            icon: const Icon(Icons.camera_alt_outlined),
            label: const Text('立即截取'),
          ),
      ];
      final controlsContent = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '图片截取设置',
            style: Theme.of(context).textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
          ),
          const SizedBox(height: 4),
          Text(
            _supportsCompositedScreenshot
                ? '预览与导出会按下方叠加内容设置生成。'
                : 'Erika 当前输出视频原始帧，截图不包含字幕和弹幕。',
            style: TextStyle(
              color: colors.onSurface.withValues(alpha: 0.58),
              fontSize: 12,
              height: 1.4,
            ),
          ),
          SizedBox(height: phoneLandscape ? 10 : 18),
          if (phoneLandscape) ...[
            ...actionButtons,
            const SizedBox(height: 10),
          ],
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: const Text('包含弹幕'),
            subtitle: const Text('将当前屏幕上的弹幕合成到截图'),
            value: _includeDanmaku,
            onChanged: !_supportsCompositedScreenshot || _isWorking
                ? null
                : (value) {
                    setState(() => _includeDanmaku = value);
                    unawaited(_refreshImagePreview());
                  },
          ),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: const Text('包含字幕'),
            subtitle: const Text('将当前外挂字幕合成到截图'),
            value: _includeSubtitles,
            onChanged: !_supportsCompositedScreenshot || _isWorking
                ? null
                : (value) {
                    setState(() => _includeSubtitles = value);
                    unawaited(_refreshImagePreview());
                  },
          ),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: const Text('裁剪黑边'),
            subtitle: const Text('截图不包含视频画面外的上下/左右黑边'),
            value: widget.videoState.screenshotCropLetterbox,
            onChanged: !_supportsCompositedScreenshot || _isWorking
                ? null
                : (value) {
                    unawaited(
                      widget.videoState.setScreenshotCropLetterbox(value),
                    );
                    unawaited(_refreshImagePreview());
                  },
          ),
          if (!phoneLandscape) ...[
            const SizedBox(height: 18),
            ...actionButtons,
          ],
        ],
      );
      final controls = _Panel(
        child: Padding(
          padding: const EdgeInsets.all(22),
          child: phoneLayout
              ? controlsContent
              : Scrollbar(
                  controller: _imageControlsScrollController,
                  thumbVisibility: true,
                  child: SingleChildScrollView(
                    controller: _imageControlsScrollController,
                    child: controlsContent,
                  ),
                ),
        ),
      );
      if (phoneLandscape) {
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(flex: 9, child: SizedBox(height: 230, child: preview)),
            const SizedBox(width: 16),
            Expanded(flex: 11, child: controls),
          ],
        );
      }
      if (phoneLayout) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(height: 230, child: preview),
            const SizedBox(height: 16),
            controls,
          ],
        );
      }
      if (wide) {
        return Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(flex: 11, child: preview),
            const SizedBox(width: 18),
            Expanded(flex: 9, child: controls),
          ],
        );
      }
      return ListView(
        children: [
          SizedBox(height: 230, child: preview),
          const SizedBox(height: 16),
          SizedBox(height: 350, child: controls),
        ],
      );
    });
  }

  Widget _buildGifTab(ColorScheme colors,
      {bool phoneLayout = false, bool phoneLandscape = false}) {
    final preview = RepaintBoundary(
      key: const ValueKey('gif-preview'),
      child: _buildPreview(colors),
    );
    final settings = _buildSettings(colors,
        phoneLayout: phoneLayout, phoneLandscape: phoneLandscape);
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 820;
        if (phoneLandscape) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(flex: 9, child: SizedBox(height: 230, child: preview)),
              const SizedBox(width: 16),
              Expanded(flex: 11, child: settings),
            ],
          );
        }
        if (phoneLayout) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(height: 250, child: preview),
              const SizedBox(height: 16),
              settings,
            ],
          );
        }
        if (wide) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(flex: 11, child: preview),
              const SizedBox(width: 18),
              Expanded(flex: 10, child: settings),
            ],
          );
        }
        return ListView(
          children: [
            SizedBox(height: 250, child: preview),
            const SizedBox(height: 16),
            settings,
          ],
        );
      },
    );
  }

  Widget _buildPreview(ColorScheme colors) {
    return _Panel(
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (_previewPath != null)
            RepaintBoundary(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Image.file(
                  File(_previewPath!),
                  key: ValueKey(_previewPath),
                  fit: BoxFit.contain,
                  gaplessPlayback: true,
                ),
              ),
            )
          else
            Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.gif_box_outlined,
                    size: 72, color: colors.onSurface.withValues(alpha: 0.22)),
                const SizedBox(height: 12),
                Text('调整参数后刷新预览',
                    style: TextStyle(
                      color: colors.onSurface.withValues(alpha: 0.55),
                    )),
              ],
            ),
          Positioned(
            left: 12,
            top: 12,
            child: ValueListenableBuilder<(double, double)>(
              valueListenable: _timeRange,
              builder: (context, range, _) => _Badge(
                icon: Icons.play_circle_outline_rounded,
                text: '${_formatTime(range.$1)} – ${_formatTime(range.$2)}',
              ),
            ),
          ),
          if (_isWorking)
            ColoredBox(
              color: colors.surface.withValues(alpha: 0.74),
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircularProgressIndicator(color: AppAccentColors.current),
                    const SizedBox(height: 14),
                    Text(_workingLabel ?? '正在处理…'),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildSettings(ColorScheme colors,
      {bool phoneLayout = false, bool phoneLandscape = false}) {
    final actions = Wrap(
      alignment: WrapAlignment.end,
      spacing: 8,
      runSpacing: 8,
      children: [
        _actionButton(Icons.refresh_rounded, '刷新预览', _refreshPreview),
        if (ClipboardImageService.isSupported)
          _actionButton(Icons.copy_rounded, '复制到剪贴板', _copyPreview),
        _actionButton(Icons.save_alt_rounded, '导出动图文件', _exportFile,
            primary: true),
        if (!phoneLandscape)
          _actionButton(Icons.close_rounded, '关闭',
              () async => Navigator.of(context).pop()),
      ],
    );
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('GIF 导出设置',
            style: Theme.of(context).textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                )),
        const SizedBox(height: 4),
        Text('独立导出，不会中断当前播放。最长 30 秒。',
            style: TextStyle(
                color: colors.onSurface.withValues(alpha: 0.58), fontSize: 12)),
        if (phoneLandscape) ...[
          const SizedBox(height: 10),
          actions,
        ],
        const SizedBox(height: 14),
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(child: _sectionLabel('时间范围')),
            _smallAction('填入当前时间', _fillCurrentTime),
          ],
        ),
        _buildTimeRow(start: true, colors: colors),
        const SizedBox(height: 10),
        _buildTimeRow(start: false, colors: colors),
        const SizedBox(height: 6),
        Align(
          alignment: Alignment.centerRight,
          child: ValueListenableBuilder<(double, double)>(
            valueListenable: _timeRange,
            builder: (context, range, _) => Text(
              range.$2 > range.$1
                  ? '共 ${((range.$2 - range.$1) / 1000).toStringAsFixed(1)} 秒'
                  : '时间范围无效',
              style: TextStyle(
                color: range.$2 > range.$1
                    ? colors.onSurface.withValues(alpha: 0.68)
                    : colors.error,
              ),
            ),
          ),
        ),
        const SizedBox(height: 14),
        _sectionLabel('输出尺寸'),
        Row(
          children: [
            Expanded(
              child: _numberField(
                _widthController,
                _widthFocusNode,
                '宽度',
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Text('×',
                  style: TextStyle(
                      color: colors.onSurface.withValues(alpha: 0.5))),
            ),
            Expanded(
              child: _numberField(
                _heightController,
                _heightFocusNode,
                '高度',
              ),
            ),
            const SizedBox(width: 8),
            _smallAction('推荐', () => _setOutputSize(_recommendedSize())),
            const SizedBox(width: 6),
            _smallAction('原始', () => _setOutputSize(_sourceSize())),
          ],
        ),
        const SizedBox(height: 12),
        RepaintBoundary(
          key: const ValueKey('gif-frame-rate'),
          child: ValueListenableBuilder<int>(
            valueListenable: _framesPerSecond,
            child: _sectionLabel('帧率'),
            builder: (context, fps, label) => Column(
              children: [
                Row(
                  children: [
                    Expanded(child: label!),
                    Text('$fps fps',
                        style: TextStyle(color: AppAccentColors.current)),
                  ],
                ),
                Slider(
                  min: 5,
                  max: 30,
                  divisions: 25,
                  value: fps.toDouble(),
                  onChanged: _isWorking
                      ? null
                      : (value) => _framesPerSecond.value = value.round(),
                ),
              ],
            ),
          ),
        ),
        _sectionLabel('输出质量'),
        ValueListenableBuilder<GifExportQuality>(
          valueListenable: _quality,
          builder: (context, quality, _) => SegmentedButton<GifExportQuality>(
            segments: const [
              ButtonSegment(
                value: GifExportQuality.normal,
                icon: Icon(Icons.bolt_rounded),
                label: Text('普通'),
              ),
              ButtonSegment(
                value: GifExportQuality.high,
                icon: Icon(Icons.auto_awesome_rounded),
                label: Text('高质量'),
              ),
            ],
            selected: {quality},
            onSelectionChanged:
                _isWorking ? null : (value) => _quality.value = value.first,
          ),
        ),
        if (!phoneLandscape) ...[
          const SizedBox(height: 18),
          actions,
        ],
      ],
    );
    return _Panel(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: phoneLayout ? content : SingleChildScrollView(child: content),
      ),
    );
  }

  Widget _sectionLabel(String text) => Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Text(text,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
      );

  Widget _numberField(
      TextEditingController controller, FocusNode focusNode, String label) {
    return TextField(
      controller: controller,
      focusNode: focusNode,
      enabled: !_isWorking,
      keyboardType: _numericFieldKeyboardType(),
      textInputAction: TextInputAction.done,
      onTap: () => _focusGifField(focusNode),
      onTapOutside: (_) => FocusManager.instance.primaryFocus?.unfocus(),
      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
      decoration: InputDecoration(
        labelText: label,
        isDense: true,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
      ),
    );
  }

  Widget _buildTimeRow({required bool start, required ColorScheme colors}) {
    final controllers = start ? _startTimeControllers : _endTimeControllers;
    final focusNodes = start ? _startTimeFocusNodes : _endTimeFocusNodes;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          start ? '开始时间' : '结束时间',
          style: TextStyle(
            fontSize: 12,
            color: colors.onSurface.withValues(alpha: 0.7),
          ),
        ),
        const SizedBox(height: 4),
        Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onFocusChange: (hasFocus) {
            if (!hasFocus) _normalizeTimeFields(start: start);
          },
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: _timeSegmentField(
                  controller: controllers[0],
                  focusNode: focusNodes[0],
                  label: '分',
                  hint: '00',
                  maxLength: 4,
                  start: start,
                  segment: 0,
                ),
              ),
              _timeSeparator(':', colors),
              Expanded(
                child: _timeSegmentField(
                  controller: controllers[1],
                  focusNode: focusNodes[1],
                  label: '秒',
                  hint: '00',
                  maxLength: 2,
                  start: start,
                  segment: 1,
                ),
              ),
              _timeSeparator('.', colors),
              Expanded(
                child: _timeSegmentField(
                  controller: controllers[2],
                  focusNode: focusNodes[2],
                  label: '小数',
                  hint: '0',
                  maxLength: 1,
                  start: start,
                  segment: 2,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _timeSeparator(String symbol, ColorScheme colors) => SizedBox(
        width: 12,
        height: 44,
        child: Center(
          child: Text(
            symbol,
            style: TextStyle(
              color: colors.onSurface.withValues(alpha: 0.8),
              fontSize: 24,
              fontWeight: FontWeight.w800,
              height: 1,
            ),
          ),
        ),
      );

  Widget _timeSegmentField({
    required TextEditingController controller,
    required FocusNode focusNode,
    required String label,
    required String hint,
    required int maxLength,
    required bool start,
    required int segment,
  }) {
    return ListenableBuilder(
      listenable: focusNode,
      builder: (context, _) {
        final focused = focusNode.hasFocus;
        return TextFieldTapRegion(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: TextField(
                  key: ValueKey('gif-time-${start ? 'start' : 'end'}-$segment'),
                  controller: controller,
                  focusNode: focusNode,
                  enabled: !_isWorking,
                  keyboardType: _numericFieldKeyboardType(),
                  textInputAction: TextInputAction.done,
                  onTapOutside: (_) =>
                      FocusManager.instance.primaryFocus?.unfocus(),
                  textAlign: TextAlign.center,
                  maxLength: maxLength,
                  buildCounter: (
                    BuildContext context, {
                    required int currentLength,
                    required bool isFocused,
                    required int? maxLength,
                  }) =>
                      null,
                  inputFormatters: [
                    FilteringTextInputFormatter.digitsOnly,
                    LengthLimitingTextInputFormatter(maxLength),
                  ],
                  onTap: () => _focusGifField(focusNode),
                  onChanged: (_) => _handleTimeFieldsChanged(start: start),
                  onSubmitted: (_) => _normalizeTimeFields(start: start),
                  decoration: InputDecoration(
                    labelText: label,
                    hintText: hint,
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 10,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                ),
              ),
              SizedBox(
                width: 24,
                child: focused
                    ? Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _timeStepButton(
                            icon: Icons.arrow_drop_up_rounded,
                            tooltip: '增加$label',
                            onPressed: _isWorking
                                ? null
                                : () => _stepTimeSegment(
                                      start: start,
                                      segment: segment,
                                      delta: 1,
                                    ),
                          ),
                          _timeStepButton(
                            icon: Icons.arrow_drop_down_rounded,
                            tooltip: '减少$label',
                            onPressed: _isWorking
                                ? null
                                : () => _stepTimeSegment(
                                      start: start,
                                      segment: segment,
                                      delta: -1,
                                    ),
                          ),
                        ],
                      )
                    : null,
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _timeStepButton({
    required IconData icon,
    required String tooltip,
    required VoidCallback? onPressed,
  }) {
    return Focus(
      canRequestFocus: false,
      descendantsAreFocusable: false,
      child: Tooltip(
        message: tooltip,
        child: InkResponse(
          onTap: onPressed,
          radius: 18,
          containedInkWell: true,
          child: SizedBox(
            width: 24,
            height: 24,
            child: Icon(icon, size: 24),
          ),
        ),
      ),
    );
  }

  Widget _smallAction(String label, VoidCallback action) => TextButton(
        onPressed: _isWorking ? null : action,
        child: Text(label),
      );

  Widget _actionButton(
    IconData icon,
    String label,
    Future<void> Function() action, {
    bool primary = false,
  }) {
    final callback = _isWorking ? null : () => unawaited(action());
    return primary
        ? FilledButton.icon(
            onPressed: callback, icon: Icon(icon), label: Text(label))
        : OutlinedButton.icon(
            onPressed: callback, icon: Icon(icon), label: Text(label));
  }
}

class _Panel extends StatelessWidget {
  const _Panel({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.onSurface.withValues(alpha: 0.045),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: colors.onSurface.withValues(alpha: 0.09)),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: Material(type: MaterialType.transparency, child: child),
      ),
    );
  }
}

class _Badge extends StatelessWidget {
  const _Badge({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.62),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: Colors.white70),
          const SizedBox(width: 6),
          Text(text, style: const TextStyle(color: Colors.white, fontSize: 12)),
        ],
      ),
    );
  }
}
