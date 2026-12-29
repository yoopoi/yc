part of 'preview.dart';

typedef ReadRange = Future<Uint8List> Function(int start, int end);

/// APK files often exceed 100 MiB. Only request the central directory,
/// the local manifest header and the compressed manifest. Ranges are half-open.
Future<ApkInfo> readApk(int size, ReadRange read) async {
  const invalid = FormatException('安装包目录或清单不完整，请下载后查看。');
  if (size < 22) throw invalid;
  final tailStart = math.max(0, size - 65557);
  final tail = await read(tailStart, size);
  final data = ByteData.sublistView(tail);
  int end = tail.length - 22;
  while (end >= 0 &&
      (data.getUint32(end, Endian.little) != ZipDirectory.eocdSignature ||
          end + 22 + data.getUint16(end + 20, Endian.little) != tail.length)) {
    end--;
  }
  if (end < 0) throw invalid;
  final count = data.getUint16(end + 10, Endian.little);
  final length = data.getUint32(end + 12, Endian.little);
  final first = data.getUint32(end + 16, Endian.little);
  if (length > 8 << 20 || count > 50000 || first + length != tailStart + end) {
    throw const FormatException('安装包目录超过预览限制或采用了 ZIP64。');
  }
  final directory = InputMemoryStream(
    first >= tailStart
        ? Uint8List.sublistView(tail, first - tailStart, end)
        : await read(first, first + length),
  );
  ZipFileHeader? manifest;
  final libraries = <String>[];
  for (int i = 0; i < count; i++) {
    if (directory.readUint32() != ZipFileHeader.signature) throw invalid;
    final entry = ZipFileHeader()..read(directory, verify: true);
    if (entry.filename == 'AndroidManifest.xml') {
      if (manifest != null) throw invalid;
      manifest = entry;
    }
    if (entry.filename.startsWith('lib/') && entry.filename.endsWith('.so')) {
      libraries.add(entry.filename);
    }
  }
  if (manifest == null ||
      manifest.uncompressedSize > 6 << 20 ||
      manifest.compressedSize > 6 << 20 ||
      manifest.uncompressedSize <= 0 ||
      manifest.compressedSize <= 0 ||
      manifest.generalPurposeBitFlag & 1 != 0) {
    throw invalid;
  }
  final start = manifest.localHeaderOffset;
  if (start < 0 || start + 30 + manifest.compressedSize > first) throw invalid;
  final header = ByteData.sublistView(await read(start, start + 30));
  if (header.getUint32(0, Endian.little) != 0x04034b50 ||
      header.getUint16(8, Endian.little) != manifest.compressionMethod) {
    throw invalid;
  }
  final offset =
      start +
      30 +
      header.getUint16(26, Endian.little) +
      header.getUint16(28, Endian.little);
  if (offset + manifest.compressedSize > first) throw invalid;
  final raw = await read(offset, offset + manifest.compressedSize);
  final bytes = switch (manifest.compressionMethod) {
    0 => raw,
    8 => const ZLibDecoder().decodeBytes(
      raw,
      raw: true,
      maxOutputSize: manifest.uncompressedSize,
      verify: true,
    ),
    _ => throw invalid,
  };
  if (bytes.length != manifest.uncompressedSize ||
      getCrc32(bytes) != manifest.crc32) {
    throw invalid;
  }
  return _manifest(bytes, libraries);
}

// DXF records may span network chunks. Feed the same parser on both hosts,
// giving Flutter time to paint and handle cancellation even on fast local I/O.
Future<Drawing> readDxf(
  Stream<List<int>> input,
  int size, {
  required bool Function() cancelled,
  required void Function(int bytes) progress,
}) async {
  final parser = DxfParser();
  var received = 0;
  final frame = Stopwatch()..start();
  await for (final chunk in input) {
    if (received + chunk.length > size) {
      throw const FormatException('图纸大小已改变，请重新打开。');
    }
    for (var offset = 0; offset < chunk.length; offset += 32768) {
      if (cancelled()) throw const FormatException('图纸已关闭');
      final end = math.min(offset + 32768, chunk.length);
      final part = chunk is Uint8List
          ? Uint8List.sublistView(chunk, offset, end)
          : Uint8List.fromList(chunk.sublist(offset, end));
      parser.add(part);
      received += part.length;
      if (frame.elapsedMilliseconds >= 7) {
        progress(received);
        await Future<void>.delayed(Duration.zero);
        frame.reset();
      }
    }
  }
  if (cancelled()) throw const FormatException('图纸已关闭');
  if (received != size) throw const FormatException('图纸未读取完整，请重新打开。');
  return parser.finish();
}

// Applies only to formats decoded from a single in-memory buffer.
int documentByteLimit(String name) {
  final key = _key(name);
  // Extra byte marks the preview as truncated when parsing the prefix.
  if (_languages.containsKey(key)) return (2 << 20) + 1;
  if (!_formats.contains(key)) return fallbackByteLimit;
  return 32 << 20;
}

bool canReadPrefix(String name) => !_formats.contains(_key(name));
