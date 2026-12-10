import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/player_abstraction/erika_player_adapter.dart';

ErikaGpu _gpu(String name, int vendor, int device, String location) =>
    ErikaGpu(
      name: name,
      luid: location,
      vendorId: vendor,
      deviceId: device,
      software: false,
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

  test('the plugin JSON gives the fields used, software adapters marked', () {
    final gpu = ErikaGpu.fromJson({
      'name': 'NVIDIA GeForce RTX 5060 Ti',
      'luid': '123456',
      'vendorId': 0x10de,
      'deviceId': 0x2d04,
      'dedicatedVideoMemory': 17179869184,
      'software': false,
      'systemDefault': false,
      'highPerformance': true,
      'pciLocation': '01:00.0',
    });
    expect(ErikaPlayerAdapter.graphicsAdapterId(gpu), '10de:2d04@01:00.0');
    expect(gpu.luid, '123456');
    final basic = ErikaGpu.fromJson(
        {'name': 'Microsoft Basic Render Driver', 'software': true});
    expect(basic.software, isTrue);
    expect(basic.pciLocation, isNull);
  });
}
