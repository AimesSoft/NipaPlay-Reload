import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/utils/dart_file_head.dart' as headless;
import 'package:nipaplay/utils/file_hash.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('computeFileHeadMd5 只使用前16MiB进行计算', () async {
    const headSize = defaultFileHeadHashBytes;
    final tempDir = await Directory.systemTemp.createTemp(
      'nipaplay-file-head-hash-test-',
    );
    addTearDown(() async {
      await tempDir.delete(recursive: true);
    });

    final file = File('${tempDir.path}/sample.bin');
    final headBytes = Uint8List(headSize);
    for (var i = 0; i < headSize; i++) {
      headBytes[i] = i % 251;
    }
    await file.writeAsBytes(headBytes);
    await file.writeAsBytes(Uint8List(4096), mode: FileMode.append, flush: true);

    final expected = md5.convert(headBytes).toString();
    final actual = await computeFileHeadMd5(file.path);
    expect(actual, expected);
    expect(await headless.computeFileHeadMd5(file.path), expected);
  });

  test('空文件与短文件使用实际长度，并发请求区分不同前缀', () async {
    final root = await Directory.systemTemp.createTemp('video-head-');
    addTearDown(() => root.delete(recursive: true));
    final file = await File('${root.path}/第 1 集.mkv').create();
    expect(await computeFileHeadMd5(file.path), md5.convert([]).toString());
    final bytes = Uint8List(128 * 1024)..fillRange(0, 128 * 1024, 43);
    await file.writeAsBytes(bytes);
    final hashes = await Future.wait([
      for (var i = 0; i < 8; i++)
        computeFileHeadMd5(file.path, maxBytes: i.isEven ? 3 : bytes.length),
    ]);
    final short = md5.convert(bytes.sublist(0, 3)).toString();
    final full = md5.convert(bytes).toString();
    expect(hashes, [for (var i = 0; i < 4; i++) ...[short, full]]);

    final modified = await file.lastModified();
    bytes[1]++;
    await file.writeAsBytes(bytes);
    await file.setLastModified(modified);
    expect(await computeFileHeadMd5(file.path), md5.convert(bytes).toString(),
        reason: '同名同大小、修改时间不变的文件也不能复用上次已完成的结果');
    await expectLater(computeFileHeadMd5(file.path, maxBytes: 0),
        throwsArgumentError);
  });

  test('computeFileHeadMd5 在文件不存在时抛错', () async {
    await expectLater(
      () => computeFileHeadMd5('/tmp/nipaplay-not-exists-${DateTime.now().microsecondsSinceEpoch}.bin'),
      throwsA(isA<FileSystemException>()),
    );
  });
}
