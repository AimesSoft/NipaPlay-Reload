import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/utils/danmaku/style.dart';

void main() {
  group('normalizeDanmakuOutlineWidthLevel', () {
    test('uses thick outline for missing or invalid settings', () {
      expect(normalizeDanmakuOutlineWidthLevel(null), 2.0);
      expect(normalizeDanmakuOutlineWidthLevel(double.nan), 2.0);
      expect(normalizeDanmakuOutlineWidthLevel(double.infinity), 2.0);
    });

    test('maps current values to off, thin, and thick levels', () {
      expect(normalizeDanmakuOutlineWidthLevel(0.0), 0.0);
      expect(normalizeDanmakuOutlineWidthLevel(1.0), 1.0);
      expect(normalizeDanmakuOutlineWidthLevel(2.0), 2.0);
    });

    test('migrates legacy continuous values without losing outlines', () {
      expect(normalizeDanmakuOutlineWidthLevel(-1.0), 0.0);
      expect(normalizeDanmakuOutlineWidthLevel(0.05), 1.0);
      expect(normalizeDanmakuOutlineWidthLevel(1.49), 1.0);
      expect(normalizeDanmakuOutlineWidthLevel(1.5), 2.0);
      expect(normalizeDanmakuOutlineWidthLevel(4.0), 2.0);
    });
  });
}
