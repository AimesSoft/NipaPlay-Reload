import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:nipa_harness/nipa_harness.dart';
import 'package:path/path.dart' as p;

import 'scan_disc_structure.dart';

const _videoExtensions = {
  '.mkv',
  '.mp4',
  '.avi',
  '.mov',
  '.m4v',
  '.ts',
  '.webm',
  '.wmv',
  '.flv'
};

typedef ScanEntry = ({
  String path,
  String? locator,
  int bytes,
  String modifiedAt,
  JsonMap? disc,
});

/// Enumerate an already authorised, canonical directory. The worker only
/// reads metadata. It cannot write to the catalogue or start a media probe.
/// After each batch it waits for the consumer, keeping the queue bounded even
/// when a single new video takes seconds to probe.
Stream<List<ScanEntry>> scanEntries(
  String root, {
  required Future<void> stopRequested,
  required void Function(FileSystemException) onListingError,
}) async* {
  final messages = ReceivePort();
  Isolate? worker;
  try {
    worker = await Isolate.spawn(_walk, (root, messages.sendPort),
        debugName: 'media-scan',
        onError: messages.sendPort,
        onExit: messages.sendPort);
    unawaited(stopRequested.then((_) => messages.close()));
    await for (final message in messages) {
      if (message == null) return;
      if (message is FileSystemException) {
        onListingError(message);
      } else if (message
          case (final List<ScanEntry> batch, final SendPort next)) {
        yield batch;
        next.send(null);
      } else {
        final error = message as List;
        throw RemoteError(error.first.toString(), error.last.toString());
      }
    }
  } finally {
    messages.close();
    worker?.kill(priority: Isolate.immediate);
  }
}

Future<void> _walk((String, SendPort) args) async {
  final (root, host) = args;
  final disc = ScanDiscStructure(root);
  final pending = <ScanEntry>[];
  String? previousFolder;
  JsonMap? discFacts;

  Future<void> flush() async {
    final next = ReceivePort();
    try {
      host.send((pending, next.sendPort));
      pending.clear();
      await next.first;
    } finally {
      next.close();
    }
  }

  final entries = Directory(root)
      .list(recursive: true, followLinks: false)
      .handleError(host.send, test: (error) => error is FileSystemException);
  await for (final entry in entries) {
    if (!_videoExtensions.contains(p.extension(entry.path).toLowerCase())) {
      continue;
    }
    // This isolate owns only the directory walk. Synchronous stat avoids
    // two round trips through the event queue per file on large volumes.
    final stat = FileStat.statSync(entry.path);
    if (stat.type != FileSystemEntityType.file) continue;
    String? locator;
    if (entry is! Link) {
      try {
        final resolved = File(entry.path).resolveSymbolicLinksSync();
        if (p.isWithin(root, resolved)) locator = resolved;
      } on FileSystemException {
        // The host checks unresolved paths and links again with its current
        // folder permissions before reusing any stored metadata.
      }
    }
    final folder = p.dirname(entry.path);
    if (folder != previousFolder) {
      discFacts = await disc.fileFacts(entry.path);
      previousFolder = folder;
    }
    pending.add((
      path: entry.path,
      locator: locator,
      bytes: stat.size,
      modifiedAt: stat.modified.toUtc().toIso8601String(),
      disc: discFacts,
    ));
    if (pending.length == 48) await flush();
  }
  if (pending.isNotEmpty) await flush();
}
