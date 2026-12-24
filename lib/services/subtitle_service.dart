import 'dart:io';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path/path.dart' as p;
import 'package:nipaplay/services/file_picker_service.dart';
import 'package:nipaplay/utils/subtitle_parser.dart';
import 'package:nipaplay/utils/subtitle_file_utils.dart';
import 'package:nipaplay/utils/subtitle_preferences.dart';
import 'package:nipaplay/services/remote_subtitle_service.dart';
import 'package:nipaplay/utils/subtitle_language_utils.dart';

class SubtitleService {
  static final SubtitleService _instance = SubtitleService._internal();
  factory SubtitleService() => _instance;
  SubtitleService._internal();

  // Cache only decoded preferences. Give every caller its own editable list
  // and recheck the filesystem when displaying a menu.
  final _externalSubtitlesCache = <String,
      ({
    String raw,
    int? index,
    ClassicSubtitlePreferences data,
  })>{};
  final _pendingWrites = <String, Future<bool>>{};

  String _getVideoHashKey(String videoPath) {
    if (kIsWeb) return p.basename(videoPath);
    if (videoPath.contains('://')) {
      final key = RemoteSubtitleService.instance.videoPreferenceKey(videoPath);
      return sha1.convert(utf8.encode(key)).toString();
    }
    final stat = File(videoPath).statSync();
    if (stat.type == FileSystemEntityType.file) {
      return '${p.basename(videoPath)}-${stat.size}';
    }
    return sha1.convert(utf8.encode(videoPath)).toString();
  }

  ClassicSubtitlePreferences _read(SharedPreferences prefs, String key) {
    final stored = prefs.get('external_subtitles_$key');
    final selected = prefs.get('last_active_subtitle_$key');
    final raw = stored is String ? stored : '';
    final index = selected is int ? selected : null;
    var cached = _externalSubtitlesCache[key];
    if (cached == null || cached.raw != raw || cached.index != index) {
      cached = (
        raw: raw,
        index: index,
        data: decodeClassicSubtitlePreferences(raw, index),
      );
      if (_externalSubtitlesCache.length >= 64) {
        _externalSubtitlesCache.remove(_externalSubtitlesCache.keys.first);
      }
      _externalSubtitlesCache[key] = cached;
    }
    return (
      subtitles: [
        for (final row in cached.data.subtitles) Map<String, dynamic>.of(row)
      ],
      activeIndex: cached.data.activeIndex,
    );
  }

  /// Read persisted choices without pruning files or updating menu state.
  Future<ClassicSubtitlePreferences> readExternalSubtitlePreferences(
      String videoPath,
      {int? knownSize}) async {
    final prefs = await SharedPreferences.getInstance();
    final key = knownSize != null
        ? '${p.basename(videoPath)}-$knownSize'
        : _getVideoHashKey(videoPath);
    return _read(prefs, key);
  }

  Future<List<Map<String, dynamic>>> loadExternalSubtitles(
      String videoPath) async {
    if (kIsWeb) return [];
    try {
      final saved = await readExternalSubtitlePreferences(videoPath);
      final visible = <Map<String, dynamic>>[];
      for (final row in saved.subtitles) {
        final path = row['path'] as String;
        if (!File(path).existsSync()) continue;
        final name =
            await RemoteSubtitleService.instance.lookupDisplayName(path);
        row['name'] = name ?? row['name'] ?? p.basename(path);
        row['type'] ??= p.extension(path).replaceFirst('.', '').toLowerCase();
        visible.add(row);
      }
      return visible;
    } catch (e) {
      debugPrint('加载外部字幕失败: $e');
      return [];
    }
  }

  /// A background download, a menu edit and a track switch may finish on
  /// the same event loop turn. Always re-read after the previous edit and
  /// keep the active index attached to the same path as rows move.
  Future<bool> _edit(
    String videoPath,
    bool Function(List<Map<String, dynamic>>) change, {
    String? primaryPath,
  }) async {
    if (kIsWeb || videoPath.isEmpty) return false;
    final key = _getVideoHashKey(videoPath);
    final previous = _pendingWrites[key] ?? Future.value(true);
    final write = previous.then((_) async {
      try {
        final prefs = await SharedPreferences.getInstance();
        final snapshot = _read(prefs, key);
        final rows = snapshot.subtitles;
        final prior = snapshot.activeIndex;
        final preferred =
            primaryPath ?? (prior == null ? null : rows[prior]['path']);
        if (!change(rows)) return false;
        var index = rows
            .indexWhere((s) => s['path'] == preferred && s['isActive'] == true);
        if (index < 0) index = rows.indexWhere((s) => s['isActive'] == true);
        final listKey = 'external_subtitles_$key';
        final activeKey = 'last_active_subtitle_$key';
        final encoded = jsonEncode(rows);
        final results = await Future.wait([
          if (prefs.get(listKey) != encoded) prefs.setString(listKey, encoded),
          if (index >= 0 && prefs.get(activeKey) != index)
            prefs.setInt(activeKey, index),
          if (index < 0 && prefs.containsKey(activeKey))
            prefs.remove(activeKey),
        ]);
        return results.every((ok) => ok);
      } catch (e) {
        debugPrint('保存外部字幕失败: $e');
        return false;
      }
    });
    _pendingWrites[key] = write;
    try {
      return await write;
    } finally {
      if (identical(_pendingWrites[key], write)) _pendingWrites.remove(key);
    }
  }

  /// 保存最后激活的字幕索引
  Future<void> saveLastActiveSubtitleIndex(String videoPath, int index) async {
    if (kIsWeb) return;

    try {
      final videoHashKey = _getVideoHashKey(videoPath);
      final prefs = await SharedPreferences.getInstance();

      if (index >= 0) {
        await prefs.setInt('last_active_subtitle_$videoHashKey', index);
      } else {
        await prefs.remove('last_active_subtitle_$videoHashKey');
      }
    } catch (e) {
      debugPrint('保存最后激活字幕索引失败: $e');
    }
  }

  /// 获取最后激活的字幕索引
  Future<int?> getLastActiveSubtitleIndex(String videoPath) async {
    if (kIsWeb) return null;

    try {
      final videoHashKey = _getVideoHashKey(videoPath);
      final prefs = await SharedPreferences.getInstance();
      return prefs.getInt('last_active_subtitle_$videoHashKey');
    } catch (e) {
      debugPrint('获取最后激活字幕索引失败: $e');
      return null;
    }
  }

  /// 选择并加载外部字幕文件
  Future<Map<String, dynamic>?> pickAndLoadSubtitleFile() async {
    if (kIsWeb) {
      throw UnsupportedError('Web平台不支持加载本地字幕文件');
    }

    try {
      final filePickerService = FilePickerService();
      var filePath = await filePickerService.pickSubtitleFile();

      if (filePath == null) return null;

      final fileName = p.basename(filePath);

      // 检查文件格式
      final extension = p.extension(filePath).toLowerCase();

      if (!supportedSubtitleExtensions.contains(extension)) {
        throw UnsupportedError(
            '不支持的字幕格式，请选择 .srt、.vtt、.ass、.ssa、.sub、.sup 或 .idx 文件');
      }
      if (!isVobSubPairComplete(filePath)) {
        throw UnsupportedError('VobSub 字幕需要同名 .sub 与 .idx 成对选择');
      }

      filePath = canonicalSubtitlePath(filePath);
      // 检查文件是否存在
      if (!File(filePath).existsSync()) {
        throw FileSystemException('字幕文件不存在', filePath);
      }

      // 创建字幕信息
      return {
        'path': filePath,
        'name': fileName,
        'type': p.extension(filePath).substring(1),
        'addTime': DateTime.now().millisecondsSinceEpoch,
        'isActive': false
      };
    } catch (e) {
      debugPrint('选择字幕文件失败: $e');
      rethrow;
    }
  }

  Future<bool> addExternalSubtitle(
          String videoPath, Map<String, dynamic> subtitleInfo) =>
      addExternalSubtitles(videoPath, [subtitleInfo]);

  Future<bool> addExternalSubtitles(
    String videoPath,
    List<Map<String, dynamic>> subtitleInfos, {
    String? activePath,
  }) =>
      mergeExternalSubtitles(
        videoPath,
        subtitleInfos,
        activePaths: activePath == null ? null : {activePath},
        primaryPath: activePath,
      );

  /// Merge by path so a stale menu cannot silently remove a newly arrived
  /// candidate. Passing an active set also saves the complete overlay stack.
  Future<bool> mergeExternalSubtitles(
    String videoPath,
    List<Map<String, dynamic>> subtitleInfos, {
    Set<String>? activePaths,
    String? primaryPath,
    bool registerOnly = false,
  }) {
    final additions = [
      for (final row in subtitleInfos) Map<String, dynamic>.of(row)
    ];
    final active = activePaths?.toSet();
    return _edit(videoPath, (rows) {
      final indices = {for (final (i, row) in rows.indexed) row['path']: i};
      for (final row in additions) {
        final path = row['path'];
        if (path is! String || path.isEmpty) return false;
        final index = indices[path];
        if (index == null) {
          indices[path] = rows.length;
          rows.add(row);
        } else {
          final old = rows[index];
          if (registerOnly) row.remove('isActive');
          if (old['addTime'] != null) row.remove('addTime');
          rows[index] = {...old, ...row};
        }
      }
      if (active != null) {
        for (final row in rows) {
          row['isActive'] = active.contains(row['path']);
        }
      }
      return true;
    }, primaryPath: primaryPath);
  }

  Future<bool> removeExternalSubtitleByPath(
          String videoPath, String subtitlePath) =>
      _edit(videoPath, (rows) {
        final before = rows.length;
        rows.removeWhere((s) => s['path'] == subtitlePath);
        return rows.length != before;
      });

  Future<bool> removeExternalSubtitle(String videoPath, int index) async {
    final visible = await loadExternalSubtitles(videoPath);
    if (index < 0 || index >= visible.length) return false;
    return removeExternalSubtitleByPath(
        videoPath, visible[index]['path'] as String);
  }

  Future<bool> setExternalSubtitleActive(
      String videoPath, int index, bool isActive) async {
    String? path;
    if (isActive) {
      final visible = await loadExternalSubtitles(videoPath);
      if (index < 0 || index >= visible.length) return false;
      path = visible[index]['path'] as String;
    }
    return _edit(videoPath, (rows) {
      if (path != null && !rows.any((s) => s['path'] == path)) return false;
      for (final row in rows) {
        row['isActive'] = row['path'] == path;
      }
      return true;
    }, primaryPath: path);
  }

  /// 查找视频对应的默认字幕文件
  Future<String?> findDefaultSubtitleFile(String videoPath) async {
    if (kIsWeb) return null;

    try {
      final videoFile = File(videoPath);
      if (!await videoFile.exists()) return null;

      final videoDir = videoFile.parent.path;
      final videoName = p.basenameWithoutExtension(videoPath);

      final subtitleExts = subtitleExtensionMatchScore.keys;

      // 尝试查找同名字幕文件
      for (final ext in subtitleExts) {
        final potentialPath = p.join(videoDir, '$videoName$ext');
        // .idx 无独立播放语义：同名 .sub 不存在时跳过
        if (await File(potentialPath).exists() &&
            isVobSubPairComplete(potentialPath)) {
          return potentialPath;
        }
      }

      return null;
    } catch (e) {
      debugPrint('查找默认字幕文件失败: $e');
      return null;
    }
  }

  /// 解析字幕文件
  Future<List<SubtitleEntry>> parseSubtitleFile(String subtitlePath) async {
    try {
      if (!await File(subtitlePath).exists()) {
        throw FileSystemException('字幕文件不存在', subtitlePath);
      }
      final extension = p.extension(subtitlePath).toLowerCase();
      if (extension == '.sup') {
        throw UnsupportedError('图像字幕(.sup)暂不支持预览');
      }

      return await SubtitleParser.parseAssFile(subtitlePath);
    } catch (e) {
      debugPrint('解析字幕文件失败: $e');
      rethrow;
    }
  }

  /// 获取语言友好名称
  String getLanguageName(String language) {
    return getSubtitleLanguageName(language);
  }

  /// 清除指定视频的字幕缓存
  void clearCache(String videoPath) {
    final videoHashKey = _getVideoHashKey(videoPath);
    _externalSubtitlesCache.remove(videoHashKey);
  }

  /// 清除所有缓存
  void clearAllCache() {
    _externalSubtitlesCache.clear();
  }
}
