import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:nipaplay/utils/lab_profile.dart';

/// Local UI only. The Startup shortcut belongs to this Windows user and must
/// not be copied by settings sync or changed through a remote settings action.
class LaunchAtLoginSetting extends StatefulWidget {
  const LaunchAtLoginSetting({super.key, required this.builder});

  static bool get supported =>
      !kIsWeb && Platform.isWindows && !LabProfile.active;

  final Widget Function(
      bool enabled, bool failed, ValueChanged<bool>? onChanged) builder;

  @override
  State<LaunchAtLoginSetting> createState() => _LaunchAtLoginSettingState();
}

class _LaunchAtLoginSettingState extends State<LaunchAtLoginSetting>
    with WidgetsBindingObserver {
  static const _channel = MethodChannel('nipaplay/launch_at_login');
  bool? _enabled;
  bool _busy = false;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _update();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _update();
  }

  Future<void> _update([bool? requested]) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final value = await _channel.invokeMethod<bool>(
        requested == null ? 'isEnabled' : 'setEnabled',
        requested,
      );
      if (value == null || (requested != null && value != requested)) {
        throw StateError('Startup shortcut change was not confirmed.');
      }
      _enabled = value;
      _failed = false;
    } catch (_) {
      if (requested == null) _enabled = null;
      _failed = true;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => widget.builder(
        _enabled ?? false,
        _failed,
        _busy || _enabled == null ? null : _update,
      );
}
