part of 'storage.dart';

// File.rename can replace a destination created by Explorer between an
// existence check and the rename. Use the OS no-replace operation instead.
Future<void> _publish(String temporary, String destination) async {
  final bool moved;
  if (Platform.isWindows) {
    final move = DynamicLibrary.open('kernel32.dll')
        .lookupFunction<
          Int32 Function(Pointer<Utf16>, Pointer<Utf16>),
          int Function(Pointer<Utf16>, Pointer<Utf16>)
        >('MoveFileW');
    String absolute(String path) =>
        path.startsWith(r'\\') ? path : r'\\?\' + path;
    moved = using(
      (arena) =>
          move(
            absolute(temporary).toNativeUtf16(allocator: arena),
            absolute(destination).toNativeUtf16(allocator: arena),
          ) !=
          0,
    );
  } else {
    final libc = DynamicLibrary.process();
    moved = using((arena) {
      final from = temporary.toNativeUtf8(allocator: arena);
      final to = destination.toNativeUtf8(allocator: arena);
      if (Platform.isMacOS || Platform.isIOS) {
        final rename = libc
            .lookupFunction<
              Int32 Function(Pointer<Utf8>, Pointer<Utf8>, Uint32),
              int Function(Pointer<Utf8>, Pointer<Utf8>, int)
            >('renamex_np');
        return rename(from, to, 4) == 0; // RENAME_EXCL
      }
      const cwd = -100, noReplace = 1;
      if (libc.providesSymbol('renameat2')) {
        final rename = libc
            .lookupFunction<
              Int32 Function(
                Int32,
                Pointer<Utf8>,
                Int32,
                Pointer<Utf8>,
                Uint32,
              ),
              int Function(int, Pointer<Utf8>, int, Pointer<Utf8>, int)
            >('renameat2');
        return rename(cwd, from, cwd, to, noReplace) == 0;
      }
      // Android API 24–29 lacks the bionic wrapper. The kernel numbers come
      // from the Android NDK asm/unistd*.h headers for each supported ABI.
      final number = switch (Abi.current()) {
        Abi.androidArm => 382,
        Abi.androidArm64 => 276,
        Abi.androidIA32 => 353,
        Abi.androidX64 => 316,
        _ => throw const FormatException('系统不支持安全写入文件'),
      };
      final rename = libc
          .lookupFunction<
            Long Function(
              Long,
              VarArgs<(IntPtr, Pointer<Utf8>, IntPtr, Pointer<Utf8>, IntPtr)>,
            ),
            int Function(int, int, Pointer<Utf8>, int, Pointer<Utf8>, int)
          >('syscall');
      return rename(number, cwd, from, cwd, to, noReplace) == 0;
    });
  }
  if (!moved) {
    if (await FileSystemEntity.type(destination, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw const FormatException('同名文件或目录已存在，请先重命名');
    }
    throw const FileSystemException('无法安全保存文件');
  }
}
