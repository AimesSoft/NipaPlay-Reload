import 'dart:io';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:file_selector/file_selector.dart';
import 'package:intl/intl.dart';
import 'package:nipaplay/services/debug_log_service.dart';
import 'package:nipaplay/widgets/debug_log_scroll_controller.dart';
import 'package:nipaplay/services/log_share_service.dart';
import 'package:nipaplay/utils/settings_storage.dart';
import 'package:nipaplay/themes/nipaplay/widgets/blur_snackbar.dart';
import 'package:nipaplay/themes/nipaplay/widgets/blur_dialog.dart';
import 'package:nipaplay/themes/nipaplay/widgets/hover_scale_text_button.dart';
import 'package:nipaplay/themes/nipaplay/widgets/keyboard_activatable.dart';
import 'package:nipaplay/themes/nipaplay/widgets/bounce_hover_scale.dart';
import 'package:nipaplay/themes/nipaplay/widgets/blur_dropdown.dart';
import 'package:nipaplay/themes/nipaplay/widgets/fluent_settings_switch.dart';
import 'package:nipaplay/themes/nipaplay/widgets/glass_bottom_sheet.dart';
import 'package:nipaplay/themes/nipaplay/widgets/tvos_remote_text_input_scope.dart';
import 'package:nipaplay/themes/nipaplay/widgets/large_screen_focusable_action.dart';
import 'package:nipaplay/themes/nipaplay/widgets/large_screen_mode_scope.dart';
import 'package:nipaplay/themes/nipaplay/widgets/large_screen_view_container.dart';
import 'package:kmbal_ionicons/kmbal_ionicons.dart';
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:nipaplay/utils/app_accent_color.dart';

/// 调试日志查看器页面
/// 提供日志查看、搜索、过滤和导出功能
class DebugLogViewerPage extends StatefulWidget {
  const DebugLogViewerPage({super.key});

  @override
  State<DebugLogViewerPage> createState() => _DebugLogViewerPageState();
}

class _DebugLogViewerPageState extends State<DebugLogViewerPage>
    with TickerProviderStateMixin {
  final _scrollController = DebugLogScrollController();
  late TextEditingController _searchController;
  late GlobalKey<State> _levelDropdownKey;
  late GlobalKey<State> _tagDropdownKey;

  bool _showTimestamp = true;
  bool get _autoScroll => _scrollController.enabled;
  bool _isMoreOptionsHovered = false;
  bool _isMoreOptionsFocused = false;
  String _selectedLevel = '全部';
  String _selectedTag = '全部';
  String _searchQuery = '';
  final _logService = DebugLogService();
  late final _view = DebugLogView(_logService);
  final List<String> _logLevels = ['全部', 'DEBUG', 'INFO', 'WARN', 'ERROR'];

  bool get _isLargeScreen => NipaplayLargeScreenModeScope.isActiveOf(context);

  @override
  void initState() {
    super.initState();
    _searchController = TextEditingController();
    _levelDropdownKey = GlobalKey();
    _tagDropdownKey = GlobalKey();
    _searchController.addListener(_onSearchChanged);

    _logService.addListener(_handleLogsUpdated);

    // 加载保存的设置
    _loadSettings();
  }

  @override
  void dispose() {
    _logService.removeListener(_handleLogsUpdated);
    _searchController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  void _onSearchChanged() {
    if (_searchQuery == _searchController.text) return;
    setState(() {
      _searchQuery = _searchController.text;
    });
  }

  // 加载保存的设置
  Future<void> _loadSettings() async {
    final showTimestamp = await SettingsStorage.loadBool(
        'debug_log_show_timestamp',
        defaultValue: true);
    final autoScroll = await SettingsStorage.loadBool('debug_log_auto_scroll',
        defaultValue: false);

    if (mounted) {
      setState(() {
        _showTimestamp = showTimestamp;
        _scrollController.enabled = autoScroll;
      });
    }
  }

  void _handleLogsUpdated() {
    if (_selectedTag != '全部' && !_logService.hasTag(_selectedTag)) {
      setState(() => _selectedTag = '全部');
    }
    _scrollController.followLatest();
  }

  List<LogEntry> _getFilteredLogs() => _view.entries(
        level: _selectedLevel == '全部' ? null : _selectedLevel,
        tag: _selectedTag == '全部' ? null : _selectedTag,
        search: _searchQuery,
      );

  Color _getLevelColor(String level) {
    switch (level) {
      case 'ERROR':
        return Colors.red;
      case 'WARN':
        return Colors.orange;
      case 'INFO':
        return Colors.blue;
      case 'DEBUG':
      default:
        return Colors.grey;
    }
  }

  Widget _buildLogEntryContent(LogEntry entry, {required bool compact}) {
    final colorScheme = Theme.of(context).colorScheme;
    final timestamp = entry.timestamp;
    final meta = [
      if (_showTimestamp)
        Text(
          '${timestamp.hour.toString().padLeft(2, '0')}:'
          '${timestamp.minute.toString().padLeft(2, '0')}:'
          '${timestamp.second.toString().padLeft(2, '0')}',
          style: TextStyle(
            color: colorScheme.onSurface.withValues(alpha: 0.54),
            fontSize: 12,
            fontFamily: 'monospace',
          ),
        ),
      _badge(entry.level, _getLevelColor(entry.level), Colors.white,
          bold: true),
      _badge(entry.tag, colorScheme.onSurface.withValues(alpha: 0.12),
          colorScheme.onSurface.withValues(alpha: 0.8)),
    ];
    final message = Text(
      entry.message,
      style: TextStyle(
        color: colorScheme.onSurface,
        fontSize: 13,
        fontFamily: 'monospace',
      ),
    );
    if (compact) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8,
        children: [
          Wrap(spacing: 8, runSpacing: 4, children: meta),
          message,
        ],
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 8,
      children: [
        ...meta.take(meta.length - 1),
        Flexible(child: meta.last),
        Expanded(flex: 3, child: message),
      ],
    );
  }

  Widget _badge(String text, Color background, Color foreground,
      {bool bold = false}) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(3),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Text(
          text,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: foreground,
            fontSize: 10,
            fontWeight: bold ? FontWeight.bold : null,
          ),
        ),
      ),
    );
  }

  void _clearLogs() {
    final colorScheme = Theme.of(context).colorScheme;
    BlurDialog.show(
      context: context,
      title: '确认清空',
      content: '确定要清空所有日志吗？此操作无法撤销。',
      actionsBuilder: (dialogContext) => [
        HoverScaleTextButton(
          onPressed: () => Navigator.pop(dialogContext),
          child: Text('取消',
              style: TextStyle(
                  color: colorScheme.onSurface.withValues(alpha: 0.7))),
        ),
        HoverScaleTextButton(
          onPressed: () {
            Navigator.pop(dialogContext);
            DebugLogService().clearLogs();
            BlurSnackBar.show(context, '日志已清空');
          },
          child: const Text('确认', style: TextStyle(color: Colors.red)),
        ),
      ],
    );
  }

  void _exportLogs() {
    final logService = DebugLogService();
    final exportText = logService.exportLogs();

    Clipboard.setData(ClipboardData(text: exportText));
    BlurSnackBar.show(context, '日志已复制到剪贴板');
  }

  Future<void> _exportLogsToFile() async {
    try {
      final logService = DebugLogService();
      final exportText = logService.exportLogs();

      // 生成文件名：NipaPlay_YYYY-MM-DD_HH-mm-ss.txt
      final now = DateTime.now();
      final formatter = DateFormat('yyyy-MM-dd_HH-mm-ss');
      final fileName = 'NipaPlay_${formatter.format(now)}.txt';

      // 使用file_selector弹出保存对话框
      final savePath = await getSaveLocation(
        suggestedName: fileName,
        acceptedTypeGroups: [
          const XTypeGroup(
            label: '文本文件',
            extensions: ['txt'],
          ),
        ],
      );

      if (savePath != null) {
        // 写入文件
        final file = File(savePath.path);
        await file.writeAsString(exportText, encoding: utf8);

        if (mounted) {
          BlurSnackBar.show(context, '日志已导出到: ${savePath.path}');
        }
      }
    } catch (e) {
      if (mounted) {
        BlurSnackBar.show(context, '导出失败: $e');
      }
    }
  }

  void _copyLogEntry(LogEntry entry) {
    Clipboard.setData(ClipboardData(text: entry.toFormattedString()));
    BlurSnackBar.show(context, '日志条目已复制');
  }

  void _showLogStatistics() {
    final logService = DebugLogService();
    final stats = logService.getLogStatistics();
    final colorScheme = Theme.of(context).colorScheme;

    final contentBuffer = StringBuffer();
    contentBuffer.writeln('总计: ${stats['total'] ?? 0} 条\n');

    final levelStats = stats.entries
        .where((entry) => entry.key.startsWith('level_'))
        .map((entry) => '${entry.key.substring(6)}: ${entry.value} 条')
        .join('\n');

    contentBuffer.write(levelStats);

    BlurDialog.show(
      context: context,
      title: '日志统计',
      content: contentBuffer.toString(),
      actionsBuilder: (dialogContext) => [
        HoverScaleTextButton(
          onPressed: () => Navigator.pop(dialogContext),
          child: Text('关闭', style: TextStyle(color: colorScheme.onSurface)),
        ),
      ],
    );
  }

  // 显示更多选项对话框
  void _showMoreOptions(BuildContext context) {
    if (_isLargeScreen) {
      NipaplayLargeScreenViewContainer.show<void>(
        context: context,
        title: '终端输出选项',
        subtitle: '选择日志显示、导出与清理操作',
        maxWidth: 760,
        maxHeightFactor: 0.82,
        autofocusClose: false,
        builder: (_) => SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: _buildMoreOptionsContent(context),
        ),
      );
      return;
    }
    GlassBottomSheet.show(
      context: context,
      title: '终端输出选项',
      height: MediaQuery.of(context).size.height * 0.6,
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: _buildMoreOptionsContent(context),
      ),
    );
  }

  Widget _buildMoreOptionsContent(BuildContext context) {
    return Column(
      children: [
        // 显示时间戳开关
        _buildOptionItem(
          icon: Icons.access_time,
          title: '显示时间戳',
          isSwitch: true,
          switchValue: _showTimestamp,
          onSwitchChanged: (value) {
            setState(() {
              _showTimestamp = value;
            });
            SettingsStorage.saveBool('debug_log_show_timestamp', value);
            Navigator.pop(context);
          },
        ),

        const SizedBox(height: 12),

        // 自动滚动开关
        _buildOptionItem(
          icon: Icons.auto_awesome,
          title: '自动滚动',
          isSwitch: true,
          switchValue: _autoScroll,
          onSwitchChanged: (value) {
            setState(() {
              _scrollController.enabled = value;
            });
            SettingsStorage.saveBool('debug_log_auto_scroll', value);
            Navigator.pop(context);
          },
        ),

        const SizedBox(height: 20),

        // 分隔线
        Divider(
            color:
                Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.3)),

        const SizedBox(height: 12),

        // 统计信息
        _buildOptionItem(
          icon: Icons.bar_chart,
          title: '统计信息',
          onTap: () {
            Navigator.pop(context);
            _showLogStatistics();
          },
        ),

        const SizedBox(height: 12),

        // 导出全部
        _buildOptionItem(
          icon: Icons.copy_all,
          title: Platform.isWindows || Platform.isMacOS || Platform.isLinux
              ? '导出到文件'
              : '导出全部',
          onTap: () {
            Navigator.pop(context);
            if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
              _exportLogsToFile();
            } else {
              _exportLogs();
            }
          },
        ),

        // PC端额外显示复制到剪贴板选项
        if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) ...[
          const SizedBox(height: 12),
          _buildOptionItem(
            icon: Icons.content_copy,
            title: '复制到剪贴板',
            onTap: () {
              Navigator.pop(context);
              _exportLogs();
            },
          ),
        ],

        const SizedBox(height: 12),

        // 分享二维码选项
        _buildOptionItem(
          icon: Icons.qr_code,
          title: '分享二维码',
          onTap: () {
            Navigator.pop(context);
            Future.microtask(() {
              if (mounted) {
                _showQRCode();
              }
            });
          },
        ),

        const SizedBox(height: 12),

        // 清空日志
        _buildOptionItem(
          icon: Icons.clear_all,
          title: '清空日志',
          iconColor: Colors.red,
          textColor: Colors.red,
          onTap: () {
            Navigator.pop(context);
            _clearLogs();
          },
        ),

        // 添加底部边距，确保最后一项可以完全显示
        const SizedBox(height: 16),
      ],
    );
  }

  Widget _buildOptionItem({
    required IconData icon,
    required String title,
    Color? iconColor,
    Color? textColor,
    bool isSwitch = false,
    bool? switchValue,
    Function(bool)? onSwitchChanged,
    VoidCallback? onTap,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final item = Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: isSwitch ? null : onTap,
        splashColor: Colors.transparent,
        highlightColor: Colors.transparent,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Row(
            children: [
              Icon(
                icon,
                color:
                    iconColor ?? colorScheme.onSurface.withValues(alpha: 0.7),
                size: 20,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    color: textColor ?? colorScheme.onSurface,
                    fontSize: 16,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              if (isSwitch)
                FluentSettingsSwitch(
                  value: switchValue ?? false,
                  onChanged: onSwitchChanged,
                )
              else
                Icon(
                  Icons.chevron_right,
                  color: colorScheme.onSurface.withValues(alpha: 0.54),
                  size: 20,
                ),
            ],
          ),
        ),
      ),
    );
    if (!_isLargeScreen) return item;
    return NipaplayLargeScreenFocusableAction(
      onActivate: isSwitch
          ? () => onSwitchChanged?.call(!(switchValue ?? false))
          : onTap,
      borderRadius: BorderRadius.circular(10),
      focusScale: 1,
      child: ExcludeFocus(child: item),
    );
  }

  // 显示二维码对话框
  Future<void> _showQRCode() async {
    if (!mounted) return;
    debugPrint('[QRCode] 开始生成二维码...');

    try {
      debugPrint('[QRCode] 开始上传日志');
      // 上传日志并获取URL
      final url = await LogShareService.uploadLogs();
      debugPrint('[QRCode] 获取到URL: $url');

      if (!mounted) return;

      debugPrint('[QRCode] 显示二维码对话框');
      final colorScheme = Theme.of(context).colorScheme;
      await BlurDialog.show(
        context: context,
        title: '扫描二维码查看日志',
        contentWidget: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(8),
              ),
              child: QrImageView(
                data: url,
                version: QrVersions.auto,
                size: 200.0,
                backgroundColor: Colors.white,
              ),
            ),
            const SizedBox(height: 20),
            Text(
              '日志将在1小时后自动删除',
              style: TextStyle(
                color: colorScheme.onSurface.withValues(alpha: 0.7),
                fontSize: 12,
              ),
            ),
          ],
        ),
        actions: [
          HoverScaleTextButton(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: url));
              if (mounted) {
                BlurSnackBar.show(context, '链接已复制到剪贴板');
              }
            },
            child: Text('复制链接', style: TextStyle(color: colorScheme.onSurface)),
          ),
        ],
      );
      debugPrint('[QRCode] 二码对话框显示完成');
    } catch (e) {
      debugPrint('[QRCode] 发生错误: $e');
      if (!mounted) return;

      BlurSnackBar.show(context, '生成二维码失败: $e');
    }
  }

  Widget _buildFilter({
    required String label,
    required bool compact,
    required GlobalKey<State> dropdownKey,
    required List<String> values,
    required String selected,
    required ValueChanged<String> onSelected,
  }) {
    final colors = Theme.of(context).colorScheme;
    return BlurDropdown<String>(
      dropdownKey: dropdownKey,
      items: [
        for (final value in values)
          DropdownMenuItemData(
            title: value,
            value: value,
            isSelected: value == selected,
          ),
      ],
      onItemSelected: onSelected,
      controlBuilder: (context, selection) {
        final labelText = Text(label,
            style: TextStyle(
              color: colors.onSurface.withValues(alpha: .7),
              fontSize: 13,
            ));
        final value = Row(children: [
          Expanded(
            child: Text(
              selection,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: colors.onSurface, fontSize: 14),
            ),
          ),
          const Icon(Icons.keyboard_arrow_down, size: 18),
        ]);
        return DecoratedBox(
          decoration: BoxDecoration(
            color: colors.onSurface.withValues(alpha: .06),
            border: Border.all(color: colors.onSurface.withValues(alpha: .15)),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
            child: compact
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [labelText, value])
                : Row(
                    spacing: 8, children: [labelText, Expanded(child: value)]),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      final compact = constraints.maxWidth <
          MediaQuery.textScalerOf(context).scale(14) * 36;
      return NotificationListener<ScrollNotification>(
        onNotification: _scrollController.onScroll,
        child: _buildViewer(context, compact: compact),
      );
    });
  }

  Widget _buildViewer(BuildContext context, {required bool compact}) {
    final colorScheme = Theme.of(context).colorScheme;
    return ChangeNotifierProvider.value(
      value: _logService,
      child: Column(
        children: [
          // 工具栏
          Container(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                // 搜索框
                TvOSRemoteTextInputControl(
                  title: '搜索日志内容',
                  child: TextField(
                    controller: _searchController,
                    cursorColor: AppAccentColors.current,
                    style: TextStyle(color: colorScheme.onSurface),
                    decoration: InputDecoration(
                      hintText: '搜索日志内容...',
                      hintStyle: TextStyle(
                          color: colorScheme.onSurface.withValues(alpha: 0.54)),
                      prefixIcon: Icon(Icons.search,
                          color: colorScheme.onSurface.withValues(alpha: 0.54)),
                      border: OutlineInputBorder(
                        borderSide: BorderSide(
                            color:
                                colorScheme.onSurface.withValues(alpha: 0.3)),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderSide: BorderSide(
                            color: AppAccentColors.current, width: 2),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 12),

                // 过滤器和控制按钮
                Row(
                  children: [
                    Expanded(
                      child: _buildFilter(
                        label: '级别',
                        compact: compact,
                        dropdownKey: _levelDropdownKey,
                        values: _logLevels,
                        selected: _selectedLevel,
                        onSelected: (level) =>
                            setState(() => _selectedLevel = level),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Selector<DebugLogService, List<String>>(
                        selector: (_, logs) => logs.tags,
                        builder: (context, tags, _) => _buildFilter(
                          label: '标签',
                          compact: compact,
                          dropdownKey: _tagDropdownKey,
                          values: ['全部', ...tags.where((tag) => tag != '全部')],
                          selected: _selectedTag,
                          onSelected: (tag) => setState(() => _selectedTag =
                              _logService.hasTag(tag) ? tag : '全部'),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    // 选项按钮
                    KeyboardActivatable(
                      onActivate: () => _showMoreOptions(context),
                      onFocusChange: (focused) =>
                          setState(() => _isMoreOptionsFocused = focused),
                      child: MouseRegion(
                        onEnter: (_) =>
                            setState(() => _isMoreOptionsHovered = true),
                        onExit: (_) =>
                            setState(() => _isMoreOptionsHovered = false),
                        cursor: SystemMouseCursors.click,
                        child: GestureDetector(
                          onTap: () => _showMoreOptions(context),
                          child: BounceHoverScale(
                            isHovered:
                                _isMoreOptionsHovered || _isMoreOptionsFocused,
                            isPressed: false,
                            child: Icon(
                              Ionicons.ellipsis_vertical,
                              color: (_isMoreOptionsHovered ||
                                      _isMoreOptionsFocused)
                                  ? AppAccentColors.current
                                  : colorScheme.onSurface,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),

          // 日志状态栏 - 使用Consumer监听状态
          Consumer<DebugLogService>(
            builder: (context, logService, child) {
              final filteredLogs = _getFilteredLogs();

              return Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                color: colorScheme.onSurface.withValues(alpha: 0.1),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  alignment: WrapAlignment.spaceBetween,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 8,
                      children: [
                        Icon(
                          logService.isCollecting
                              ? Icons.fiber_manual_record
                              : Icons.stop,
                          color: logService.isCollecting
                              ? Colors.green
                              : Colors.red,
                          size: 12,
                        ),
                        Flexible(
                            child: Text(
                          logService.isCollecting ? '正在收集日志' : '日志收集已停止',
                          style: TextStyle(
                            color: colorScheme.onSurface.withValues(alpha: .7),
                            fontSize: 12,
                          ),
                        )),
                      ],
                    ),
                    Text(
                      '显示 ${filteredLogs.length}/${logService.logCount} 条',
                      style: TextStyle(
                          color: colorScheme.onSurface.withValues(alpha: 0.7),
                          fontSize: 12),
                    ),
                  ],
                ),
              );
            },
          ),

          // 日志列表 - 使用Consumer监听内容变化
          Expanded(
            child: Consumer<DebugLogService>(
              builder: (context, logService, child) {
                final filteredLogs = _getFilteredLogs();
                final window = _scrollController.window(filteredLogs);

                return filteredLogs.isEmpty
                    ? Center(
                        child: Text(
                          '暂无日志',
                          style: TextStyle(
                              color:
                                  colorScheme.onSurface.withValues(alpha: 0.54),
                              fontSize: 16),
                        ),
                      )
                    : CustomScrollView(
                        controller: _scrollController,
                        center: window.center,
                        anchor: window.anchor,
                        slivers: window.slivers((context, entry) {
                          final entryContent = Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 16, vertical: 8),
                            decoration: BoxDecoration(
                              border: Border(
                                bottom: BorderSide(
                                  color: colorScheme.onSurface
                                      .withValues(alpha: 0.1),
                                  width: 0.5,
                                ),
                              ),
                            ),
                            child:
                                _buildLogEntryContent(entry, compact: compact),
                          );
                          if (_isLargeScreen) {
                            return Padding(
                              padding: const EdgeInsets.fromLTRB(8, 2, 8, 2),
                              child: NipaplayLargeScreenFocusableAction(
                                onActivate: () => _copyLogEntry(entry),
                                borderRadius: BorderRadius.circular(8),
                                focusScale: 1,
                                child: entryContent,
                              ),
                            );
                          }

                          return InkWell(
                            onTap: () => _copyLogEntry(entry),
                            onLongPress: () {
                              // 显示详细信息
                              final detailsContent = '时间: ${entry.timestamp}\n'
                                  '级别: ${entry.level}\n'
                                  '标签: ${entry.tag}\n'
                                  '内容: ${entry.message}';

                              BlurDialog.show(
                                context: context,
                                title: '日志详细信息',
                                content: detailsContent,
                                actionsBuilder: (dialogContext) => [
                                  HoverScaleTextButton(
                                    onPressed: () =>
                                        Navigator.pop(dialogContext),
                                    child: Text('关闭',
                                        style: TextStyle(
                                            color: colorScheme.onSurface)),
                                  ),
                                  HoverScaleTextButton(
                                    onPressed: () {
                                      Navigator.pop(dialogContext);
                                      _copyLogEntry(entry);
                                    },
                                    child: Text('复制',
                                        style: TextStyle(
                                            color: colorScheme.onSurface)),
                                  ),
                                ],
                              );
                            },
                            child: entryContent,
                          );
                        }),
                      );
              },
            ),
          ),
        ],
      ),
    );
  }
}
