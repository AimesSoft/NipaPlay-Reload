import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:nipaplay/services/debug_log_service.dart';

/// Keeps a live log at the newest line without pulling a reader back down while
/// they inspect earlier entries. Returning to the bottom resumes following.
class DebugLogScrollController extends ScrollController {
  bool _enabled = false;
  bool _paused = false;
  bool _scheduled = false;
  bool _disposed = false;

  LogEntry? _pivot;
  bool get enabled => _enabled;
  bool get following => _enabled && !_paused;

  /// Anchor long histories at a recent entry. Scrolling a normal SliverList
  /// from zero to its end would build every intermediate variable-height row.
  /// Keep the same entry at the split while reading, including during eviction.
  DebugLogWindow window(List<LogEntry> entries) {
    const batch = 64;
    // A clear or an empty filter can remove the scrollable area completely.
    // No drag-end event is emitted in that case to resume following.
    if (_paused &&
        (!hasClients ||
            (position.hasContentDimensions &&
                position.minScrollExtent == position.maxScrollExtent))) {
      _paused = false;
      followLatest();
    }
    final pivot = _pivot;
    var split = pivot == null ? 0 : entries.lastIndexOf(pivot) + 1;
    if (following && entries.length - split > batch) {
      split = entries.length;
    }
    _pivot = split == 0 ? null : entries[split - 1];
    return DebugLogWindow._(entries, split);
  }

  set enabled(bool value) {
    _enabled = value;
    _paused = false;
    if (value) followLatest();
  }

  bool onScroll(ScrollNotification event) {
    if (!_enabled || event.depth != 0 || event.metrics.axis != Axis.vertical) {
      return false;
    }
    if (event is ScrollStartNotification && event.dragDetails != null ||
        event is UserScrollNotification &&
            event.direction != ScrollDirection.idle) {
      _paused = true;
    } else if (event is ScrollEndNotification) {
      _paused = event.metrics.extentAfter > 16;
    }
    return false;
  }

  void followLatest({int corrections = 4}) {
    if (!following || _scheduled || _disposed) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (!following || _disposed || !hasClients) return;
      final end = position.maxScrollExtent;
      if (!end.isFinite || (end - offset).abs() < 0.5) return;
      jumpTo(end);
      // A lazy list estimates the height of wrapped messages until layout.
      // Recheck after the jump, never schedule a permanent frame loop.
      if (corrections > 0) followLatest(corrections: corrections - 1);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

class DebugLogWindow {
  const DebugLogWindow._(this._entries, this._split);

  final List<LogEntry> _entries;
  final int _split;

  Key? get center => _split == 0 ? null : const ValueKey('recent-logs');
  double get anchor => _split == 0 ? 0 : 1;

  List<Widget> slivers(Widget Function(BuildContext, LogEntry) buildEntry) => [
        if (_split > 0)
          SliverList.builder(
            itemCount: _split,
            itemBuilder: (context, index) =>
                buildEntry(context, _entries[_split - index - 1]),
          ),
        SliverList.builder(
          key: center,
          itemCount: _entries.length - _split,
          itemBuilder: (context, index) =>
              buildEntry(context, _entries[_split + index]),
        ),
      ];
}
