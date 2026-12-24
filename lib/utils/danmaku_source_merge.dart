typedef _Row = Map<String, dynamic>;
typedef _Key = (Object?, Object?, Object?);

Object? _track(_Row row) =>
    row['nextTrackId'] ?? row['sourceId'] ?? row['source'];

bool _unknown(_Row row) =>
    row['aggregation'] == true && row['source'] == 'unknown';

bool _present(Object? value) => value != null && value != '';

/// Subtracting two times in seconds can put an exact 100 ms gap a fraction
/// over 0.1. The tolerance is one nanosecond, well below the input precision.
const _window = .1 + 1e-9;

/// Display-only folding. The default leaves every source map untouched.
/// [inPlace] is for private, writable display maps owned by the caller.
List<Map<String, dynamic>> foldDanmakuSources(List<Map<String, dynamic>> input,
    {bool inPlace = false}) {
  final result = <_Row>[];
  final identities = <_Key, _Candidates>{};
  final texts = <_Key, _Candidates>{};
  final tracks = <Object?>{};
  var hasUnknown = false;
  var sorted = true;
  num previous = double.negativeInfinity;
  for (final row in input) {
    if (row['foldEnabled'] != true || row['time'] is! num) continue;
    tracks.add(_track(row));
    hasUnknown |= _unknown(row);
    final time = row['time'] as num;
    if (time < previous) sorted = false;
    previous = time;
  }

  for (final row in input) {
    final track = _track(row);
    final source = row['source'];
    final id = row['platformDanmakuId'];
    final member = <String, dynamic>{
      'trackId': track,
      'source': source,
      'id': id
    };
    _Key? identity, textKey;
    _Group? duplicate;
    final time = row['time'];
    if (tracks.length > 1 &&
        row['foldEnabled'] == true &&
        time is num &&
        time.isFinite) {
      final video = row['platformVideoId'];
      if (_present(source) &&
          source != 'unknown' &&
          _present(video) &&
          _present(id)) {
        identity = (source, video, id);
        duplicate =
            identities[identity]?.find(track, time, sorted, _Match.identity);
      }
      if (duplicate == null && hasUnknown) {
        final text = row['content'];
        if (text is String &&
            text.length >= 8 &&
            text.runes.take(8).length == 8) {
          textKey = (text, row['type'], row['color']);
          final mode = _unknown(row)
              ? _Match.anyText
              : identity == null
                  ? _Match.unknownText
                  : _Match.unclaimedText;
          duplicate = texts[textKey]?.find(track, time, sorted, mode);
        }
      }
    }

    if (duplicate != null) {
      duplicate.add(member);
      // Once an unknown aggregate has a reliable origin, future copies must
      // follow that origin. Equal text cannot join two distinct sender IDs.
      if (identity != null && !duplicate.identified) {
        duplicate.identified = true;
        (identities[identity] ??= _Candidates()).add(duplicate);
      }
      continue;
    }
    final display = inPlace ? row : {...row};
    final members = <_Row>[member];
    display['displayMembers'] = members;
    display['displayCount'] = 1;
    result.add(display);
    if (identity == null && textKey == null) continue;
    final group = _Group(display, members, identity != null);
    if (identity != null) (identities[identity] ??= _Candidates()).add(group);
    if (textKey != null) (texts[textKey] ??= _Candidates()).add(group);
  }
  return result;
}

enum _Match { identity, anyText, unknownText, unclaimedText }

final class _Group {
  _Group(this.row, this.members, this.identified);
  final _Row row;
  final List<_Row> members;
  bool identified;

  void add(_Row member) {
    members.add(member);
    row['displayCount'] = members.length;
  }

  bool accepts(Object? track, _Match mode) {
    if (mode == _Match.unclaimedText && identified) return false;
    if ((mode == _Match.unknownText || mode == _Match.unclaimedText) &&
        !_unknown(row)) {
      return false;
    }
    return !members.any((member) => member['trackId'] == track);
  }

  bool near(num time) => (time - (row['time'] as num)).abs() <= _window;
}

/// Most keys occur once. For a crowd repeating the same message, each track
/// consumes its own stack, newest first. A match by identity may also have
/// consumed a text candidate, so recheck membership at the point of use.
final class _Candidates {
  final _groups = <_Group>[];
  Map<(Object?, _Match), _Pending>? _pending;

  void add(_Group group) => _groups.add(group);

  _Group? find(Object? track, num time, bool sorted, _Match mode) {
    if (_groups.length <= 8 || !sorted) {
      for (var i = _groups.length - 1; i >= 0; i--) {
        final group = _groups[i];
        if (group.near(time) && group.accepts(track, mode)) return group;
      }
      return null;
    }
    // With monotonic timestamps, a candidate too old or already used by
    // this track will never become eligible again.
    final pending = (_pending ??= {})[(track, mode)] ??= _Pending();
    while (pending.seen < _groups.length) {
      final group = _groups[pending.seen++];
      if (_track(group.row) != track) pending.groups.add(group);
    }
    while (pending.groups.isNotEmpty) {
      final group = pending.groups.removeLast();
      if (group.near(time) && group.accepts(track, mode)) return group;
    }
    return null;
  }
}

final class _Pending {
  int seen = 0;
  final groups = <_Group>[];
}
