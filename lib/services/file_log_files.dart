/// Naming shared by the file log writer and its readers.
///
/// The writer creates one file per run named `<epochMillis>$fileLogExtension`.
library;

/// Extension of the log files the file log writer creates now.
const String fileLogExtension = '.txt';

/// Extensions a reader treats as log files: the current one and the legacy
/// `.log` used by earlier builds.
const List<String> readableFileLogExtensions = [fileLogExtension, '.log'];

/// Whether [path] names a log file by its extension (case-insensitive).
bool isFileLogPath(String path) {
  final lower = path.toLowerCase();
  return readableFileLogExtensions.any(lower.endsWith);
}
