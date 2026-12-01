import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/next/player/core/arbiter.dart';
import 'package:nipaplay/next/player/core/session.dart';
import 'package:nipaplay/next/player/kernel/driver.dart';
import 'package:nipaplay/next/player/sources/fallback.dart';
import 'package:nipaplay/services/smb_service.dart';

import 'fake_driver.dart';

/// An SMB file whose local proxy stream does not open is opened again from
/// the share's UNC path (Windows); the session says which one opened.
void main() {
  group('the UNC path of an SMB file', () {
    test('is the host, the share and the path, with backslashes', () {
      expect(
          smbUncPath(host: 'nas', port: 445, sharePath: '/anime/S1/第10集.mkv'),
          r'\\nas\anime\S1\第10集.mkv');
      expect(smbUncPath(host: ' 192.168.1.20 ', sharePath: 'share/a.mkv'),
          r'\\192.168.1.20\share\a.mkv');
      // The default port, said as 0 or not at all.
      expect(smbUncPath(host: 'nas', port: 0, sharePath: '/s/a.mkv'),
          r'\\nas\s\a.mkv');
      expect(smbUncPath(host: 'nas.local', sharePath: r'/s//dir\a.mkv'),
          r'\\nas.local\s\dir\a.mkv');
    });

    test('is none where a UNC path cannot say it', () {
      // UNC names no port.
      expect(smbUncPath(host: 'nas', port: 4455, sharePath: '/s/a.mkv'),
          isNull);
      expect(smbUncPath(host: '', sharePath: '/s/a.mkv'), isNull);
      expect(smbUncPath(host: '::1', sharePath: '/s/a.mkv'), isNull);
      expect(smbUncPath(host: '[fe80::1]', sharePath: '/s/a.mkv'), isNull);
      // Nothing of the credentials ever goes in.
      expect(smbUncPath(host: 'user:pw@nas', sharePath: '/s/a.mkv'), isNull);
      expect(smbUncPath(host: r'nas\evil', sharePath: '/s/a.mkv'), isNull);
      // A share alone, or a path stepping out of it.
      expect(smbUncPath(host: 'nas', sharePath: '/share'), isNull);
      expect(smbUncPath(host: 'nas', sharePath: '/'), isNull);
      expect(smbUncPath(host: 'nas', sharePath: '/s/../x/a.mkv'), isNull);
    });

    test('is none for a host off the local network', () {
      // The internet: Windows would offer it the user's credentials.
      for (final host in [
        '8.8.8.8',
        '172.32.0.1',
        '172.15.255.255',
        '192.169.1.1',
        '100.64.0.1',
        '127.0.0.1',
        'nas.example.com',
        'example.com',
        'nas.local.example.com',
      ]) {
        expect(isLocalSmbHost(host), isFalse, reason: host);
        expect(smbUncPath(host: host, sharePath: '/s/a.mkv'), isNull,
            reason: host);
      }
    });

    test('is none for a dot-only host or a number Windows reads as one', () {
      for (final host in [
        '.',
        '..',
        '...',
        '-',
        '_',
        '.local',
        'nas.',
        'nas..local',
        // Numeric forms of public addresses: 8.8.8.8, octal 8.0.0.1.
        '134744072',
        '0x08080808',
        '010.0.0.1',
        '10.1',
        '10.0.0',
        '10.0.0.256',
        '10.0.0.1.5',
      ]) {
        expect(isLocalSmbHost(host), isFalse, reason: host);
        expect(smbUncPath(host: host, sharePath: '/s/a.mkv'), isNull,
            reason: host);
      }
    });

    test('is there for a private, link-local or local-network name', () {
      for (final host in [
        '10.0.0.5',
        '172.16.0.1',
        '172.31.255.255',
        '192.168.1.20',
        '169.254.10.2',
        'nas',
        'NAS-1',
        'my_nas',
        'nas.local',
        'nas.home.lan',
        'NAS.LOCAL',
      ]) {
        expect(isLocalSmbHost(host), isTrue, reason: host);
        expect(smbUncPath(host: host, sharePath: '/s/a.mkv'),
            '\\\\$host\\s\\a.mkv',
            reason: host);
      }
    });
  });

  group('the alternates of a source', () {
    const proxy = ResolvedSource(
        locator: 'smb://conn-1/anime/a.mkv',
        uri: 'http://127.0.0.1:33221/smb/stream?conn=NAS&path=%2Fanime%2Fa.mkv',
        kind: 'network',
        direct: true,
        audioTrack: 1);
    SmbEndpoint? nas(String id) =>
        id == 'conn-1' ? (host: 'nas', port: 445) : null;

    test('an SMB file on Windows has its UNC path, the same locator', () {
      final alternates =
          smbAlternates(proxy, isWindows: () => true, endpointOf: nas);
      expect(alternates, hasLength(1));
      final unc = alternates.single;
      expect(unc.label, 'unc');
      expect(unc.source.uri, r'\\nas\anime\a.mkv');
      expect(unc.source.locator, proxy.locator);
      expect(unc.source.kind, proxy.kind);
      expect(unc.source.audioTrack, 1);
      expect(unc.source.direct, isTrue);
    });

    test('the legacy proxy URL as locator has one too', () {
      const legacy = ResolvedSource(
          locator:
              'http://127.0.0.1:33221/smb/stream?conn=conn-1&path=%2Fanime%2Fa.mkv',
          uri:
              'http://127.0.0.1:33221/smb/stream?conn=conn-1&path=%2Fanime%2Fa.mkv',
          kind: 'network');
      expect(
          smbAlternates(legacy, isWindows: () => true, endpointOf: nas)
              .single
              .source
              .uri,
          r'\\nas\anime\a.mkv');
    });

    test('there is none elsewhere', () {
      // Not Windows.
      expect(smbAlternates(proxy, isWindows: () => false, endpointOf: nas),
          isEmpty);
      // A connection this device does not have.
      expect(
          smbAlternates(proxy,
              isWindows: () => true, endpointOf: (_) => null),
          isEmpty);
      // Served on another port.
      expect(
          smbAlternates(proxy,
              isWindows: () => true,
              endpointOf: (_) => (host: 'nas', port: 1445)),
          isEmpty);
      // Not SMB.
      for (final locator in [
        r'C:\video\a.mkv',
        'webdav://conn-1/a.mkv',
        'https://example.com/a.mkv'
      ]) {
        expect(
            smbAlternates(
                ResolvedSource(locator: locator, uri: locator, kind: 'local'),
                isWindows: () => true,
                endpointOf: (_) =>
                    throw StateError('no connection is looked up')),
            isEmpty,
            reason: locator);
      }
    });

    test('are reached by the LAN address, never the WAN one', () {
      final service =
          SMBService.forTesting(connectionValidator: (_) async => true);
      final both = SMBConnection(
          id: 'conn-1',
          name: 'NAS',
          host: '192.168.1.20:445',
          wanHost: 'nas.example.com',
          username: 'u',
          password: 'p');
      // Even while the WAN address is the one in use.
      service.setPreferredAddress('conn-1', useWan: true);
      expect(service.effectiveConnection(both).host, 'nas.example.com');
      expect(smbLanEndpoint(service, both), (host: '192.168.1.20', port: 445));
      expect(
          smbAlternates(proxy,
                  isWindows: () => true,
                  endpointOf: (_) => smbLanEndpoint(service, both))
              .single
              .source
              .uri,
          r'\\192.168.1.20\anime\a.mkv');
      // A WAN address alone, even a private one: no UNC path.
      final wanOnly = SMBConnection(
          id: 'conn-2',
          name: 'NAS',
          host: '',
          wanHost: '10.0.0.9',
          username: 'u',
          password: 'p');
      expect(smbLanEndpoint(service, wanOnly).host, isEmpty);
      expect(
          smbAlternates(proxy,
              isWindows: () => true,
              endpointOf: (_) => smbLanEndpoint(service, wanOnly)),
          isEmpty);
    });

    test('a source is named by what it is', () {
      expect(sourceLabel(proxy), 'proxy');
      expect(
          sourceLabel(const ResolvedSource(
              locator: 's', uri: r'\\nas\s\a.mkv', kind: 'network')),
          'unc');
      expect(
          sourceLabel(const ResolvedSource(
              locator: '/a.mkv', uri: '/a.mkv', kind: 'local')),
          'primary');
      expect(
          sourceLabel(const ResolvedSource(
              locator: 'x', uri: 'https://example.com/a.mkv', kind: 'network')),
          'primary');
    });
  });

  group('a session', () {
    const locator = 'smb://conn-1/anime/a.mkv';
    const proxy = ResolvedSource(
        locator: locator,
        uri: 'http://127.0.0.1:33221/smb/stream?conn=NAS&path=%2Fanime%2Fa.mkv',
        kind: 'network',
        direct: true);
    List<AlternateSource> unc(ResolvedSource primary) => smbAlternates(primary,
        isWindows: () => true, endpointOf: (_) => (host: 'nas', port: 445));

    ({FakeHost rig, List<String> opened}) makeRig(
        bool Function(ResolvedSource source) fails,
        {String stage = 'media_open',
        bool saysFailed = false}) {
      final opened = <String>[];
      final rig = FakeHost(
          driver: (kernel, lease) => _SourceDriver(lease,
              kernel: kernel,
              opened: opened,
              fails: fails,
              stage: stage,
              saysFailed: saysFailed));
      return (rig: rig, opened: opened);
    }

    Future<PlaybackSession> open(FakeHost rig,
            {List<AlternateSource> Function(ResolvedSource)? alternates}) =>
        rig.host.open(
            const MediaRequest(
                locator: locator,
                origin: 'test',
                start: Duration(minutes: 3)),
            resolvedSource: proxy,
            onCreated: (session) =>
                session.alternatesOf = alternates ?? unc);

    test('whose proxy opens plays from it and says so', () async {
      final (:rig, :opened) = makeRig((_) => false);
      final session = await open(rig);
      expect(session.phase.value, SessionPhase.active);
      expect(opened, [proxy.uri]);
      expect(session.sourceUsed, 'proxy');
      expect(session.facts()['sourceUsed'], 'proxy');
      expect(rig.drivers, hasLength(1));
      await rig.host.close(reason: 'test');
    });

    test('whose proxy does not open plays from the UNC path on a new instance',
        () async {
      final (:rig, :opened) = makeRig((s) => s.uri.startsWith('http'));
      final events = <String>[];
      rig.host.events.listen((e) => events.add(e.kind));
      final session = await open(rig);
      expect(session.phase.value, SessionPhase.active);
      expect(opened, [proxy.uri, r'\\nas\anime\a.mkv']);
      expect(session.sourceUsed, 'unc');
      expect(session.source.uri, r'\\nas\anime\a.mkv');
      // Progress stays the media's own.
      expect(session.source.locator, locator);
      expect(session.position.inMilliseconds, closeTo(180000, 200));
      final facts = session.facts();
      expect(facts['sourceUsed'], 'unc');
      expect(facts['sourceAttempts'], [
        {'source': 'proxy', 'opened': false, 'stage': 'media_open'},
        {'source': 'unc', 'opened': true},
      ]);
      expect(events, contains('source_fallback'));
      // The instance that failed is gone; the one that opened plays.
      expect(rig.drivers, hasLength(2));
      expect(rig.drivers.first.released, isTrue);
      expect(identical(session.driver, rig.drivers.last), isTrue);
      expect(rig.arbiter.owner, KernelOwner.next);
      await rig.host.close(reason: 'test');
      expect(rig.arbiter.owner, isNull);
    });

    test('whose proxy said it failed before not opening plays without a fault',
        () async {
      // Erika and video_player say `failed` as the open fails, then the
      // open does not get ready in time.
      final (:rig, :opened) = makeRig((s) => s.uri.startsWith('http'),
          stage: 'media_ready_timeout', saysFailed: true);
      final events = <String>[];
      rig.host.events.listen((e) => events.add(e.kind));
      final session = await open(rig);
      expect(session.phase.value, SessionPhase.active);
      expect(opened, [proxy.uri, r'\\nas\anime\a.mkv']);
      expect(session.sourceUsed, 'unc');
      expect(session.fault.value, isNull);
      expect(session.facts()['fault'], isNull);
      // The proxy's `failed`, then what came of it.
      expect(events, containsAllInOrder(['failed', 'source_fallback']));
      expect(session.facts()['sourceAttempts'], [
        {'source': 'proxy', 'opened': false, 'stage': 'media_ready_timeout'},
        {'source': 'unc', 'opened': true},
      ]);
      await rig.host.close(reason: 'test');
    });

    test('whose file is no media does not try the UNC path', () async {
      final (:rig, :opened) = makeRig((_) => true, stage: 'invalid_media');
      final events = <String>[];
      rig.host.events.listen((e) => events.add(e.kind));
      var asked = 0;
      final session = await open(rig, alternates: (primary) {
        asked++;
        return unc(primary);
      });
      expect(session.phase.value, SessionPhase.failed);
      expect(session.fault.value?.stage, 'invalid_media');
      expect(opened, [proxy.uri]);
      expect(asked, 0);
      expect(events, isNot(contains('source_fallback')));
      expect(session.facts()['sourceAttempts'], [
        {'source': 'proxy', 'opened': false, 'stage': 'invalid_media'},
      ]);
      expect(rig.drivers.single.released, isTrue);
      expect(rig.arbiter.owner, isNull);
    });

    test('with no alternate fails as before', () async {
      final (:rig, :opened) = makeRig((s) => s.uri.startsWith('http'));
      final session = await open(rig, alternates: (_) => const []);
      expect(session.phase.value, SessionPhase.failed);
      expect(session.fault.value?.stage, 'media_open');
      expect(opened, [proxy.uri]);
      expect(rig.drivers.single.released, isTrue);
      expect(rig.arbiter.owner, isNull);
    });

    test('where neither opens fails with the proxy\'s failure', () async {
      final (:rig, :opened) = makeRig((_) => true);
      final session = await open(rig);
      expect(session.phase.value, SessionPhase.failed);
      expect(session.fault.value?.stage, 'media_open');
      expect(opened, [proxy.uri, r'\\nas\anime\a.mkv']);
      expect(session.facts()['sourceAttempts'], [
        {'source': 'proxy', 'opened': false, 'stage': 'media_open'},
        {'source': 'unc', 'opened': false, 'stage': 'media_open'},
      ]);
      expect(rig.drivers.every((d) => d.released), isTrue);
      expect(rig.arbiter.owner, isNull);
    });

    test('reopened on another kernel tries the proxy first, then the UNC path',
        () async {
      final (:rig, :opened) = makeRig((s) => s.uri.startsWith('http'));
      final session = await open(rig);
      opened.clear();
      final reply = await session.swapKernel(KernelId.mediaKit, origin: 'test');
      expect(reply['opened'], isTrue);
      expect(reply['sourceUsed'], 'unc');
      expect(reply['sourceAttempts'], [
        {'source': 'proxy', 'opened': false, 'stage': 'media_open'},
        {'source': 'unc', 'opened': true},
      ]);
      expect(opened, [proxy.uri, r'\\nas\anime\a.mkv']);
      expect(session.driver!.kernel, KernelId.mediaKit);
      expect(session.phase.value, SessionPhase.active);
      expect(session.position.inMilliseconds, closeTo(180000, 200));
      await rig.host.close(reason: 'test');
    });

    test('reopened once the proxy works again plays from the proxy', () async {
      var proxyDown = true;
      final (:rig, :opened) =
          makeRig((s) => proxyDown && s.uri.startsWith('http'));
      final session = await open(rig);
      expect(session.sourceUsed, 'unc');
      proxyDown = false;
      final reply = await session.swapKernel(KernelId.erika, origin: 'test');
      expect(reply['sourceUsed'], 'proxy');
      expect(opened.last, proxy.uri);
      expect(session.source.uri, proxy.uri);
      expect(session.facts()['sourceUsed'], 'proxy');
      await rig.host.close(reason: 'test');
    });
  });
}

/// A [FakeDriver] that writes down the address it was given and does not
/// open the ones [fails] names.
class _SourceDriver extends FakeDriver {
  _SourceDriver(super.lease,
      {super.kernel,
      required this.opened,
      required this.fails,
      this.stage = 'media_open',
      this.saysFailed = false});
  final List<String> opened;
  final bool Function(ResolvedSource source) fails;

  /// The stage of the failure the open throws.
  final String stage;

  /// Says `failed` (a [KernelFailed]) before the open throws, as Erika and
  /// video_player do.
  final bool saysFailed;

  @override
  Future<KernelOpened> open(ResolvedSource source,
      {Duration start = Duration.zero,
      double volume = 1,
      double rate = 1,
      KernelTrackPlan tracks = const KernelTrackPlan()}) async {
    if (fenced) throw const KernelFenced();
    opened.add(source.uri);
    if (fails(source)) {
      if (saysFailed) {
        emit((seq, at) => KernelFailed(instance, seq, at,
            stage: 'playback', message: 'HTTP 500'));
      }
      throw KernelOpenFailure(stage, 'HTTP 500');
    }
    return super.open(source,
        start: start, volume: volume, rate: rate, tracks: tracks);
  }
}
