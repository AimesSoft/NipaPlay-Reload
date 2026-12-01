import 'package:nipa_harness/nipa_harness.dart';

import '../media/local_works.dart';
import 'service.dart';

/// The entities of this device that an ID from the library names, for the
/// actions that write this device's catalogue.
extension UiLocalTargets on UiDataService {
  /// This device's entities behind [id]: a merged work ID (`mesh-work:…`,
  /// `mesh-ref:…`) names its local member works (every one of them, the
  /// primary first; see [LocalWorks]), a merged episode ID ([episode]) its
  /// local episode; any other ID stands for itself. A merged ID with nothing
  /// on this device fails with invalid_input: it is written on the device
  /// that holds it, through mesh.invoke.
  Future<List<String>> localEntities(String id, {bool episode = false}) async {
    if (!isMergedLibraryId(id)) return [id];
    if (!episode) return (await media.localWorks(id)).ids;
    final mesh = meshLibrary;
    if (mesh == null) return [id];
    final local = await mesh.localEpisodeId(id);
    if (local == null) {
      throw Failure(
          FailureCode.invalidInput,
          'This merged episode is not on this device; act on the device that '
          'holds it through mesh.invoke with that device\'s own episodeId.',
          details: {'episodeId': id});
    }
    return [local];
  }
}
