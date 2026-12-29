import 'thumbnail_format.dart';
import 'viewers/documents/preview.dart' show supportsDocument;

/// Local classification shared by the search filters, file browser and gallery.
/// Treat TypeScript as code, in agreement with the chat attachment viewer.
String chatFileType(String name) {
  final base = name.toLowerCase();
  final ext = base.substring(base.lastIndexOf('.') + 1);
  if (ext == 'ts' || base == 'cmakelists.txt') return 'code';
  if (ext == 'svg') return 'image';
  final kind = thumbnailKind(name);
  if (kind == 'video' || kind == 'image') return kind!;
  if (kind != null || _documents.contains(ext)) return 'document';
  if (_archives.contains(ext)) return 'archive';
  if (supportsDocument(name) || _code.contains(ext)) return 'code';
  return 'other';
}

final _documents = _types(
  'md markdown mdown txt csv tsv log rst rtf odt ods odp epub mobi pages key '
  'numbers dwg dxf wps et dps ofd tex srt vtt readme license dot dotm xlt '
  'xltm pps ppsm pot potm',
);
final _archives = _types(
  'zip zipx rar 7z tar gz tgz xz txz bz bz2 tbz tbz2 zst tzst lz lz4 lzma cab '
  'jar war apk apks aab ipa iso dmg br z cbz cbr',
);
final _code = _types(
  'zig ex exs erl hrl nim ipynb clj cljc cljs pas adb f90 f95 groovy styl '
  'astro cuh cu rkt cob coffee vala vhd vhdl rsx wgsl gradlew psql',
);

Set<String> _types(String suffixes) => suffixes.split(' ').toSet();

final _address = RegExp(
  r'''(?:https?://|www\.)[^\s<>"'\\\u0000-\u001f\u007f，。！？；：【】（）《》“”‘’、]+''',
  caseSensitive: false,
);
final _trailing = RegExp(r'[.,;!?:]+$');
final _prefix = RegExp(r'[a-zA-Z0-9_.@:/\\-]');

/// Indices refer to the original message. Copying and forwarding never use the
/// presentation text or the inferred scheme of a www link.
Iterable<({int start, int end, String url})> chatLinks(String text) sync* {
  for (final match in _address.allMatches(text)) {
    if (match.start > 0 && _prefix.hasMatch(text[match.start - 1])) continue;
    var display = match[0]!.replaceFirst(_trailing, '');
    for (final (left, right) in [('(', ')'), ('[', ']'), ('{', '}')]) {
      final excess =
          right.allMatches(display).length - left.allMatches(display).length;
      for (int i = 0; i < excess && display.endsWith(right); i++) {
        display = display.substring(0, display.length - 1);
      }
    }
    if (display.length > 4096 ||
        text.startsWith('\\', match.start + display.length)) {
      continue;
    }
    final url = display.toLowerCase().startsWith('www.')
        ? 'https://$display'
        : display;
    final uri = Uri.tryParse(url);
    if (uri == null ||
        !uri.hasAuthority ||
        uri.userInfo.isNotEmpty ||
        uri.host.isEmpty ||
        uri.authority.contains('@') ||
        !const {'http', 'https'}.contains(uri.scheme) ||
        uri.port < 1 ||
        uri.port > 65535) {
      continue;
    }
    yield (
      start: match.start,
      end: match.start + display.length,
      url: uri.toString(),
    );
  }
}
