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
  'session':
      'Read live session transfer speeds (bytes/s), totals (bytes), limits, DHT node count and connectionStatus. A reachable WebUI does not imply a connected swarm.',
  'list':
      'Page through all qBittorrent torrents including untracked ones. Use the returned hash, not a NipaPlay jobId. No jobs are adopted.',
  'health':
      'Read one torrent: state, bytes, progress (0–1), peers, seeds, availability, priority, ratio and rates. Null or negative qB values can mean unknown.',
  'trackers':
      'Read tracker status, protocol, tier, swarm counts and messageCategory. DHT/PeX/LSD are separate rows. Raw messages and URLs are intentionally withheld.',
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

Action _action(QbittorrentHub hub, String op) {
  final limits = op.startsWith('limits.');
  final write =
      _simpleCommands.contains(op) || op == 'queue' || op == 'limits.set';
  final single = !limits && op != 'session' && op != 'list';
  final page = op == 'list' || op == 'files';
  final collection = switch (op) {
    'list' => 'torrents',
    'files' => 'files',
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
            '${write ? 'Requires explicit userAuthorization for this server and target. For commands, accepted means the API accepted a request; verify state via health or trackers.' : ''}',
        effect: write ? Effect.write : Effect.read,
        input: ObjectSchema({
          'id': _id,
          if (single || limits) 'hash': _hash,
          if (limits)
            'scope': const StringSchema(values: ['session', 'torrent']),
          if (op == 'limits.set')
            for (final direction in _directions) direction: _rate,
          if (page) ...const {
            'offset': IntegerSchema(minimum: 0, maximum: 2147483647),
            'limit': IntegerSchema(minimum: 1, maximum: 500)
          },
          if (op == 'queue')
            'position':
                const StringSchema(values: ['up', 'down', 'top', 'bottom']),
          if (write) 'userAuthorization': userAuthorizationSchema,
        }, required: [
          'id',
          if (single) 'hash',
          if (limits) 'scope',
          if (op == 'queue') 'position',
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
          if (write && !limits) ...const {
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
          if (write && !limits) 'accepted'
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
        'session' => backend.seedboxSession(),
        'list' => backend.seedboxList(offset: offset, limit: limit),
        'health' => backend.seedboxHealth(hash!),
        'trackers' => backend.seedboxTrackers(hash!),
        'files' => backend.seedboxFiles(hash!, offset: offset, limit: limit),
        'limits.get' || 'limits.set' => backend.seedboxLimits(
            hash: hash,
            download: number(_directions.first),
            upload: number(_directions.last)),
        _ => backend.seedboxCommand(
            hash!,
            SeedboxCommand.values
                .byName(op == 'queue' ? input['position'] as String : op)),
      };
      return {'id': backend.id, ...result};
    } catch (error) {
      // Transport exceptions can contain the WebUI URL. Never forward raw
      // exceptions, server bodies, or vault diagnostics across Mesh.
      final code = error is Failure ? error.code : FailureCode.unavailable;
      throw Failure(
          code,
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
