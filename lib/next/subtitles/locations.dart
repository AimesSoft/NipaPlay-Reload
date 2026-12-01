import 'package:nipa_harness/nipa_harness.dart';

import '../media/identity_store.dart';

/// A media library locator of a file on an SMB or WebDAV source
/// (`smb://<connection>/<share>/<path>`, `webdav://<connection>/<path>`).
/// Its subtitles are kept by file id like a local file's; the file itself
/// is never read or probed for them, and what is applied to it are the
/// library's own local copies (imported files).
bool isRemoteLibraryLocator(String locator) {
  final lower = locator.trimLeft().toLowerCase();
  return lower.startsWith('smb://') || lower.startsWith('webdav://');
}

/// A file's location on this device, for subtitle choices; [local]: a path
/// on this device's disks, else a remote locator.
typedef SubtitleFileLocation = ({String locator, bool local});

/// Where the file of [locations] (its `media_locations` rows) is on device
/// [ownerDeviceId], for subtitle choices: its local path first (as
/// `MediaService.readFile` has it), else its SMB or WebDAV library locator
/// ([isRemoteLibraryLocator]), an available one before one that is not.
/// Another source's locator (Jellyfin, Emby, a mesh peer) does not count:
/// playback never loads library subtitles for those. Null when the file has
/// no such location on this device.
SubtitleFileLocation? subtitleTargetLocator(
    Iterable<Map<String, Object?>> locations, String ownerDeviceId) {
  final mine = [
    for (final row in locations)
      if (row['owner_device_id'] == ownerDeviceId &&
          row['locator'] is String &&
          (row['locator'] as String).trim().isNotEmpty)
        row
  ];
  for (final row in mine) {
    if (row['source'] == 'local') {
      return (locator: row['locator'] as String, local: true);
    }
  }
  int rank(Map<String, Object?> row) => row['available'] == 0 ? 1 : 0;
  final remote = [
    for (final row in mine)
      if (isRemoteLibraryLocator(row['locator'] as String)) row
  ]..sort((a, b) => rank(a).compareTo(rank(b)));
  return remote.isEmpty
      ? null
      : (locator: remote.first['locator'] as String, local: false);
}

/// [subtitleTargetLocator] of the file entity [id] in [store]. Throws a
/// [Failure] when [id] is not a file or the file has no location on this
/// device; nothing is read from the file.
Future<SubtitleFileLocation> subtitleTargetOf(
    IdentityStore store, String id) async {
  final entity = await store.entity(id);
  if (entity['kind'] != 'file') {
    throw const Failure(
        FailureCode.invalidInput, 'entityId must reference a file.');
  }
  final target = subtitleTargetLocator(
      await store.locations(entity['id'] as String), store.ownerDeviceId);
  if (target == null) {
    throw const Failure(
        FailureCode.unavailable, 'File has no location on this device.');
  }
  return target;
}
