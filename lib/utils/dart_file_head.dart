import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:crypto/crypto.dart';

const int defaultFileHeadHashBytes = 16 * 1024 * 1024;

/// The headless host and the Flutter fallback use the same bounded read.
/// Send just the path to the worker, never a 16 MiB payload or a list of ints.
Future<String> computeFileHeadMd5(
  String filePath, {
  int maxBytes = defaultFileHeadHashBytes,
  FileStat? stat,
}) async {
  if (maxBytes <= 0) throw ArgumentError.value(maxBytes, 'maxBytes');
  final info = stat ?? await File(filePath).stat();
  if (info.type != FileSystemEntityType.file) {
    throw FileSystemException('文件不存在', filePath);
  }
  final length = min(maxBytes, info.size);
  if (length <= 64 * 1024) return _read(filePath, length);
  return Isolate.run(() => _read(filePath, length), debugName: 'media-head');
}

Future<String> _read(String path, int length) async {
  final digest = await md5.bind(File(path).openRead(0, length)).single;
  return digest.toString();
}
