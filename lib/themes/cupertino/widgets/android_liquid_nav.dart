import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show PlatformViewHitTestBehavior;
import 'package:flutter/services.dart';

/// One tab in the native Android liquid-glass navigation bar.
class AndroidLiquidNavItem {
  const AndroidLiquidNavItem({required this.label, required this.symbol});

  final String label;

  /// SF Symbol name used by the shared page model. The native side maps the
  /// known symbols to Material icons and picks the filled/outlined variant
  /// from the selected state.
  final String symbol;
}

/// Hybrid-composition host for the native Compose liquid-glass bottom bar.
///
/// Hybrid composition keeps Flutter's background image surface in the native
/// view hierarchy so the Kotlin `FlutterBackdrop` can sample what is rendered
/// behind the bar. Do not replace `initExpensiveAndroidView` with
/// `initAndroidView`: virtual-display mode has no sampleable Flutter surface.
class AndroidLiquidNav extends StatefulWidget {
  const AndroidLiquidNav({
    super.key,
    required this.items,
    required this.selectedIndex,
    required this.onSelected,
    required this.primaryColor,
    required this.onSurfaceColor,
    required this.surfaceColor,
    required this.dark,
  });

  final List<AndroidLiquidNavItem> items;
  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final Color primaryColor;
  final Color onSurfaceColor;
  final Color surfaceColor;
  final bool dark;

  @override
  State<AndroidLiquidNav> createState() => _AndroidLiquidNavState();
}

class _AndroidLiquidNavState extends State<AndroidLiquidNav> {
  static const String _viewType = 'com.aimessoft.nipaplay/liquid_nav';

  MethodChannel? _channel;
  bool _ready = false;

  Map<String, Object?> get _configuration {
    final media = MediaQuery.of(context);
    return <String, Object?>{
      'selectedIndex': widget.selectedIndex,
      'primary': widget.primaryColor.toARGB32(),
      'onSurface': widget.onSurfaceColor.toARGB32(),
      'surface': widget.surfaceColor.toARGB32(),
      'dark': widget.dark,
      'textScale': media.textScaler.scale(12) / 12,
      'reduceMotion': media.disableAnimations,
      'rtl': Directionality.of(context) == TextDirection.rtl,
      'items': <Map<String, Object?>>[
        for (final item in widget.items)
          <String, Object?>{'label': item.label, 'symbol': item.symbol},
      ],
    };
  }

  Future<void> _update() async {
    if (!_ready) return;
    try {
      await _channel?.invokeMethod<void>('configure', _configuration);
    } on PlatformException {
      // A disposed platform view can finish a queued configuration update.
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.items.isEmpty) return const SizedBox.shrink();
    _update();
    return SafeArea(
      top: false,
      minimum: const EdgeInsets.fromLTRB(12, 0, 12, 0),
      child: Center(
        heightFactor: 1,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 472),
          child: SizedBox(
            // The 64dp bar grows to 78dp on press; reserve room so hybrid
            // composition cannot clip the indicator or its shadow.
            height: 96,
            child: PlatformViewLink(
              viewType: _viewType,
              surfaceFactory: (context, controller) => AndroidViewSurface(
                controller: controller as AndroidViewController,
                gestureRecognizers: const <Factory<
                    OneSequenceGestureRecognizer>>{
                  Factory<OneSequenceGestureRecognizer>(
                    EagerGestureRecognizer.new,
                  ),
                },
                hitTestBehavior: PlatformViewHitTestBehavior.opaque,
              ),
              onCreatePlatformView: (params) {
                final channel = MethodChannel(
                  'com.aimessoft.nipaplay/liquid_nav/${params.id}',
                );
                _channel = channel;
                channel.setMethodCallHandler((call) async {
                  if (!mounted || call.method != 'select') return;
                  final index = call.arguments;
                  if (index is int &&
                      index >= 0 &&
                      index < widget.items.length) {
                    widget.onSelected(index);
                  }
                });
                return PlatformViewsService.initExpensiveAndroidView(
                  id: params.id,
                  viewType: _viewType,
                  layoutDirection: Directionality.of(context),
                  creationParams: _configuration,
                  creationParamsCodec: const StandardMessageCodec(),
                  onFocus: () => params.onFocusChanged(true),
                )
                  ..addOnPlatformViewCreatedListener(
                    params.onPlatformViewCreated,
                  )
                  ..addOnPlatformViewCreatedListener((_) {
                    if (!mounted) return;
                    _ready = true;
                    _update();
                  })
                  ..create();
              },
            ),
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _ready = false;
    _channel?.setMethodCallHandler(null);
    _channel = null;
    super.dispose();
  }
}
