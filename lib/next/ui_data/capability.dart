import 'package:nipa_harness/nipa_harness.dart';

import 'service.dart';
import 'metadata_facts.dart';
import 'metadata_put.dart';
import 'detail_layout.dart';
import 'local_targets.dart';
import '../capabilities/classic_action.dart';

const _text = StringSchema(minLength: 1);
const _ref = StringSchema(minLength: 1);

/// A work outside the library, as media.metadata.search/get return it.
const _workRef = ObjectSchema({
  'provider': StringSchema(values: ['tmdb', 'bangumi', 'dandanplay']),
  'objectType': StringSchema(values: ['tv', 'movie', 'subject', 'anime']),
  'externalId': _ref,
  'scope': StringSchema(
      values: [''], description: 'A work has no scope: "" or omitted.'),
}, required: [
  'provider',
  'objectType',
  'externalId'
], description: 'tmdb tv/movie, bangumi subject or dandanplay anime.');
const _card = ObjectSchema({
  'kind': StringSchema(
      values: ['work', 'episode', 'candidates', 'preparation', 'task', 'choices']),
  'workId': _ref,
  'ref': _workRef,
  'episodeId': _ref,
  'taskId': _ref,
  'title': _text,
  'items': ArraySchema(
    ObjectSchema({'workId': _ref, 'ref': _workRef, 'reason': _text},
        oneOfRequired: [
          ['workId'],
          ['ref']
        ]),
  ),
  'question': _text,
  'options': ArraySchema(
    ObjectSchema({'label': _text, 'detail': _text, 'recommended': BooleanSchema()},
        required: ['label']),
  ),
  'steps': ArraySchema(
    ObjectSchema({
      'label': _text,
      'detail': _text,
      'entityId': _ref,
      'taskId': _ref,
      'followupId': _ref
    }, required: [
      'label'
    ]),
  ),
}, required: [
  'kind'
]);

final class UiDataCapability implements Capability {
  UiDataCapability(UiDataService service)
      : actions = [
          _UiAction(service, 'present'),
          _UiAction(service, 'shelves.put'),
          _UiAction(service, 'shelves.remove'),
          _MetadataAction(service, false),
          _MetadataAction(service, true)
          , ClassicAction(_putSpec, service.putMetadata)
          , ClassicAction(const ActionSpec(
              id: 'media.artwork.clear', title: '清除图片覆盖',
              description: 'Atomically clear explicit artwork overrides and reveal the source artwork. Keeps cached/local copies and edit provenance. Does not delete disk files. A merged library ID (mesh-work:… / mesh-episode:…, as the library lists it) clears every member of it on this device (localEntityIds); one only on other devices is cleared there through mesh.invoke.',
              effect: Effect.write, input: ObjectSchema({'entries': ArraySchema(ObjectSchema({
                'entityId': _ref, 'kind': StringSchema(values: ['backdrop','poster','logo','still'])
              }, required: ['entityId','kind']))}, required: ['entries']),
              output: ObjectSchema({}, additionalProperties: true)), (input, invocation) async {
                final entries = (input['entries'] as List).cast<JsonMap>();
                final targets = <List<String>>[];
                for(final e in entries) {
                  final ids = await service.localEntities(e['entityId'] as String,
                      episode: e['kind'] == 'still');
                  for (final id in ids) {
                    final entity = await service.media.store.entity(id);
                    if(entity['kind'] != (e['kind'] == 'still' ? 'episode' : 'work')) {
                      throw const Failure(FailureCode.invalidInput, 'Artwork kind does not match entity kind.');
                    }
                  }
                  targets.add(ids);
                }
                await service.media.store.overrideFields([
                  for (final (i, e) in entries.indexed)
                    for (final id in targets[i])
                      {'entityId':id, 'field':'artwork.${e['kind']}', 'value':null, 'mode':'clear'}], invocation);
                return {'atomic':true, 'entries':[for (final (i, e) in entries.indexed) {
                  ...e,
                  if (targets[i].length != 1 || targets[i].single != e['entityId'])
                    'localEntityIds': targets[i],
                  'cleared':true,'copyRetained':true}]};
              }),
          ClassicAction(_layoutSpec, (input, _) =>
              service.detailLayout(workId: input['workId'] as String?)),
          ClassicAction(_setLayoutSpec, service.setDetailLayout),
          ClassicAction(const ActionSpec(
              id: 'media.metadata.ui_facts_batch', title: '批量读取资料完整情况',
              description: 'Read the same metadata facts for multiple works, including sourceCoverage and review. Check all missing groups, not just missing.fields: identity and merged page fields do not prove source details were saved. Each item returns facts or a structured failure; atomic:false.',
              effect: Effect.read, input: ObjectSchema({'workIds': ArraySchema(_ref)}, required: ['workIds']),
              output: ObjectSchema({}, additionalProperties: true)), (input, _) async {
                final results = <JsonMap>[];
                for(final id in (input['workIds'] as List).cast<String>()) {
                  try { results.add({'workId':id,'facts':await service.metadataFacts(id)}); }
                  on Failure catch(e) { results.add({'workId':id,'error':e.toJson()}); }
                }
                return {'atomic':false,'entries':results};
              })
        ];
  @override
  final List<Action> actions;
}

const _ruleSchema = ObjectSchema({
  'sources': ObjectSchema({}, additionalProperties: true,
      description: 'Field → providers in the order they are taken: title, originalTitle, overview, year, studio, runtimeMs, episodeCount, genres, tags (tmdb, bangumi, dandanplay), people (tmdb, bangumi). Providers left out come after the ones named.'),
  'ratings': ArraySchema(StringSchema(values: ['tmdb', 'bangumi', 'dandanplay']),
      description: 'Ratings shown, in this order; providers left out are hidden.'),
  'sections': ArraySchema(StringSchema(values: ['characters', 'cast', 'crew', 'related', 'gallery', 'facts', 'files', 'links']),
      description: 'Sections below the episodes, in this order; sections left out are hidden. Omit for the default order (where a work\'s characters stand for its cast).'),
  'limits': ObjectSchema({}, additionalProperties: true,
      description: 'Section → most entries shown (1–100): characters, cast, crew, gallery.'),
});
const _layoutSpec = ActionSpec(
    id: 'ui.detail.layout',
    title: '读取作品详情页的展示规则',
    description:
        'The rules a work\'s page follows: defaults, this device\'s global rule, and with workId that work\'s own rule; effective is the work\'s rule over the global one, part by part. slots says what each place of the page shows and which part of the rule chooses it. For one work\'s current values, sources and the alternatives each provider offers, read media.metadata.ui_facts (presentation).',
    effect: Effect.read,
    input: ObjectSchema({'workId': _ref}),
    output: ObjectSchema({}, additionalProperties: true));
const _setLayoutSpec = ActionSpec(
    id: 'ui.detail.layout.set',
    title: '修改作品详情页的展示规则',
    description:
        'Replace the rule of a scope: "global" (every work of this device) or a workId of this device (a merged library ID resolves to its works on this device, and the rule is set on every one of them; a work only on another device is set there). The rule replaces the scope\'s previous rule whole; parts it leaves out fall back (work → global → default). reset:true removes the scope\'s rule. sources reorder which provider a field is taken from (the first that has the field wins, whatever its language; within one provider a Chinese text still wins); persistent edits (media.metadata.override / put) still show before any source. ratings filters and orders the ratings shown; sections orders and hides the page\'s sections; limits caps entries. The library and the open page rebuild at once. Stored in media_presentation (global) and media_overrides field presentation (per work, audited in media_metadata_edits).',
    effect: Effect.write,
    input: ObjectSchema({
      'scope': _ref,
      'rule': _ruleSchema,
      'reset': BooleanSchema(),
    }, required: ['scope']),
    output: ObjectSchema({}, additionalProperties: true));

const _image = StringSchema(minLength: 1, description:
    'HTTPS image URL or absolute local file path. It is fetched and decoded before anything is committed.');
const _putSpec = ActionSpec(
    id: 'media.metadata.put',
    title: '交一部作品的资料',
    description:
        'Hand in one library work\'s data in a single atomic commit: the work\'s title, originalTitle, overview, year, genres, poster, backdrop, logo, and per episode title, overview, airDate, runtime (minutes) and still. '
        'Every field is optional; omitted fields are not touched. There is no clearing here (use media.metadata.override / media.artwork.clear). '
        'For credits/cast/crew, Bangumi staff/characters, scores and other rich source facts, use media.metadata.import_batch with an accepted ref; its fields retain additional JSON facts. put edits the viewer copy and images, not an exhaustive provider snapshot. '
        'work.* applies to workId (the whole work family: its releases share this view). '
        'Each episodes[] item names its episode by episodeId, or by number (string, e.g. "3" or "12.5") with season (integer, omitted when the episode has none; season and number are matched exactly as ui_facts reports them, "03" equals "3"). '
        'An episode that does not exist is created as a local catalogue episode (localOnly, no file needed) under the work\'s release with that season; a work without one gets a local release. '
        'The batch is refused whole when a season/number matches several episodes or several releases, when the season and number an episodeId item would leave on its episode are already held by another episode of the same release, or when two items name one episode. '
        'An episodes[] item with episodeId together with season and/or number writes that episode\'s season and/or number (its own catalogue attributes; Classic data is untouched); an episode without a number gets it, a different existing number is replaced. The result lists numbering {written, before:{season,number}, after:{season,number}} for each such item; a value equal to the stored one is unchanged. Season/number without episodeId only locate or create the episode as described above. '
        'language (e.g. zh-CN) is the declared language of title and overview; omitted means unknown. '
        'source {label, url?, ref?} says where the data came from (a TMDB page, or your own synthesis of several); ref is an external object reference kept as provenance only: it creates no identity binding. '
        'Images are fetched, decoded and copied into the artwork cache before commit; if any is unreachable or undecodable nothing is written and the error lists every failing path. '
        'Everything is committed in one transaction; the same requestId with the same input replays the saved result (replayed:true), with different input it is a conflict. '
        'Storage: the same persistent edits as media.metadata.override and media.artwork.set (media_overrides, audited in media_metadata_edits with actor, origin, invocationId) plus a fieldSources edit holding each text field\'s source; no separate tables. '
        'Priority: persistent edits show before any provider snapshot (TMDB, Bangumi, dandanplay, imported) and survive media.metadata.refresh; a field you wrote is replaced only by a later edit or by clear. Artwork edits show before artworkUrls fetched from TMDB and before imageUrl. '
        'A value equal to the persistent edit already stored (and with the same source) is unchanged; writing a value equal to a snapshot still stores it as your edit. runtime sets the episode runtime shown by the library. '
        'Returns per item written/unchanged, created release and episode ids, and uiFacts (the missing summary of media.metadata.ui_facts after the commit). Missing work: not_found. '
        'workId may be a merged library ID (mesh-work:…, as the library lists it): everything is written on its work on this device; with several such works the identified one takes the whole put (workId in the result) and the others receive the same work.* fields (members[]), merged naming them all; episodes[] then address the primary work\'s episodes. A merged work only on other devices fails with invalid_input: put it there through mesh.invoke with that device\'s own workId (media.management.targets). Backdrop, logo and episode stills otherwise come only from a TMDB identity.',
    effect: Effect.write,
    input: ObjectSchema({
      'requestId': _text,
      'workId': _ref,
      'language': _text,
      'source': ObjectSchema({
        'label': _text,
        'url': _text,
        'ref': ObjectSchema({
          'provider': _text,
          'objectType': _text,
          'externalId': _text,
          'scope': StringSchema()
        }, required: ['provider', 'objectType', 'externalId'])
      }, required: ['label']),
      'work': ObjectSchema({
        'title': _text,
        'originalTitle': _text,
        'overview': _text,
        'year': IntegerSchema(minimum: 1800, maximum: 2200),
        'genres': ArraySchema(_text),
        'poster': _image,
        'backdrop': _image,
        'logo': _image,
      }),
      'episodes': ArraySchema(ObjectSchema({
        'episodeId': _ref,
        'season': IntegerSchema(minimum: 0),
        'number': _text,
        'title': _text,
        'overview': _text,
        'airDate': StringSchema(description: 'YYYY-MM-DD'),
        'runtime': IntegerSchema(minimum: 1, maximum: 2000, description: 'Minutes.'),
        'still': _image,
      }))
    }, required: [
      'requestId',
      'workId',
      'source'
    ]),
    output: ObjectSchema({}, additionalProperties: true));

final class _MetadataAction extends Action<_Json, _Json> {
  const _MetadataAction(this.service, this.write);
  final UiDataService service;
  final bool write;
  @override
  ActionSpec get spec => ActionSpec(
      id: write ? 'media.artwork.set' : 'media.metadata.ui_facts',
      title: write ? '设置作品与剧集图片' : '读取界面元数据完整情况',
      description: write
          ? 'Set independent persistent artwork overrides in one atomic batch. backdrop/poster/logo require entityId of a work; still requires an episode. A merged library ID (mesh-work:… / mesh-episode:…, as the library lists it) is written on every member of it on this device (one entry each, requestedEntityId naming the merged ID); one only on other devices fails with invalid_input and is set there through mesh.invoke with that device\'s own ID (media.management.targets). Each entry supplies exactly one HTTP(S) url without userinfo or absolute local file, plus source:{label,url?}. Images are decoded and cached by X26 before commit; local files are copied. Source, actor and invocation are retained in metadata edits/activity. Overrides survive metadata refresh and need no provider identity or credentials. Text title/overview use media.metadata.override.'
          : 'Read sourceCoverage and review alongside all missing groups: identity_only means no saved snapshot; catalogue_only/search_only are summaries; snapshot_unverified lacks acquisition evidence; detail_partial has unreceived sections; detail_fetched confirms requested sections, not every field or freshness. Never infer full source metadata from identities or missing.fields alone. Also read the same NextUiData work/episodes as the viewer: availability, actual values/local image paths, source provenance, synopsis/title language, ratings, per-episode titles/stills/danmaku and subtitles (languages, embedded/external origin, availability, provenance and selection), and coverage counts. Includes heroImage fallback and tint. Missing fields remain explicit. Language uses observed Japanese kana when present, otherwise declared language or unknown; declaredLanguage is retained. Episodes of a film (a TMDB movie identity) are not counted in missing.episodes.withoutNumber. Does not change domain metadata; reading may populate the disposable image cache.',
      effect: write ? Effect.write : Effect.read,
      input: write
          ? const ObjectSchema({
              'entries': ArraySchema(ObjectSchema({
                'entityId': _ref,
                'kind': StringSchema(
                    values: ['backdrop', 'poster', 'logo', 'still']),
                'url': _ref,
                'file': _ref,
                'source': ObjectSchema({'label': _text, 'url': _text},
                    required: ['label'])
              }, required: [
                'entityId',
                'kind',
                'source'
              ]))
            }, required: [
              'entries'
            ])
          : const ObjectSchema({'workId': _ref}, required: ['workId']),
      output: const ObjectSchema({}, additionalProperties: true));
  @override
  _Json decodeInput(JsonMap json) => _Json(json);
  @override
  Future<Outcome<_Json>> run(_Json input, Invocation invocation) async =>
      Completed(_Json(write
          ? await service.setArtwork(input.value, invocation)
          : await service.metadataFacts(input.value['workId'] as String)));
}

final class _Json implements JsonEncodable {
  const _Json(this.value);
  final JsonMap value;
  @override
  JsonMap toJson() => value;
}

final class _UiAction extends Action<_Json, _Json> {
  const _UiAction(this.service, this.operation);
  final UiDataService service;
  final String operation;
  @override
  ActionSpec get spec => ActionSpec(
      id: 'ui.$operation',
      title: switch (operation) {
        'present' => '把卡片放到当前对话',
        'shelves.put' => '把作品放到首页',
        _ => '从首页移除作品'
      },
      description: switch (operation) {
        'present' =>
          'Append cards to your current NIPAPLAY_CHAT turn. kind=work uses workId or ref; episode uses episodeId; task uses taskId (jobId); candidates uses items:[{workId or ref, reason?}]; preparation uses title, optional workId and steps:[{label,detail?, exactly one entityId/taskId/followupId}]. ref is a work outside the library, {provider, objectType, externalId, scope:""} as media.metadata.search/get return it: tmdb tv/movie, bangumi subject, dandanplay anime. Its title, poster, year, episode count and rating are read from the provider when presented and kept for the card; its page offers to prepare it. A ref the library already holds as an accepted identity shows and opens the library work. All references must exist: an unknown workId, or a ref its provider does not return, rejects the whole batch. The result lists each ref with its library workId (null when outside) and title, `cards:[{index, alreadyShown}]` for each submitted card, and `conversation`: \'main\' or \'subagent\'. A turn\'s cards are shown after that turn\'s answer, in the order presented; card content is resolved live, so states and progress update by themselves and are not supplied. A card identical to one already presented in the same turn is recorded but shown once, at its first position (identical: same kind and same object, i.e. work workId/ref, episode episodeId, task taskId; choices, candidates and preparation with exactly the same content); alreadyShown reports this. Called from a subagent, the cards go into that subagent\'s own conversation, which is not the main conversation: the user sees them there by opening that subagent\'s conversation, and the cards it has presented by the time its result is delivered are copied into the main conversation with that result; cards presented after delivery stay in its own conversation. Viewer text is a natural short sentence without IDs or process details.',
        'shelves.put' =>
          'Replace hero (zero or one item, optional note) or an Agent shelf (stable id, title, items). items:[{workId,note?}]. Empty items removes the placement. Shelf item note becomes its caption. Hero always uses id hero; shelf IDs hero, continue, airing, recent and recently-played are reserved. Reference existing library.works IDs; viewer text contains no IDs, paths, source chains or debugging details.',
        _ =>
          'Remove a whole Agent shelf/hero by id, or a single workId from it. UiShelf.id is the shelf id. Removes only the home placement, not media entities, identities or files. Missing shelf or workId returns not_found. A GUI-origin removal is recorded in activity as a user action.'
      },
      effect: Effect.write,
      input: switch (operation) {
        'present' => const ObjectSchema({'cards': ArraySchema(_card)},
            required: ['cards']),
        'shelves.put' => const ObjectSchema({
            'placement': StringSchema(values: ['hero', 'shelf']),
            'id': _ref,
            'title': _text,
            'note': _text,
            'items': ArraySchema(ObjectSchema({'workId': _ref, 'note': _text},
                required: ['workId']))
          }, required: [
            'placement',
            'items'
          ]),
        _ => const ObjectSchema({'id': _ref, 'workId': _ref}, required: ['id'])
      },
      output: const ObjectSchema({}, additionalProperties: true));
  @override
  _Json decodeInput(JsonMap json) => _Json(json);
  @override
  Future<Outcome<_Json>> run(_Json input, Invocation invocation) async {
    if (operation == 'shelves.remove') {
      await service.removeShelf(input.value['id'] as String,
          workId: input.value['workId'] as String?, invocation: invocation);
      return Completed(_Json({'id': input.value['id'], 'removed': true}));
    }
    return Completed(_Json(operation == 'present'
        ? await service.present(input.value, invocation)
        : await service.putShelf(input.value, invocation)));
  }
}
