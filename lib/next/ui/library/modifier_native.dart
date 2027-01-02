import 'dart:ffi' as ffi;
import 'dart:io' show Platform;
import 'package:flutter/services.dart';

// A shortcut intercepted by Windows may leave Flutter missing the key-up.
// Only confirm a reported modifier, never introduce one from another app.
final _keyState = ffi.DynamicLibrary.open('user32.dll')
    .lookupFunction<ffi.Int16 Function(ffi.Int32), int Function(int)>('GetKeyState');

bool selectionModifierDown() {
  if (!Platform.isWindows) return true;
  final keys = HardwareKeyboard.instance;
  return (keys.isControlPressed && _keyState(0x11) < 0) ||
      (keys.isShiftPressed && _keyState(0x10) < 0) ||
      (keys.isMetaPressed && (_keyState(0x5B) < 0 || _keyState(0x5C) < 0));
}
