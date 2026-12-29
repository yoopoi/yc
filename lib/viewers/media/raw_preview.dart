import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

/// Extract a camera-rendered JPEG without loading or demosaicing the RAW.
/// DNG/NEF/ARW/CR2/RW2, RAF and CR3 use different containers, but their
/// standalone preview streams all carry the JPEG frame and scan markers.
/// Keep the original APP segments (including ICC profiles and orientation).
Future<Uint8List?> embeddedRawPreview(File file) {
  final path = file.path;
  return Isolate.run(() => _extract(path));
}

const _maxJpeg = 48 << 20;
const _pageSize = 256 << 10;
typedef _Preview = ({int offset, int length, int pixels});

Uint8List? _extract(String path) {
  try {
    final input = File(path).openSync();
    try {
      final source = _Source(input);
      final best = source.bestPreview();
      if (best == null || input.lengthSync() != source.size) return null;
      input.setPositionSync(best.offset);
      final bytes = input.readSync(best.length);
      return bytes.length == best.length ? bytes : null;
    } finally {
      input.closeSync();
    }
  } on FileSystemException {
    return null;
  } on FormatException {
    return null;
  }
}

class _Source {
  _Source(this.file) : size = file.lengthSync();

  final RandomAccessFile file;
  final int size;
  final _page = Uint8List(_pageSize);
  int _base = 0, _end = 0;
  // Limit repeated seeks on malformed input, independently of file length.
  int _budget = 512 << 20;

  void _load(int pos) {
    if (_budget <= 0 || pos < 0 || pos >= size) {
      throw const FormatException('Invalid RAW offset');
    }
    file.setPositionSync(pos);
    final count = file.readIntoSync(_page);
    if (count == 0) throw const FormatException('Truncated RAW');
    _budget -= count;
    _base = pos;
    _end = pos + count;
  }

  int operator [](int pos) {
    if (pos < _base || pos >= _end) _load(pos);
    return _page[pos - _base];
  }

  int _word(int pos) => this[pos] << 8 | this[pos + 1];

  int _findStart(int pos, int stop) {
    while (pos + 2 < stop) {
      // Two bytes of overlap cover SOI and the next marker across pages.
      if (pos < _base || pos + 2 >= _end) _load(pos);
      final limit = math.min(_end, stop) - _base - 2;
      if (limit <= 0) return -1;
      for (var i = pos - _base; i < limit; i++) {
        if (_page[i] == 0xff && _page[i + 1] == 0xd8 && _page[i + 2] == 0xff) {
          return _base + i;
        }
      }
      pos = _base + limit;
    }
    return -1;
  }

  _Preview? bestPreview() {
    _Preview? best;
    var attempts = 0;
    void inspect(int start, int stop) {
      var pos = start;
      while (attempts < 8192 && _budget > 0) {
        final offset = _findStart(pos, stop);
        if (offset < 0) return;
        attempts++;
        final candidate = _jpeg(offset);
        if (candidate == null) {
          // A damaged metadata length must not hide a later intact image.
          pos = offset + 2;
          continue;
        }
        final previous = best;
        if (previous == null ||
            candidate.pixels > previous.pixels ||
            candidate.pixels == previous.pixels &&
                candidate.length > previous.length) {
          best = candidate;
        }
        pos = offset + candidate.length;
      }
    }

    // Huge containers may put a preview after the sensor payload. Bound
    // scanning to the front and back, and honor RAF's explicit JPEG offset.
    try {
      if (size >= 92 &&
          String.fromCharCodes(file.readSync(16)) == 'FUJIFILMCCD-RAW ') {
        file.setPositionSync(84);
        final header = file.readSync(8);
        if (header.length != 8) return null;
        final fields = ByteData.sublistView(header);
        final offset = fields.getUint32(0), length = fields.getUint32(4);
        if (offset >= 92 && length >= 4 && offset + length <= size) {
          inspect(offset, offset + 3);
        }
      }
      final front = math.min(size, 256 << 20);
      inspect(0, front);
      if (front < size) inspect(math.max(front - 2, size - (64 << 20)), size);
    } on FormatException {
      // A damaged tail or exhausted I/O budget can still leave a good frame.
    }
    return best;
  }

  // Entropy-coded bytes can contain escaped FFs and restart markers. A
  // progressive image can have several scans separated by other segments.
  int _scanEnd(int pos, int limit) {
    while (pos < limit) {
      if (pos < _base || pos >= _end) _load(pos);
      final end = math.min(_end, limit) - _base;
      var i = pos - _base;
      while (i < end && _page[i] != 0xff) {
        i++;
      }
      pos = _base + i;
      if (i == end) continue;
      final marker = pos++;
      while (pos < limit && this[pos] == 0xff) {
        pos++;
      }
      if (pos == limit) break;
      final code = this[pos++];
      if (code == 0 || code >= 0xd0 && code <= 0xd7) continue;
      return marker;
    }
    return -1;
  }

  _Preview? _jpeg(int start) {
    final limit = math.min(size, start + _maxJpeg);
    var pos = start + 2;
    var pixels = 0, tables = 0, entropy = 0;
    var progressive = false;
    final components = <int, int>{};
    final covered = <int>{};
    // Reject SOF3 lossless sensor streams, high-bit-depth data and incomplete
    // thumbnails. Only 8-bit sequential and progressive DCT frames are useful.
    for (var segments = 0; segments < 2048 && pos + 1 < limit; segments++) {
      if (this[pos++] != 0xff) return null;
      while (pos < limit && this[pos] == 0xff) {
        pos++;
      }
      if (pos >= limit) return null;
      final code = this[pos++];
      if (code == 0xd9) {
        // Even an all-zero DC scan needs at least one Huffman code per
        // block. Reject implausible dimensions paired with only a few bytes.
        if (pixels == 0 ||
            covered.length != components.length ||
            entropy * 1024 < pixels) {
          return null;
        }
        return (offset: start, length: pos - start, pixels: pixels);
      }
      if (pos + 2 > limit) return null;
      final length = _word(pos);
      final end = pos + length;
      if (length < 2 || end > limit) return null;
      if (code == 0xc0 || code == 0xc1 || code == 0xc2) {
        if (pixels != 0 || length < 11 || this[pos + 2] != 8) return null;
        final height = _word(pos + 3), width = _word(pos + 5);
        pixels = width * height;
        progressive = code == 0xc2;
        final count = this[pos + 7];
        if (pixels == 0 ||
            pixels > 160000000 ||
            !const {1, 3, 4}.contains(count) ||
            length != 8 + 3 * count) {
          return null;
        }
        for (var i = pos + 8; i < end; i += 3) {
          final id = this[i], h = this[i + 1] >> 4, v = this[i + 1] & 15;
          final table = this[i + 2];
          if (components.containsKey(id) ||
              h < 1 ||
              h > 4 ||
              v < 1 ||
              v > 4 ||
              table > 3) {
            return null;
          }
          components[id] = table;
        }
      } else if (code == 0xdb) {
        if (length < 67) return null;
        for (var i = pos + 2; i < end;) {
          final table = this[i++], index = table & 15;
          if (index > 3 || table >> 4 > 1) return null;
          i += (table >> 4 == 0) ? 64 : 128;
          if (i > end) return null;
          tables |= 1 << index;
        }
      } else if (code == 0xda) {
        if (pixels == 0 || length < 8) return null;
        final count = this[pos + 2];
        if (count < 1 || count > components.length || length != 6 + count * 2) {
          return null;
        }
        final first = this[end - 3],
            last = this[end - 2],
            approx = this[end - 1];
        if (progressive
            ? first > last || last > 63 || (first == 0 ? last != 0 : count != 1)
            : first != 0 || last != 63 || approx != 0) {
          return null;
        }
        final scan = <int>{};
        for (var i = pos + 3; i < end - 3; i += 2) {
          final id = this[i], table = components[id];
          if (table == null || tables & (1 << table) == 0 || !scan.add(id)) {
            return null;
          }
        }
        if (first == 0 && approx >> 4 == 0) covered.addAll(scan);
        pos = _scanEnd(end, limit);
        if (pos <= end) return null;
        entropy += pos - end;
        continue;
      } else if (code == 0xc4) {
        if (length < 20) return null;
      } else if (code == 0xdd) {
        if (length != 4) return null;
      } else if (code != 0xfe && (code < 0xe0 || code > 0xef)) {
        return null;
      }
      // Skip APP1/APP2 and all other length-delimited payloads. A nested
      // thumbnail's EOI must not truncate the outer full-resolution image.
      pos = end;
    }
    return null;
  }
}
