import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:nipaplay/utils/platform_identity.dart' as platform;
import 'package:screen_brightness/screen_brightness.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../theme/tokens.dart';
import 'playback.dart';
import 'timeline.dart' show playerTime;

/// The picture under a finger (a phone, a tablet): a tap shows or hides the
/// controls, a double tap on the left or right third goes back or on ten
/// seconds (in the middle it plays or pauses), a sideways drag moves
/// through the video, an upright drag on the left half sets the screen's
/// brightness and on the right half the volume, and a long press plays
/// faster until the finger lifts. What a gesture is doing
/// shows in the middle while it does it. Nothing here reads the kernel:
/// the playback's own snapshot and calls only.
class PlayerTouchSurface extends StatefulWidget {
  const PlayerTouchSurface(
      {super.key, required this.playback, required this.onTap});
  final NextPlayback playback;

  /// Show or hide the controls.
  final VoidCallback onTap;

  /// A double tap's step.
  static const step = Duration(seconds: 10);

  /// A drag across the whole width moves this far.
  static const sweep = Duration(seconds: 120);

  @override
  State<PlayerTouchSurface> createState() => _PlayerTouchSurfaceState();
}

enum _Drag { seek, brightness, volume }

class _PlayerTouchSurfaceState extends State<PlayerTouchSurface> {
  Offset? _doubleAt;
  Offset? _start;
  _Drag? _drag;
  Duration _from = Duration.zero;
  Duration? _target;
  double _level = 0;
  double _levelFrom = 0;
  bool _brightnessKnown = false;
  String? _hint;
  Timer? _hintGone;

  NextPlayback get _p => widget.playback;

  @override
  void dispose() {
    _hintGone?.cancel();
    // The screen's own brightness comes back with the controls' end.
    if (_brightnessKnown) {
      unawaited(ScreenBrightness()
          .resetApplicationScreenBrightness()
          .catchError((Object _) {}));
    }
    super.dispose();
  }

  void _say(String text, {bool linger = true}) {
    _hintGone?.cancel();
    setState(() => _hint = text);
    if (linger) {
      _hintGone = Timer(const Duration(milliseconds: 700), () {
        if (mounted) setState(() => _hint = null);
      });
    }
  }

  bool _holding = false;

  /// The speed before the long press; null while there is none.
  double? _beforeHold;

  Future<void> _holdStart() async {
    _holding = true;
    final prefs = await SharedPreferences.getInstance();
    final boost = prefs.getDouble('speed_boost_rate') ?? 2.0;
    if (!_holding || !mounted) return;
    _beforeHold = _p.rate;
    unawaited(HapticFeedback.selectionClick());
    unawaited(_p.setRate(boost));
    final shown = boost == boost.roundToDouble() ? boost.toInt() : boost;
    _say('$shown× 倍速', linger: false);
  }

  void _holdEnd() {
    _holding = false;
    final before = _beforeHold;
    _beforeHold = null;
    if (before == null) return;
    unawaited(_p.setRate(before));
    _hintGone?.cancel();
    setState(() => _hint = null);
  }

  void _double() {
    final at = _doubleAt;
    final box = context.size;
    if (at == null || box == null || !_p.hasVideo) return;
    final third = box.width / 3;
    if (at.dx > third && at.dx < 2 * third) {
      _p.togglePlay();
      return;
    }
    final back = at.dx <= third;
    final d = _p.duration;
    var to = _p.position + (back ? -PlayerTouchSurface.step : PlayerTouchSurface.step);
    if (to < Duration.zero) to = Duration.zero;
    if (d > Duration.zero && to > d) to = d;
    _p.seek(to);
    unawaited(HapticFeedback.selectionClick());
    _say(back ? '−10 秒' : '+10 秒');
  }

  void _panStart(DragStartDetails d) {
    _start = d.localPosition;
    _drag = null;
  }

  Future<void> _panUpdate(DragUpdateDetails d) async {
    final start = _start;
    final box = context.size;
    if (start == null || box == null || !_p.hasVideo) return;
    final delta = d.localPosition - start;
    if (_drag == null) {
      if (delta.distance < 8) return;
      if (delta.dx.abs() > delta.dy.abs()) {
        _drag = _Drag.seek;
        _from = _p.position;
      } else if (start.dx < box.width / 2) {
        _drag = _Drag.brightness;
        _levelFrom = _level = await _brightness();
      } else {
        _drag = _Drag.volume;
        _levelFrom = _level = _p.volume;
      }
    }
    switch (_drag!) {
      case _Drag.seek:
        final d = _p.duration;
        var to = _from +
            PlayerTouchSurface.sweep * (delta.dx / math.max(1.0, box.width));
        if (to < Duration.zero) to = Duration.zero;
        if (d > Duration.zero && to > d) to = d;
        _target = to;
        _say('${playerTime(to)} / ${playerTime(d)}', linger: false);
      case _Drag.brightness:
      case _Drag.volume:
        final value = (_levelFrom - delta.dy / math.max(1.0, box.height * 0.8))
            .clamp(0.0, 1.0);
        if ((value - _level).abs() < 0.01) return;
        _level = value;
        final percent = '${(value * 100).round()}%';
        if (_drag == _Drag.brightness) {
          unawaited(ScreenBrightness()
              .setApplicationScreenBrightness(value)
              .catchError((Object _) {}));
          _say('亮度 $percent', linger: false);
        } else {
          unawaited(_p.setVolume(value));
          _say('音量 $percent', linger: false);
        }
    }
  }

  void _panEnd(DragEndDetails _) {
    if (_drag == _Drag.seek && _target != null) _p.seek(_target!);
    _drag = null;
    _start = null;
    _target = null;
    if (_hint != null) _say(_hint!);
  }

  Future<double> _brightness() async {
    try {
      final value = await ScreenBrightness().application;
      _brightnessKnown = true;
      return value;
    } catch (_) {
      return 0.5;
    }
  }

  @override
  Widget build(BuildContext context) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        // Measured from where the finger came down.
        dragStartBehavior: DragStartBehavior.down,
        onTap: widget.onTap,
        onDoubleTapDown: (d) => _doubleAt = d.localPosition,
        onDoubleTap: _double,
        onLongPressStart: (_) => unawaited(_holdStart()),
        onLongPressEnd: (_) => _holdEnd(),
        onLongPressCancel: _holdEnd,
        onPanStart: _panStart,
        onPanUpdate: (d) => unawaited(_panUpdate(d)),
        onPanEnd: _panEnd,
        child: Stack(fit: StackFit.expand, children: [
          const SizedBox.expand(),
          Center(
            child: IgnorePointer(
              child: AnimatedOpacity(
                opacity: _hint == null ? 0 : 1,
                duration: const Duration(milliseconds: 160),
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                  decoration: BoxDecoration(
                    color: const Color(0xB308080B),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Text(_hint ?? '',
                      style: NextText.num(16,
                          weight: FontWeight.w600, color: NextColors.paper)),
                ),
              ),
            ),
          ),
        ]),
      );
}

/// A phone turns sideways for a video's full screen and stands up again
/// for the pages. The pages are upright; while a video is open the phone
/// may turn either way.
abstract final class PhoneOrientation {
  @visibleForTesting
  static bool Function() harmonyOS = () => platform.isHarmonyOS;

  static Future<void> _requests = Future.value();
  static const _upright = [DeviceOrientation.portraitUp];
  static const _sideways = [
    DeviceOrientation.landscapeLeft,
    DeviceOrientation.landscapeRight,
  ];
  static const _any = [
    DeviceOrientation.portraitUp,
    DeviceOrientation.landscapeLeft,
    DeviceOrientation.landscapeRight,
  ];

  static Future<void> pages() => _set(_upright, SystemUiMode.edgeToEdge);
  // HarmonyOS follows the system's portrait lock for AUTO_ROTATION, even
  // when landscape is included. Explicitly request the player's landscape
  // orientation; pages() restores the phone's upright application shell.
  static Future<void> video() => harmonyOS()
      ? fullScreen(true)
      : _set(_any, SystemUiMode.edgeToEdge);

  /// Full screen: sideways, the system's bars away; and back.
  static Future<void> fullScreen(bool on) => on
      ? _set(_sideways, SystemUiMode.immersiveSticky)
      : _set(_upright, SystemUiMode.edgeToEdge);

  /// A tablet's video fills the screen however it is held: the system's
  /// status bar and home indicator go while it is up, and come back with
  /// the pages. The orientation is left as it is.
  static Future<void> tabletVideo(bool on) =>
      _requests = _requests.then((_) async {
        try {
          await _platformCall(SystemChrome.setEnabledSystemUIMode(
              on ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge));
        } catch (e) {
          debugPrint('[NextPlayer] system bars: $e');
        }
      });

  static Future<void> _set(
      List<DeviceOrientation> orientations, SystemUiMode mode) =>
      _requests = _requests.then((_) async {
        // A slow exit must finish before a subsequent player's request, so
        // its portrait restoration cannot overwrite the new landscape mode.
        try {
          await _platformCall(SystemChrome.setPreferredOrientations(orientations));
          await _platformCall(SystemChrome.setEnabledSystemUIMode(mode));
        } catch (e) {
          debugPrint('[NextPlayer] orientation: $e');
        }
      });

  static Future<void> _platformCall(Future<void> operation) async {
    if (!harmonyOS()) return operation;
    try {
      // Like ScreenOrientationManager, do not hold later transitions behind
      // a system-bar change that the OHOS embedder applies without replying.
      await operation.timeout(const Duration(milliseconds: 300));
    } on TimeoutException {
      debugPrint('[NextPlayer] HarmonyOS display call timed out; continuing.');
    }
  }
}
