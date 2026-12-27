import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/player_abstraction/player_abstraction.dart';
import 'package:nipaplay/utils/storage_service.dart';
import 'package:nipaplay/utils/video_player_state.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

class _Player extends Fake implements AbstractPlayer {
  @override
  bool get supportsExternalSubtitles => false;
  @override
  List<int> get activeSubtitleTracks => [];
  @override
  void setDecoders(PlayerMediaType type, List<String> decoders) {}
  @override
  void setProperty(String key, String value) {}
  @override
  void dispose() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late Directory library;
  late Directory folder;
  late VideoPlayerState player;

  Future<File> font(Directory dir, String name) =>
      File('assets/subfont.ttf').copy(p.join(dir.path, name));

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('nipaplay-fonts-');
    StorageService.debugAppStorageDirectoryOverride = root;
    library = await Directory(p.join(root.path, 'subtitle_fonts')).create();
    folder = await Directory(p.join(root.path, '文件夹')).create();
    player = VideoPlayerState.forSettings(Player.withDelegate(_Player()));
  });

  tearDown(() async {
    player.dispose();
    StorageService.debugAppStorageDirectoryOverride = null;
    await root.delete(recursive: true);
  });

  test('导入目录保留现有的共享字体和当前选择，跳过坏文件', () async {
    final existing = await font(library, '已选.ttf');
    await player.importSubtitleFontFile(existing.path);
    await font(folder, '新增.TTF');
    await File(p.join(folder.path, '损坏.ttf')).writeAsString('empty');
    await File(p.join(folder.path, '普通.txt')).writeAsString('text');
    final count = await player.importSubtitleFontDirectory(folder.path);
    expect(count, 1);
    expect(await player.listSubtitleFonts(), unorderedEquals(['已选', '新增']));
    expect(await existing.exists(), isTrue);
    expect(player.subtitleFontName, '已选');
  });

  test('选择字体库本身不会把已有字体清空', () async {
    final original = await font(library, '自用.ttf');
    final size = await original.length();
    await player.importSubtitleFontDirectory(library.path);
    expect(await original.length(), size);
    expect(await player.listSubtitleFonts(), ['自用']);
  });

  test('不接收普通文件或伪装成字体的文本', () async {
    await player.importSubtitleFontFile((await font(folder, '数据.txt')).path);
    final bad = await File(p.join(folder.path, '损坏.otf')).writeAsString('bad');
    await player.importSubtitleFontFile(bad.path);
    expect(await player.listSubtitleFonts(), isEmpty);
    expect(player.subtitleFontName, isEmpty);
    expect(player.subtitleFontDir, isEmpty);
    expect(await player.importDanmakuFontFile(bad.path), isFalse);
  });

  test('字体库也显示 OTC，扩展名大小写不敏感', () async {
    await font(library, '中文.OTC');
    await font(library, '英文.ttc');
    expect(await player.listSubtitleFonts(), unorderedEquals(['中文', '英文']));
  });

  test('同名等长但内容不同的字体分别保留，相同副本不重复写入', () async {
    final original = await font(library, 'Family.ttf');
    final alternate = await font(folder, 'Family.ttf');
    final bytes = await alternate.readAsBytes();
    bytes[bytes.length - 1] ^= 1;
    await alternate.writeAsBytes(bytes);
    final result = await player.importSubtitleFonts([alternate.path]);
    expect(result.added, 1);
    expect(p.basename(result.paths.single), 'Family (2).ttf');
    expect((await original.readAsBytes()).last, isNot(bytes.last));
    expect((await File(result.paths.single).readAsBytes()).last, bytes.last);
    final again = await player.importSubtitleFonts([alternate.path]);
    expect(again.added, 0);
    expect(again.existing, 1);
    expect(again.paths, result.paths);
    expect(await library.list().length, 2);
  });

  test('并发导入同一文件只写入一份，保留原有选择', () async {
    final file = await font(folder, '思源,简体.TTF');
    await player.setSubtitleFontName('系统字体');
    final results = await Future.wait([
      for (var i = 0; i < 3; i++) player.importSubtitleFonts([file.path]),
    ]);
    expect(results.map((result) => result.added).reduce((a, b) => a + b), 1);
    expect(await player.listSubtitleFonts(), ['思源，简体']);
    expect(player.subtitleFontName, '系统字体');
    expect(await library.list().length, 1);
  });

  test('源文件已消失或被截断，不影响本批其余字体且只更新一次播放器', () async {
    final file = await font(folder, '正常.ttf');
    final truncated = await font(folder, '不完整.ttf');
    final prefix = await truncated.open();
    final data = await prefix.read(1024);
    await prefix.close();
    await truncated.writeAsBytes(data);
    var updates = 0;
    player.addListener(() => updates++);
    final result = await player.importSubtitleFonts([
      truncated.path,
      file.path,
      p.join(folder.path, '不存在.otf'),
    ]);
    expect(result.failed, 2);
    expect(result.added, 1);
    expect(await player.listSubtitleFonts(), ['正常']);
    expect(updates, 1);
  });

  test('批量导入弹幕字体只应用最后一个可用文件并且与字幕共享库', () async {
    final first = await font(folder, '第一.ttf');
    final second = await font(folder, '第二.ttf');
    var updates = 0;
    player.addListener(() => updates++);
    final result = await player
        .importDanmakuFonts([first.path, second.path, 'missing.ttf']);
    expect(result.failed, 1);
    expect(result.added, 2);
    expect(updates, 1);
    expect(p.basename(player.danmakuFontFilePath), '第二.ttf');
    expect(await player.listSubtitleFonts(), unorderedEquals(['第一', '第二']));
    expect(await player.applyDanmakuFontFromLibrary('第一'), isTrue);
    expect(p.basename(player.danmakuFontFilePath), '第一.ttf');
    expect(await player.applyDanmakuFontFromLibrary('不存在'), isFalse);
    expect(await library.list().length, 2);
  });

  test('清空字体库仅删除字体，重置引用同一文件的弹幕和字幕，不影响原件或其他资料', () async {
    final source = await font(folder, '自用.ttf');
    await player.importSubtitleFontFile(source.path);
    await player.setExternalSubtitleFontName('自用');
    expect(await player.applyDanmakuFontFromLibrary('自用'), isTrue);
    final readme =
        await File(p.join(library.path, '说明.txt')).writeAsString('keep');
    final nested = await File(p.join(library.path, '备份', 'old.ttf'))
        .create(recursive: true);
    expect(await player.clearSubtitleFontCache(), isTrue);
    expect(await player.listSubtitleFonts(), isEmpty);
    expect(player.subtitleFontName, isEmpty);
    expect(player.externalSubtitleFontName, isEmpty);
    expect(player.subtitleFontDir, isEmpty);
    expect(player.danmakuFontFilePath, isEmpty);
    expect(player.danmakuFontFamily, isEmpty);
    expect(await source.exists(), isTrue);
    expect(await readme.readAsString(), 'keep');
    expect(await nested.exists(), isTrue);
  });

  test('清空字体库时保留无关的系统弹幕字体', () async {
    await player.setDanmakuFontFamily('系统字体');
    expect(await player.clearSubtitleFontCache(), isTrue);
    expect(player.danmakuFontFamily, '系统字体');
  });
  test('手动字体文件名与远程缓存命名相似时避免被自动清理', () async {
    final file = await font(folder, "np-remote-${'a' * 64}.ttf");
    final result = await player.importSubtitleFonts([file.path]);
    expect(result.added, 1);
    expect(p.basename(result.paths.single), endsWith(' (导入).ttf'));
  });
}
