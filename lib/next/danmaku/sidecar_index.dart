import 'package:nipa_harness/nipa_harness.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:nipaplay/utils/local_danmaku_match.dart';

import 'sidecar.dart';
import 'store.dart';

/// Reconciles the sidecar pointers for the complete local catalogue. This runs
/// in the library worker: directory walks, candidate ranking, sidecar parsing
/// and comparisons never execute in the UI isolate.
Future<JsonMap> reconcileSidecarIndex({
  required DanmakuStore store,
  required Database db,
  required List<JsonMap> locations,
}) async {
  var changed = 0, failed = 0;
  String? lastRun, lastError;
  final index = LocalDanmakuIndex();
  // A missing sidecar requires a write only if a previous binding exists.
  final previous = <String>{
    for (final row in await db.rawQuery('''
      WITH sidecars AS (
        SELECT entity_id FROM danmaku_bindings WHERE local_file IS NOT NULL
      )
      SELECT entity_id FROM sidecars
      UNION SELECT old_id FROM media_file_aliases WHERE file_id IN (SELECT entity_id FROM sidecars)
      UNION SELECT old_id FROM media_entity_aliases WHERE entity_id IN (SELECT entity_id FROM sidecars)
    ''')) row['entity_id'] as String,
  };
  for (final row in locations) {
    try {
      final id = row['file_id'] as String;
      final path = row['locator'] as String;
      final candidates = await index.forVideo(path);
      if (candidates.isNotEmpty || previous.contains(id)) {
        final result = await inspectSidecarCandidates(
          store,
          id,
          candidates,
          readFacts: readSidecarFactsHere,
        );
        if (result.changed) changed++;
      }
      lastRun = store.now;
    } catch (error) {
      failed++;
      lastError = error.runtimeType.toString();
    }
  }
  return {
    'scanned': locations.length,
    'changed': changed,
    'failed': failed,
    'lastRun': lastRun,
    'error': lastError,
  };
}
