import '../models/media_server_playback.dart';
import '../next/harness_redaction.dart' show redactHarnessText;
import 'media_source_utils.dart';
import '../services/webdav_service.dart';

/// Keep file names and public paths readable without including authentication
/// or query parameters in the player menu and copied diagnostics.
String? playbackSourceLabel(String? source, {bool fileNameOnly = false}) {
  if (source == null || source.isEmpty) return null;
  if (!source.contains('://')) {
    final path = fileNameOnly ? source.split(RegExp(r'[/\\]')).last : source;
    return redactHarnessText(path);
  }
  final uri = Uri.tryParse(source);
  if (uri == null) return '已隐藏地址';
  if (uri.scheme == 'file' && fileNameOnly) {
    return redactHarnessText(uri.path.split('/').last);
  }
  final withoutAuth =
      uri.replace(userInfo: '').toString().split(RegExp(r'[?#]')).first;
  return redactHarnessText(withoutAuth);
}

({String type, String? protocol}) playbackSourceInfo(String? source) {
  if (source == null || source.isEmpty) return (type: '未知', protocol: null);
  if (!source.contains('://')) return (type: '本地文件', protocol: null);
  final scheme = Uri.tryParse(source)?.scheme.toLowerCase();
  if (MediaSourceUtils.isSmbPath(source)) {
    return (type: '网络文件', protocol: 'SMB');
  }
  if (scheme == 'webdav' ||
      scheme == 'webdavs' ||
      scheme == 'dav' ||
      scheme == 'davs' ||
      WebDAVService.parseProxyPath(source) != null) {
    return (type: '网络文件', protocol: 'WebDAV');
  }
  return switch (scheme) {
    'jellyfin' => (type: 'Jellyfin 流媒体', protocol: 'Jellyfin API'),
    'emby' => (type: 'Emby 流媒体', protocol: 'Emby API'),
    'file' || 'content' => (type: '本地文件', protocol: null),
    'http' || 'https' => (type: 'HTTP 流媒体', protocol: scheme!.toUpperCase()),
    _ => (type: '媒体流', protocol: scheme?.toUpperCase()),
  };
}

/// A direct stream can use a /stream path and a transcode can be proxied.
/// Only the negotiated session can reliably distinguish those cases.
String playbackTranscodeLabel(PlaybackSession? session) {
  if (session == null) return '未知';
  if (!session.isTranscoding) return '直接播放';
  final protocol = session.transcodingProtocol?.trim().toUpperCase();
  if (protocol != null && protocol.isNotEmpty) return '$protocol 转码';
  if (Uri.tryParse(session.streamUrl)?.path.toLowerCase().endsWith('.m3u8') ==
      true) {
    return 'HLS 转码';
  }
  return '服务器转码';
}
