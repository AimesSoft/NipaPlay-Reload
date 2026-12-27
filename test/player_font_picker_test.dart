import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/constants/media_extensions.dart';
import 'package:nipaplay/player_menu/font_picker.dart';
import 'package:nipaplay/utils/font_library.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('nipaplay/font_folder');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory folder;
  late List<String> events;
  late Future<String?> Function() choose;

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    folder = await Directory.systemTemp.createTemp('font-picker-');
    events = [];
    choose = () async => folder.path;
    messenger.setMockMethodCallHandler(channel, (call) async {
      events.add(call.method);
      if (call.method == 'pick') return choose();
      return null;
    });
  });
  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
    if (await folder.exists()) await folder.delete(recursive: true);
  });

  Future<String?> pick() => pickPlayerFonts(
      folder: true,
      importFiles: (paths) async {
        events.add('copy');
        return FontImportResult(paths, added: paths.length);
      });

  test('字体多选和单选都能给 iOS 提供有效、限定范围的 UTI', () {
    expect(fontFileTypes.extensions!.map((ext) => '.$ext').toSet(),
        fontExtensions);
    expect(
        fontFileTypes.uniformTypeIdentifiers,
        unorderedEquals([
          'public.font',
          'public.truetype-ttf-font',
          'public.truetype-collection-font',
          'public.opentype-font',
          'public.opentype-collection-font',
        ]));
  });

  test('连点只打开一个窗口，取消后可以重试', () async {
    final reply = Completer<String?>();
    choose = () => reply.future;
    final first = pick();
    expect(await pick(), isNull);
    reply.complete(null);
    expect(await first, isNull);
    expect(events, ['pick']);
    choose = () async => folder.path;
    expect(await pick(), contains('没有'));
    expect(events, ['pick', 'pick', 'release']);
  });

  test('选中的目录只导入顶层字体，按结果提示，复制完成后才释放目录', () async {
    final font = await File(p.join(folder.path, '示例.TTF')).create();
    final collection = await File(p.join(folder.path, '字库.otc')).create();
    await File(p.join(folder.path, '说明.txt')).create();
    await File(p.join(folder.path, 'nested', 'nested.ttf'))
        .create(recursive: true);
    final message = await pickPlayerFonts(
        folder: true,
        importFiles: (paths) async {
          expect(paths, unorderedEquals([font.path, collection.path]));
          await Future<void>.delayed(Duration.zero);
          events.add('copy');
          expect(events, ['pick', 'copy']);
          return FontImportResult([font.path], added: 1, failed: 1);
        });
    expect(events, ['pick', 'copy', 'release']);
    expect(message, contains('已导入 1'));
    expect(message, contains('跳过 1'));
  });

  test('获取目录权限失败、目录已删除和复制失败都会有可见提示', () async {
    choose = () async => throw PlatformException(code: 'busy');
    expect(await pick(), contains('无法'));
    expect(events, ['pick']);
    choose = () async => folder.path;
    await File(p.join(folder.path, '字库.otc')).create();
    expect(
        await pickPlayerFonts(
            folder: true,
            importFiles: (paths) async {
              throw const FileSystemException('cannot save');
            }),
        contains('无法'));
    expect(events, ['pick', 'pick', 'release']);
    await folder.delete(recursive: true);
    expect(await pick(), contains('无法'));
    expect(events, ['pick', 'pick', 'release', 'pick', 'release']);
  });

  test('已在库中的文件可直接应用，重复导入不会虚报新增', () async {
    final font = await File(p.join(folder.path, 'Nipa.otf')).create();
    final message = await pickPlayerFonts(
      folder: true,
      danmaku: true,
      importFiles: (paths) async => FontImportResult([font.path]),
    );
    expect(message, contains('1 个已在字体库中'));
    expect(message, contains('已应用 Nipa.otf'));
    expect(message, isNot(contains('已导入')));
  });
}
