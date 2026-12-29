import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../engine/storage.dart' show DropSource;

const _maxInput = 512 << 20;
const _maxOutput = 32 << 20;

/// Only accept the viewer's own temporary, local copy. A codec never gets a
/// network URL, a user-selected executable or access via a shell association.
Future<Uint8List?> windowsPhotoPreview(File file, int side) async {
  if (!Platform.isWindows || side <= 0) return null;
  Process? child;
  var finished = false;
  try {
    final parent = file.parent;
    if (!p.equals(parent.parent.path, Directory.systemTemp.path) ||
        !RegExp(
          r'^hardphoto-[a-zA-Z0-9_-]{4,128}$',
        ).hasMatch(p.basename(parent.path)) ||
        !RegExp(
          r'^original\.[a-zA-Z0-9]{1,16}$',
        ).hasMatch(p.basename(file.path)) ||
        file.path.length > 32767) {
      return null;
    }
    // DropSource checks the drive type, every reparse point, and file type.
    final item = await DropSource(file.path).describe();
    if (item['dir'] == true || item['size'] < 1 || item['size'] > _maxInput) {
      return null;
    }
    const testBin = String.fromEnvironment('SYNCDESK_TEST_PHOTO_BIN');
    final bin =
        !const bool.fromEnvironment('dart.vm.product') && testBin.isNotEmpty
        ? testBin
        : p.join(p.dirname(Platform.resolvedExecutable), 'bin');
    final exe = p.join(bin, 'SyncDeskPhoto.exe');
    if (!p.isAbsolute(exe) || !await File(exe).exists()) return null;
    final process = child = await Process.start(
      exe,
      const [],
      workingDirectory: bin,
    );
    unawaited(process.stderr.drain<void>());

    Future<Uint8List?> decode() async {
      // A length-prefixed UTF-16 path avoids quoting, code page and newline
      // ambiguity. Neither file paths nor pixels are written to logs.
      final request = ByteData(8 + 2 * file.path.length)
        ..setUint32(0, side.clamp(1, 4096), Endian.little)
        ..setUint32(4, file.path.length, Endian.little);
      request.buffer.asUint16List(8).setAll(0, file.path.codeUnits);
      process.stdin.add(request.buffer.asUint8List());
      await process.stdin.close();
      final buffer = BytesBuilder(copy: false);
      await for (final chunk in process.stdout) {
        if (buffer.length + chunk.length > _maxOutput) return null;
        buffer.add(chunk);
      }
      final code = await process.exitCode;
      finished = true;
      if (code != 0 || buffer.length < 4) return null;
      final data = buffer.takeBytes();
      if (data[0] != 0xff ||
          data[1] != 0xd8 ||
          data[data.length - 2] != 0xff ||
          data.last != 0xd9) {
        return null;
      }
      return data;
    }

    return await decode().timeout(const Duration(seconds: 16));
  } on Exception {
    // Unsupported codecs, malformed files, disappearing temp folders and
    // timeouts all fall through to the caller's embedded preview reader.
    return null;
  } finally {
    if (!finished && child != null && child.kill()) {
      await child.exitCode.timeout(
        const Duration(seconds: 2),
        onTimeout: () => -1,
      );
    }
  }
}
