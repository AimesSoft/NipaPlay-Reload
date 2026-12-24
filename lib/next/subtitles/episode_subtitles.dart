import 'package:nipa_harness/nipa_harness.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../media/identity_store.dart';
import '../media/file_identity_merge.dart';
import 'facts.dart' show EpisodeSubtitles;

const _subtitleRows = '''
  SELECT fe.episode_id, fe.file_id AS asked,
         COALESCE(a.file_id, fe.file_id) AS id, s.facts
  FROM media_file_episodes fe
  LEFT JOIN media_file_aliases a ON a.old_id=fe.file_id
  LEFT JOIN file_subtitles s ON s.file_id=COALESCE(a.file_id, fe.file_id)
''';

/// An episode's subtitle tracks and its files' subtitle facts (the facts
/// without their tracks), from one query: what [SubtitleFacts.episodeTracks]
/// and [SubtitleFacts.episodeFiles] give, for a caller that wants both.
Future<EpisodeSubtitles> readEpisodeSubtitles(
    DatabaseExecutor db, String episodeId) async {
  episodeId = await canonicalFileId(db, episodeId);
  final result = (tracks: <JsonMap>[], files: <JsonMap>[]);
  for (final row in await db.rawQuery(
      '$_subtitleRows WHERE fe.episode_id=? ORDER BY fe.rowid', [episodeId])) {
    _addFile(result, row);
  }
  return result;
}

Future<Map<String, EpisodeSubtitles>> readCatalogueSubtitles(
    DatabaseExecutor db) async {
  final result = <String, EpisodeSubtitles>{};
  for (final row in await db.rawQuery('$_subtitleRows ORDER BY fe.rowid')) {
    final episode = result[row['episode_id'] as String] ??=
        (tracks: <JsonMap>[], files: <JsonMap>[]);
    _addFile(episode, row);
  }
  return result;
}

void _addFile(EpisodeSubtitles result, JsonMap row) {
  final facts = row['facts'] == null
      ? <String, Object?>{
          'fileId': row['id'],
          'revision': 0,
          'tracks': <JsonMap>[],
          'embeddedStatus': 'pending',
          'selection': null
        }
      : decodeMediaJson(row['facts']);
  for (final track in (facts['tracks'] as List).cast<JsonMap>()) {
    result.tracks.add({
      ...track,
      'fileId': row['asked'],
      'selected': (facts['selection'] as Map?)?['trackId'] == track['id'],
      'selectionBasis': (facts['selection'] as Map?)?['basis']
    });
  }
  result.files.add({...facts}..remove('tracks'));
}
