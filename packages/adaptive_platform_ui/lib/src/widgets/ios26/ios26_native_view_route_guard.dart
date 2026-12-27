import 'package:flutter/widgets.dart';

/// Returns true when an iOS native platform view belongs to the active Flutter
/// route.
///
/// UIKit platform views are real native siblings of Flutter's raster overlay
/// views. When a Flutter modal route is pushed above a page, the underlying
/// native controls can otherwise remain visible or interactive. Checking route
/// visibility avoids guessing from Flutter engine overlay view bounds, which are
/// often full-screen transparent composition surfaces.
bool ios26NativeViewRouteIsCurrent(BuildContext context) {
  final parent = context
      .dependOnInheritedWidgetOfExactType<_NativeViewRouteVisibility>();
  return (parent?.visible ?? true) && (ModalRoute.isCurrentOf(context) ?? true);
}

/// Place immediately above a nested [Navigator]. A page can remain current
/// inside it while a modal on the root navigator covers the entire subtree.
class NativeViewRouteScope extends StatelessWidget {
  const NativeViewRouteScope({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => _NativeViewRouteVisibility(
    visible: ios26NativeViewRouteIsCurrent(context),
    child: child,
  );
}

class _NativeViewRouteVisibility extends InheritedWidget {
  const _NativeViewRouteVisibility({
    required this.visible,
    required super.child,
  });

  final bool visible;

  @override
  bool updateShouldNotify(_NativeViewRouteVisibility oldWidget) =>
      visible != oldWidget.visible;
}
