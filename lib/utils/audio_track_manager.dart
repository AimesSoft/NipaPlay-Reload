import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import '../player_abstraction/player_abstraction.dart';
import '../services/remote_subtitle_service.dart';
import 'media_source_utils.dart';

/// 外部音频轨道管理器
/// 负责自动检测同名MKA文件并加载为外部音频轨道
class AudioTrackManager {
  Player _player;
  String? _currentVideoPath;
  String? _externalAudioPath;

  static const String _prefsKey = 'external_audio_mappings';

  AudioTrackManager({required Player player}) : _player = player;

  int _generation = 0;
  Future<void>? _pending;

  void _invalidate() {
    _generation++;
    _pending = null;
    _externalAudioPath = null;
  }

  void updatePlayer(Player newPlayer) {
    if (identical(_player, newPlayer)) return;
    _invalidate();
    _player = newPlayer;
  }

  void setCurrentVideoPath(String? path) {
    if (_currentVideoPath != path || path == null) _invalidate();
    _currentVideoPath = path;
  }

  String? get externalAudioPath => _externalAudioPath;

  Future<String?> _detect(String videoPath, bool Function() current) async {
    if (kIsWeb || MediaSourceUtils.isContentUri(videoPath)) return null;
    if (videoPath.startsWith('http://') || videoPath.startsWith('https://')) {
      final remote = RemoteSubtitleService.instance;
      final candidates = await remote.listExternalAudioForVideo(videoPath);
      if (!current()) return null;
      for (final candidate in candidates) {
        // A directory may include OP/ED songs and other episodes.
        if (candidate.isLikelyMatch) return remote.ensureAudioCached(candidate);
      }
      return null;
    }
    if (videoPath.contains('://') ||
        p.extension(videoPath).toLowerCase() == '.mka') {
      return null;
    }
    final base = p.withoutExtension(videoPath);
    for (final extension in ['.mka', '.MKA']) {
      final path = '$base$extension';
      if (await File(path).exists()) return path;
      if (!current()) break;
    }
    return null;
  }

  /// A remote track can take much longer than opening the actual video.
  /// Only attach it while this exact playback session is still active.
  Future<void> autoDetectAndLoadExternalAudio(
    String videoPath, {
    bool Function()? cancelled,
  }) {
    final player = _player;
    final generation = _generation;
    bool current() =>
        generation == _generation &&
        videoPath == _currentVideoPath &&
        cancelled?.call() != true;
    if (!current() ||
        !player.supportsExternalAudio ||
        _externalAudioPath != null) {
      return Future.value();
    }
    Future<void> load() async {
      try {
        final path = await _detect(videoPath, current);
        if (path == null || !current()) return;
        if (await player.attachExternalAudio(path, isCurrent: current) &&
            current()) {
          _externalAudioPath = path;
        }
      } catch (error) {
        if (current()) debugPrint('外挂音轨加载失败 (${error.runtimeType})');
      } finally {
        if (generation == _generation) _pending = null;
      }
    }

    return _pending ??= load();
  }

  void clearExternalAudio() {
    final attached = _externalAudioPath != null;
    _invalidate();
    if (attached) _player.setMedia('', MediaType.audio);
  }

  /// 保存视频→外部音频的映射
  Future<void> saveVideoAudioMapping(String videoPath, String audioPath) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = _getMappingKey(videoPath);
      await prefs.setString(key, audioPath);
    } catch (e) {
      debugPrint('AudioTrackManager: 保存映射失败: $e');
    }
  }

  /// 获取视频对应的外部音频路径
  Future<String?> getVideoAudioPath(String videoPath) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = _getMappingKey(videoPath);
      return prefs.getString(key);
    } catch (e) {
      debugPrint('AudioTrackManager: 读取映射失败: $e');
      return null;
    }
  }

  String _getMappingKey(String videoPath) {
    final hash = videoPath.hashCode.toUnsigned(32).toString();
    return '${_prefsKey}_$hash';
  }
}
