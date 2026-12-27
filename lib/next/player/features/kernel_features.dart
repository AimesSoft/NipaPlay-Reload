import 'dart:typed_data';

import '../kernel/driver.dart';

/// Optional native frame primitives. Implementations use the same fenced
/// command queue as transport commands; no native handle reaches the UI.
abstract interface class KernelFrameFeatures
    implements KernelFrameStep, KernelPictureSnapshot {}

/// A kernel that steps one frame itself. One that does not is not asked: the
/// navigation seeks by the frame interval the media reports and says so.
abstract interface class KernelFrameStep {
  Future<SeekOutcome> stepFrame(int delta);
}

/// Seek-only kernels may need to determine frame timing lazily. A network
/// stream without frame metadata can still decline the request.
abstract interface class KernelFrameTiming {
  Future<double?> frameRateForStep();
  bool get seeksToFirstFrameAtOrAfter;
}

/// A kernel that gives back the picture it has drawn, with what it draws
/// itself (its subtitles) in it.
abstract interface class KernelPictureSnapshot {
  Future<KernelPicture> snapshotPicture();
}

final class KernelPicture {
  const KernelPicture(this.width, this.height, this.rgba,
      {this.subtitlesDrawn = true});
  final int width;
  final int height;
  final Uint8List rgba;

  /// Whether the picture has the subtitles the kernel draws in it. Erika on
  /// Windows has no picture of its own window: its frame comes from the
  /// frame export, which draws none.
  final bool subtitlesDrawn;
}

final class ChapterFacts {
  const ChapterFacts(this.title, this.startMs, {this.endMs});
  final String title;
  final int startMs;
  final int? endMs;

  Map<String, Object?> toJson() => {
        'title': title,
        'startMs': startMs,
        if (endMs != null) 'endMs': endMs,
      };
}
