import 'package:nipa_harness/nipa_harness.dart';

import '../downloads/qbittorrent_download_backend.dart';
import '../downloads/qbittorrent_hub.dart';
import 'classic_action.dart';
import 'user_authorization.dart';

/// Operates on the configured WebUI itself, not DownloadService jobs. This is
/// also the Mesh boundary: use ordinary harness effects and validate consent
/// again on the receiving device. No access to the builtin engine is needed.
final class SeedboxCapability implements Capability {
  SeedboxCapability({required QbittorrentHub qbittorrent})
      : actions = [
          for (final operation in _descriptions.keys)
            _action(qbittorrent, operation),
        ];

  @override
  final List<Action> actions;
}

const _descriptions = {
  'peers':
      'Page through the connected peers for one torrent: IP, port, client, flags, transport, progress and transfer speeds. Live snapshot; contents may change between pages.',
  'properties':
      'Read per-torrent connection counts, limits, reannounce countdown, seed and peer counts, piece completion, wasted bytes and timing. qB native field names, bytes and seconds.',
  'trackers.add':
      'Add a tracker URL, then verify membership. Never include URLs or credentials in userAuthorization.',
  'trackers.edit':
      'Replace exactly one tracker by trackerId from trackers; verify membership. Reference expires on backend restart.',
  'trackers.remove':
      'Remove one tracker by trackerId from trackers. Does not remove torrents or files.',
  'preferences.get':
      'Read supported network, DHT, PEX, LSD, connection, slot and queue settings using qB field names. Does not expose authentication settings.',
  'preferences.set':
      'Update selected server-wide network and queue settings only. Read back actual settings and applied. Settings may disrupt transfers across the server.',
  'files.priority':
      'Change priority for named manifest indices only. 0 skip, 1 normal, 6 high, 7 maximum. Read back after applying.',
  'force_start':
      'Set force-start on or off, bypassing normal queue limits when on. Reads back force_start.',
  'share.set':
      'Set ratio and seeding time limits. -2 inherit, -1 unlimited, otherwise nonnegative. Times in minutes. Reaching a limit invokes the server configured share action, which may remove files; check preferences.get first.',
  'batch':
      'Apply one command to explicit torrent hashes in input order, once per distinct hash. Non-atomic: check every result. Only retry failed items after checking health. Queue order is sequential.',
  'session':
      'Read live session transfer speeds (bytes/s), totals (bytes), limits, DHT node count and connectionStatus. A reachable WebUI does not imply a connected swarm.',
  'list':
      'Page through all qBittorrent torrents including untracked ones. Use the returned hash, not a NipaPlay jobId. No jobs are adopted.',
  'health':
      'Read one torrent: state, bytes, progress (0–1), peers, seeds, availability, priority, ratio and rates. Null or negative qB values can mean unknown.',
  'trackers':
      'Read tracker host, port, opaque trackerId, protocol, tier, swarm counts, diagnosis and specific protocol errors. DHT/PeX/LSD are separate rows. Raw messages and URLs are intentionally withheld.',
  'files':
      'Page through the remote file manifest (relative names, indices, bytes, priority, availability and 0–1 progress). No disk access or transfer. An empty manifest can mean pending metadata.',
  'pause': 'Pause one torrent, including seeding.',
  'resume':
      'Resume one torrent. This may download or seed on the named server.',
  'reannounce':
      'Force one tracker reannounce. Acceptance is not evidence of peers or tracker success.',
  'recheck':
      'Force a piece recheck on the server. This can interrupt transfer and use disk I/O. Acceptance is not completion.',
  'queue':
      'Move one torrent up, down, to the top or bottom of the queue. Queueing must be enabled. Do not blindly retry after a lost response.',
  'limits.get':
      'Read current limits in bytes/s. Select scope session for global limits, torrent + hash for one torrent. Zero means unlimited.',
  'limits.set':
      'Set and read back at least one limit in bytes/s; zero clears it. Omitted directions stay unchanged. Session affects all torrents, torrent requires hash. Two directions are not atomic; read back after errors.',
};

const _id = StringSchema(
    minLength: 1,
    description:
        'Existing qBittorrent id from download.backends.list on the receiving device. Never an address.');
const _hash = StringSchema(
    minLength: 40,
    maxLength: 64,
    description:
        'One 40/64-digit hexadecimal qBittorrent hash from download.seedbox.list. No lists or all.');
const _rate = IntegerSchema(minimum: 0, maximum: 2147483647);
const _directions = ['downloadBytesPerSecond', 'uploadBytesPerSecond'];
const _simpleCommands = {'pause', 'resume', 'reannounce', 'recheck'};
const _num = NumberSchema(nullable: true);
const _transfer = {
  'downloadBytesPerSecond': _num,
  'uploadBytesPerSecond': _num,
  'downloadLimitBytesPerSecond': _num,
  'uploadLimitBytesPerSecond': _num,
  'uploadedBytes': _num,
};
const _healthFields = {
  ..._transfer,
  'hash': _hash,
  'name': StringSchema(),
  'state': StringSchema(),
  'paused': BooleanSchema(),
  'progress': _num,
  'completedBytes': _num,
  'totalBytes': _num,
  'wantedBytes': _num,
  'remainingBytes': _num,
  'connectedSeeds': _num,
  'connectedLeechers': _num,
  'swarmSeeds': _num,
  'swarmLeechers': _num,
  'availability': _num,
  'lastActivity': _num,
  'priority': _num,
  'forceStart': BooleanSchema(nullable: true),
  'ratio': _num,
  'etaSeconds': _num,
  'ratioLimit': _num,
  'seedingTimeLimit': _num,
  'inactiveSeedingTimeLimit': _num,
  'seedingSeconds': _num,
  'trackerCount': _num,
  'private': BooleanSchema(nullable: true),
};
const _manifestRow = ObjectSchema({
  'index': _num,
  'name': StringSchema(),
  'sizeBytes': _num,
  'progress': _num,
  'priority': _num,
  'availability': _num,
}, required: [
  'index',
  'name',
  'sizeBytes',
  'progress',
  'priority'
]);
const _trackerRow = ObjectSchema({
  'index': IntegerSchema(minimum: 0),
  'kind': StringSchema(values: ['tracker', 'dht', 'pex', 'lsd']),
  'protocol': StringSchema(nullable: true),
  'tier': _num,
  'host': StringSchema(nullable: true),
  'port': _num,
  'detail': StringSchema(nullable: true),
  'trackerId': StringSchema(nullable: true),
  'status': StringSchema(values: [
    'disabled',
    'not_contacted',
    'working',
    'updating',
    'not_working',
    'unknown'
  ]),
  'messageCategory': StringSchema(nullable: true),
  'peers': _num,
  'seeds': _num,
  'leeches': _num,
  'completed': _num,
}, required: [
  'index',
  'kind',
  'status',
  'messageCategory'
]);

const _switch = BooleanSchema();
const _priority = IntegerSchema(
    minimum: 0, maximum: 7, description: '0 skip, 1 normal, 6 high, 7 maximum');
const _share = {
  'ratioLimit': NumberSchema(minimum: -2),
  'seedingTimeLimit': IntegerSchema(minimum: -2),
  'inactiveSeedingTimeLimit': IntegerSchema(minimum: -2)
};
const _position = StringSchema(values: ['up', 'down', 'top', 'bottom']);
const _batchCommands = [
  ..._simpleCommands,
  'queue',
  'share.set',
  'force_start',
  'limits.set'
];
const _verified = {
  'force_start',
  'share.set',
  'files.priority',
  'trackers.add',
  'trackers.edit',
  'trackers.remove'
};
const _peerRow = ObjectSchema({
  'ip': StringSchema(nullable: true),
  'port': _num,
  'countryCode': StringSchema(nullable: true),
  'client': StringSchema(),
  'connection': StringSchema(),
  'flags': StringSchema(),
  'progress': _num,
  'downloadBytesPerSecond': _num,
  'uploadBytesPerSecond': _num,
  'downloadedBytes': _num,
  'uploadedBytes': _num,
  'relevance': _num,
});
final _settings = <String, Schema>{
  for (final key in seedboxSwitches) key: _switch,
  for (final key in seedboxCounts) key: const IntegerSchema(minimum: -1),
  for (final key in seedboxEnums)
    key: const IntegerSchema(minimum: 0, maximum: 2),
  'listen_port': const IntegerSchema(minimum: 1, maximum: 65535),
};

Action _action(QbittorrentHub hub, String op) {
  final limits = op.startsWith('limits.');
  final preferences = op.startsWith('preferences.');
  final batch = op == 'batch';
  final write = _simpleCommands.contains(op) ||
      _verified.contains(op) ||
      batch ||
      op == 'preferences.set' ||
      op == 'queue' ||
      op == 'limits.set';
  final single =
      !limits && !preferences && !batch && op != 'session' && op != 'list';
  final page = op == 'list' || op == 'files' || op == 'peers';
  final collection = switch (op) {
    'list' => 'torrents',
    'files' => 'files',
    'peers' => 'peers',
    'trackers' => 'trackers',
    _ => null
  };
  return ClassicAction(
      ActionSpec(
        id: 'download.seedbox.$op',
        title: 'qBittorrent · $op',
        description:
            '${_descriptions[op]} Uses only the configured qBittorrent, independent of builtin BT. '
            '${page ? 'Offset starts at zero; limit defaults to 100. nextOffset is null at the end. ' : ''}'
            '${write ? 'Record existing user instruction for this server and target in userAuthorization; no second approval. For commands, accepted means the API accepted a request; verify state via health or trackers.' : ''}',
        effect: write ? Effect.write : Effect.read,
        input: ObjectSchema({
          'id': _id,
          if (single || limits) 'hash': _hash,
          if (limits)
            'scope': const StringSchema(values: ['session', 'torrent']),
          if (batch) ...const {
            'hashes': ArraySchema(_hash, minItems: 1),
            'command': StringSchema(values: _batchCommands),
          },
          if (op == 'preferences.set') 'settings': ObjectSchema(_settings),
          if (op == 'trackers.edit' || op == 'trackers.remove')
            'trackerId': const StringSchema(minLength: 64, maxLength: 64),
          if (op == 'trackers.add' || op == 'trackers.edit')
            'url': const StringSchema(
                minLength: 1,
                secret: true,
                description:
                    'Single tracker URL, no userinfo. Do not paste private URLs in chat.'),
          if (op == 'force_start' || batch) 'enabled': _switch,
          if (op == 'share.set' || batch) ..._share,
          if (op == 'files.priority') ...const {
            'indices': ArraySchema(IntegerSchema(minimum: 0), minItems: 1),
            'priority': _priority
          },
          if (op == 'limits.set' || batch)
            for (final direction in _directions) direction: _rate,
          if (page) ...const {
            'offset': IntegerSchema(minimum: 0, maximum: 2147483647),
            'limit': IntegerSchema(minimum: 1, maximum: 500)
          },
          if (op == 'queue' || batch) 'position': _position,
          if (write) 'userAuthorization': userAuthorizationSchema,
        }, required: [
          'id',
          if (single) 'hash',
          if (limits) 'scope',
          if (op == 'queue') 'position',
          if (batch) ...['hashes', 'command'],
          if (op == 'preferences.set') 'settings',
          if (op == 'trackers.edit' || op == 'trackers.remove') 'trackerId',
          if (op == 'trackers.add' || op == 'trackers.edit') 'url',
          if (op == 'share.set') ...['ratioLimit', 'seedingTimeLimit'],
          if (op == 'force_start') 'enabled',
          if (op == 'files.priority') ...['indices', 'priority'],
          if (write) 'userAuthorization'
        ]),
        output: ObjectSchema({
          'id': _id,
          if (single || limits) 'hash': _hash,
          if (op == 'session') ...const {
            ..._transfer,
            'downloadedBytes': _num,
            'dhtNodes': _num,
            'connectionStatus': StringSchema(
                values: ['connected', 'disconnected', 'firewalled', 'unknown']),
          },
          if (op == 'health') ..._healthFields,
          if (op == 'list')
            'torrents': const ArraySchema(ObjectSchema(_healthFields,
                required: ['hash', 'name', 'state'])),
          if (op == 'files') ...const {
            'files': ArraySchema(_manifestRow),
            'total': IntegerSchema(minimum: 0)
          },
          if (op == 'trackers') 'trackers': const ArraySchema(_trackerRow),
          if (page) 'nextOffset': const IntegerSchema(nullable: true),
          if (limits) ...const {
            'actual': ObjectSchema(
                {'downloadBytesPerSecond': _num, 'uploadBytesPerSecond': _num},
                required: _directions),
            'scope': StringSchema(values: ['session', 'torrent']),
            'applied': BooleanSchema(),
            'alternativeLimitsActive': BooleanSchema(nullable: true),
          },
          if (op == 'peers') ...const {
            'total': IntegerSchema(minimum: 0),
            'peers': ArraySchema(_peerRow)
          },
          if (op == 'properties')
            'properties': ObjectSchema(
                {for (final key in seedboxPropertyKeys) key: _num}),
          if (preferences)
            'settings': ObjectSchema({..._settings, ..._shareStatus}),
          if (op == 'preferences.set' || _verified.contains(op))
            'applied': _switch,
          if (batch)
            'results': const ArraySchema(ObjectSchema({
              'hash': _hash,
              'accepted': _switch,
              'applied': _switch,
              'errorCode': StringSchema()
            }, required: [
              'hash',
              'accepted'
            ])),
          if (write && !limits && !preferences && !batch) ...const {
            'accepted': BooleanSchema(),
            'command': StringSchema()
          },
        }, required: [
          'id',
          if (single) 'hash',
          if (collection != null) collection,
          if (page) 'nextOffset',
          if (limits) ...['actual', 'scope', 'applied'],
          if (op == 'session') ...['connectionStatus', 'dhtNodes'],
          if (op == 'health') ...['name', 'state'],
          if (batch) 'results',
          if (preferences) 'settings',
          if (op == 'properties') 'properties',
          if (write && !limits && !preferences && !batch) 'accepted'
        ]),
      ), (input, _) async {
    if (write) requireUserAuthorization(input);
    final id = input['id'] as String;
    final hash = input['hash'] as String?;
    if (limits && (input['scope'] == 'torrent') != (hash != null)) {
      throw const Failure(
          FailureCode.invalidInput, 'Use a hash for torrent scope only.');
    }
    if (op == 'limits.set' && !_directions.any(input.containsKey)) {
      throw const Failure(FailureCode.invalidInput,
          'Provide at least one bandwidth direction.');
    }
    if (batch) _validateBatch(input);
    int? number(String key) => (input[key] as num?)?.toInt();
    final offset = number('offset') ?? 0, limit = number('limit') ?? 100;
    try {
      await hub.load();
      final backend = hub.backend(id);
      if (backend == null) {
        throw const Failure(
            FailureCode.notFound, 'No configured qBittorrent with this id.');
      }
      final result = await switch (op) {
        'batch' => _batch(backend, input),
        'peers' => backend.seedboxPeers(hash!, offset: offset, limit: limit),
        'properties' => backend.seedboxProperties(hash!),
        'preferences.get' ||
        'preferences.set' =>
          backend.seedboxPreferences(input['settings'] as JsonMap?),
        'trackers.add' ||
        'trackers.edit' ||
        'trackers.remove' =>
          backend.seedboxTrackerChange(hash!,
              trackerId: input['trackerId'] as String?,
              url: input['url'] as String?),
        'files.priority' => backend.seedboxFilePriority(
            hash!, (input['indices'] as List).cast<int>(), number('priority')!),
        'share.set' || 'force_start' => _command(backend, hash!, op, input),
        'session' => backend.seedboxSession(),
        'list' => backend.seedboxList(offset: offset, limit: limit),
        'health' => backend.seedboxHealth(hash!),
        'trackers' => backend.seedboxTrackers(hash!),
        'files' => backend.seedboxFiles(hash!, offset: offset, limit: limit),
        'limits.get' || 'limits.set' => backend.seedboxLimits(
            hash: hash,
            download: number(_directions.first),
            upload: number(_directions.last)),
        _ => _command(backend, hash!, op, input),
      };
      return {'id': backend.id, ...result};
    } on SeedboxProblem catch (error) {
      throw Failure(error.code, error.message);
    } catch (error) {
      // Transport exceptions can contain the WebUI URL. Never forward raw
      // exceptions, server bodies, or vault diagnostics across Mesh.
      final code = error is Failure ? error.code : FailureCode.unavailable;
      final cause = error is Failure ? _diagnosis(error.message) : null;
      throw Failure(
          code,
          cause ??
              switch (code) {
                FailureCode.invalidInput =>
                  'Expected a single complete qBittorrent hash.',
                FailureCode.notFound =>
                  'Configured qBittorrent, torrent or WebUI operation not found.',
                FailureCode.conflict =>
                  'qBittorrent rejected the operation. Check queueing and torrent state.',
                _ => write
                    ? 'qBittorrent write could not be confirmed. Check current state before retrying.'
                    : 'Could not read qBittorrent. Check backend connectivity, API and saved login.',
              },
          retryable: !write && code == FailureCode.unavailable);
    }
  });
}

const _shareStatus = {
  'max_ratio_act': IntegerSchema(),
  'max_ratio_enabled': _switch,
  'max_ratio': NumberSchema(),
  'max_seeding_time_enabled': _switch,
  'max_seeding_time': IntegerSchema(),
  'max_inactive_seeding_time_enabled': _switch,
  'max_inactive_seeding_time': IntegerSchema(),
};
String? _diagnosis(String text) {
  final code = RegExp(r'^qBittorrent answered (\d{3})').firstMatch(text);
  if (code != null) {
    return 'WebUI HTTP ${code[1]}. Verify server status and operation before retrying.';
  }
  if (text.startsWith('qBittorrent did not answer')) {
    return 'WebUI request timed out.';
  }
  if (text.startsWith('qBittorrent is unreachable')) {
    return 'WebUI transport failed. Check DNS, TLS and network connectivity.';
  }
  if (text.startsWith('qBittorrent rejected the login') ||
      text.startsWith('qBittorrent refused') ||
      text.startsWith('qBittorrent needs a login')) {
    return 'WebUI login rejected. Check login, host header and address restrictions.';
  }
  return null;
}

void _validateBatch(JsonMap input) {
  final hashes = (input['hashes'] as List).cast<String>();
  final command = input['command'];
  final keys = switch (command) {
    'queue' => {'position'},
    'force_start' => {'enabled'},
    'share.set' => _share.keys.toSet(),
    'limits.set' => _directions.toSet(),
    _ => <String>{},
  };
  if (hashes.any((h) =>
          !RegExp(r'^(?:[0-9a-fA-F]{40}|[0-9a-fA-F]{64})$').hasMatch(h)) ||
      input.keys.any((k) =>
          !const {'id', 'command', 'hashes', 'userAuthorization'}.contains(k) &&
          !keys.contains(k)) ||
      (command == 'limits.set'
          ? !_directions.any(input.containsKey)
          : keys
              .where((k) => k != 'inactiveSeedingTimeLimit')
              .any((k) => !input.containsKey(k)))) {
    throw const Failure(FailureCode.invalidInput,
        'Provide explicit hashes and parameters for exactly one batch command.');
  }
}

Future<JsonMap> _command(QbittorrentDownloadBackend backend, String hash,
        String op, JsonMap input) =>
    switch (op) {
      'share.set' => backend.seedboxShare(
          hash,
          input['ratioLimit'] as num,
          input['seedingTimeLimit'] as int,
          input['inactiveSeedingTimeLimit'] as int?),
      'force_start' =>
        backend.seedboxForceStart(hash, input['enabled'] as bool),
      'limits.set' => backend.seedboxLimits(
          hash: hash,
          download: input[_directions.first] as int?,
          upload: input[_directions.last] as int?),
      _ => backend.seedboxCommand(
          hash,
          SeedboxCommand.values
              .byName(op == 'queue' ? input['position'] as String : op)),
    };

Future<JsonMap> _batch(
    QbittorrentDownloadBackend backend, JsonMap input) async {
  final results = <JsonMap>[];
  final hashes = (input['hashes'] as List)
      .cast<String>()
      .map((h) => h.toLowerCase())
      .toSet();
  for (final hash in hashes) {
    try {
      final receipt =
          await _command(backend, hash, input['command'] as String, input);
      results.add({
        'hash': hash,
        'accepted': true,
        if (receipt.containsKey('applied')) 'applied': receipt['applied']
      });
    } catch (error) {
      final code = switch (error) {
        Failure f => f.code,
        SeedboxProblem p => p.code,
        _ => FailureCode.unavailable
      };
      results
          .add({'hash': hash, 'accepted': false, 'errorCode': code.wireName});
    }
  }
  return {'results': results};
}
