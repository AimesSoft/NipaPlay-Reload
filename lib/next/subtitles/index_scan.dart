import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:nipa_harness/nipa_harness.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:nipaplay/utils/subtitle_file_utils.dart';
import 'package:nipaplay/utils/subtitle_language_utils.dart';
import 'package:nipaplay/utils/subtitle_preferences.dart';
import 'package:nipaplay/utils/local_subtitle_candidates.dart';

import '../media/identity_store.dart';
import 'webvtt.dart';

/// Everything from Classic that a subtitle scan needs, captured once in the UI
/// isolate before the complete catalogue is handed to the library worker.
final class SubtitleIndexPreferences {
  const SubtitleIndexPreferences({
    required this.videoSubtitleMap,
    required this.languageMode,
    required this.traditional,
    required this.values,
  });

  factory SubtitleIndexPreferences.fromJson(JsonMap json) =>
      SubtitleIndexPreferences(
        videoSubtitleMap: json['videoSubtitleMap'] as String? ?? '{}',
        languageMode: json['languageMode'] as String? ?? 'auto',
        traditional: json['traditional'] as bool? ?? false,
        values: (json['values'] as JsonMap?) ?? const {},
      );

  final String videoSubtitleMap;
  final String languageMode;
  final bool traditional;
  final JsonMap values;

  JsonMap toJson() => {
        'videoSubtitleMap': videoSubtitleMap,
        'languageMode': languageMode,
        'traditional': traditional,
        'values': values,
      };

  ClassicSubtitlePreferences classicFor(String path, int size) {
    final key = '${p.basename(path)}-$size';
    return decodeClassicSubtitlePreferences(
      values['external_subtitles_$key'],
      values['last_active_subtitle_$key'],
    );
  }
}

typedef SubtitleFilePreferences = ({
  ClassicSubtitlePreferences? classic,
  Object? savedPath,
  String languageMode,
  bool traditional,
});

/// The complete subtitle pass, kept in one worker message. Results are built
/// and compared here; the UI isolate receives only counters and status.
Future<JsonMap> reconcileSubtitleIndex({
  required Database db,
  required IdentityStore identities,
  required Directory root,
  required List<JsonMap> locations,
  required Future<JsonMap> Function(String) probe,
  required SubtitleIndexPreferences preferences,
}) async {
  final changes = <({String id, JsonMap value})>[];
  final mapping = decodeSubtitlePathMap(preferences.videoSubtitleMap);
  final subtitles = LocalSubtitleIndex(includeLanguageFolders: true);
  var failed = 0;
  String? lastRun, lastError;
  for (final row in locations) {
    final id = row['file_id'] as String;
    final path = row['locator'] as String;
    try {
      final result = await buildSubtitleUpdate(
        identities: identities,
        root: root,
        id: id,
        path: path,
        old: await readSubtitleFacts(db, id),
        probe: probe,
        candidates: subtitles.forVideo,
        preferencesFor: (size) => (
          classic: size == null ? null : preferences.classicFor(path, size),
          savedPath: mapping[path],
          languageMode: preferences.languageMode,
          traditional: preferences.traditional,
        ),
      );
      if (result != null) {
        final value = result.facts;
        value['revision'] = (value['revision'] as int? ?? 0) + 1;
        changes.add((id: id, value: value));
      }
      lastRun = DateTime.now().toUtc().toIso8601String();
      lastError = null;
    } catch (error) {
      failed++;
      lastError = error.runtimeType.toString();
    }
  }
  if (changes.isNotEmpty) {
    final batch = db.batch();
    for (final change in changes) {
      batch.insert('file_subtitles',
          {'file_id': change.id, 'facts': jsonEncode(change.value)},
          conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  }
  return {
    'scanned': locations.length,
    'changed': changes.length,
    'failed': failed,
    'lastRun': lastRun,
    'error': lastError,
  };
}

Future<JsonMap> readSubtitleFacts(Database db, String id) async {
  final rows =
      await db.query('file_subtitles', where: 'file_id=?', whereArgs: [id]);
  return rows.isEmpty
      ? <String, Object?>{
          'fileId': id,
          'revision': 0,
          'tracks': <JsonMap>[],
          'embeddedStatus': 'pending',
          'selection': null
        }
      : decodeMediaJson(rows.single['facts']);
}

/// Interactive inspections and bulk scans share the same facts and choices.
/// The caller owns database writes, revision changes and UI notifications.
Future<({JsonMap facts, bool initialEmpty})?> buildSubtitleUpdate({
  required IdentityStore identities,
  required Directory root,
  required String id,
  required String path,
  required JsonMap old,
  required Future<JsonMap> Function(String) probe,
  required Future<List<LocalSubtitleCandidate>> Function(String) candidates,
  required FutureOr<SubtitleFilePreferences> Function(int? size) preferencesFor,
}) async {
  final before = await File(path).stat();
  final tracks = (old['tracks'] as List).cast<JsonMap>();
  final fingerprint =
      '${before.size}:${before.modified.toUtc().toIso8601String()}';
  final exists = before.type == FileSystemEntityType.file;
  JsonMap? embedded;
  if (!exists) {
    embedded = <String, Object?>{};
  } else if (old['fingerprint'] != fingerprint ||
      old['embeddedStatus'] != 'ready') {
    final entity = await identities.entity(id);
    final indexed = (entity['attributes'] as JsonMap)['probe'] as JsonMap;
    final indexedFingerprint = '${indexed['size']}:${indexed['modifiedAt']}';
    embedded = indexed['subtitles'] != null && indexedFingerprint == fingerprint
        ? indexed
        : await probe(path);
  }
  final updated = <JsonMap>[
    if (embedded == null)
      ...tracks.where((t) => t['origin'] == 'embedded')
    else if (embedded['subtitles'] is! List)
      ...tracks
          .where((t) => t['origin'] == 'embedded')
          .map((t) => {...t, 'available': false})
    else
      for (final t in (embedded['subtitles'] as List).cast<Map>())
        {
          'id': 'embedded:${t['index']}',
          'origin': 'embedded',
          ...t,
          'language': subtitleLanguage(t['language'] as String),
          'declaredLanguage': t['language'],
          'languageBasis': 'container',
          'available': true,
          'source': {'label': 'container probe'}
        },
  ];
  if (exists) {
    for (final candidate in await candidates(path)) {
      final stat = await File(candidate.path).stat();
      if (stat.type != FileSystemEntityType.file) continue;
      final title = p.basename(candidate.path);
      updated.add({
        'id': stableMediaId('subtitle', candidate.path),
        'origin': 'sidecar',
        'path': candidate.path,
        if (p.extension(candidate.path).toLowerCase() == '.vtt')
          'playbackPath': await prepareWebVtt(candidate.path, root),
        'title': title,
        'format': p.extension(candidate.path).substring(1).toLowerCase(),
        'language': subtitleLanguage(title),
        'languageBasis': 'filename',
        'available': true,
        'matchScore': candidate.score,
        'matchBasis': p.dirname(candidate.path) == p.dirname(path)
            ? 'classic_filename_match'
            : 'single_video_subdirectory',
        'size': stat.size,
        'modifiedAt': stat.modified.toUtc().toIso8601String(),
        'source': {'label': 'adjacent subtitle'}
      });
    }
  }
  for (final t in tracks.where((t) => t['origin'] != 'embedded')) {
    if (updated.any((x) => x['id'] == t['id'])) continue;
    updated.add({
      ...t,
      'available': t['origin'] == 'sidecar'
          ? false
          : await File(t['path'] as String).exists()
    });
  }
  final preferences = await preferencesFor(exists ? before.size : null);
  final classic = preferences.classic;
  if (classic != null) {
    for (final t in classic.subtitles) {
      final subPath = t['path'] as String;
      if ((old['detachedPaths'] as List? ?? []).contains(subPath)) continue;
      if (updated
          .any((x) => x['path'] == subPath || x['playbackPath'] == subPath)) {
        continue;
      }
      updated.add({
        'id': stableMediaId('subtitle', subPath),
        'origin': 'classic',
        'path': subPath,
        'title': t['name'] ?? p.basename(subPath),
        'format': p.extension(subPath).replaceFirst('.', '').toLowerCase(),
        'available': await File(subPath).exists(),
        'language':
            subtitleLanguage(t['name'] as String? ?? p.basename(subPath)),
        'languageBasis': 'filename',
        'source': {'label': 'Classic saved subtitle'}
      });
    }
  }
  final value = <String, Object?>{
    ...old,
    'fileId': id,
    'fingerprint': fingerprint,
    'embeddedStatus': !exists
        ? 'unavailable'
        : embedded == null || embedded.containsKey('subtitles')
            ? 'ready'
            : 'unavailable',
    'tracks': updated
  };
  value['selection'] = defaultSubtitleSelection(value, preferences);
  if (jsonEncode(old) == jsonEncode(value)) return null;
  value['checkedAt'] = DateTime.now().toUtc().toIso8601String();
  return (
    facts: value,
    initialEmpty: (old['revision'] as int? ?? 0) == 0 &&
        updated.isEmpty &&
        value['selection'] == null
  );
}

JsonMap? defaultSubtitleSelection(
    JsonMap facts, SubtitleFilePreferences preferences) {
  final old = facts['selection'] as JsonMap?;
  final tracks = (facts['tracks'] as List)
      .cast<JsonMap>()
      .where((t) => t['available'] == true)
      .toList();
  if (old?['basis'] == 'explicit' &&
      (old?['trackId'] == null ||
          tracks.any((t) => t['id'] == old?['trackId']))) {
    return old;
  }
  if (tracks.isEmpty) return null;
  JsonMap? byPath(Object? path) {
    if (path is! String || path.isEmpty) return null;
    return tracks
        .where((t) => t['path'] == path || t['playbackPath'] == path)
        .firstOrNull;
  }

  // The path uniquely identifies the user's saved choice. A menu index may be
  // stale after reordering or removing a different entry.
  final classic = preferences.classic;
  final active = classic?.activeIndex;
  final previous = byPath(preferences.savedPath) ??
      (classic != null &&
              active != null &&
              active >= 0 &&
              active < classic.subtitles.length
          ? byPath(classic.subtitles[active]['path'])
          : null);
  if (previous != null &&
      facts['automaticSelection'] != true &&
      !(old?['basis'] == 'language_preference' &&
          old?['trackId'] == previous['id'])) {
    return {'trackId': previous['id'], 'basis': 'classic_choice'};
  }
  final external = tracks
      .where((t) =>
          t['origin'] != 'embedded' &&
          t['format'] != 'idx' &&
          t['format'] != 'sup' &&
          (t['format'] != 'sub' || !isVobSubBinaryFile(t['path'] as String)))
      .toList();
  final language =
      SubtitleLanguagePreference(traditional: preferences.traditional);
  int rank(JsonMap t) => language.score(t['language'] as String?);

  external.sort((a, b) {
    final score = (rank(b) + (b['matchScore'] as int? ?? 0))
        .compareTo(rank(a) + (a['matchScore'] as int? ?? 0));
    return score == 0
        ? (a['id'] as String).compareTo(b['id'] as String)
        : score;
  });
  final embedded = tracks.where((t) => t['origin'] == 'embedded').toList()
    ..sort((a, b) => rank(b).compareTo(rank(a)));
  final chosen = external.firstOrNull ?? embedded.firstOrNull;
  return chosen == null
      ? null
      : {
          'trackId': chosen['id'],
          'basis': 'language_preference',
          'preferredLanguages': language.languages,
          'languageMode': preferences.languageMode,
          'externalTextFirst': true
        };
}
