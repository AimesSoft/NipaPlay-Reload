import 'dart:io';
import 'package:nipa_harness/nipa_harness.dart';
import 'local_read.dart';
import 'source.dart';

/// Explicit local imports use Classic's parser; discovery remains with Classic.
final class LocalDanmakuSource implements DanmakuSource {
  const LocalDanmakuSource(this.authorize);
  final Future<String> Function(String path) authorize;
  @override
  DanmakuDescriptor get describe => const DanmakuDescriptor(
      id: 'local',
      platform: 'unknown',
      hosts: [],
      profiles: [],
      access: 'localFile',
      segmentMs: 0,
      listEpisodes: false);
  @override
  Future<List<DanmakuVideo>> search(String query, DanmakuCancellation cancel) =>
      throw const Failure(
          FailureCode.unavailable, 'Local files do not support title search.');
  @override
  Future<List<DanmakuVideo>> listEpisodes(
          String workId, int page, DanmakuCancellation cancel) =>
      throw const Failure(
          FailureCode.unavailable, 'Local files have no catalogue.');
  @override
  Future<List<DanmakuVideo>> resolve(
      String locator, DanmakuCancellation cancel) async {
    cancel.check();
    final path = await authorize(locator);
    cancel.check();
    return [
      DanmakuVideo(
          sourceId: 'local',
          videoId: path,
          title: File(path).uri.pathSegments.last,
          durationMs: 0,
          objectType: 'file')
    ];
  }

  @override
  List<DanmakuChunk> planFetch(DanmakuVideo video, int startMs, int endMs) {
    if (video.sourceId != 'local' ||
        video.objectType != 'file' ||
        startMs < 0 ||
        endMs <= startMs ||
        endMs > video.durationMs ||
        video.durationMs > 7200000) {
      throw const Failure(
          FailureCode.invalidInput, 'Invalid local file range.');
    }
    return [DanmakuChunk(0, startMs, endMs)];
  }

  @override
  bool validate(List<DanmakuChunk> plan, Set<int> completed) =>
      plan.length == completed.length &&
      plan.every((c) => completed.contains(c.index));
  @override
  Future<DanmakuChunkResult> fetchChunk(DanmakuVideo video, DanmakuChunk chunk,
      DanmakuCancellation cancel) async {
    cancel.check();
    final path = await authorize(video.videoId);
    cancel.check();
    // Authorize each request independently, including cache hits. A cancelled
    // caller can stop waiting without interrupting another reader of the file.
    try {
      final entries = await Future.any<List<DanmakuEntry>>([
        readSidecarEntries(path, fileSizeLimit: 8 * 1024 * 1024),
        cancel.stopped
            .then((_) => throw const SourceFailure(SourceStatus.cancelled)),
      ]);
      cancel.check();
      return DanmakuChunkResult(entries);
    } on FormatException {
      throw const SourceFailure(SourceStatus.schemaChanged);
    }
  }
}
