import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

part 'apk.dart';
part 'cad.dart';
part 'office.dart';
part 'remote.dart';

const _formats = {'docx', 'xlsx', 'pptx', 'dxf', 'dwg', 'apk'};

// The keys are highlight.dart grammars, not arbitrary file suffixes.
final _languages = {
  for (final group in const {
    'python': 'py pyw pyx pyi',
    'javascript': 'js mjs cjs jsx',
    'typescript': 'ts tsx mts cts',
    'dart': 'dart',
    'java': 'java',
    'kotlin': 'kt kts',
    'swift': 'swift',
    'objectivec': 'm mm',
    'cpp': 'cpp c cc cxx h hpp hh hxx ino',
    'cs': 'cs csx',
    'go': 'go',
    'rust': 'rs',
    'scala': 'scala sc',
    'lua': 'lua',
    'ruby': 'rb gemspec',
    'php': 'php phtml',
    'bash': 'sh bash zsh fish',
    'powershell': 'ps1 psm1 psd1',
    'dos': 'bat cmd',
    'perl': 'pl pm',
    'sql': 'sql',
    'xml': 'xml html htm xhtml svg xaml plist csproj pom svelte',
    'vue': 'vue',
    'css': 'css',
    'scss': 'scss sass',
    'less': 'less',
    'yaml': 'yml yaml',
    'json': 'json jsonl jsonc geojson',
    'ini': 'ini toml conf cfg .env env properties .gitconfig',
    'markdown': 'md markdown mdown',
    'diff': 'diff patch',
    'dockerfile': 'dockerfile',
    'makefile': 'makefile mk',
    'cmake': 'cmake cmakelists.txt',
    'gradle': 'gradle',
    'r': 'r',
    'julia': 'jl',
    'haskell': 'hs',
    'fsharp': 'fs fsx',
    'shell': 'shell',
    'graphql': 'graphql gql',
    'protobuf': 'proto',
    'solidity': 'sol',
    'vbnet': 'vb',
    'vbscript': 'vbs',
    'tex': 'tex',
    'x86asm': 'asm',
    'verilog': 'v sv',
    'glsl': 'glsl frag vert',
    'plaintext':
        'txt csv tsv log rst srt vtt readme license .gitignore .editorconfig',
  }.entries)
    for (final key in group.value.split(' ')) key: group.key,
};

String _key(String name) {
  final base = p.windows.basename(name).toLowerCase();
  return _languages.containsKey(base) ? base : base.split('.').last;
}

bool supportsDocument(String name) =>
    _formats.contains(_key(name)) || _languages.containsKey(_key(name));

sealed class Preview {}

class TextPreview extends Preview {
  final String language;
  final List<String> lines;
  final bool truncated;
  final List<md.Node>? markdown;
  TextPreview(this.language, this.lines, this.truncated, this.markdown);
}

class BinaryPreview extends Preview {
  BinaryPreview(this.bytes, this.totalBytes);
  final Uint8List bytes;
  final int totalBytes;
}

class PreviewMessage extends Preview {
  final String message;
  PreviewMessage(this.message);
}

// Called via compute on native Flutter. Keep platform APIs and UI objects out.
Preview parseDocument((String, Uint8List) input) {
  final (name, bytes) = input;
  if (!supportsDocument(name)) return inspectPrefix((bytes, bytes.length));
  final type = _key(name);
  if (bytes.isEmpty) return PreviewMessage('文件为空');
  if (type != 'dxf' && bytes.length > 32 << 20) {
    return PreviewMessage('该格式的内置预览上限为 32 MiB。');
  }
  try {
    return switch (type) {
      'dwg' => _dwg(bytes),
      'dxf' => _dxf(bytes),
      'docx' => _word(_Package(bytes)),
      'pptx' => _slides(_Package(bytes)),
      'xlsx' => _sheets(_Package(bytes)),
      'apk' => _apk(_Package(bytes)),
      _ => _text(bytes, _languages[type] ?? 'plaintext'),
    };
  } on FormatException catch (e) {
    return PreviewMessage(e.message);
  } catch (_) {
    return PreviewMessage('无法读取此文件。文件可能已加密、损坏，或使用了暂不支持的格式。');
  }
}

const fallbackByteLimit = 64 << 10;

// Unknown files may be very large. Copy only the inspected bytes before
// sending them to a worker, even if they are a small view of a large buffer.
Uint8List boundedPrefix(Uint8List bytes) {
  if (bytes.buffer.lengthInBytes <= fallbackByteLimit) return bytes;
  return Uint8List.fromList(
    Uint8List.sublistView(bytes, 0, math.min(bytes.length, fallbackByteLimit)),
  );
}

Preview inspectPrefix((Uint8List, int) input) {
  final data = boundedPrefix(input.$1);
  final total = input.$2;
  if (data.isEmpty) return PreviewMessage('文件为空');
  final partial = total > data.length;
  final bom = data.length >= 2 ? ByteData.sublistView(data).getUint16(0) : null;
  String raw;
  if (bom == 0xfeff || bom == 0xfffe) {
    if (!partial && data.length.isOdd) return BinaryPreview(data, total);
    raw = _decoded(data);
    if (partial &&
        raw.isNotEmpty &&
        raw.codeUnitAt(raw.length - 1) & 0xfc00 == 0xd800) {
      raw = raw.substring(0, raw.length - 1);
    }
    if (raw.runes.any((r) => r >= 0xd800 && r <= 0xdfff)) {
      return BinaryPreview(data, total);
    }
  } else {
    try {
      // A range may end midway through a UTF-8 character. Ignore only the
      // unfinished character, rejecting malformed sequences inside the range.
      final output = StringBuffer();
      final decoder = utf8.decoder.startChunkedConversion(
        StringConversionSink.fromStringSink(output),
      );
      decoder.add(data);
      if (!partial) decoder.close();
      raw = output.toString();
    } on FormatException {
      return BinaryPreview(data, total);
    }
  }
  if (raw.isEmpty ||
      RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f]').hasMatch(raw)) {
    return BinaryPreview(data, total);
  }
  return _textContent(raw, 'plaintext', partial);
}

String _decoded(Uint8List bytes) {
  if (bytes.length >= 2) {
    final data = ByteData.sublistView(bytes);
    final bom = data.getUint16(0);
    if (bom == 0xfeff || bom == 0xfffe) {
      final order = bom == 0xfeff ? Endian.big : Endian.little;
      return String.fromCharCodes(
        Iterable.generate(
          bytes.length ~/ 2 - 1,
          (i) => data.getUint16((i + 1) * 2, order),
        ),
      );
    }
  }
  return utf8.decode(bytes, allowMalformed: true);
}

TextPreview _text(Uint8List bytes, String language) {
  const maxBytes = 2 << 20;
  final truncated = bytes.length > maxBytes;
  final raw = _decoded(
    truncated ? Uint8List.sublistView(bytes, 0, maxBytes) : bytes,
  );
  return _textContent(raw, language, truncated);
}

TextPreview _textContent(String raw, String language, bool truncated) {
  if (raw.contains('\u0000')) throw const FormatException('无法以文本方式读取二进制内容。');
  final lines = <String>[];
  for (final line in LineSplitter.split(raw).take(80001)) {
    if (lines.length == 80000) {
      truncated = true;
      break;
    }
    if (line.length > 8192) truncated = true;
    lines.add(line.length <= 8192 ? line : '${line.substring(0, 8192)}…');
  }
  List<md.Node>? markdown;
  if (language == 'markdown' && raw.length <= 200000 && !truncated) {
    try {
      markdown = md.Document(
        encodeHtml: false,
        extensionSet: md.ExtensionSet.gitHubFlavored,
      ).parseLines(lines);
    } catch (_) {
      // Broken markup can still be inspected in source mode.
    }
  }
  return TextPreview(language, lines, truncated, markdown);
}

// Read only named in-memory parts. Never extract paths or follow external links.
class _Package {
  final entries = <String, ZipFileHeader>{};
  int remaining = 20 << 20;
  _Package(Uint8List input) : this.stream(InputMemoryStream(input));
  _Package.stream(InputStream input) {
    var count = 0;
    for (final h in ZipDirectory().headers(input, verify: true)) {
      if (++count > 30000) throw const FormatException('文件内的资源数量超过预览上限。');
      entries[h.filename] = h;
    }
  }

  Uint8List read(String name) {
    final entry = entries[name];
    if (entry == null) throw const FormatException('缺少必要的数据，无法预览此文件。');
    if ((entry.generalPurposeBitFlag & 1) != 0) {
      throw const FormatException('文档已加密，请使用原应用解密后打开。');
    }
    final n = entry.uncompressedSize;
    remaining -= n;
    if (n < 0 ||
        n > 6 << 20 ||
        entry.compressedSize > 8 << 20 ||
        remaining < 0) {
      throw const FormatException('文档解压后的内容超过内置预览上限。');
    }
    final bytes = entry.file!.getStream().toUint8List();
    if (bytes.length != n || getCrc32(bytes) != entry.crc32) {
      throw const FormatException('文件内容校验失败。');
    }
    return bytes;
  }

  XmlElement xml(String name) => _xml(read(name));
}

XmlElement _xml(Uint8List bytes) {
  final raw = _decoded(bytes);
  if (raw.contains('<!DOCTYPE') || '<'.allMatches(raw).length > 220000) {
    throw const FormatException('文档结构过于复杂，无法在应用内预览。');
  }
  return XmlDocument.parse(raw).rootElement;
}

extension _Tags on XmlElement {
  Iterable<XmlElement> tags(String tag) =>
      descendants.whereType<XmlElement>().where((e) => e.name.local == tag);
  String? attr(String key) =>
      attributes.where((a) => a.name.local == key).firstOrNull?.value;
}
