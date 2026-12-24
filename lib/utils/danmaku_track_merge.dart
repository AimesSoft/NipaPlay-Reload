import 'dart:collection';

import 'package:flutter/foundation.dart' show mergeSort;

import 'danmaku_source_merge.dart';
import 'danmaku_track_timing.dart';

typedef _Comment = Map<String, dynamic>;

/// Standard provider comments are read-only. A timing adjustment only
/// changes one field, so share the text, source identities and style fields
/// instead of copying a complete map for each on-screen entry.
final class _TimedComment extends UnmodifiableMapBase<String, dynamic> {
  _TimedComment(this.source, this.time);

  final _Comment source;
  final double time;

  @override
  Iterable<String> get keys => source.keys;

  @override
  dynamic operator [](Object? key) => key == 'time' ? time : source[key];
}

_Comment _shiftForDisplay(_Comment row, double offset) {
  if (row is UnmodifiableMapView<String, dynamic> &&
      row['time'] is double &&
      !row.containsKey('t') &&
      offset.isFinite) {
    return _TimedComment(row, (row['time'] as double) - offset);
  }
  return DanmakuTrackTiming.shift(row, offset);
}

double _timeOf(_Comment row) {
  final value = row['time'] ?? row['t'];
  return value is num ? value.toDouble() : double.tryParse('$value') ?? 0;
}

/// Keep source order for comments that arrive together. Most single-track
/// episodes are already sorted, including after a constant offset adjustment.
void sortDanmakuTimeline(List<Map<String, dynamic>> rows) {
  var previous = double.negativeInfinity;
  for (final row in rows) {
    final time = _timeOf(row);
    if (time.compareTo(previous) < 0) {
      mergeSort<_Comment>(rows,
          compare: (a, b) => _timeOf(a).compareTo(_timeOf(b)));
      return;
    }
    previous = time;
  }
}

/// Merge enabled tracks without mutating any of the source lists. Managed
/// tracks use the media timeline, so compensate for the automatic offset
/// added globally by the player.
List<Map<String, dynamic>> mergeDanmakuTracks(
  Map<String, Map<String, dynamic>> tracks,
  Map<String, bool> enabled,
  double autoOffset,
) {
  final merged = <_Comment>[];
  final fold = tracks.values.any((track) =>
      track['usesMediaTimeline'] == true || track['deduplicate'] == true);
  for (final entry in tracks.entries) {
    final id = entry.key;
    if (enabled[id] != true) continue;
    final track = entry.value;
    final rows = track['danmakuList'] as List<Map<String, dynamic>>;
    final managed = track['usesMediaTimeline'] == true;
    final offset =
        DanmakuTrackTiming.offsetOf(track) - (managed ? autoOffset : 0);
    final tagged = managed || track.containsKey('deduplicate');
    final automatic = !tagged && fold && id == 'dandanplay';
    if (!fold && !tagged && !automatic && offset == 0) {
      merged.addAll(rows);
      continue;
    }
    final foldEnabled = automatic || track['deduplicate'] == true;
    final aggregation = automatic || track['aggregation'] == true;
    for (final row in rows) {
      if (!tagged && !automatic) {
        final shifted = _shiftForDisplay(row, offset);
        merged.add(fold ? {...shifted} : shifted);
      } else {
        merged.add({
          ...DanmakuTrackTiming.shift(row, offset),
          if (automatic) 'source': row['source'] ?? 'unknown',
          'nextTrackId': id,
          'foldEnabled': foldEnabled,
          'aggregation': aggregation,
        });
      }
    }
  }
  sortDanmakuTimeline(merged);
  return fold ? foldDanmakuSources(merged, inPlace: true) : merged;
}
