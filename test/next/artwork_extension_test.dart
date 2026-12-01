import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/next/ui_data/artwork.dart';

void main() {
  test('an imported image is named by its format', () {
    expect(ArtworkCache.artworkExtension([0xFF, 0xD8, 0xFF, 0xE0]), '.jpg');
    expect(
        ArtworkCache.artworkExtension(
            [0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, 0x57, 0x45, 0x42, 0x50]),
        '.webp');
    expect(ArtworkCache.artworkExtension('GIF89a'.codeUnits), '.gif');
    expect(ArtworkCache.artworkExtension([0x89, 0x50, 0x4E, 0x47]), '.png');
    expect(ArtworkCache.artworkExtension([0xFF]), '.png');
  });
}
