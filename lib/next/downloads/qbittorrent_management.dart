part of 'qbittorrent_download_backend.dart';

Hmac _newTrackerKey() {
  final random = Random.secure();
  return Hmac(sha256, List.generate(32, (_) => random.nextInt(256)));
}

String _trackerId(Hmac key, String hash, String url) =>
    key.convert(utf8.encode('$hash\n$url')).toString();

String? _trackerHost(String name) {
  if (!RegExp(r'^[a-zA-Z0-9.:_-]+$').hasMatch(name) ||
      SecretRedactor.text(name) != name) {
    return null;
  }
  if (InternetAddress.tryParse(name) != null) return name;
  // Some private trackers use per-account DNS labels.
  return name
      .split('.')
      .map((part) => part.length >= 24 ||
              RegExp(r'(passkey|token|apikey)', caseSensitive: false)
                  .hasMatch(part)
          ? '[redacted]'
          : part)
      .join('.');
}

/// The qB preference names on the wire. Never forward full app/preferences:
/// it contains WebUI credentials, proxy information and executable paths.
const seedboxSwitches = {
  'dht',
  'pex',
  'lsd',
  'upnp',
  'random_port',
  'queueing_enabled',
  'dont_count_slow_torrents',
  'announce_to_all_tiers',
  'announce_to_all_trackers',
  'limit_utp_rate',
  'limit_tcp_overhead',
  'limit_lan_peers',
  'anonymous_mode',
  'enable_multi_connections_from_same_ip',
};
const seedboxCounts = {
  'max_connec',
  'max_connec_per_torrent',
  'max_uploads',
  'max_uploads_per_torrent',
  'max_active_downloads',
  'max_active_uploads',
  'max_active_torrents',
};
const seedboxEnums = {'encryption', 'bittorrent_protocol'};
const seedboxNetworkKeys = {
  ...seedboxSwitches,
  ...seedboxCounts,
  ...seedboxEnums,
  'listen_port'
};

Never _invalid(String message) =>
    throw SeedboxProblem(FailureCode.invalidInput, message);

/// Messages must be literals or composed from typed, non-secret values only.
final class SeedboxProblem implements Exception {
  const SeedboxProblem(this.code, this.message);
  final FailureCode code;
  final String message;
}

String _validatedTracker(String value) {
  final uri = Uri.tryParse(value);
  if (uri == null ||
      !const {'http', 'https', 'udp', 'ws', 'wss'}.contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasFragment ||
      RegExp(r'[\s\x00-\x1f|]').hasMatch(value) ||
      (uri.hasPort && (uri.port < 1 || uri.port > 65535))) {
    _invalid(
        'Use one HTTP(S), UDP or WS(S) tracker URL without userinfo, spaces or fragments.');
  }
  return value;
}

JsonMap _peer(Map peer) {
  final ip = peer['ip'];
  final country = peer['country_code'];
  return {
    'ip': ip is String && !ip.contains('%')
        ? InternetAddress.tryParse(ip)?.address
        : null,
    'port': _number(peer['port']),
    'countryCode':
        country is String && RegExp(r'^[a-zA-Z]{2}$').hasMatch(country)
            ? country
            : null,
    'client': _label(peer['client']),
    'connection': _label(peer['connection']),
    'flags': _label(peer['flags']),
    'progress': _number(peer['progress']),
    'downloadBytesPerSecond': _number(peer['dl_speed']),
    'uploadBytesPerSecond': _number(peer['up_speed']),
    'downloadedBytes': _number(peer['downloaded']),
    'uploadedBytes': _number(peer['uploaded']),
    'relevance': _number(peer['relevance']),
  };
}

extension QbittorrentManagement on QbittorrentDownloadBackend {
  Future<void> _writeCommand(String endpoint, Map<String, String> form) async {
    final reply = await _call('POST', endpoint, form: form);
    switch (reply.status) {
      case 200:
      case 204:
        return;
      case 400:
        _invalid('qBittorrent rejected the parameters (HTTP 400).');
      case 404:
        throw const SeedboxProblem(FailureCode.notFound,
            'Torrent, tracker or WebUI operation not found (HTTP 404).');
      case 409:
        throw const SeedboxProblem(FailureCode.conflict,
            'qBittorrent rejected the change (HTTP 409); check metadata, duplicate trackers and queueing.');
      default:
        throw SeedboxProblem(FailureCode.unavailable,
            'WebUI returned HTTP ${reply.status}. Read back before retrying.');
    }
  }

  Future<JsonMap> seedboxPreferences([JsonMap? changes]) async {
    Future<JsonMap> current() async {
      final prefs = await _json('app/preferences') as Map;
      return {
        for (final key in const {
          'max_ratio_act',
          'max_ratio_enabled',
          'max_ratio',
          'max_seeding_time_enabled',
          'max_seeding_time',
          'max_inactive_seeding_time_enabled',
          'max_inactive_seeding_time'
        })
          if (prefs[key] is num || prefs[key] is bool) key: prefs[key],
        for (final key in seedboxNetworkKeys)
          if (seedboxSwitches.contains(key)
              ? prefs[key] is bool
              : prefs[key] is int)
            key: prefs[key]
      };
    }

    if (changes == null) return {'settings': await current()};
    if (changes.isEmpty ||
        changes.keys.any((k) => !seedboxNetworkKeys.contains(k))) {
      _invalid('Provide supported network or queue settings.');
    }
    final before = await current();
    if (!before.keys.toSet().containsAll(changes.keys)) {
      _invalid(
          'This WebUI does not support one or more requested settings. Read settings first.');
    }
    await _writeCommand('app/setPreferences', {'json': jsonEncode(changes)});
    final actual = await current();
    return {
      'settings': actual,
      'applied': changes.entries.every((e) => actual[e.key] == e.value)
    };
  }

  Future<JsonMap> seedboxPeers(String hash,
      {required int offset, required int limit}) async {
    final key = _oneHash(hash);
    final data =
        await _json('sync/torrentPeers', query: {'hash': key, 'rid': '0'})
            as Map;
    final peers = (data['peers'] as Map?)?.values ?? const [];
    return {
      'hash': key,
      'total': peers.length,
      'peers': [
        for (final p in peers.skip(offset).take(limit)) _peer(p as Map)
      ],
      'nextOffset': offset + limit < peers.length ? offset + limit : null
    };
  }

  Future<JsonMap> seedboxProperties(String hash) async {
    final key = _oneHash(hash);
    final data =
        await _json('torrents/properties', query: {'hash': key}) as Map;
    return {
      'hash': key,
      'properties': {
        for (final field in seedboxPropertyKeys) field: _number(data[field])
      }
    };
  }

  Future<JsonMap> seedboxTrackerChange(String hash,
      {String? trackerId, String? url}) async {
    final key = _oneHash(hash);
    final replacement = url == null ? null : _validatedTracker(url);
    Future<List<String>> read() async {
      final rows =
          await _json('torrents/trackers', query: {'hash': key}) as List;
      return [
        for (final row in rows)
          if (row['url'] is String && (row['url'] as String).contains('://'))
            row['url'] as String
      ];
    }

    final before = await read();
    final original = trackerId == null
        ? null
        : before
            .where((v) => _trackerId(_trackerKey, key, v) == trackerId)
            .firstOrNull;
    if (trackerId != null && original == null) {
      throw const SeedboxProblem(FailureCode.conflict,
          'Tracker changed or reference expired. Read trackers again.');
    }
    if (replacement != null && before.contains(replacement)) {
      throw const SeedboxProblem(
          FailureCode.conflict, 'This tracker is already present.');
    }
    if (original == null) {
      if (replacement == null) _invalid('Provide a new tracker URL.');
      await _writeCommand(
          'torrents/addTrackers', {'hash': key, 'urls': replacement});
    } else if (replacement == null) {
      if (original.contains('|')) {
        _invalid('This tracker contains a WebUI list delimiter.');
      }
      await _writeCommand(
          'torrents/removeTrackers', {'hash': key, 'urls': original});
    } else {
      await _writeCommand('torrents/editTracker',
          {'hash': key, 'origUrl': original, 'newUrl': replacement});
    }
    final actual = await read();
    return {
      'hash': key,
      'accepted': true,
      'applied': (original == null || !actual.contains(original)) &&
          (replacement == null || actual.contains(replacement))
    };
  }

  Future<JsonMap> seedboxFilePriority(
      String hash, List<int> indices, int priority) async {
    final key = _oneHash(hash);
    final selected = indices.toSet();
    if (selected.isEmpty || !const {0, 1, 6, 7}.contains(priority)) {
      _invalid('Use manifest indices and priority 0, 1, 6 or 7.');
    }
    Future<Map<num, Object?>> priorities() async {
      final files = await _files(key, fresh: true);
      return {
        for (var i = 0; i < files.length; i++)
          _number(files[i]['index']) ?? i: files[i]['priority']
      };
    }

    if (!(await priorities()).keys.toSet().containsAll(selected)) {
      _invalid('File index not found in the manifest.');
    }
    await _writeCommand('torrents/filePrio',
        {'hash': key, 'id': selected.join('|'), 'priority': '$priority'});
    _filesCache.remove(key);
    final after = await priorities();
    return {
      'hash': key,
      'accepted': true,
      'applied': selected.every((i) => after[i] == priority)
    };
  }

  Future<JsonMap> seedboxForceStart(String hash, bool enabled) async {
    final key = _oneHash(hash);
    await _existing(key);
    await _writeCommand(
        'torrents/setForceStart', {'hashes': key, 'value': '$enabled'});
    final actual = await _existing(key);
    return {
      'hash': key,
      'accepted': true,
      'applied': actual['force_start'] == enabled
    };
  }

  Future<JsonMap> seedboxShare(
      String hash, num ratio, int minutes, int? inactive) async {
    final key = _oneHash(hash);
    if (!ratio.isFinite || ratio < 0 && ratio != -1 && ratio != -2) {
      _invalid('Ratio must be nonnegative, -1 (unlimited) or -2 (inherit).');
    }
    final item = await _existing(key);
    final oldInactive = _number(item['inactive_seeding_time_limit']);
    if (inactive != null && oldInactive == null) {
      _invalid('This WebUI does not report inactive seeding limits.');
    }
    final effective = inactive ?? oldInactive;
    await _writeCommand('torrents/setShareLimits', {
      'hashes': key,
      'ratioLimit': '$ratio',
      'seedingTimeLimit': '$minutes',
      if (effective != null) 'inactiveSeedingTimeLimit': '$effective'
    });
    final actual = await _existing(key);
    return {
      'hash': key,
      'accepted': true,
      'applied': actual['ratio_limit'] == ratio &&
          actual['seeding_time_limit'] == minutes &&
          (effective == null ||
              actual['inactive_seeding_time_limit'] == effective)
    };
  }
}

const seedboxPropertyKeys = {
  'nb_connections',
  'nb_connections_limit',
  'peers',
  'peers_total',
  'seeds',
  'seeds_total',
  'reannounce',
  'last_seen',
  'time_elapsed',
  'seeding_time',
  'total_wasted',
  'pieces_have',
  'pieces_num',
  'piece_size',
  'dl_speed_avg',
  'up_speed_avg',
  'total_downloaded_session',
  'total_uploaded_session',
  'share_ratio',
};
