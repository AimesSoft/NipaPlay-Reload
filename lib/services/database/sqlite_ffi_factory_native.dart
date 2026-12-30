import 'dart:ffi';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqlite3/open.dart';

/// The desktop database factory.
///
/// sqlite3 only looks for `libsqlite3.so` on Linux, a name distributions ship
/// in their development package. The runtime package our .deb and .rpm depend on
/// provides `libsqlite3.so.0`, so without this every database access fails on a
/// clean install (#1223).
final DatabaseFactory appDatabaseFactoryFfi = Platform.isLinux
    ? createDatabaseFactoryFfi(ffiInit: _initLinuxSqlite)
    : databaseFactoryFfi;

/// Runs in sqflite's worker isolate, so it must stay a top-level function.
void _initLinuxSqlite() {
  open.overrideFor(OperatingSystem.linux, openLinuxSqlite);
}

@visibleForTesting
DynamicLibrary openLinuxSqlite([
  DynamicLibrary Function(String name) load = DynamicLibrary.open,
]) {
  try {
    return load('libsqlite3.so');
    // DynamicLibrary.open reports a missing library as an ArgumentError.
    // ignore: avoid_catching_errors
  } on ArgumentError {
    return load('libsqlite3.so.0');
  }
}
