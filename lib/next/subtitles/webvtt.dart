import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:nipa_harness/nipa_harness.dart';
import '../../utils/webvtt.dart';

String webVttToSrt(String text) {
  try {
    return convertWebVttToSrt(text);
  } on FormatException catch (error) {
    throw Failure(FailureCode.invalidInput, error.message);
  }
}

Future<String> prepareWebVtt(String path, Directory root) async {
  final text = webVttToSrt(await File(path).readAsString());
  final hash = sha256.convert(utf8.encode(text)).toString();
  final dir = await Directory('${root.path}/subtitles').create(recursive: true);
  final saved = File('${dir.path}/vtt-$hash.srt');
  if (!await saved.exists()) await saved.writeAsString(text, flush: true);
  return saved.path;
}
