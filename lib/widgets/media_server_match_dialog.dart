import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:nipaplay/media_library/adaptive_media_library_primitives.dart';
import 'package:nipaplay/services/media_server_danmaku_match.dart';
import 'package:nipaplay/themes/nipaplay/widgets/settings_no_ripple_theme.dart';
import 'package:nipaplay/themes/nipaplay/widgets/tvos_remote_text_input_scope.dart';

/// Shared manual matcher for episodes and movies on both media servers.
class MediaServerMatchDialog extends StatefulWidget {
  const MediaServerMatchDialog({
    super.key,
    required this.matches,
    required this.seriesName,
    required this.episodeName,
    required this.indexNumber,
  });

  final List<MediaServerMatchEntry> matches;
  final String? seriesName;
  final String episodeName;
  final int? indexNumber;

  @override
  State<MediaServerMatchDialog> createState() => _MediaServerMatchDialogState();
}

class _MediaServerMatchDialogState extends State<MediaServerMatchDialog> {
  final _search = TextEditingController();
  final _list = ScrollController();
  late List<MediaServerMatchEntry> _matches = widget.matches;
  List<MediaServerMatchEntry> _episodes = const [];
  MediaServerMatchEntry? _anime;
  MediaServerMatchEntry? _episode;
  int _generation = 0;
  bool _busy = false;
  bool _searched = false;

  @override
  void dispose() {
    _search.dispose();
    _list.dispose();
    super.dispose();
  }

  Future<void> _performSearch() async {
    final keyword = _search.text.trim();
    if (keyword.isEmpty) return;
    final generation = ++_generation;
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _searched = true;
    });
    final matches = await MediaServerDanmakuMatch.searchAnime(keyword);
    if (!mounted || generation != _generation) return;
    setState(() {
      _busy = false;
      _matches = matches;
    });
  }

  Future<void> _loadEpisodes(MediaServerMatchEntry anime) async {
    final id = int.tryParse(anime['animeId'].toString());
    if (id == null || id <= 0) return;
    final generation = ++_generation;
    bool cancelled() => !mounted || generation != _generation;
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _anime = anime;
      _episodes = const [];
      _episode = null;
    });
    final episodes = await MediaServerDanmakuMatch.getEpisodes(
      id,
      anime['animeTitle']?.toString() ?? '',
      isCancelled: cancelled,
    );
    if (cancelled()) return;
    final selected = MediaServerDanmakuMatch.episodeForNumber(
      episodes,
      widget.indexNumber,
    );
    setState(() {
      _busy = false;
      _episodes = episodes;
      _episode = selected;
    });

    // Keep exact matches in view even for large seasons. The list remains lazy.
    if (selected == null) return;
    final index = episodes.indexOf(selected);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (cancelled() || !_list.hasClients || _episode != selected) return;
      final position = _list.position;
      final offset =
          (index + 0.5) * _rowHeight - position.viewportDimension / 2;
      _list.jumpTo(offset.clamp(0.0, position.maxScrollExtent));
    });
  }

  void _backToAnime() {
    ++_generation;
    setState(() {
      _busy = false;
      _anime = null;
      _episode = null;
      _episodes = const [];
    });
  }

  void _confirm() {
    final episode = _episode;
    final anime = _anime;
    if (episode == null || anime == null) return;
    Navigator.of(context).pop(<String, dynamic>{
      ...anime,
      'episodeId': episode['episodeId'],
      'episodeTitle': episode['episodeTitle'],
    });
  }

  double get _rowHeight {
    final scale = MediaQuery.textScalerOf(context);
    return 24 + (scale.scale(15) + scale.scale(12)) * 1.4;
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final compact = MediaQuery.sizeOf(context).shortestSide < 600;
    final blur = !SettingsVisualScope.isBlurDisabled(context);
    final surface = colors.brightness == Brightness.dark
        ? Color.alphaBlend(
            colors.onSurface.withValues(alpha: 0.075), colors.surface)
        : colors.surface;
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(18),
      side: BorderSide(color: colors.onSurface.withValues(alpha: 0.13)),
    );
    Widget content = ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 640, maxHeight: 620),
      child: ColoredBox(
        color: surface.withValues(alpha: blur ? 0.94 : 1),
        child: LayoutBuilder(builder: (context, constraints) {
          final short = constraints.maxHeight < 370;
          final tiny = constraints.maxHeight < 245 ||
              MediaQuery.textScalerOf(context).scale(16) > 28;
          final header = _header(context, short);
          final footer = _footer(context);
          // Let the controls scroll with the results when the keyboard or
          // enlarged system fonts leave too little space for a fixed header.
          if (tiny) {
            return CustomScrollView(
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              slivers: [
                SliverToBoxAdapter(child: header),
                if (_busy || _entries.isEmpty)
                  SliverToBoxAdapter(
                      child: SizedBox(height: 72, child: _status()))
                else
                  SliverList.builder(
                    itemCount: _entries.length,
                    itemBuilder: _row,
                  ),
                SliverToBoxAdapter(child: footer),
              ],
            );
          }
          return Column(
            children: [
              header,
              Expanded(
                child: _busy || _entries.isEmpty
                    ? _status()
                    : ListView.builder(
                        controller: _list,
                        key: ValueKey(_anime?['animeId']),
                        padding: EdgeInsets.zero,
                        keyboardDismissBehavior:
                            ScrollViewKeyboardDismissBehavior.onDrag,
                        itemCount: _entries.length,
                        itemExtent: _rowHeight,
                        itemBuilder: _row,
                      ),
              ),
              footer,
            ],
          );
        }),
      ),
    );
    if (blur) {
      content = BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: 14, sigmaY: 14),
        child: content,
      );
    }
    return PopScope<Object?>(
      canPop: _anime == null,
      onPopInvokedWithResult: (popped, _) {
        if (!popped && _anime != null) _backToAnime();
      },
      child: Dialog(
        insetPadding: EdgeInsets.all(compact ? 12 : 28),
        shape: shape,
        clipBehavior: Clip.antiAlias,
        backgroundColor: Colors.transparent,
        child: content,
      ),
    );
  }

  List<MediaServerMatchEntry> get _entries =>
      _anime == null ? _matches : _episodes;

  Widget _header(BuildContext context, bool short) {
    final theme = Theme.of(context);
    final current = [
      if (widget.seriesName?.trim().isNotEmpty == true)
        widget.seriesName!.trim(),
      if (widget.indexNumber != null) '第 ${widget.indexNumber} 集',
      if (widget.episodeName.trim().isNotEmpty) widget.episodeName.trim(),
    ].join(' · ');
    return Padding(
      padding: EdgeInsets.fromLTRB(16, short ? 4 : 12, 10, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              if (_anime != null)
                if (MediaQuery.sizeOf(context).width >= 480)
                  TextButton.icon(
                    onPressed: _backToAnime,
                    style: TextButton.styleFrom(
                      foregroundColor: theme.colorScheme.onSurface,
                      padding: const EdgeInsets.only(right: 18),
                    ),
                    icon: const Icon(Icons.arrow_back_rounded, size: 18),
                    label: const Text('返回动画选择'),
                  )
                else
                  IconButton(
                    onPressed: _backToAnime,
                    tooltip: '返回动画选择',
                    icon: const Icon(Icons.arrow_back_rounded),
                  ),
              Expanded(
                child: Text(
                  _anime?['animeTitle']?.toString() ?? '选择匹配的动画',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontSize: 18,
                    fontWeight: FontWeight.w600,
                    color: theme.colorScheme.onSurface,
                  ),
                ),
              ),
              IconButton(
                tooltip: '取消匹配并返回',
                onPressed: () =>
                    Navigator.of(context).pop({'__cancel__': true}),
                icon: const Icon(Icons.close),
              ),
            ],
          ),
          if (!short && current.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 12, right: 12),
              child: Tooltip(
                message: current,
                child: Text(
                  current,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.7),
                  ),
                ),
              ),
            ),
          if (_anime == null)
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: TvOSRemoteTextInputControl(
                title: '手动搜索动画名称',
                child: TextField(
                  controller: _search,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (_) => _performSearch(),
                  decoration: InputDecoration(
                    hintText: '搜索动画名称',
                    isDense: true,
                    filled: true,
                    fillColor:
                        theme.colorScheme.onSurface.withValues(alpha: 0.055),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide.none,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    suffixIcon: IconButton(
                      tooltip: '搜索',
                      icon: const Icon(Icons.search_rounded),
                      onPressed: _performSearch,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _status() {
    if (_busy) return const Center(child: AdaptiveMediaActivityIndicator());
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14),
        child: Text(
          _anime != null
              ? '没有可用的剧集，请返回选择其他动画'
              : _searched
                  ? '没有找到匹配的动画，请尝试其他名称'
                  : '未找到匹配结果，请手动搜索动画名称',
          style:
              TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant),
          textAlign: TextAlign.center,
        ),
      ),
    );
  }

  Widget _row(BuildContext context, int index) {
    final entry = _entries[index];
    final episode = _anime != null;
    final selected = episode && entry == _episode;
    final colors = Theme.of(context).colorScheme;
    final title = (entry[episode ? 'episodeTitle' : 'animeTitle'] ?? '')
        .toString()
        .trim();
    final number = entry['episodeNumber'] ?? entry['episodeIndex'];
    final subtitle = entry['typeDescription']?.toString() ?? '';
    final secondary = colors.onSurface.withValues(alpha: 0.7);
    final highlight = Color.alphaBlend(
      colors.onSurface.withValues(alpha: 0.35),
      colors.primary,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
      child: Material(
        color: selected
            ? colors.primary.withValues(alpha: 0.15)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        clipBehavior: Clip.antiAlias,
        child: Semantics(
          selected: selected,
          button: true,
          child: InkWell(
            onTap: () {
              if (episode) {
                setState(() => _episode = entry);
              } else {
                _loadEpisodes(entry);
              }
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              child: Row(
                children: [
                  if (episode && number != null)
                    Padding(
                      padding: const EdgeInsets.only(right: 12),
                      child: SizedBox(
                        width: MediaQuery.textScalerOf(context)
                            .scale(60)
                            .clamp(54, 92),
                        child: Text(
                          '第 $number 集',
                          overflow: TextOverflow.ellipsis,
                          maxLines: 1,
                          style: TextStyle(
                            fontSize: 13,
                            color: selected ? highlight : secondary,
                            fontWeight: FontWeight.w600,
                            fontFeatures: const [
                              ui.FontFeature.tabularFigures()
                            ],
                          ),
                        ),
                      ),
                    ),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title.isEmpty
                              ? (subtitle.isEmpty ? '未命名剧集' : subtitle)
                              : title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 15,
                            height: 1.3,
                            color: colors.onSurface,
                            fontWeight:
                                selected ? FontWeight.w600 : FontWeight.w500,
                          ),
                        ),
                        if (title.isNotEmpty && subtitle.isNotEmpty)
                          Text(
                            subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              height: 1.3,
                              color: secondary,
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Icon(
                    !episode
                        ? Icons.chevron_right_rounded
                        : selected
                            ? Icons.check_circle
                            : Icons.radio_button_unchecked,
                    color: selected
                        ? highlight
                        : colors.onSurface.withValues(alpha: 0.48),
                    size: 21,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _footer(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Divider(height: 1, color: colors.onSurface.withValues(alpha: 0.12)),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Wrap(
            alignment: WrapAlignment.end,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            children: [
              TextButton(
                onPressed: () => Navigator.of(context).pop({'__skip__': true}),
                style: TextButton.styleFrom(foregroundColor: colors.onSurface),
                child: const Text('跳过匹配'),
              ),
              if (_anime != null)
                FilledButton(
                  onPressed: _episode == null ? null : _confirm,
                  child: const Text('确认选择剧集'),
                ),
            ],
          ),
        ),
      ],
    );
  }
}
