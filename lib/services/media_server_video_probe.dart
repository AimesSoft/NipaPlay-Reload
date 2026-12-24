import 'package:flutter/foundation.dart';
import 'package:nipaplay/services/media_server_service_base.dart';
import 'package:nipaplay/utils/remote_media_fetcher.dart';

typedef MediaServerProbeScope = ({
  String service,
  String? profile,
  String? server,
  Uri endpoint,
  String? user,
});

MediaServerProbeScope? mediaServerProbeScope(MediaServerServiceBase service) {
  final endpoint = Uri.tryParse(service.serverUrl ?? '');
  if (!service.isConnected ||
      service.accessToken == null ||
      endpoint == null ||
      !endpoint.hasAuthority) {
    return null;
  }
  return (
    service: service.serviceType,
    profile: service.currentProfile?.id,
    server: service.currentProfile?.serverId,
    endpoint: endpoint.replace(userInfo: '', query: '', fragment: ''),
    user: service.userId ?? service.username,
  );
}

typedef _ProbeKey = ({
  MediaServerProbeScope scope,
  String item,
  int? duration,
});

/// Emby 和 Jellyfin 的剧集 ID 只在当前媒体库内有效。
/// 只共享远程文件的探测结果，标题等回退信息按本次调用生成。
final class MediaServerVideoProbe {
  MediaServerVideoProbe({this.capacity = 128}) : assert(capacity > 0);

  final int capacity;
  final _pending = <_ProbeKey, Future<RemoteMediaHead>>{};
  final _completed = <_ProbeKey, RemoteMediaHead>{};

  Future<Map<String, dynamic>> probe({
    required MediaServerServiceBase service,
    required String itemId,
    required int? runTimeTicks,
    required String? seriesName,
    required String episodeName,
    required Future<String> Function() getPlayUrl,
  }) async {
    final title = episodeName.isNotEmpty ? episodeName : '未知标题';
    final fallback = '${seriesName ?? '未知剧集'} - $title.mp4';
    // Snapshot the server before awaiting anything. Never use the signed
    // playback URL as a cache key.
    final scope = mediaServerProbeScope(service);
    if (scope != null) {
      final key = (scope: scope, item: itemId, duration: runTimeTicks);
      try {
        final head = await _resolve(key, getPlayUrl);
        if (head.hash.isNotEmpty && head.fileSize > 0) {
          final name = head.fileName.trim();
          return {
            'hash': head.hash,
            'fileName':
                name.contains('.') && name.toLowerCase() != 'master.m3u8'
                    ? name
                    : fallback,
            'fileSize': head.fileSize,
          };
        }
      } catch (error) {
        debugPrint(
            '${service.serviceName} 自动哈希失败，回退手动匹配 (${error.runtimeType})');
      }
    }
    return {'hash': '', 'fileName': fallback, 'fileSize': 0};
  }

  Future<RemoteMediaHead> _resolve(
    _ProbeKey key,
    Future<String> Function() getPlayUrl,
  ) {
    final cached = _completed.remove(key);
    if (cached != null) {
      _completed[key] = cached;
      return Future.value(cached);
    }
    return _pending[key] ??= _load(key, getPlayUrl).whenComplete(() {
      _pending.remove(key);
    });
  }

  Future<RemoteMediaHead> _load(
    _ProbeKey key,
    Future<String> Function() getPlayUrl,
  ) async {
    final uri = Uri.parse(await getPlayUrl());
    final head = await RemoteMediaFetcher.fetchHead(
      uri,
      retainFallbackBytes: false,
    );
    if (head.hash.isNotEmpty && head.fileSize > 0) {
      _completed[key] = head;
      if (_completed.length > capacity) {
        _completed.remove(_completed.keys.first);
      }
    }
    return head;
  }
}
