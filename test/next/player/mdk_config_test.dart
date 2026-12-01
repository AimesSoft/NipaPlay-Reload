import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/next/player/kernel/mdk_driver.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  Future<Object?> decoderOptions(Map<String, Object> prefs) async {
    SharedPreferences.setMockInitialValues(prefs);
    return mdkConfigFrom(await SharedPreferences.getInstance())
        .properties['video.decoder'];
  }

  test('Windows decodes into a copied texture, not zero-copy', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    expect(await decoderOptions({}), 'copy=2');
    expect(await decoderOptions({'soft_decode_pixel_format': 'nv12'}),
        'pixel_format=nv12:copy=2');
  });

  test('other platforms keep their decoder options', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    expect(await decoderOptions({}), isNull);
    expect(await decoderOptions({'soft_decode_pixel_format': 'nv12'}),
        'pixel_format=nv12');
  });
}
