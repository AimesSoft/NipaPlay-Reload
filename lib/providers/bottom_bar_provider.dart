import 'package:flutter/foundation.dart';

/// 控制底部导航栏显示状态的 Provider
class BottomBarProvider extends ChangeNotifier {
  final bool _useNativeBottomBar = true;
  int _coveringSheets = 0;

  bool get useNativeBottomBar => _useNativeBottomBar;
  bool get isBottomBarVisible => _coveringSheets == 0;

  // Nested sheets can close in either order. Only the last one restores the bar.
  void showBottomBar() {
    if (_coveringSheets == 0) return;
    _coveringSheets--;
    if (isBottomBarVisible && hasListeners) notifyListeners();
  }

  void hideBottomBar() {
    _coveringSheets++;
    if (_coveringSheets == 1 && hasListeners) notifyListeners();
  }
}
