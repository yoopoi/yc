import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:highlight/highlight.dart' as hl;
import 'package:http/http.dart' as http;
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:markdown/markdown.dart' as md;

import '../../ui/kit.dart' as ui;
import 'preview.dart';
export 'preview.dart' show supportsDocument;

part 'reader.dart';
part 'binary.dart';
part 'drawing.dart';
part 'workbook.dart';

// The Windows bridge registers the local CJK system font under this alias.
// CanvasKit cannot discover installed Windows fonts by their system names.
const _documentFamily = kIsWeb ? 'SyncUI' : null;
BorderSide get _line => BorderSide(color: ui.edge);
TextStyle get _caption =>
    TextStyle(fontFamily: _documentFamily, color: ui.sub, fontSize: 13);
TextStyle get _mono => TextStyle(
  fontFamily: 'monospace',
  fontFamilyFallback: const ['Consolas', 'Courier New', if (kIsWeb) 'SyncUI'],
  fontSize: 14,
  color: ui.ink,
);

/// Parent supplies navigation and an explicit download / external-open action.
class DocumentView extends StatefulWidget {
  const DocumentView({
    super.key,
    required this.name,
    required Uint8List this.bytes,
  }) : url = null,
       size = null;
  const DocumentView.remote({
    super.key,
    required this.name,
    required String this.url,
    required int this.size,
  }) : bytes = null;
  final String name;
  final Uint8List? bytes;
  final String? url;
  final int? size;
  @override
  State<DocumentView> createState() => _DocumentState();
}

class _DocumentState extends State<DocumentView> {
  late Future<Preview> preview = _load();
  http.Client? _client;
  int _generation = 0, _percent = 0;
  bool get _isDxf => widget.name.toLowerCase().endsWith('.dxf');

  Future<Preview> _load() async {
    final generation = ++_generation;
    _percent = 0;
    final name = widget.name;
    Future<Preview> parse(Uint8List data, int total) => supportsDocument(name)
        ? compute(parseDocument, (name, data))
        : compute(inspectPrefix, (boundedPrefix(data), total));
    final local = widget.bytes;
    if (local != null && !_isDxf) return parse(local, local.length);
    final size = local?.length ?? widget.size!;
    if (size <= 0) return PreviewMessage('文件为空');
    final uri = local == null ? Uri.parse(widget.url!) : null;
    final client = http.Client();
    _client = client;
    Future<Uint8List> read(int start, int end) async {
      if (start < 0 || end > size || start >= end) {
        throw const FormatException('文件读取范围无效。');
      }
      const timeout = Duration(seconds: 20);
      final partial = start != 0 || end != size;
      final req = http.Request('GET', uri!)..followRedirects = false;
      if (partial) req.headers['Range'] = 'bytes=$start-${end - 1}';
      final response = await client.send(req).timeout(timeout);
      final count = end - start;
      if (response.statusCode != (partial ? 206 : 200) ||
          response.contentLength != null && response.contentLength != count) {
        throw http.ClientException('读取失败');
      }
      final data = Uint8List(count);
      int received = 0;
      await for (final bytes in response.stream.timeout(timeout)) {
        if (received + bytes.length > count) {
          throw http.ClientException('文件已变更');
        }
        data.setRange(received, received + bytes.length, bytes);
        received += bytes.length;
      }
      if (received != count) throw http.ClientException('传输中断');
      return data;
    }

    try {
      if (_isDxf) {
        final Stream<List<int>> input;
        if (local != null) {
          input = Stream.value(local);
        } else {
          const timeout = Duration(seconds: 30);
          final req = http.Request('GET', uri!)..followRedirects = false;
          final response = await client.send(req).timeout(timeout);
          if (response.statusCode != 200 ||
              response.contentLength != null &&
                  response.contentLength != size) {
            throw http.ClientException('无法读取图纸');
          }
          input = response.stream.timeout(timeout);
        }
        return await readDxf(
          input,
          size,
          cancelled: () => !mounted || generation != _generation,
          progress: (bytes) {
            final percent = (bytes * 100 ~/ size).clamp(0, 99);
            if (mounted &&
                generation == _generation &&
                percent - _percent >= (ui.paperMode ? 10 : 2)) {
              setState(() => _percent = percent);
            }
          },
        );
      }
      if (name.toLowerCase().endsWith('.apk')) return await readApk(size, read);
      final limit = documentByteLimit(name);
      if (size > limit && !canReadPrefix(name)) {
        return PreviewMessage('该格式的内置预览上限为 ${limit >> 20} MiB。');
      }
      return await parse(await read(0, math.min(size, limit)), size);
    } on FormatException catch (e) {
      return PreviewMessage(e.message);
    } finally {
      client.close();
      if (identical(_client, client)) _client = null;
    }
  }

  @override
  void dispose() {
    _client?.close();
    super.dispose();
  }

  @override
  void didUpdateWidget(DocumentView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.name != oldWidget.name ||
        widget.bytes != oldWidget.bytes ||
        widget.url != oldWidget.url ||
        widget.size != oldWidget.size) {
      _client?.close();
      preview = _load();
    }
  }

  @override
  Widget build(BuildContext context) {
    // Keep the loaded future and all reader state when appearance changes.
    MediaQuery.platformBrightnessOf(context);
    return ColoredBox(
      color: ui.white,
      child: DefaultTextStyle(
        style: TextStyle(
          fontFamily: _documentFamily,
          color: ui.ink,
          fontSize: 15,
          height: 1.4,
        ),
        child: FutureBuilder<Preview>(
          key: ObjectKey(preview),
          future: preview,
          builder: (context, snapshot) {
            if (snapshot.hasError) {
              return Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _message('读取失败，请检查文件或设备连接后重试。'),
                    CupertinoButton(
                      onPressed: () => setState(() => preview = _load()),
                      child: const Text(
                        '重新加载',
                        style: TextStyle(fontFamily: _documentFamily),
                      ),
                    ),
                  ],
                ),
              );
            }
            return switch (snapshot.data) {
              null when _isDxf => Center(
                child: SizedBox(
                  width: 210,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      ui.txt('正在读取 DXF 图纸  $_percent%', c: ui.sub),
                      ui.gap,
                      ui.bar(_percent / 100),
                    ],
                  ),
                ),
              ),
              null => const Center(child: CupertinoActivityIndicator()),
              PreviewMessage m => _message(m.message),
              TextPreview t => _Reader(t),
              BinaryPreview b => _ByteView(b),
              Pages p => _PagesView(p),
              Workbook w => _WorkbookView(w),
              ApkInfo a => _apkView(a),
              Drawing d => _DrawingView(d),
              DwgPreview d => Column(
                children: [
                  _bar([_note('DWG   ·   ${d.version}   ·   内嵌预览图')]),
                  Expanded(
                    child: d.image == null
                        ? _message(
                            '图纸没有可读取的内嵌预览图。下载后使用 CAD 打开，或导出为 DXF 查看二维图元。',
                          )
                        : InteractiveViewer(
                            maxScale: 12,
                            child: Center(
                              child: _illustration(d.image!, '无法读取 DWG 内嵌图像。'),
                            ),
                          ),
                  ),
                ],
              ),
            };
          },
        ),
      ),
    );
  }
}

// Keep transparent document artwork on its original paper-colored backing
// without filtering the image or changing the surrounding reading surface.
Widget _illustration(Uint8List bytes, String fallback, {int? cacheWidth}) =>
    Image.memory(
      bytes,
      fit: BoxFit.contain,
      cacheWidth: cacheWidth,
      frameBuilder: (_, child, frame, _) =>
          frame == null ? child : ColoredBox(color: ui.onAccent, child: child),
      errorBuilder: (_, _, _) => Text(fallback, style: _caption),
    );

Widget _message(String text) => Center(
  child: Padding(
    padding: const EdgeInsets.all(28),
    child: Text(
      text,
      textAlign: TextAlign.center,
      style: TextStyle(color: ui.sub, fontSize: 15, height: 1.65),
    ),
  ),
);

Widget _bar(List<Widget> children) => Container(
  constraints: const BoxConstraints(minHeight: 48),
  decoration: BoxDecoration(
    color: ui.mist,
    border: Border(bottom: _line),
  ),
  padding: const EdgeInsets.symmetric(horizontal: 8),
  child: Row(children: children),
);

Widget _note(String text) => Expanded(
  child: Padding(
    padding: const EdgeInsets.symmetric(horizontal: 8),
    child: Text(
      text,
      overflow: TextOverflow.ellipsis,
      maxLines: 2,
      style: _caption,
    ),
  ),
);

Widget _button(
  String label,
  IconData icon,
  VoidCallback? action, {
  bool selected = false,
}) => Semantics(
  label: label,
  button: true,
  selected: selected,
  child: CupertinoButton(
    padding: EdgeInsets.zero,
    minimumSize: const Size.square(48),
    onPressed: action,
    child: Icon(
      icon,
      size: 19,
      color: action == null
          ? ui.adaptive(0xffa6b3c3, 0xff61738c)
          : selected
          ? ui.blue
          : ui.sub,
    ),
  ),
);

Widget _apkView(ApkInfo apk) {
  final entries = apk.fields.entries.toList();
  final permissions = apk.permissions.toList()..sort();
  return ListView.separated(
    padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
    itemCount: entries.length + permissions.length + 2,
    separatorBuilder: (_, _) => const SizedBox(height: 14),
    itemBuilder: (_, index) {
      if (index == 0) {
        return const Text(
          'Android 安装包',
          style: TextStyle(fontSize: 21, fontWeight: FontWeight.w600),
        );
      }
      if (index <= entries.length) {
        final entry = entries[index - 1];
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(width: 88, child: Text(entry.key, style: _caption)),
            Expanded(child: Text(entry.value)),
          ],
        );
      }
      if (index == entries.length + 1) {
        return Container(
          decoration: BoxDecoration(border: Border(top: _line)),
          padding: const EdgeInsets.only(top: 16),
          child: Text(
            '声明的权限   ·   ${permissions.length}',
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
          ),
        );
      }
      return Text(permissions[index - entries.length - 2], style: _mono);
    },
  );
}

class _PagesView extends StatefulWidget {
  const _PagesView(this.document);
  final Pages document;
  @override
  State<_PagesView> createState() => _PagesState();
}

class _PagesState extends State<_PagesView> {
  final controller = PageController();
  int index = 0;
  double size = 16;
  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final doc = widget.document;
    final count = doc.pages.length;
    return Column(
      children: [
        _bar([
          _note(
            doc.slides
                ? '内容预览  ${index + 1} / $count${doc.partial ? '（已截取）' : ''}'
                : 'Word   ·   图文预览',
          ),
          if (doc.slides) ...[
            _button(
              '上一页',
              LucideIcons.chevronLeft,
              index > 0 ? () => controller.jumpToPage(index - 1) : null,
            ),
            _button(
              '下一页',
              LucideIcons.chevronRight,
              index < count - 1 ? () => controller.jumpToPage(index + 1) : null,
            ),
          ] else ...[
            _button(
              '缩小字号',
              LucideIcons.minus,
              size > 12 ? () => setState(() => size -= 2) : null,
            ),
            _button(
              '增大字号',
              LucideIcons.plus,
              size < 26 ? () => setState(() => size += 2) : null,
            ),
          ],
        ]),
        Expanded(
          child: PageView.builder(
            controller: controller,
            itemCount: count,
            onPageChanged: (i) => setState(() => index = i),
            itemBuilder: (_, i) {
              final blocks = doc.pages[i];
              if (blocks.isEmpty) return _message('此页没有可读取的正文或图片。');
              return Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 840),
                  child: SelectableRegion(
                    selectionControls: cupertinoTextSelectionControls,
                    child: ListView.separated(
                      key: PageStorageKey(i),
                      padding: const EdgeInsets.fromLTRB(24, 26, 24, 48),
                      itemCount: blocks.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 14),
                      itemBuilder: (_, j) {
                        final part = blocks[j];
                        if (part.picture != null) {
                          return Center(
                            child: _illustration(
                              part.picture!,
                              '〔图片无法显示〕',
                              cacheWidth: 960,
                            ),
                          );
                        }
                        final heading = part.level > 0;
                        return Text(
                          part.text,
                          style: TextStyle(
                            fontSize:
                                size +
                                (heading
                                    ? part.level == 1
                                          ? 9
                                          : 4
                                    : 0),
                            height: heading ? 1.4 : 1.75,
                            fontWeight: heading
                                ? FontWeight.w600
                                : FontWeight.w400,
                          ),
                        );
                      },
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}
