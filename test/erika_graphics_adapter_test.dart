import 'package:erika_flutter/erika_flutter.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/player_abstraction/erika_player_adapter.dart';

ErikaGraphicsAdapter _gpu(String name, int vendor, int device, String location) =>
    ErikaGraphicsAdapter(
      name: name,
      luid: location,
      vendorId: vendor,
      deviceId: device,
      dedicatedVideoMemory: 0,
      software: false,
      systemDefault: false,
      highPerformance: false,
      pciLocation: location,
    );

void main() {
  final a = _gpu('GPU A', 0x1111, 0x000a, '01:00.0');
  final b = _gpu('GPU B', 0x2222, 0x000b, '02:00.0');
  final twin = _gpu('GPU B', 0x2222, 0x000b, '03:00.0');
  final gpus = [a, b, twin];

  test('a GPU id is its vendor and device ids and its PCI location', () {
    expect(ErikaPlayerAdapter.graphicsAdapterId(b), '2222:000b@02:00.0');
  });

  test('auto leaves the GPU to the system', () {
    expect(ErikaPlayerAdapter.resolveGraphicsAdapter('auto', gpus), isNull);
  });

  test('a chosen GPU is used, two of one model told apart', () {
    expect(
        ErikaPlayerAdapter.resolveGraphicsAdapter('1111:000a@01:00.0', gpus), a);
    expect(
        ErikaPlayerAdapter.resolveGraphicsAdapter('2222:000b@02:00.0', gpus), b);
    expect(
        ErikaPlayerAdapter.resolveGraphicsAdapter('2222:000b@03:00.0', gpus),
        twin);
  });

  test('a GPU that is gone leaves the choice to the system', () {
    expect(
        ErikaPlayerAdapter.resolveGraphicsAdapter('3333:000c@04:00.0', gpus),
        isNull);
  });
}
