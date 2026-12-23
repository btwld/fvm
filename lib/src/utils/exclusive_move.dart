import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart' show MoveFile;

import 'exceptions.dart';

typedef _NativeRename = Int32 Function(
  Int32,
  Pointer<Utf8>,
  Int32,
  Pointer<Utf8>,
  Uint32,
);
typedef _Rename = int Function(int, Pointer<Utf8>, int, Pointer<Utf8>, int);

/// A separate existence check followed by Directory.renameSync can replace
/// a directory created in between. Require the OS to enforce exclusion.
void moveDirectoryExclusively(String source, String destination) {
  final moved = using((arena) {
    if (Platform.isWindows) {
      return MoveFile(
            source.toNativeUtf16(allocator: arena),
            destination.toNativeUtf16(allocator: arena),
          ) !=
          0;
    }
    if (!Platform.isMacOS && !Platform.isLinux) return false;

    final libc = DynamicLibrary.process();
    final symbol = Platform.isMacOS ? 'renameatx_np' : 'renameat2';
    if (!libc.providesSymbol(symbol)) return false;
    final rename = libc.lookupFunction<_NativeRename, _Rename>(symbol);
    final currentDir = Platform.isMacOS ? -2 : -100; // AT_FDCWD
    final exclusive =
        Platform.isMacOS ? 4 : 1; // RENAME_EXCL / RENAME_NOREPLACE

    return rename(
          currentDir,
          source.toNativeUtf8(allocator: arena),
          currentDir,
          destination.toNativeUtf8(allocator: arena),
          exclusive,
        ) ==
        0;
  });
  if (!moved) {
    throw AppException(
      'Cannot safely move $source to $destination without overwriting files. '
      'Check both directories and move the SDK manually.',
    );
  }
}
