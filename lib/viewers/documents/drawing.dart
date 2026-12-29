part of 'documents.dart';

class _DrawingView extends StatefulWidget {
  const _DrawingView(this.data);
  final Drawing data;
  @override
  State<_DrawingView> createState() => _DrawingState();
}

class _DrawingState extends State<_DrawingView> {
  final transform = TransformationController();
  final labelView = TransformationController();
  late final plan = _Plan(widget.data);
  Size viewport = Size.zero;
  String? layer;
  late final layers = widget.data.layers.toList()..sort();

  @override
  void initState() {
    super.initState();
    transform.addListener(_trackLabels);
  }

  // The extra margin in the label painter lets the cached layer move during a
  // gesture. Refresh only when panning past it or changing zoom substantially.
  void _trackLabels() {
    if (plan.labels.isEmpty) return;
    final zoom = transform.value.getMaxScaleOnAxis();
    final ratio = zoom / labelView.value.getMaxScaleOnAxis();
    final delta =
        (transform.toScene(Offset.zero) - labelView.toScene(Offset.zero)) *
        zoom;
    if (ratio < .8 ||
        ratio > 1.25 ||
        delta.dx.abs() > viewport.width / 4 ||
        delta.dy.abs() > viewport.height / 4 ||
        zoom == 1) {
      labelView.value = transform.value;
    }
  }

  @override
  void dispose() {
    transform.dispose();
    labelView.dispose();
    super.dispose();
  }

  void _scale(Size size, double factor) {
    final before = transform.value.getMaxScaleOnAxis();
    final ratio = (before * factor).clamp(1, 40) / before;
    final center = transform.toScene(size.center(Offset.zero));
    transform.value = transform.value.clone()
      ..translateByDouble(center.dx, center.dy, 0, 1)
      ..scaleByDouble(ratio, ratio, 1, 1)
      ..translateByDouble(-center.dx, -center.dy, 0, 1);
  }

  @override
  Widget build(BuildContext context) {
    final drawing = widget.data;
    final omitted = drawing.skipped;
    return LayoutBuilder(
      builder: (_, box) {
        final size = Size(box.maxWidth, box.maxHeight - 96);
        viewport = size;
        return Column(
          children: [
            _bar([
              _note(
                'DXF · 二维预览 · ${drawing.entities.length} 图元${omitted > 0 ? "（跳过 $omitted）" : ""}',
              ),
              _button('缩小', LucideIcons.minus, () => _scale(size, 0.75)),
              _button('放大', LucideIcons.plus, () => _scale(size, 1.5)),
              _button(
                '适合窗口',
                LucideIcons.maximize,
                () => transform.value = Matrix4.identity(),
              ),
            ]),
            Expanded(
              child: ColoredBox(
                color: ui.adaptive(0xfff9fcff, 0xff112239),
                child: InteractiveViewer(
                  transformationController: transform,
                  maxScale: 40,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      RepaintBoundary(
                        child: CustomPaint(
                          isComplex: true,
                          painter: _PlanPainter(plan, layer, ui.darkMode),
                        ),
                      ),
                      if (plan.labels.isNotEmpty)
                        RepaintBoundary(
                          child: CustomPaint(
                            painter: _PlanPainter(
                              plan,
                              layer,
                              ui.darkMode,
                              labelView,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
            SizedBox(
              height: 48,
              child: ListView.builder(
                scrollDirection: Axis.horizontal,
                itemCount: layers.length + 1,
                itemBuilder: (_, i) {
                  final option = i == 0 ? null : layers[i - 1];
                  return CupertinoButton(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    onPressed: () => setState(() => layer = option),
                    child: Text(
                      option ?? '全部图层',
                      style: TextStyle(
                        fontFamily: _documentFamily,
                        fontSize: 14,
                        color: layer == option ? ui.blue : ui.sub,
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        );
      },
    );
  }
}

class _Plan {
  final geometry = <String, List<Entity>>{};
  final labels = <Entity>[];
  late final Rect bounds;

  _Plan(Drawing drawing) {
    double x1 = double.infinity, y1 = x1, x2 = -x1, y2 = -x1;
    for (final e in drawing.entities) {
      if (e.label != null) {
        if (e.label!.isNotEmpty) labels.add(e);
      } else {
        (geometry[e.layer] ??= []).add(e);
      }
      for (final point in e.points) {
        x1 = math.min(x1, point.x - e.radius);
        x2 = math.max(x2, point.x + e.radius);
        y1 = math.min(y1, point.y - e.radius);
        y2 = math.max(y2, point.y + e.radius);
      }
    }
    bounds = Rect.fromLTRB(x1, y1, x2, y2);
  }
}

class _PlanPainter extends CustomPainter {
  final _Plan plan;
  final String? layer;
  final bool dark;
  final TransformationController? labelView;
  _PlanPainter(this.plan, this.layer, this.dark, [this.labelView])
    : super(repaint: labelView);

  @override
  void paint(Canvas canvas, Size size) {
    if (size.shortestSide < 32) return;
    final bounds = plan.bounds;
    final center = bounds.center;
    final ratio = math.min(
      (size.width - 32) / math.max(1e-9, bounds.width),
      (size.height - 32) / math.max(1e-9, bounds.height),
    );
    Offset screen(Point2 v) => Offset(
      size.width / 2 + (v.x - center.dx) * ratio,
      size.height / 2 - (v.y - center.dy) * ratio,
    );
    final pen = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0;
    final colors = dark
        ? const [
            Color(0xff78d6ff),
            Color(0xffffd882),
            Color(0xff9fe4ce),
            Color(0xffeef5ff),
            Color(0xfff29da8),
          ]
        : const [
            Color(0xff005c99),
            Color(0xff874708),
            Color(0xff076455),
            Color(0xff1c2a41),
            Color(0xffa02c49),
          ];
    final view = labelView;
    if (view != null) {
      final scale = view.value.getMaxScaleOnAxis();
      final visible = Rect.fromPoints(
        view.toScene(Offset(-size.width / 2, -size.height / 2)),
        view.toScene(Offset(size.width * 1.5, size.height * 1.5)),
      );
      final font = math.min(10.0, 16 / scale);
      // Limit text layout to distinct visible cells. Zooming reveals labels
      // that shared a cell in the overview, even late in a very large file.
      final cells = <(int, int)>{};
      for (final e in plan.labels) {
        if (layer != null && e.layer != layer) continue;
        final start = screen(e.points.first);
        if (!visible.contains(start)) continue;
        final cell = (
          (start.dx / (4 * font)).floor(),
          (start.dy / (1.5 * font)).floor(),
        );
        if (!cells.add(cell)) continue;
        final painter = TextPainter(
          text: TextSpan(
            text: e.label,
            style: TextStyle(
              fontFamily: _documentFamily,
              color: colors[e.layer.hashCode % colors.length],
              fontSize: font,
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        painter.paint(canvas, start - Offset(0, painter.height));
        painter.dispose();
        if (cells.length >= 600) break;
      }
      return;
    }
    // Batch by layer, bounding each path so very large drawings don't build
    // a single enormous native path. The layer filter skips unrelated batches.
    for (final entry in plan.geometry.entries) {
      if (layer != null && entry.key != layer) continue;
      pen.color = colors[entry.key.hashCode % colors.length];
      var path = Path();
      int count = 0;
      for (final e in entry.value) {
        final start = screen(e.points.first);
        if (e.radius > 0) {
          path.addArc(
            Rect.fromCircle(center: start, radius: e.radius * ratio),
            -e.angle,
            -e.sweep,
          );
        } else {
          path.moveTo(start.dx, start.dy);
          for (int i = 1; i < e.points.length; i++) {
            final point = screen(e.points[i]);
            path.lineTo(point.dx, point.dy);
          }
        }
        count += e.points.length;
        if (count >= 2048) {
          canvas.drawPath(path, pen);
          path = Path();
          count = 0;
        }
      }
      if (count > 0) canvas.drawPath(path, pen);
    }
  }

  @override
  bool shouldRepaint(_PlanPainter oldDelegate) =>
      plan != oldDelegate.plan ||
      labelView != oldDelegate.labelView ||
      layer != oldDelegate.layer ||
      dark != oldDelegate.dark;
}
