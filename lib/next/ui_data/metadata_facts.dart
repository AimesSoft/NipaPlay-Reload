import 'dart:convert';

import 'package:nipa_harness/nipa_harness.dart';

import 'service.dart';
import 'detail_layout.dart';
import 'local_targets.dart';
import '../subtitles/facts.dart';
import '../media/metadata_coverage.dart';

extension UiMetadataFacts on UiDataService {
  Future<JsonMap> metadataFacts(String workId) async {
    final work = await this.work(workId);
    if (work == null) {
      throw const Failure(
          FailureCode.notFound, 'workId must identify a library work.');
    }
    final evidence = workId.startsWith('source-work:') ? null : await meshLibrary?.evidence(workId);
    final metadata = evidence == null ? await media.store.mergedMetadata(workId) : evidence['metadata'] as JsonMap;
    final fields = metadata['fields'] as JsonMap;
    final provenance = metadata['provenance'] as JsonMap;
    final attrs = evidence == null ? (await media.store.entity(workId))['attributes'] as JsonMap : evidence['attributes'] as JsonMap;
    JsonMap text(String field, Object? value) {
      final source = provenance[field] as Map?;
      final declared = source?.containsKey('mode') == true
          ? fields['${field}Language']
          : source?['language'];
      final sources = fields['fieldSources'];
      final recorded = source?.containsKey('mode') == true && sources is Map
          ? sources[field]
          : null;
      final kana = value is String &&
          RegExp(r'[\u3041-\u3096\u30a1-\u30fa]').hasMatch(value);
      return {
        'available': value != null,
        'value': value,
        'source': source == null
            ? (value == null ? null : {'source': 'entity_attributes'})
            : recorded == null
                ? source
                : {...source, 'record': recorded},
        if (field == 'title' || field == 'overview') ...{
          'inChinese': declared is String &&
              declared.toLowerCase().startsWith('zh'),
          'language': kana ? 'ja' : declared ?? 'unknown',
          'declaredLanguage': declared,
          'languageBasis': kana
              ? 'observed_kana'
              : declared == null
                  ? 'unknown'
                  : 'declared',
        }
      };
    }

    JsonMap image(String kind, String? path, JsonMap metadata) {
      final f = metadata['fields'] as JsonMap;
      final p = metadata['provenance'] as JsonMap;
      final edit = f['artwork.$kind'] as Map?;
      final urls = f['artworkUrls'] as Map?;
      final url = edit != null ? edit['url'] : urls?[kind] ??
          ((kind == 'poster' || kind == 'still') ? f['imageUrl'] : null);
      return {
        'available': path != null,
        'path': path,
        'url': url,
        'source': edit == null
            ? (url == null ? null : p[urls?[kind] == null ? 'imageUrl' : 'artworkUrls'])
            : {
                'record': edit['source'],
                'edit': p['artwork.$kind'],
                if (edit['originalFile'] != null)
                  'originalFile': edit['originalFile']
              }
      };
    }

    // An edit's own source, when it was handed in with one.
    Object? editSource(JsonMap m, String field) {
      final edit = (m['provenance'] as Map)[field] as Map?;
      final sources = (m['fields'] as Map)['fieldSources'];
      return edit != null && edit.containsKey('mode') && sources is Map &&
              sources[field] != null
          ? {...edit, 'record': sources[field]}
          : edit;
    }

    final episodes = await this.episodes(workId);
    final episodeFacts = <JsonMap>[];
    // Whether the episode's own number is stored.
    final numbered = <String, bool>{};
    for (final e in episodes) {
      final episodeEvidence = e.episodeId.startsWith('source-episode:') ? null : await meshLibrary?.evidence(e.episodeId);
      final stored = (episodeEvidence == null
          ? (await media.store.entity(e.episodeId))['attributes']
          : episodeEvidence['attributes']) as Map?;
      // With the mesh the number is the merged episode's own, the one
      // `items[].number` reports; the evidence attributes do not carry it.
      numbered[e.episodeId] = episodeEvidence != null
          ? e.number != null
          : (stored?['number']?.toString().trim() ?? '').isNotEmpty;
      final m = episodeEvidence == null ? await media.store.mergedMetadata(e.episodeId) : episodeEvidence['metadata'] as JsonMap;
      final tracks = episodeEvidence == null ? await heat.tracks(e.episodeId) : <JsonMap>[];
      final danmaku = <JsonMap>[];
      if (episodeEvidence != null) danmaku.addAll((episodeEvidence['danmaku'] as List).cast<JsonMap>());
      final subtitleTracks = episodeEvidence == null ? await (subtitles ?? subtitleFacts(media, mediaRoot)).episodeTracks(e.episodeId) : (episodeEvidence['subtitles'] as List).cast<JsonMap>();
      for (final track in tracks) {
        final local = track['local_file'] as JsonMap?;
        final video = track['video'] as JsonMap;
        final count = local?['count'] ??
            (await heat.store.entries(track['cache_key'] as String)).length;
        danmaku.add({
          'bindingId': track['id'],
          'source': video['sourceId'],
          'platform': local?['platform'] ?? video['sourceId'],
          'platformVideoId': local?['platformVideoId'] ?? video['videoId'],
          'count': count,
          'enabled': track['enabled'] == 1,
          'origin': local != null
              ? 'sidecar'
              : track['bound_by'] == 'automatic' ? 'playback' : track['provenance'] != null
                  ? 'import'
                  : 'binding',
          if (local != null) 'file': {...local}..remove('timeCounts'),
        });
      }
      final metadataIdentities = <JsonMap>[];
      if (episodeEvidence != null) {
        for (final key in episodeEvidence['keys'] as List? ?? const []) {
          final parts = key is String ? jsonDecode(key) as List : key as List;
          metadataIdentities.add({'provider': parts[0], 'objectType': parts[1],
            'scope': parts[2], 'externalId': parts[3]});
        }
      } else {
        metadataIdentities.addAll(await db.rawQuery(
          "SELECT o.provider,o.object_type AS objectType,o.external_id AS externalId,o.scope "
          "FROM media_bindings b JOIN media_external_objects o ON o.id=b.object_id "
          "WHERE b.entity_id=? AND b.status='accepted' AND b.relation='exact'", [e.episodeId]));
      }
      episodeFacts.add({
        'metadataIdentities': metadataIdentities,
        'sourceCoverage': metadataSourceCoverage(metadataIdentities, m),
        'subtitles': {
          'files': episodeEvidence == null ? await (subtitles ?? subtitleFacts(media, mediaRoot)).episodeFiles(e.episodeId) : episodeEvidence['subtitleFiles'],
          'available': subtitleTracks.any((t) => t['available'] == true),
          'languages': subtitleTracks
              .where((t) => t['available'] == true)
              .map((t) => t['language'])
              .toSet()
              .toList(),
          'tracks': subtitleTracks,
        },
        'danmaku': {
          'available': danmaku.isNotEmpty,
          'tracks': danmaku,
          'count': danmaku.fold<int>(0, (n, t) => n + (t['count'] as int))
        },
        'episodeId': e.episodeId,
        if (episodeEvidence != null) 'deviceId': episodeEvidence['deviceId'],
        'number': e.number,
        'season': e.season,
        'title': {
          'available': e.title != null,
          'value': e.title,
          'source': (m['provenance'] as Map)['title'] == null
              ? (e.title == null ? null : {'source': 'entity_attributes'})
              : editSource(m, 'title')
        },
        'still': image('still', e.still, m)
      });
    }
    final creditSources = <JsonMap>[];
    for (final source in (metadata['sources'] as List? ?? const []).whereType<Map>()) {
      final values = source['fields'] as Map? ?? const {};
      final credits = values['credits'] as Map? ?? const {};
      int count(Object? value) => value is List ? value.length : 0;
      creditSources.add({
        'provider': source['provider'], 'externalId': source['externalId'],
        'fetched': values.containsKey('credits') || values.containsKey('staff') || values.containsKey('characters'),
        'cast': count(credits['cast']), 'crew': count(credits['crew']),
        'staff': count(values['staff']), 'characters': count(values['characters']),
        if (values['detailErrors'] != null) 'errors': values['detailErrors'],
      });
    }
    final fieldFacts = <String, Object?>{
        'title': {...text('title', work.title),
          'available': (fields['title'] ?? attrs['title']) is String &&
              ((fields['title'] ?? attrs['title']) as String).trim().isNotEmpty,
          'fallback': work.title == '未命名作品'},
        'originalTitle': text('originalTitle', work.originalTitle),
        'overview': text('overview', work.overview),
        'year': text('year', work.year),
        'genres': text('genres', work.genres.isEmpty ? null : work.genres),
        'episodeCount': {...text('episodeCount', work.episodeCount),
          if (provenance['episodeCount'] == null && work.episodeCount != null)
            'source': {'source': 'library_episode_count'}},
        'studio': text('studio', work.studio),
        'credits': {
          'available': creditSources.any((s) => ['cast','crew','staff','characters']
              .any((field) => (s[field] as int) > 0)),
          'sources': creditSources,
        },
        'ratings': {
          'available': work.ratings.isNotEmpty,
          'value': [
            for (final r in work.ratings) {'source': r.source, 'value': r.value}
          ],
          'source': metadata['ratings']
        },
        'backdrop': image('backdrop', work.artwork.backdrop, metadata),
        'poster': image('poster', work.artwork.poster, metadata),
        'logo': image('logo', work.artwork.logo, metadata),
    };
    final metadataIdentities = <JsonMap>[];
    if (evidence != null) {
      for (final key in evidence['keys'] as List? ?? const []) {
        final parts = key is String ? jsonDecode(key) as List : key as List;
        metadataIdentities.add({'provider': parts[0], 'objectType': parts[1],
          'scope': parts[2], 'externalId': parts[3]});
      }
    } else {
      final family = await media.store.metadataFamily(workId);
      metadataIdentities.addAll(await db.rawQuery(
        "SELECT DISTINCT o.provider,o.object_type AS objectType,o.external_id AS externalId,o.scope "
        "FROM media_bindings b JOIN media_external_objects o ON o.id=b.object_id "
        "WHERE b.entity_id IN (${List.filled(family.length, '?').join(',')}) "
        "AND b.status='accepted' AND b.relation IN ('exact','contains')", family));
    }
    final identities = <String, bool>{
      for (final provider in ['tmdb', 'bangumi', 'dandanplay'])
        provider: metadataIdentities.any((ref) => ref['provider'] == provider),
    };
    final sourceCoverage = metadataSourceCoverage(metadataIdentities, metadata);
    final animation = !work.film && (identities['bangumi'] == true ||
        identities['dandanplay'] == true || attrs['type'] == 'anime' ||
        work.genres.any((g) => ['动画', '動畫', 'Animation', 'アニメ'].contains(g)));
    final result = <String, Object?>{
      'workId': workId,
      'fields': fieldFacts,
      'identities': identities,
      'metadata': metadata,
      'sourceCoverage': sourceCoverage,
      // Where each of these shows on the work's page, from which provider,
      // and what the others would show (ui.detail.layout.set changes it).
      'presentation': presentationFacts(metadata),
      'identityTargets': ['tmdb', if (animation) ...['bangumi', 'dandanplay']],
      // What the facts above lack, as plain lists; nothing else is implied.
      'missing': {
        'sourceDetails': [for (final source in sourceCoverage)
          if (const ['tmdb', 'bangumi', 'dandanplay'].contains((source['ref'] as Map)['provider']) &&
              source['state'] != 'detail_fetched') source],
        'identities': [for (final p in ['tmdb', if (animation) ...['bangumi', 'dandanplay']]) if (identities[p] == false) p],
        'fields': [
          for (final e in fieldFacts.entries)
            if ((e.value as Map)['available'] != true) e.key
        ],
        'chinese': [
          for (final name in ['title', 'overview'])
            if ((fieldFacts[name] as Map)['inChinese'] != true) name
        ],
        'episodes': {
          'withoutTmdbIdentity': [
            if (!work.film)
              for (final e in episodeFacts)
                if (!(e['metadataIdentities'] as List).cast<Map>().any((r) =>
                    r['provider'] == 'tmdb' && r['objectType'] == 'episode')) e['episodeId']
          ],
          'tmdbDetailsToReview': [
            if (!work.film)
              for (final e in episodeFacts)
                for (final source in (e['sourceCoverage'] as List).cast<Map>())
                  if ((source['ref'] as Map)['provider'] == 'tmdb' &&
                      source['state'] != 'detail_fetched')
                    {'episodeId': e['episodeId'], ...source},
          ],
          'withoutDandanplayEpisodeIdentity': [
            if (animation)
              for (final e in episodeFacts)
                if (!(e['metadataIdentities'] as List).cast<Map>().any((r) =>
                    r['provider'] == 'dandanplay' && r['objectType'] == 'episode')) e['episodeId']
          ],
          'withoutTitle': [
            for (final e in episodes)
              if (e.title == null) e.episodeId
          ],
          'withoutStill': [
            for (final e in episodes)
              if (e.still == null) e.episodeId
          ],
          'withoutNumber': [
            // A film's episode has no number to lack.
            if (!work.film)
              for (final e in episodes)
                if (!(numbered[e.episodeId] ?? false)) e.episodeId
          ],
        },
      },
      'heroImage': work.artwork.backdrop != null
          ? 'backdrop'
          : work.artwork.poster != null
              ? 'poster'
              : null,
      'tint': work.artwork.tint,
      'episodes': {
        'total': episodes.length,
        'titles': episodes.where((e) => e.title != null).length,
        'stills': episodes.where((e) => e.still != null).length,
        'danmaku': episodeFacts
            .where((e) => (e['danmaku'] as JsonMap)['available'] == true)
            .length,
        'subtitles': episodeFacts
            .where((e) => (e['subtitles'] as JsonMap)['available'] == true)
            .length,
        'items': episodeFacts
      }
    };
    final missing = result['missing'] as Map;
    final episodeGaps = missing['episodes'] as Map;
    final counts = <String, int>{
      for (final name in ['identities', 'fields', 'chinese', 'sourceDetails'])
        name: (missing[name] as List).length,
      for (final entry in episodeGaps.entries)
        'episodes.${entry.key}': (entry.value as List).length,
    };
    result['review'] = {
      'status': counts.values.any((n) => n > 0) ? 'needs_review' : 'no_reported_gaps',
      'gapCounts': counts,
      'meaning': 'Stored metadata evidence only. Identity, source detail acquisition and merged field availability are separate. Detail fetched is not a claim that every field exists. Unverified snapshots need inspection, not automatic re-fetching. Playback, subtitles and danmaku are separate checks.',
    };
    return result;
  }

  /// The part of [metadataFacts] that says what is missing.
  Future<JsonMap> metadataSummary(String workId) async {
    final facts = await metadataFacts(workId);
    final episodes = facts['episodes'] as Map;
    return {
      'identities': facts['identities'],
      'missing': facts['missing'],
      'sourceCoverage': facts['sourceCoverage'],
      'review': facts['review'],
      'heroImage': facts['heroImage'],
      'episodes': {
        'total': episodes['total'],
        'titles': episodes['titles'],
        'stills': episodes['stills'],
      },
    };
  }

  Future<JsonMap> setArtwork(JsonMap input, Invocation invocation) =>
      media.mutate(() async {
        final edits = <JsonMap>[];
        final seen = <String>{};
        final entries = (input['entries'] as List).cast<Map>();
        if (entries.isEmpty) {
          throw const Failure(
              FailureCode.invalidInput, 'entries must not be empty.');
        }
        // The ID each edit was asked for: a merged library ID writes every
        // member of it on this device.
        final requested = <String>[];
        for (final entry in entries) {
          final asked = entry['entityId'] as String,
              kind = entry['kind'] as String;
          final ids = await localEntities(asked, episode: kind == 'still');
          for (final id in ids) {
            final entity = await media.store.entity(id);
            if (entity['kind'] != (kind == 'still' ? 'episode' : 'work')) {
              throw const Failure(FailureCode.invalidInput,
                  'backdrop/poster/logo require a work; still requires an episode.');
            }
            if (!seen.add('$id/$kind')) {
              throw const Failure(FailureCode.invalidInput,
                  'Duplicate entityId/kind in batch.');
            }
          }
          final value = {
            ...await artwork.prepare(
                url: entry['url'] as String?, file: entry['file'] as String?),
            'source': entry['source']
          };
          for (final id in ids) {
            requested.add(asked);
            edits.add({
              'entityId': id,
              'field': 'artwork.$kind',
              'mode': 'persistent',
              'value': value
            });
          }
        }
        await media.store.overrideFields(edits, invocation);
        return {
          'entries': [
            for (final (i, e) in edits.indexed)
              {
                'entityId': e['entityId'],
                if (requested[i] != e['entityId'])
                  'requestedEntityId': requested[i],
                'kind': (e['field'] as String).substring(8),
                'saved': true,
                'effectiveKind': (e['field'] as String).substring(8),
                'path': (e['value'] as JsonMap)['file'] ??
                    (e['value'] as JsonMap)['cachedPath'],
                'sha256': (e['value'] as JsonMap)['sha256'],
                'source': (e['value'] as JsonMap)['source'],
              }
          ]
        };
      });
}
