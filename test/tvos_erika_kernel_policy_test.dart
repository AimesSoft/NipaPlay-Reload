import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/player_abstraction/player_factory.dart';
import 'package:nipaplay/utils/danmaku/style.dart';

void main() {
  test('tvOS exposes Erika as its only player kernel', () {
    expect(
      PlayerFactory.isKernelSupportedOnTvOS(PlayerKernelType.videoPlayer),
      isFalse,
    );
    expect(
      PlayerFactory.isKernelSupportedOnTvOS(PlayerKernelType.erika),
      isTrue,
    );
    expect(
      PlayerFactory.isKernelSupportedOnTvOS(PlayerKernelType.mdk),
      isFalse,
    );
    expect(
      PlayerFactory.isKernelSupportedOnTvOS(PlayerKernelType.mediaKit),
      isFalse,
    );
  });

  test('tvOS Erika defaults to thin danmaku outlines', () {
    expect(defaultTvOSErikaDanmakuOutlineWidthLevel, 1.0);
    expect(
      normalizeDanmakuOutlineWidthLevel(
        null,
        fallback: defaultTvOSErikaDanmakuOutlineWidthLevel,
      ),
      1.0,
    );
  });
}
