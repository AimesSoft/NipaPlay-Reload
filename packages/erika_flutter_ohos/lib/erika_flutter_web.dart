import 'package:flutter_web_plugins/flutter_web_plugins.dart';

import 'src/web/erika_web_view.dart';

/// Web plugin entry point; Flutter calls [registerWith] on startup.
///
/// Players are plain Dart over `@aimessoft/liberika-web`, so the only thing to
/// register is the platform view that hosts a player's canvas.
class ErikaFlutterWeb {
  static void registerWith(Registrar registrar) {
    registerErikaWebViewFactory();
  }
}
