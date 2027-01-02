import 'package:flutter/foundation.dart';

/// True only after the main window has successfully hidden to the tray.
/// Losing focus, cancelling close and minimizing to the taskbar are separate.
final windowsTrayHidden = ValueNotifier<bool>(false);
