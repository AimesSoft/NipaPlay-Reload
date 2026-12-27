import 'package:nipaplay/themes/cupertino/cupertino_adaptive_platform_ui.dart';
import 'package:nipaplay/themes/cupertino/cupertino_imports.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'package:nipaplay/services/debug_log_service.dart';
import 'package:nipaplay/widgets/debug_log_scroll_controller.dart';
import 'package:nipaplay/services/log_share_service.dart';
import 'package:nipaplay/utils/settings_storage.dart';
import 'package:nipaplay/themes/cupertino/widgets/cupertino_bottom_sheet.dart';

class CupertinoDebugLogViewerSheet extends StatefulWidget {
  const CupertinoDebugLogViewerSheet({super.key});

  @override
  State<CupertinoDebugLogViewerSheet> createState() =>
      _CupertinoDebugLogViewerSheetState();
}

class _CupertinoDebugLogViewerSheetState
    extends State<CupertinoDebugLogViewerSheet> {
  final _scrollController = DebugLogScrollController();
  final TextEditingController _searchController = TextEditingController();

  final List<String> _logLevels = const [
    '全部',
    'DEBUG',
    'INFO',
    'WARN',
    'ERROR'
  ];
  final _logService = DebugLogService();
  late final _view = DebugLogView(_logService);

  double _scrollOffset = 0;
  String _selectedLevel = '全部';
  String _selectedTag = '全部';
  String _searchQuery = '';
  bool _showTimestamp = true;
  bool get _autoScroll => _scrollController.enabled;
  bool _isUploading = false;

  @override
  void initState() {
    super.initState();
    _logService.addListener(_handleLogsUpdated);
    _searchController.addListener(_handleSearchChanged);
    _scrollController.addListener(_handleScroll);
    _loadPreferences();
  }

  @override
  void dispose() {
    _scrollController.removeListener(_handleScroll);
    _scrollController.dispose();
    _searchController
      ..removeListener(_handleSearchChanged)
      ..dispose();
    _logService.removeListener(_handleLogsUpdated);
    super.dispose();
  }

  void _handleScroll() {
    if (!mounted) return;
    _scrollOffset = _scrollController.position.extentBefore;
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return;
    CupertinoBottomSheetScope.maybeOf(context)
        ?.pageController
        .setTitleOpacity((1 - _scrollOffset / 18).clamp(0.0, 1.0));
  }

  void _handleSearchChanged() {
    if (_searchQuery == _searchController.text) return;
    setState(() {
      _searchQuery = _searchController.text;
    });
  }

  void _handleLogsUpdated() {
    if (!mounted) return;
    setState(() {
      if (_selectedTag != '全部' && !_logService.hasTag(_selectedTag)) {
        _selectedTag = '全部';
      }
    });
    _scrollController.followLatest();
  }

  Future<void> _loadPreferences() async {
    final showTimestamp = await SettingsStorage.loadBool(
      'debug_log_show_timestamp',
      defaultValue: true,
    );
    final autoScroll = await SettingsStorage.loadBool(
      'debug_log_auto_scroll',
      defaultValue: false,
    );
    if (!mounted) return;
    setState(() {
      _showTimestamp = showTimestamp;
      _scrollController.enabled = autoScroll;
    });
  }

  List<LogEntry> _filteredLogs() => _view.entries(
        level: _selectedLevel == '全部' ? null : _selectedLevel,
        tag: _selectedTag == '全部' ? null : _selectedTag,
        search: _searchQuery,
      );

  Future<void> _pickLevel() async {
    final result = await CupertinoBottomSheet.showSelection<String>(
      context: context,
      title: '选择日志级别',
      options: [
        for (final level in _logLevels)
          CupertinoBottomSheetOption(
            label: level,
            value: level,
            selected: level == _selectedLevel,
          ),
      ],
    );
    if (result != null && mounted) {
      setState(() {
        _selectedLevel = result;
      });
    }
  }

  Future<void> _pickTag() async {
    final result = await CupertinoBottomSheet.showSelection<String>(
      context: context,
      title: '选择日志标签',
      options: [
        for (final tag in [
          '全部',
          ..._logService.tags.where((tag) => tag != '全部')
        ])
          CupertinoBottomSheetOption(
            label: tag,
            value: tag,
            selected: tag == _selectedTag,
          ),
      ],
    );
    if (result != null && mounted) {
      setState(() {
        _selectedTag = _logService.hasTag(result) ? result : '全部';
      });
    }
  }

  Future<void> _copyLogEntry(LogEntry entry) async {
    await Clipboard.setData(ClipboardData(text: entry.toFormattedString()));
    if (!mounted) return;
    AdaptiveSnackBar.show(
      context,
      message: '该条日志已复制',
      type: AdaptiveSnackBarType.success,
    );
  }

  Future<void> _copyAllLogs() async {
    final logs = _logService.logEntries;
    if (logs.isEmpty) {
      AdaptiveSnackBar.show(
        context,
        message: '当前没有可复制的日志',
        type: AdaptiveSnackBarType.warning,
      );
      return;
    }
    final buffer = StringBuffer();
    for (final entry in logs) {
      buffer.writeln(entry.toFormattedString());
    }
    await Clipboard.setData(ClipboardData(text: buffer.toString()));
    if (!mounted) return;
    AdaptiveSnackBar.show(
      context,
      message: '所有日志已复制到剪贴板',
      type: AdaptiveSnackBarType.success,
    );
  }

  void _clearLogs() {
    _logService.clearLogs();
    AdaptiveSnackBar.show(
      context,
      message: '日志已清空',
      type: AdaptiveSnackBarType.success,
    );
  }

  Future<void> _showQRCode() async {
    if (_isUploading) return;
    setState(() {
      _isUploading = true;
    });
    try {
      final url = await LogShareService.uploadLogs();
      if (!mounted) return;
      await CupertinoBottomSheet.show(
        context: context,
        title: '扫描二维码查看日志',
        floatingTitle: true,
        child: _CupertinoLogQrSheet(url: url),
      );
    } catch (e) {
      if (mounted) {
        AdaptiveSnackBar.show(
          context,
          message: '生成二维码失败: $e',
          type: AdaptiveSnackBarType.error,
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _isUploading = false;
        });
      }
    }
  }

  void _toggleTimestamp(bool value) {
    setState(() {
      _showTimestamp = value;
    });
    SettingsStorage.saveBool('debug_log_show_timestamp', value);
  }

  void _toggleAutoScroll(bool value) {
    setState(() {
      _scrollController.enabled = value;
    });
    SettingsStorage.saveBool('debug_log_auto_scroll', value);
  }

  @override
  Widget build(BuildContext context) {
    final logs = _filteredLogs();
    final window = _scrollController.window(logs);
    final double titleOpacity =
        window.center != null && _scrollController.following
            ? 0
            : (1.0 - (_scrollOffset / 18.0)).clamp(0.0, 1.0);

    return NotificationListener<ScrollNotification>(
      onNotification: _scrollController.onScroll,
      child: DefaultTextStyle(
        style: CupertinoTheme.of(context).textTheme.textStyle,
        child: CupertinoBottomSheetContentLayout(
          controller: _scrollController,
          center: window.center,
          anchor: window.anchor,
          floatingTitleOpacity: titleOpacity,
          sliversBuilder: (context, topSpacing) {
            return [
              SliverToBoxAdapter(
                child: _buildControlCard(context, topSpacing),
              ),
              SliverToBoxAdapter(
                child: _buildStatusRow(context),
              ),
              if (logs.isEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: Center(
                    child: Text(
                      '尚未收集到日志，尝试执行一些操作后再试。',
                      style: TextStyle(
                        color: CupertinoDynamicColor.resolve(
                          CupertinoColors.secondaryLabel,
                          context,
                        ),
                      ),
                      textAlign: TextAlign.center,
                    ),
                  ),
                )
              else
                ...window.slivers(_buildLogEntry),
              const SliverPadding(padding: EdgeInsets.only(bottom: 32)),
            ];
          },
        ),
      ),
    );
  }

  Widget _buildControlCard(BuildContext context, double topSpacing) {
    final Color cardColor = CupertinoDynamicColor.resolve(
      CupertinoColors.secondarySystemGroupedBackground,
      context,
    );
    return Padding(
      padding: EdgeInsets.fromLTRB(20, topSpacing, 20, 16),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: cardColor,
          borderRadius: BorderRadius.circular(20),
        ),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            children: [
              CupertinoSearchTextField(
                controller: _searchController,
                placeholder: '搜索日志内容...',
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 12,
                runSpacing: 12,
                children: [
                  _buildFilterButton(
                    context,
                    icon: CupertinoIcons.line_horizontal_3_decrease,
                    label: '级别',
                    value: _selectedLevel,
                    onTap: _pickLevel,
                  ),
                  _buildFilterButton(
                    context,
                    icon: CupertinoIcons.tag,
                    label: '标签',
                    value: _selectedTag,
                    onTap: _pickTag,
                  ),
                ],
              ),
              const SizedBox(height: 16),
              LayoutBuilder(builder: (context, constraints) {
                final timestamp = _buildToggleRow(
                  context,
                  label: '显示时间戳',
                  value: _showTimestamp,
                  onChanged: _toggleTimestamp,
                );
                final scroll = _buildToggleRow(
                  context,
                  label: '自动滚动',
                  value: _autoScroll,
                  onChanged: _toggleAutoScroll,
                );
                // Leave each switch room for its track, padding and the longer label.
                final labelWidth =
                    MediaQuery.textScalerOf(context).scale(13) * 5;
                if (constraints.maxWidth < 2 * (labelWidth + 86) + 12) {
                  return Column(spacing: 12, children: [timestamp, scroll]);
                }
                return Row(spacing: 12, children: [
                  Expanded(child: timestamp),
                  Expanded(child: scroll),
                ]);
              }),
              const SizedBox(height: 16),
              Wrap(
                spacing: 12,
                runSpacing: 12,
                children: [
                  _buildActionButton(
                    context,
                    icon: CupertinoIcons.doc_on_doc,
                    label: '复制全部',
                    onPressed: _copyAllLogs,
                  ),
                  _buildActionButton(
                    context,
                    background: CupertinoColors.quaternarySystemFill,
                    foreground: CupertinoColors.label,
                    icon: CupertinoIcons.qrcode,
                    label: '生成二维码',
                    loading: _isUploading,
                    onPressed: _showQRCode,
                  ),
                  _buildActionButton(
                    context,
                    foreground: CupertinoColors.systemRed,
                    background: CupertinoDynamicColor.resolve(
                      CupertinoColors.systemRed,
                      context,
                    ).withValues(alpha: 0.12),
                    icon: CupertinoIcons.delete,
                    label: '清空日志',
                    onPressed: _clearLogs,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildStatusRow(BuildContext context) {
    final Color textColor = CupertinoDynamicColor.resolve(
      CupertinoColors.secondaryLabel,
      context,
    );
    final logs = _filteredLogs();
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        spacing: 8,
        runSpacing: 4,
        children: [
          Text(
            '显示 ${logs.length} 条 / 共 ${_logService.logCount} 条',
            style: TextStyle(fontSize: 13, color: textColor),
          ),
          Text(
            _logService.isCollecting ? '收集中' : '已暂停',
            style: TextStyle(
              fontSize: 13,
              color: _logService.isCollecting
                  ? CupertinoDynamicColor.resolve(
                      CupertinoColors.activeBlue,
                      context,
                    )
                  : CupertinoDynamicColor.resolve(
                      CupertinoColors.systemGrey2,
                      context,
                    ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLogEntry(BuildContext context, LogEntry entry) {
    final Color background = CupertinoDynamicColor.resolve(
      CupertinoColors.systemBackground,
      context,
    );
    final Color secondary = CupertinoDynamicColor.resolve(
      CupertinoColors.secondaryLabel,
      context,
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 6),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: background,
          borderRadius: BorderRadius.circular(16),
          boxShadow: [
            BoxShadow(
              color: CupertinoColors.black.withValues(alpha: 0.05),
              blurRadius: 8,
              offset: const Offset(0, 2),
            ),
          ],
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        if (_showTimestamp)
                          Text(
                            _formatTimestamp(entry.timestamp),
                            style: TextStyle(
                              fontSize: 12,
                              color: secondary,
                              fontFeatures: const [
                                FontFeature.tabularFigures()
                              ],
                            ),
                          ),
                        _buildLevelBadge(context, entry.level),
                        Text(
                          entry.tag,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 13, color: secondary),
                        ),
                      ],
                    ),
                  ),
                  CupertinoButton(
                    padding: const EdgeInsets.all(4),
                    minimumSize: const Size.square(36),
                    onPressed: () => _copyLogEntry(entry),
                    child: const Icon(
                      CupertinoIcons.doc_on_doc,
                      size: 16,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                entry.message,
                style: TextStyle(
                  color: CupertinoDynamicColor.resolve(
                      CupertinoColors.label, context),
                  fontSize: 14,
                  height: 1.4,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildLevelBadge(BuildContext context, String level) {
    final color = CupertinoDynamicColor.resolve(
        switch (level) {
          'ERROR' => CupertinoColors.systemRed,
          'WARN' => CupertinoColors.systemOrange,
          'INFO' => CupertinoColors.activeBlue,
          _ => CupertinoColors.systemGrey,
        },
        context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        level,
        style: TextStyle(
          fontSize: 11,
          color: color,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.2,
        ),
      ),
    );
  }

  Widget _buildFilterButton(
    BuildContext context, {
    required IconData icon,
    required String label,
    required String value,
    required VoidCallback onTap,
  }) {
    final Color borderColor = CupertinoDynamicColor.resolve(
      CupertinoColors.separator,
      context,
    );
    final Color textColor = CupertinoDynamicColor.resolve(
      CupertinoColors.label,
      context,
    );
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: borderColor),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 16, color: textColor),
            const SizedBox(width: 6),
            Flexible(
                child: Text(
              '$label：$value',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 13, color: textColor),
            )),
            const SizedBox(width: 4),
            Icon(
              CupertinoIcons.chevron_down,
              size: 12,
              color: textColor.withValues(alpha: 0.6),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildToggleRow(
    BuildContext context, {
    required String label,
    required bool value,
    required ValueChanged<bool> onChanged,
  }) {
    final Color textColor = CupertinoDynamicColor.resolve(
      CupertinoColors.label,
      context,
    );
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: CupertinoDynamicColor.resolve(
          CupertinoColors.systemFill,
          context,
        ),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: TextStyle(fontSize: 13, color: textColor),
            ),
          ),
          CupertinoSwitch(
            value: value,
            onChanged: onChanged,
          ),
        ],
      ),
    );
  }

  Widget _buildActionButton(
    BuildContext context, {
    required IconData icon,
    required String label,
    required VoidCallback onPressed,
    Color? background,
    Color? foreground,
    bool loading = false,
  }) {
    final theme = CupertinoTheme.of(context);
    final textColor = CupertinoDynamicColor.resolve(
      foreground ?? theme.primaryContrastingColor,
      context,
    );
    return CupertinoButton(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      minimumSize: const Size.square(44),
      color: CupertinoDynamicColor.resolve(
          background ?? theme.primaryColor, context),
      onPressed: loading ? null : onPressed,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (loading)
            const CupertinoActivityIndicator(radius: 7)
          else
            Icon(icon, size: 16, color: textColor),
          const SizedBox(width: 6),
          Flexible(
              child: Text(
            loading ? '生成中...' : label,
            textAlign: TextAlign.center,
            style: TextStyle(color: textColor),
          )),
        ],
      ),
    );
  }

  String _formatTimestamp(DateTime time) {
    final hh = time.hour.toString().padLeft(2, '0');
    final mm = time.minute.toString().padLeft(2, '0');
    final ss = time.second.toString().padLeft(2, '0');
    return '$hh:$mm:$ss';
  }
}

class _CupertinoLogQrSheet extends StatelessWidget {
  const _CupertinoLogQrSheet({required this.url});

  final String url;

  @override
  Widget build(BuildContext context) {
    return CupertinoBottomSheetContentLayout(
      sliversBuilder: (context, topSpacing) => [
        SliverToBoxAdapter(
          child: SafeArea(
            top: false,
            bottom: true,
            child: Padding(
              padding: EdgeInsets.fromLTRB(20, topSpacing, 20, 32),
              child: Column(
                children: [
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: CupertinoColors.white,
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: QrImageView(
                      data: url,
                      version: QrVersions.auto,
                      size: 220,
                      backgroundColor: CupertinoColors.white,
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    '日志链接将在 1 小时后失效，请尽快扫描或分享。',
                    style: TextStyle(
                      fontSize: 13,
                      color: CupertinoDynamicColor.resolve(
                        CupertinoColors.secondaryLabel,
                        context,
                      ),
                    ),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 16),
                  CupertinoButton.filled(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 10),
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: url));
                      AdaptiveSnackBar.show(
                        context,
                        message: '链接已复制',
                        type: AdaptiveSnackBarType.success,
                      );
                    },
                    child: const SizedBox(
                      width: double.infinity,
                      child: Center(child: Text('复制链接')),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}
