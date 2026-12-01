import 'dart:io' show Platform;

import 'package:nipaplay/services/smb_service.dart';
import 'package:nipaplay/utils/media_source_utils.dart';

import '../kernel/driver.dart';

/// Another way to the same media, tried when the source asked for does not
/// open. [label] is what facts say opened (`unc`); [source] keeps the
/// locator asked for, so progress and the watch record stay the media's.
final class AlternateSource {
  const AlternateSource(this.label, this.source);
  final String label;
  final ResolvedSource source;
}

/// Where an SMB connection is reached: its host and port.
typedef SmbEndpoint = ({String host, int port});

/// SMB's own port. A UNC path names no port, so only a share served on it
/// has one.
const smbDefaultPort = 445;

/// The UNC path of [sharePath] (`/share/dir/file.mkv`, as an SMB locator
/// carries it) on [host]: `\\host\share\dir\file.mkv`. Null when there is
/// none: no host, a port other than 445 (0 or null: the default), a host
/// that is not on the local network ([isLocalSmbHost]), a path without a
/// share and a file, or one that steps out (`..`).
///
/// Never carries credentials: Windows reaches the share as the signed-in
/// user, with whatever it already holds for that server (and may offer
/// that user's NTLM/SSO credentials to it), which is why the host must be
/// one of the local network's, never one on the internet.
String? smbUncPath(
    {required String host, int? port, required String sharePath}) {
  final name = host.trim();
  if (port != null && port != 0 && port != smbDefaultPort) return null;
  if (!isLocalSmbHost(name)) return null;
  final segments = sharePath
      .split(RegExp(r'[\\/]+'))
      .where((s) => s.isNotEmpty)
      .toList(growable: false);
  if (segments.length < 2) return null;
  if (segments.any((s) => s == '.' || s == '..')) return null;
  return '\\\\$name\\${segments.join('\\')}';
}

final _dottedQuad = RegExp(r'^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$');
final _label = RegExp(r'^[A-Za-z0-9_-]+$');
final _letter = RegExp(r'[A-Za-z]');
final _hexNumber = RegExp(r'^0[xX][0-9A-Fa-f]*$');

/// Whether [host] names a machine on the local network, where Windows may
/// be sent with the signed-in user's credentials: a private or link-local
/// IPv4 address in plain dotted decimal (10/8, 172.16/12, 192.168/16,
/// 169.254/16), a single-label name (`nas`), or a name under `.local` or
/// `.lan`. Anything else is not: a public address, a DNS name, IPv6, a
/// dot-only name (`\\.\` is the device namespace), and the numeric forms
/// Windows also reads as an address (`0x08080808`, `134744072`, `010.1.1.1`
/// in octal, `10.1`).
bool isLocalSmbHost(String host) {
  if (_dottedQuad.hasMatch(host)) {
    final o = host.split('.').map(int.parse).toList(growable: false);
    if (o.any((v) => v > 255)) return false;
    return o[0] == 10 ||
        (o[0] == 172 && o[1] >= 16 && o[1] <= 31) ||
        (o[0] == 192 && o[1] == 168) ||
        (o[0] == 169 && o[1] == 254);
  }
  // A name, not a number: a letter in it, and not hexadecimal.
  bool named(String label) =>
      _label.hasMatch(label) &&
      _letter.hasMatch(label) &&
      !_hexNumber.hasMatch(label);
  final labels = host.split('.');
  if (labels.length == 1) return named(host);
  final suffix = labels.last.toLowerCase();
  if (suffix != 'local' && suffix != 'lan') return false;
  return labels.every(_label.hasMatch) && named(labels.first);
}

/// What facts call [source] when it opened: `proxy` for NipaPlay's own
/// loopback stream (the SMB and WebDAV proxies), `unc` for a UNC path,
/// else `primary`.
String sourceLabel(ResolvedSource source) {
  final uri = source.uri;
  if (uri.startsWith(r'\\')) return 'unc';
  final parsed = Uri.tryParse(uri);
  final scheme = parsed?.scheme.toLowerCase() ?? '';
  final host = parsed?.host.toLowerCase() ?? '';
  if ((scheme == 'http' || scheme == 'https') &&
      const {'127.0.0.1', 'localhost', '::1'}.contains(host)) {
    return 'proxy';
  }
  return 'primary';
}

bool _isWindows() => Platform.isWindows;

SmbEndpoint? _smbEndpointOf(String reference) {
  final service = SMBService.instance;
  final connection = service.getConnectionByIdOrName(reference);
  if (connection == null) return null;
  return smbLanEndpoint(service, connection);
}

/// The LAN address of [connection] as [service] normalizes it (`nas:445`
/// is host `nas`, port 445): never its WAN address, even while that is
/// the one in use, since a UNC path takes Windows to the host with the
/// signed-in user's own credentials. The host is empty when there is no
/// LAN address.
SmbEndpoint smbLanEndpoint(SMBService service, SMBConnection connection) {
  final lan = service.effectiveConnection(connection.copyWith(wanHost: ''));
  return (host: lan.host, port: lan.port);
}

/// The open failures an alternate may get past: the source did not open
/// (`media_open`: the kernel could not open or read it) or did not get
/// ready in time (`media_ready_timeout`) — what a stalled or broken proxy
/// stream gives. Not `invalid_media` (no audio or video stream: the file
/// is what it is, whichever way it is reached), `file_check` or anything
/// else, which would fail the same on the alternate, after another wait.
const fallbackStages = {'media_open', 'media_ready_timeout'};

/// The other ways to [primary]: on Windows, an SMB locator
/// (`smb://<connection>/<share>/<path>`, or the legacy proxy URL) on a
/// connection served on port 445 is also its UNC path, which the kernel
/// opens as a file without the local proxy. Empty for anything else.
///
/// [isWindows] and [endpointOf] are for tests; by default the platform and
/// the SMB connection's LAN address as [SMBService] has it (never its WAN
/// one); [smbUncPath] then takes only a host on the local network.
List<AlternateSource> smbAlternates(ResolvedSource primary,
    {bool Function()? isWindows,
    SmbEndpoint? Function(String connection)? endpointOf}) {
  if (!(isWindows ?? _isWindows)()) return const [];
  final parsed = MediaSourceUtils.parseSmbMediaPath(primary.locator);
  if (parsed == null) return const [];
  final endpoint = (endpointOf ?? _smbEndpointOf)(parsed.connectionName);
  if (endpoint == null) return const [];
  final unc = smbUncPath(
      host: endpoint.host,
      port: endpoint.port,
      sharePath: parsed.relativePath);
  if (unc == null || unc == primary.uri) return const [];
  return [
    AlternateSource(
        'unc',
        ResolvedSource(
          locator: primary.locator,
          uri: unc,
          kind: primary.kind,
          // A file path: no HTTP proxy between the kernel and the share.
          direct: true,
          audioTrack: primary.audioTrack,
          subtitleTrack: primary.subtitleTrack,
          externalSubtitle: primary.externalSubtitle,
        )),
  ];
}
