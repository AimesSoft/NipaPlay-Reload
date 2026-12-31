import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

/// Process-wide control of the built-in rqbit runtime, independent of remote
/// backends. The v1 symbol is optional: never call an older FRB entry point to
/// probe support, since even listing torrents there can restore a session.
abstract final class TorrentEngineControl {
  static const _symbol = 'nipaplay_torrent_engine_v1';
  static const _enabled = 1;
  static const _seed = 2;
  static const _initialized = 4;
  static const _stopping = 8;
  static int Function(int)? _resolved;

  static int Function(int)? _lookup() {
    if (_resolved != null) return _resolved;
    try {
      var library = DynamicLibrary.process();
      if (!library.providesSymbol(_symbol)) {
        if (Platform.isAndroid) {
          library = DynamicLibrary.open('librust_lib_nipaplay.so');
        } else if (Platform.isLinux || Platform.isWindows) {
          final directory = File(Platform.resolvedExecutable).parent.path;
          final file = File(Platform.isWindows
              ? '$directory/rust_lib_nipaplay.dll'
              : '$directory/lib/librust_lib_nipaplay.so');
          if (!file.existsSync()) return null;
          library = DynamicLibrary.open(file.path);
        }
      }
      if (!library.providesSymbol(_symbol)) return null;
      return _resolved = library
          .lookupFunction<Int32 Function(Int32), int Function(int)>(_symbol);
    } on ArgumentError {
      // Missing library / old binary. Retry after native initialization.
      return null;
    }
  }

  /// Read atomic flags only, never create a runtime or open the torrent store.
  static Map<String, dynamic> status() {
    final result = _lookup()?.call(-1) ?? -1;
    final flags = result < 0 ? 0 : result;
    return {
      'supported': result >= 0,
      'enabled': flags & _enabled != 0,
      'seedAfterCompletion': flags & _seed != 0,
      'sessionInitialized': flags & _initialized != 0,
      'stopping': flags & _stopping != 0,
    };
  }

  static Future<void> _tail = Future<void>.value();

  /// Preserve call order even when isolates start out of order. Shutdown waits
  /// for native I/O and the old runtime, so never do it on the UI isolate.
  static Future<void> configure({
    required bool enabled,
    required bool seedAfterCompletion,
  }) {
    final flags = (enabled ? _enabled : 0) | (seedAfterCompletion ? _seed : 0);
    final next = _tail.then((_) => _apply(flags));
    _tail = next.catchError((Object _) {});
    return next;
  }

  static Future<void> _apply(int flags) async {
    if (_lookup() == null) {
      if (flags & _enabled == 0) return;
      throw UnsupportedError('Native BT engine control is unavailable.');
    }
    final result = await Isolate.run(() => _lookup()?.call(flags) ?? -1);
    if (result < 0 || result & (_enabled | _seed | _stopping) != flags) {
      throw StateError('Failed to configure the native BT engine.');
    }
  }
}
