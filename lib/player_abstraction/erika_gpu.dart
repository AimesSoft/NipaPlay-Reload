/// Erika's GPU choice as plain data, without Flutter: the headless settings
/// presentation names a stored choice with it. ErikaPlayerAdapter fills
/// [ErikaGpus.available] on Windows.
library;

/// A GPU as erika_flutter's `graphicsAdapters` reports it (Windows): the
/// fields NipaPlay uses of its JSON.
class ErikaGpu {
  const ErikaGpu({
    required this.name,
    required this.luid,
    required this.vendorId,
    required this.deviceId,
    required this.software,
    this.pciLocation,
  });

  factory ErikaGpu.fromJson(Map<String, Object?> json) => ErikaGpu(
        name: json['name'] as String? ?? '',
        luid: json['luid'] as String? ?? '',
        vendorId: (json['vendorId'] as num?)?.toInt() ?? 0,
        deviceId: (json['deviceId'] as num?)?.toInt() ?? 0,
        software: json['software'] == true,
        pciLocation: json['pciLocation'] as String?,
      );

  final String name;

  /// Decimal LUID, which changes across reboots; it is what the plugin takes.
  final String luid;
  final int vendorId;
  final int deviceId;
  final bool software;

  /// `bus:device.function` in hex; null for software and virtual adapters.
  final String? pciLocation;
}

abstract final class ErikaGpus {
  /// The physical GPUs Erika can use on this device (Windows), read once at
  /// startup. Empty where there is no choice, and in the headless host.
  static List<ErikaGpu> available = const [];

  /// A GPU's id that survives reboots (its LUID does not): its vendor and
  /// device ids, and its PCI location to tell two of one model apart.
  static String id(ErikaGpu gpu) =>
      '${gpu.vendorId.toRadixString(16).padLeft(4, '0')}:'
      '${gpu.deviceId.toRadixString(16).padLeft(4, '0')}'
      '@${gpu.pciLocation}';

  /// The GPU's name, with its PCI location when another GPU has the name.
  static String label(ErikaGpu gpu) =>
      available.where((a) => a.name == gpu.name).length > 1
          ? '${gpu.name}（PCI ${gpu.pciLocation}）'
          : gpu.name;

  /// The GPU [choice] names; auto (or a GPU that is gone) leaves it to the
  /// system (null).
  static ErikaGpu? resolve(String choice, [List<ErikaGpu>? gpus]) =>
      (gpus ?? available).where((a) => id(a) == choice).firstOrNull;
}
