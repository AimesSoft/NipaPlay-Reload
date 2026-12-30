import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/services/database/sqlite_ffi_factory_native.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  final loaded = DynamicLibrary.process();

  test('a runtime-only sqlite install is found by its versioned name', () {
    final names = <String>[];
    final library = openLinuxSqlite((name) {
      names.add(name);
      if (name == 'libsqlite3.so') throw ArgumentError('not found');
      return loaded;
    });

    expect(library, same(loaded));
    expect(names, ['libsqlite3.so', 'libsqlite3.so.0']);
  });

  test('a bundled or development library keeps priority', () {
    final names = <String>[];
    openLinuxSqlite((name) {
      names.add(name);
      return loaded;
    });

    expect(names, ['libsqlite3.so']);
  });

  test('a machine without sqlite still reports the load failure', () {
    expect(
      () => openLinuxSqlite((name) => throw ArgumentError(name)),
      throwsArgumentError,
    );
  });

  test('the app factory opens a database through its worker isolate', () async {
    sqfliteFfiInit();
    final db = await appDatabaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);

    expect(await db.rawQuery('SELECT 1 AS one'), [
      {'one': 1},
    ]);
  });

  test(
    'the versioned library name resolves on Linux',
    () {
      final library = openLinuxSqlite((name) {
        if (name == 'libsqlite3.so') throw ArgumentError(name);
        return DynamicLibrary.open(name);
      });
      expect(library.providesSymbol('sqlite3_open_v2'), isTrue);
    },
    skip: Platform.isLinux ? false : 'Linux only',
  );
}
