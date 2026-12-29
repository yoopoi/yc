part of 'preview.dart';

class Paragraph {
  final String text;
  final int level;
  final Uint8List? picture;
  Paragraph(this.text, {this.level = 0, this.picture});
}

class Pages extends Preview {
  final List<List<Paragraph>> pages;
  final bool slides;
  final bool partial;
  Pages(this.pages, {this.slides = false, this.partial = false});
}

typedef Cell = ({String value, String formula});

class Sheet {
  final String name;
  final rows = <({int number, Map<int, Cell> cells})>[];
  int columns = 0;
  Sheet(this.name);
}

class Workbook extends Preview {
  final List<Sheet> sheets;
  final bool partial;
  Workbook(this.sheets, this.partial);
}

// Office uses relationship IDs for presentation order, sheets and images.
Map<String, String> _rels(_Package book, String file) {
  final folder = p.posix.dirname(file);
  final relFile = '$folder/_rels/${p.posix.basename(file)}.rels';
  if (!book.entries.containsKey(relFile)) return {};
  return {
    for (final rel in book.xml(relFile).tags('Relationship'))
      if (rel.attr('TargetMode') != 'External' && rel.attr('Id') != null)
        rel.attr('Id')!: p.posix
            .normalize(p.posix.join('/$folder', rel.attr('Target') ?? ''))
            .substring(1),
  };
}

String _textRuns(XmlElement node) =>
    node.tags('t').map((e) => e.innerText).join();

List<Paragraph> _paragraphs(_Package book, String file, XmlElement body) {
  final rels = _rels(book, file);
  final result = <Paragraph>[];
  for (final child in body.childElements) {
    switch (child.name.local) {
      case 'p':
        final style =
            child.tags('pStyle').firstOrNull?.attr('val')?.toLowerCase() ?? '';
        final text = child.descendants
            .whereType<XmlElement>()
            .map(
              (e) => switch (e.name.local) {
                't' => e.innerText,
                'tab' => '\t',
                'br' => '\n',
                _ => '',
              },
            )
            .join();
        if (text.isNotEmpty) {
          final heading = style.startsWith('heading') || style == 'title';
          result.add(
            Paragraph(
              child.tags('numPr').isEmpty ? text : '•  $text',
              level: heading
                  ? (int.tryParse(style.substring(style.length - 1)) ?? 1)
                  : 0,
            ),
          );
        }
      case 'sp':
        final type = child.tags('ph').firstOrNull?.attr('type');
        final title = type == 'title' || type == 'ctrTitle';
        for (final item in child.tags('p')) {
          final text = _textRuns(item);
          if (text.isNotEmpty) {
            result.add(Paragraph(text, level: title ? 1 : 0));
          }
        }
      case 'tbl' || 'graphicFrame':
        for (final row in child.tags('tr')) {
          result.add(
            Paragraph(row.tags('tc').map(_textRuns).join('    │    ')),
          );
        }
    }
    for (final blip in child.tags('blip')) {
      final key = rels[blip.attr('embed')];
      final entry = book.entries[key];
      if (key == null ||
          entry == null ||
          !RegExp(r'\.(png|jpe?g)$', caseSensitive: false).hasMatch(key) ||
          entry.uncompressedSize > 2 << 20 ||
          entry.uncompressedSize > book.remaining) {
        result.add(Paragraph('〔图片未载入〕'));
      } else {
        result.add(Paragraph('', picture: book.read(key)));
      }
    }
    if (result.length > 20000) throw const FormatException('段落数量超过预览上限。');
  }
  return result;
}

Pages _word(_Package book) {
  const file = 'word/document.xml';
  final body = book.xml(file).tags('body').first;
  return Pages([_paragraphs(book, file, body)]);
}

List<String> _slideOrder(_Package book) {
  const file = 'ppt/presentation.xml';
  final rels = _rels(book, file);
  final files = <String>[];
  if (book.entries.containsKey(file)) {
    for (final id in book.xml(file).tags('sldId')) {
      final key = rels[id.getAttribute('r:id')];
      if (key != null) files.add(key);
    }
  }
  if (files.isEmpty) {
    final pattern = RegExp(r'^ppt/slides/slide(\d+)\.xml$');
    int number(String s) => int.tryParse(pattern.firstMatch(s)![1]!) ?? 0;
    files.addAll(book.entries.keys.where(pattern.hasMatch));
    files.sort((a, b) => number(a).compareTo(number(b)));
  }
  if (files.isEmpty) throw const FormatException('未找到幻灯片。');
  return files;
}

Pages _slides(_Package book) {
  final files = _slideOrder(book);
  final pages = <List<Paragraph>>[];
  for (final path in files.take(120)) {
    final root = book.xml(path);
    pages.add(_paragraphs(book, path, root.tags('spTree').firstOrNull ?? root));
  }
  return Pages(pages, slides: true, partial: pages.length != files.length);
}

int _column(String reference) {
  var result = 0;
  for (final unit in reference.toUpperCase().codeUnits.take(4)) {
    if (unit < 65 || unit > 90) break;
    result = result * 26 + (unit - 64);
  }
  return result - 1;
}

String columnName(int column) {
  var result = '';
  for (int i = column + 1; i > 0; i = (i - 1) ~/ 26) {
    result = String.fromCharCode(65 + (i - 1) % 26) + result;
  }
  return result;
}

Workbook _sheets(_Package book, {bool cover = false}) {
  const file = 'xl/workbook.xml';
  const sharedFile = 'xl/sharedStrings.xml';
  final shared = book.entries.containsKey(sharedFile)
      ? book.xml(sharedFile).tags('si').map(_textRuns).toList()
      : <String>[];
  final rels = _rels(book, file);
  final sheets = <Sheet>[];
  final tabs = book
      .xml(file)
      .tags('sheet')
      .where(
        (tab) =>
            !cover ||
            !const {'hidden', 'veryHidden'}.contains(tab.attr('state')),
      )
      .toList();
  var partial = tabs.length > 32;
  for (final tab in tabs.take(cover ? 1 : 32)) {
    final path =
        rels[tab.getAttribute('r:id')] ??
        'xl/worksheets/sheet${sheets.length + 1}.xml';
    final sheet = Sheet(tab.attr('name') ?? '表 ${sheets.length + 1}');
    sheets.add(sheet);
    var index = 0;
    for (final row in book.xml(path).tags('row')) {
      if (sheet.rows.length == (cover ? 6 : 3000)) {
        partial = true;
        break;
      }
      index = int.tryParse(row.attr('r') ?? '') ?? index + 1;
      final cells = <int, Cell>{};
      var column = -1;
      for (final c in row.tags('c')) {
        column = c.attr('r') == null ? column + 1 : _column(c.attr('r')!);
        if (column < 0 || column >= 64) {
          partial = true;
          continue;
        }
        final raw = c.tags('v').firstOrNull?.innerText ?? '';
        final stringIndex = int.tryParse(raw) ?? -1;
        final formula = c.tags('f').firstOrNull?.innerText ?? '';
        final value = switch (c.attr('t')) {
          's' =>
            stringIndex >= 0 && stringIndex < shared.length
                ? shared[stringIndex]
                : '',
          'inlineStr' => _textRuns(c),
          'b' => raw == '1' ? 'TRUE' : 'FALSE',
          _ => raw.isEmpty && formula.isNotEmpty ? '=$formula' : raw,
        };
        cells[column] = (value: value, formula: formula);
        sheet.columns = math.max(sheet.columns, column + 1);
      }
      if (cells.isNotEmpty) sheet.rows.add((number: index, cells: cells));
    }
  }
  if (sheets.isEmpty) throw const FormatException('未找到工作表。');
  return Workbook(sheets, partial);
}

/// Prefer the publisher's embedded cover. Otherwise send just enough content
/// to typeset a miniature page, first slide or first worksheet on the client.
/// Reads individual ZIP parts on a worker isolate, even in large slide decks.
Map<String, dynamic> officeCover(
  String path,
  String kind,
  bool Function(Uint8List) validImage,
) {
  final input = InputFileStream(path);
  try {
    final book = _Package.stream(input)..remaining = 9 << 20;
    for (final entry in book.entries.values) {
      if (entry.uncompressedSize <= 192 << 10 &&
          RegExp(
            r'^docProps/thumbnail\.(png|jpe?g)$',
            caseSensitive: false,
          ).hasMatch(entry.filename)) {
        try {
          final bytes = book.read(entry.filename);
          if (validImage(bytes)) {
            return {'data': base64Encode(bytes)};
          }
        } catch (_) {
          // A damaged optional cover should not suppress readable content.
        }
      }
    }
    String clip(String value, int limit) {
      final clean = value.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (clean.length <= limit) return clean;
      final count = (clean.codeUnitAt(limit - 1) & 0xfc00) == 0xd800
          ? limit - 1
          : limit;
      return clean.substring(0, count);
    }

    final lines = <String>[];
    if (kind == 'sheet') {
      final sheet = _sheets(book, cover: true).sheets.first;
      for (final row in sheet.rows) {
        lines.add(
          [
            for (int i = 0; i < math.min(4, sheet.columns); i++)
              clip(row.cells[i]?.value ?? '', 16),
          ].join('\t'),
        );
      }
      if (lines.isEmpty) lines.add(clip(sheet.name, 64));
    } else {
      final part = kind == 'slide'
          ? _slideOrder(book).first
          : 'word/document.xml';
      final page = book.xml(part);
      for (final paragraph in page.tags('p')) {
        final text = clip(_textRuns(paragraph), 80);
        if (text.isEmpty) continue;
        lines.add(text);
        if (lines.length >= 6) break;
      }
      if (lines.isEmpty) {
        final rels = _rels(book, part);
        for (final image in page.tags('blip')) {
          final key = rels[image.attr('embed')];
          final entry = book.entries[key];
          if (entry != null &&
              entry.uncompressedSize <= 192 << 10 &&
              RegExp(r'\.(png|jpe?g)$', caseSensitive: false).hasMatch(key!)) {
            final bytes = book.read(key);
            if (validImage(bytes)) return {'data': base64Encode(bytes)};
          }
        }
      }
    }
    return lines.isEmpty ? {} : {'lines': lines};
  } finally {
    input.closeSync();
  }
}
