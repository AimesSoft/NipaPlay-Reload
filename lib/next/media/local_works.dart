import 'package:nipa_harness/nipa_harness.dart';

/// This device's own work entities that a library work ID stands for.
///
/// The library lists merged IDs (`mesh-work:…`, `mesh-ref:…`): one card for
/// the works of every device that hold the same show. Actions that read or
/// write this device's catalogue (`media.library.work`, `media.artwork.*`,
/// `media.metadata.put`, `ui.detail.layout*`, `ui.open`) act on the local
/// members behind such an ID; any other ID stands for itself.
final class LocalWorks {
  const LocalWorks(this.requested, this.ids, {this.merged = false});

  /// The ID that was asked for.
  final String requested;

  /// This device's work IDs, the primary one first: the first identified
  /// local member, else the first local member. Never empty.
  final List<String> ids;

  /// Whether [requested] was a merged library ID.
  final bool merged;

  /// The member a read shows.
  String get primary => ids.first;

  /// What a result says of the resolution.
  JsonMap toJson() =>
      {'workId': requested, 'primary': primary, 'memberIds': ids};
}

/// Whether [id] is a merged library ID rather than an entity of this device.
bool isMergedLibraryId(String id) => id.startsWith('mesh-');

/// The local members of the merged work [workId] among its [targets]
/// (the `targets` of its `media.management.targets` entry; null when the
/// merged library does not know the ID).
///
/// No local member: the work is only on other devices, so the caller is told
/// to act there through `mesh.invoke` with that device's own work ID.
LocalWorks localWorksOf(String workId, List<JsonMap>? targets) {
  if (targets == null) {
    throw Failure(FailureCode.notFound, 'Unknown merged work $workId.');
  }
  final local = [
    for (final t in targets)
      if (t['local'] == true && t['workId'] is String) t
  ];
  if (local.isEmpty) {
    throw Failure(
        FailureCode.invalidInput,
        'This merged work is not on this device; act on the device that holds '
        'it through mesh.invoke with that device\'s own workId '
        '(media.management.targets names it).',
        details: {
          'workId': workId,
          'targets': [
            for (final t in targets)
              {
                'deviceId': t['deviceId'],
                'workId': t['workId'],
                'online': t['online'],
              }
          ],
        });
  }
  final ordered = [
    ...local.where((t) => t['identified'] == true),
    ...local.where((t) => t['identified'] != true),
  ];
  return LocalWorks(
      workId, [for (final t in ordered) t['workId'] as String].toSet().toList(),
      merged: true);
}
