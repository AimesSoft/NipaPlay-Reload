#!/usr/bin/env python3
"""Make Flutter's framework thinning verify one architecture per lipo call.

Xcode 27's lipo refuses `lipo <file> -verify_arch x86_64 arm64` ("-verify_arch
requires exactly one input file"); Flutter 3.44's thinFramework passes every
architecture of a universal macOS build in one call, so the build fails in
release_unpack_macos although the framework holds both. Single-architecture
builds are unaffected. The flutter tool snapshot is removed so the patched
source is compiled on the next `flutter` run.

Usage: patch-flutter-lipo-verify.py <flutter sdk root>
"""
import pathlib
import sys

ORIGINAL = """    final ProcessResult verifyResult = await environment.processManager.run(<String>[
      'lipo',
      frameworkBinaryPath,
      '-verify_arch',
      ...archList,
    ]);
"""

PATCHED = """    // Xcode 27's lipo takes one architecture per -verify_arch (NipaPlay CI patch).
    ProcessResult verifyResult = ProcessResult(0, 0, '', '');
    for (final String arch in archList.where((String a) => a.isNotEmpty)) {
      verifyResult = await environment.processManager.run(<String>[
        'lipo',
        frameworkBinaryPath,
        '-verify_arch',
        arch,
      ]);
      if (verifyResult.exitCode != 0) {
        break;
      }
    }
"""


def main() -> int:
    root = pathlib.Path(sys.argv[1]).resolve()
    source = root / 'packages/flutter_tools/lib/src/build_system/targets/darwin.dart'
    text = source.read_text(encoding='utf-8')
    if PATCHED in text:
        print(f'{source}: already verifies one architecture per lipo call')
        return 0
    if text.count(ORIGINAL) != 1:
        print(f'::notice::{source}: thinFramework differs from Flutter 3.44; not patched')
        return 0
    source.write_text(text.replace(ORIGINAL, PATCHED), encoding='utf-8')
    for name in ('flutter_tools.snapshot', 'flutter_tools.stamp'):
        (root / 'bin/cache' / name).unlink(missing_ok=True)
    print(f'{source}: patched; the flutter tool is rebuilt on its next run')
    return 0


if __name__ == '__main__':
    sys.exit(main())
