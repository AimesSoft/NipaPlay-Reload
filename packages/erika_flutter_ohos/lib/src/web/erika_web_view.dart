import 'dart:ui_web' as ui_web;

import 'package:flutter/widgets.dart';
import 'package:web/web.dart' as web;

import '../erika_player.dart';
import 'erika_web_platform.dart';

const String _viewType = 'erika_flutter/web_video_view';
bool _registered = false;

/// Registers the platform view factory once.
void registerErikaWebViewFactory() {
  if (_registered) return;
  _registered = true;
  ui_web.platformViewRegistry.registerViewFactory(_viewType, (
    int viewId, {
    Object? params,
  }) {
    final canvas = erikaWebBackend.canvasOf(params as int);
    if (canvas == null) {
      // The player was disposed before its view was built.
      return web.document.createElement('div');
    }
    return canvas as web.HTMLElement;
  });
}

/// Hosts the player's own canvas in the Flutter widget tree.
Widget buildErikaWebVideoView({
  required ErikaPlayer player,
  ValueChanged<int?>? onPlatformViewIdChanged,
  Widget Function(BuildContext context, Object error)? errorBuilder,
}) => _ErikaWebVideoView(
  key: ObjectKey(player),
  player: player,
  onPlatformViewIdChanged: onPlatformViewIdChanged,
  errorBuilder: errorBuilder,
);

class _ErikaWebVideoView extends StatefulWidget {
  const _ErikaWebVideoView({
    super.key,
    required this.player,
    this.onPlatformViewIdChanged,
    this.errorBuilder,
  });

  final ErikaPlayer player;
  final ValueChanged<int?>? onPlatformViewIdChanged;
  final Widget Function(BuildContext context, Object error)? errorBuilder;

  @override
  State<_ErikaWebVideoView> createState() => _ErikaWebVideoViewState();
}

class _ErikaWebVideoViewState extends State<_ErikaWebVideoView> {
  late final Future<int> _playerId = widget.player.ensureCreated();

  @override
  void dispose() {
    widget.onPlatformViewIdChanged?.call(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    registerErikaWebViewFactory();
    return FutureBuilder<int>(
      future: _playerId,
      builder: (BuildContext context, AsyncSnapshot<int> snapshot) {
        final error = snapshot.error;
        if (error != null) {
          return widget.errorBuilder?.call(context, error) ??
              Center(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    '$error',
                    textAlign: TextAlign.center,
                    textDirection: TextDirection.ltr,
                    style: const TextStyle(color: Color(0xFFFFFFFF)),
                  ),
                ),
              );
        }
        final playerId = snapshot.data;
        if (playerId == null) {
          return const SizedBox.shrink();
        }
        return HtmlElementView(
          viewType: _viewType,
          creationParams: playerId,
          onPlatformViewCreated: (int id) =>
              widget.onPlatformViewIdChanged?.call(id),
        );
      },
    );
  }
}
