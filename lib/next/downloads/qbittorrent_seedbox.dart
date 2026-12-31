part of 'qbittorrent_download_backend.dart';

/// Deliberately closed set. No job adoption, file-system access, arbitrary
/// WebUI endpoint, torrent removal, or tracker mutation is exposed here.
enum SeedboxCommand {
  pause,
  resume,
  reannounce,
  recheck,
  up,
  down,
  top,
  bottom
}

final _hashPattern = RegExp(r'^(?:[a-fA-F0-9]{40}|[a-fA-F0-9]{64})$');

String _oneHash(String value) {
  if (!_hashPattern.hasMatch(value)) {
    throw const Failure(FailureCode.invalidInput,
        'Expected one complete qBittorrent hash (40 or 64 hex digits).');
  }
  return value.toLowerCase();
}

// No arbitrary tracker response, server error, IP, path to a save folder,
// magnet, comment or raw URL crosses the action boundary. Relative file names
// and torrent titles are the only free text returned by this client.
final _unsafeLabel = RegExp(
  r'://|//|www\.|magnet:|pass[ _-]?key|passw(?:or)?d|auth(?:orization)?[=:]|token|api[ _-]?key|[?&=]|[\x00-\x1f]|%[a-f0-9]{2}|[a-z0-9_-]{32,}',
  caseSensitive: false,
);

String _label(Object? value) {
  if (value is! String ||
      value.length > 1024 ||
      _unsafeLabel.hasMatch(value) ||
      SecretRedactor.text(value) != value) {
    return '[redacted]';
  }
  return value;
}

num? _number(Object? value) => value is num && value.isFinite ? value : null;

const _states = {
  'error',
  'missingFiles',
  'uploading',
  'pausedUP',
  'stoppedUP',
  'queuedUP',
  'stalledUP',
  'checkingUP',
  'forcedUP',
  'allocating',
  'downloading',
  'metaDL',
  'forcedMetaDL',
  'pausedDL',
  'stoppedDL',
  'queuedDL',
  'stalledDL',
  'checkingDL',
  'forcedDL',
  'checkingResumeData',
  'moving',
  'unknown',
};

JsonMap _health(Map t) {
  final state = _states.contains(t['state']) ? t['state'] as String : 'unknown';
  return {
    'hash': _oneHash(t['hash'] as String),
    'name': _label(t['name']),
    'state': state,
    'paused': QbittorrentDownloadBackend._paused(state),
    'progress': _number(t['progress']),
    'completedBytes': _number(t['completed']),
    'totalBytes': _number(t['total_size']),
    'wantedBytes': _number(t['size']),
    'remainingBytes': _number(t['amount_left']),
    'downloadBytesPerSecond': _number(t['dlspeed']),
    'uploadBytesPerSecond': _number(t['upspeed']),
    'downloadLimitBytesPerSecond': _number(t['dl_limit']),
    'uploadLimitBytesPerSecond': _number(t['up_limit']),
    'connectedSeeds': _number(t['num_seeds']),
    'connectedLeechers': _number(t['num_leechs']),
    'swarmSeeds': _number(t['num_complete']),
    'swarmLeechers': _number(t['num_incomplete']),
    'availability': _number(t['availability']),
    'lastActivity': _number(t['last_activity']),
    'priority': _number(t['priority']),
    'forceStart': t['force_start'] is bool ? t['force_start'] : null,
    'ratio': _number(t['ratio']),
    'uploadedBytes': _number(t['uploaded']),
    'etaSeconds': _number(t['eta']),
  };
}

// Tracker errors frequently echo the full announce URL and a private token.
// Report diagnosis, never try to redact arbitrary free-form server text in situ.
String? _trackerMessage(Object? raw) {
  if (raw is! String || raw.trim().isEmpty) return null;
  final text = raw.toLowerCase();
  if (text.contains('timed out') || text.contains('timeout')) return 'timeout';
  if (text.contains('not registered') ||
      text.contains('unregistered') ||
      text.contains('unknown torrent')) {
    return 'unregistered_torrent';
  }
  if (text.contains('passkey') ||
      text.contains('unauthorized') ||
      text.contains('forbidden') ||
      text.contains('401') ||
      text.contains('403')) {
    return 'access_denied';
  }
  if (text.contains('resolve') ||
      text.contains('host not found') ||
      text.contains('dns') ||
      text.contains('name or service')) {
    return 'dns_failure';
  }
  if (text.contains('certificate') ||
      text.contains('ssl') ||
      text.contains('tls')) {
    return 'tls_failure';
  }
  if (text.contains('refused')) return 'connection_refused';
  if (text.contains('unreachable')) return 'unreachable';
  if (text.contains('429') || text.contains('too many requests')) {
    return 'rate_limited';
  }
  if (text.contains('404')) return 'not_found';
  if (text.contains('disabled')) return 'disabled';
  return 'other';
}

JsonMap _tracker(Map row, int index) {
  final url = row['url'];
  final kind = switch (url) {
    '** [DHT] **' => 'dht',
    '** [PeX] **' => 'pex',
    '** [LSD] **' => 'lsd',
    _ => 'tracker',
  };
  final protocol = url is String ? Uri.tryParse(url)?.scheme : null;
  return {
    'index': index,
    'kind': kind,
    'protocol': const {'udp', 'http', 'https', 'ws', 'wss'}.contains(protocol)
        ? protocol
        : null,
    'tier': _number(row['tier']),
    'status': switch (row['status']) {
      0 => 'disabled',
      1 => 'not_contacted',
      2 => 'working',
      3 => 'updating',
      4 => 'not_working',
      _ => 'unknown',
    },
    'messageCategory': _trackerMessage(row['msg']),
    'peers': _number(row['num_peers']),
    'seeds': _number(row['num_seeds']),
    'leeches': _number(row['num_leeches']),
    'completed': _number(row['num_downloaded']),
  };
}

extension QbittorrentSeedbox on QbittorrentDownloadBackend {
  Future<JsonMap> seedboxSession() async {
    final t = await _json('transfer/info') as Map;
    final status = t['connection_status'];
    return {
      'connectionStatus':
          const {'connected', 'firewalled', 'disconnected'}.contains(status)
              ? status
              : 'unknown',
      'dhtNodes': _number(t['dht_nodes']),
      'downloadBytesPerSecond': _number(t['dl_info_speed']),
      'uploadBytesPerSecond': _number(t['up_info_speed']),
      'downloadedBytes': _number(t['dl_info_data']),
      'uploadedBytes': _number(t['up_info_data']),
      'downloadLimitBytesPerSecond': _number(t['dl_rate_limit']),
      'uploadLimitBytesPerSecond': _number(t['up_rate_limit']),
    };
  }

  Future<JsonMap> seedboxList({required int offset, required int limit}) async {
    final rows = await _json('torrents/info',
        query: {'offset': '$offset', 'limit': '${limit + 1}'}) as List;
    return {
      'torrents': [for (final t in rows.take(limit)) _health(t as Map)],
      'nextOffset': rows.length > limit ? offset + limit : null,
    };
  }

  Future<Map> _existing(String hash) async {
    final item = await _info(_oneHash(hash));
    if (item == null) {
      throw const Failure(FailureCode.notFound, 'No such qBittorrent torrent.');
    }
    return item;
  }

  Future<JsonMap> seedboxHealth(String hash) async =>
      _health(await _existing(hash));

  Future<JsonMap> seedboxTrackers(String hash) async {
    final key = _oneHash(hash);
    final rows = await _json('torrents/trackers', query: {'hash': key}) as List;
    return {
      'hash': key,
      'trackers': [
        for (var i = 0; i < rows.length; i++) _tracker(rows[i] as Map, i)
      ]
    };
  }

  Future<JsonMap> seedboxFiles(String hash,
      {required int offset, required int limit}) async {
    final key = _oneHash(hash);
    final files = await _files(key, fresh: true);
    final end = (offset + limit).clamp(0, files.length);
    return {
      'hash': key,
      'total': files.length,
      'files': [
        for (var i = offset; i < end; i++)
          {
            'index': _number(files[i]['index']) ?? i,
            'name': _label(files[i]['name']),
            'sizeBytes': _number(files[i]['size']),
            'progress': _number(files[i]['progress']),
            'priority': _number(files[i]['priority']),
            'availability': _number(files[i]['availability']),
          }
      ],
      'nextOffset': end < files.length ? end : null,
    };
  }

  // Many WebUI commands report 200 even when the hash was unknown. Preflight
  // the exact target; accepted is not evidence of a completed check/announce.
  Future<JsonMap> seedboxCommand(String hash, SeedboxCommand command) async {
    final key = _oneHash(hash);
    await _existing(key);
    switch (command) {
      case SeedboxCommand.pause:
        await pause(key);
      case SeedboxCommand.resume:
        await resume(key);
      default:
        final endpoint = switch (command) {
          SeedboxCommand.reannounce => 'torrents/reannounce',
          SeedboxCommand.recheck => 'torrents/recheck',
          SeedboxCommand.up => 'torrents/increasePrio',
          SeedboxCommand.down => 'torrents/decreasePrio',
          SeedboxCommand.top => 'torrents/topPrio',
          SeedboxCommand.bottom => 'torrents/bottomPrio',
          _ => throw StateError('Unexpected queue command'),
        };
        final result = await _call('POST', endpoint, form: {'hashes': key});
        if (result.status == 409) {
          throw const Failure(FailureCode.conflict,
              'Command rejected. Check torrent queueing and state.');
        }
        if (result.status == 404) {
          throw const Failure(
              FailureCode.notFound, 'Torrent or WebUI operation not found.');
        }
        if (result.status != 200 && result.status != 204) {
          throw const Failure(
              FailureCode.unavailable, 'qBittorrent rejected this command.');
        }
    }
    return {'hash': key, 'command': command.name, 'accepted': true};
  }

  /// A null hash is only used for an explicitly selected session scope.
  Future<JsonMap> seedboxLimits(
      {String? hash, int? download, int? upload}) async {
    if (hash == null) {
      final result = await bandwidth({
        if (download != null) 'downloadBytesPerSecond': download,
        if (upload != null) 'uploadBytesPerSecond': upload,
      });
      return {
        'scope': 'session',
        'applied': result['applied'],
        'actual': result['actual'],
        'alternativeLimitsActive': result['alternativeLimitsActive'],
      };
    }
    final key = _oneHash(hash);
    final before = await _existing(key);
    if (download != null) {
      await _post(
          'torrents/setDownloadLimit', {'hashes': key, 'limit': '$download'});
    }
    if (upload != null) {
      await _post(
          'torrents/setUploadLimit', {'hashes': key, 'limit': '$upload'});
    }
    final changed = download != null || upload != null;
    final actual = changed ? await _existing(key) : before;
    return {
      'scope': 'torrent',
      'hash': key,
      'applied': changed,
      'actual': {
        'downloadBytesPerSecond': _number(actual['dl_limit']),
        'uploadBytesPerSecond': _number(actual['up_limit']),
      }
    };
  }
}
