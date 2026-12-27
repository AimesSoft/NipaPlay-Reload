import 'package:flutter/widgets.dart';

/// A Navigator can be replaced (for example when changing the app theme)
/// without popping its routes. Resolve on pop as usual, or on disposal so
/// owners can release hotkeys, navigation bars and playback state.
Future<T?> pushModalRoute<T>(
  BuildContext context,
  ModalRoute<T> route, {
  bool rootNavigator = true,
}) {
  final popped =
      Navigator.of(context, rootNavigator: rootNavigator).push(route);
  return Future.any<T?>([popped, route.completed]);
}
