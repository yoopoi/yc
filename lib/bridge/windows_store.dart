import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

final class _Blob extends Struct {
  @Uint32()
  external int length;
  external Pointer<Uint8> bytes;
}

// Both functions accept NULL for the optional description; no prompt, extra
// entropy or machine-wide protection. The result belongs to LocalFree.
typedef _NativeDpapi =
    Int32 Function(
      Pointer<_Blob>,
      Pointer<Void>,
      Pointer<_Blob>,
      Pointer<Void>,
      Pointer<Void>,
      Uint32,
      Pointer<_Blob>,
    );
typedef _Dpapi =
    int Function(
      Pointer<_Blob>,
      Pointer<Void>,
      Pointer<_Blob>,
      Pointer<Void>,
      Pointer<Void>,
      int,
      Pointer<_Blob>,
    );
final _crypt = DynamicLibrary.open('crypt32.dll');
final _protect = _crypt.lookupFunction<_NativeDpapi, _Dpapi>(
  'CryptProtectData',
);
final _unprotect = _crypt.lookupFunction<_NativeDpapi, _Dpapi>(
  'CryptUnprotectData',
);
final _localFree = DynamicLibrary.open('kernel32.dll')
    .lookupFunction<
      Pointer<Void> Function(Pointer<Void>),
      Pointer<Void> Function(Pointer<Void>)
    >('LocalFree');

Uint8List _dpapi(Uint8List bytes, {required bool encrypt}) {
  const forbidUi = 1;
  final input = calloc<_Blob>();
  final output = calloc<_Blob>();
  try {
    input.ref.length = bytes.length;
    input.ref.bytes = calloc<Uint8>(max(1, bytes.length));
    input.ref.bytes.asTypedList(bytes.length).setAll(0, bytes);
    final operation = encrypt ? _protect : _unprotect;
    if (operation(
          input,
          nullptr,
          nullptr,
          nullptr,
          nullptr,
          forbidUi,
          output,
        ) ==
        0) {
      throw FormatException(encrypt ? '无法加密本机配置' : '无法读取本机配置，请使用原 Windows 账户');
    }
    return Uint8List.fromList(output.ref.bytes.asTypedList(output.ref.length));
  } finally {
    if (input.ref.bytes != nullptr) {
      input.ref.bytes.asTypedList(bytes.length).fillRange(0, bytes.length, 0);
      calloc.free(input.ref.bytes);
    }
    if (output.ref.bytes != nullptr) {
      final buffer = output.ref.bytes.asTypedList(output.ref.length);
      buffer.fillRange(0, buffer.length, 0);
      _localFree(output.ref.bytes.cast());
    }
    calloc.free(input);
    calloc.free(output);
  }
}

String _decode(Uint8List bytes) {
  final plain = _dpapi(bytes, encrypt: false);
  try {
    return utf8.decode(plain);
  } finally {
    plain.fillRange(0, plain.length, 0);
  }
}

Uint8List _encode(String data) {
  final plain = utf8.encode(data);
  try {
    return _dpapi(plain, encrypt: true);
  } finally {
    plain.fillRange(0, plain.length, 0);
  }
}

/// Current-user DPAPI storage. Keep the previous settings.enc untouched.
/// A legacy profile must be migrated before the engine can create an identity.
class WindowsStore {
  WindowsStore({Directory? directory})
    : directory =
          directory ??
          Directory(p.join(Platform.environment['APPDATA']!, 'SyncDesk'));

  final Directory directory;
  File get _file => File(p.join(directory.path, 'settings.dpapi'));
  Future<void> _writer = Future.value();

  Future<bool> _exists() async {
    final type = await FileSystemEntity.type(_file.path, followLinks: false);
    if (type == FileSystemEntityType.file) return true;
    if (type != FileSystemEntityType.notFound) {
      throw const FormatException('本机配置文件路径无效');
    }
    final old = p.join(directory.path, 'settings.enc');
    if (await FileSystemEntity.type(old, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw const FormatException('检测到旧版 SyncDesk 配置，请先完成旧版配对数据迁移');
    }
    return false;
  }

  Future<String?> load() async {
    await _writer;
    if (!await _exists()) return null;
    final bytes = await _file.readAsBytes();
    return Isolate.run(() => _decode(bytes));
  }

  Future<void> save(String data) {
    final result = _writer.then((_) => _write(data));
    _writer = result.catchError((Object _) {});
    return result;
  }

  Future<void> _write(String data) async {
    await directory.create(recursive: true);
    await _exists();
    final encrypted = await Isolate.run(() => _encode(data));
    final file = _file;
    final suffix = Random.secure().nextInt(1 << 32);
    final temp = await File(
      '${file.path}.$pid.$suffix.part',
    ).create(exclusive: true);
    try {
      await temp.writeAsBytes(encrypted, flush: true);
      await temp.rename(file.path);
    } finally {
      if (await temp.exists()) await temp.delete();
    }
  }
}
