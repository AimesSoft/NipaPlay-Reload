// Keep dart:ffi out of the embedded Web application's dependency graph.
export 'sqlite_ffi_factory_stub.dart'
    if (dart.library.ffi) 'sqlite_ffi_factory_native.dart';
