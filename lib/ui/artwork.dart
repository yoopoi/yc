part of 'kit.dart';

/// A static, vector illustration. The text, capacity and connection status
/// are separate widgets so these layers need no repaint during polling.
class DeviceBackdrop extends StatelessWidget {
  const DeviceBackdrop({super.key, required this.phone});
  final bool phone;

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: RepaintBoundary(child: CustomPaint(painter: _DeviceBackdrop(phone))),
  );
}

class _DeviceBackdrop extends CustomPainter {
  const _DeviceBackdrop(this.phone);
  final bool phone;
  @override
  void paint(Canvas c, Size size) {
    final k = math.min(size.width / 310, size.height / 150);
    c.translate(size.width - 155 * k, size.height / 2 - 75 * k);
    c.scale(k);
    final light = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = .85;
    for (int i = 0; i < 14; i++) {
      final d = i * 3.5;
      light.color = onAccent.withValues(alpha: .06 + i * .006);
      c.drawPath(
        Path()
          ..moveTo(-340, 120 + d)
          ..cubicTo(-130, 50 + d, -33, 236 - d, 170, 20 - d * 1.6),
        light,
      );
    }
    c.drawCircle(
      const Offset(83, 68),
      132,
      Paint()
        ..shader = const RadialGradient(
          colors: [Color(0x8139e3ff), Color(0x0039e3ff)],
        ).createShader(const Rect.fromLTWH(-49, -64, 264, 264)),
    );
    for (final s in [1.0, .72, .48]) {
      c.drawOval(
        Rect.fromCenter(
          center: const Offset(76, 126),
          width: 172 * s,
          height: 34 * s,
        ),
        light..color = onAccent.withValues(alpha: .16 / s),
      );
    }
    for (final pt in [
      const Offset(28, 41),
      const Offset(138, 92),
      const Offset(115, 17),
    ]) {
      c.drawCircle(pt, 1.6, Paint()..color = const Color(0xffc4faff));
      c.drawCircle(pt, 4, light..color = const Color(0x50ffffff));
    }
    c.translate(76, 126);
    c.drawOval(
      Rect.fromCenter(center: Offset.zero, width: phone ? 67 : 94, height: 13),
      Paint()
        ..color = const Color(0x701642c3)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 5),
    );
    void plate(Rect r, double radius, List<Color> colors) {
      c.drawRRect(
        RRect.fromRectAndRadius(r, Radius.circular(radius)),
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: colors,
          ).createShader(r),
      );
    }

    const steel = [
      Color(0xffeffbff),
      Color(0xff94b8f3),
      Color(0xffaccdff),
      Color(0xff5073cf),
    ];
    const rim = [Color(0xffffffff), Color(0xffe3f6ff), Color(0xff98b9f6)];
    if (!phone) {
      plate(const Rect.fromLTWH(-9, -26, 18, 22), 2, steel);
      plate(const Rect.fromLTWH(-26, -6, 52, 6), 3, steel);
      plate(const Rect.fromLTWH(-25, -7, 50, 4), 2, rim);
    } else {
      c.rotate(.20);
      c.skew(.025, -.09);
    }
    final outer = phone
        ? const Rect.fromLTWH(-30, -112, 60, 110)
        : const Rect.fromLTWH(-61, -102, 122, 82);
    final radius = phone ? 11.0 : 7.0;
    plate(outer.shift(const Offset(2, 2)), radius, steel);
    plate(outer, radius, rim);
    plate(outer.deflate(1.3), radius - 1, const [
      Color(0xff243d78),
      Color(0xff132751),
      Color(0xff4768b8),
    ]);
    final screen = outer.deflate(3.4);
    plate(screen, radius - 3, const [
      Color(0xffdffbff),
      Color(0xff68dbff),
      Color(0xff5376ff),
    ]);
    c.save();
    c.clipRRect(RRect.fromRectAndRadius(screen, Radius.circular(radius - 3)));
    c.translate(screen.left, screen.top);
    c.scale(screen.width / 100, screen.height / 100);
    void ribbon(Path p, List<Color> colors) {
      c.drawPath(
        p
          ..lineTo(104, 104)
          ..lineTo(-4, 104)
          ..close(),
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topLeft,
            end: const Alignment(.3, .8),
            colors: colors,
          ).createShader(const Rect.fromLTWH(0, 12, 100, 88)),
      );
    }

    ribbon(
      Path()
        ..moveTo(-4, 16)
        ..cubicTo(36, 11, 50, 89, 104, 41),
      const [Color(0xffcefaff), Color(0xff288aff), Color(0xff253dd5)],
    );
    ribbon(
      Path()
        ..moveTo(-4, 66)
        ..cubicTo(45, 26, 61, 73, 104, 3),
      const [Color(0xffd4ffff), Color(0xff5a9bff), Color(0xff112fbb)],
    );
    ribbon(
      Path()
        ..moveTo(-4, 91)
        ..cubicTo(43, 43, 80, 79, 104, 27),
      const [Color(0xffdcfdff), Color(0xff51dbff), Color(0xff2860ea)],
    );
    ribbon(
      Path()
        ..moveTo(-4, 78)
        ..cubicTo(33, 25, 61, 122, 104, 62),
      const [Color(0xffa9fdff), Color(0xff357cfe), Color(0xff1931c3)],
    );
    c.restore();
    if (phone) {
      c.drawCircle(
        const Offset(0, -104.5),
        1.65,
        Paint()..color = const Color(0xff122651),
      );
      c.drawRRect(
        RRect.fromLTRBR(-9, -9, 9, -7.5, const Radius.circular(1)),
        Paint()..color = onAccent,
      );
    }
  }

  @override
  bool shouldRepaint(_DeviceBackdrop old) => old.phone != phone;
}

enum QuickGlyph { folder, send, clipboard, network }

class ShortcutArt extends StatelessWidget {
  const ShortcutArt(this.glyph, {super.key, this.size = 40});
  final QuickGlyph glyph;
  final double size;

  @override
  Widget build(BuildContext context) {
    if (paperMode) {
      return SizedBox.square(
        dimension: size,
        child: Icon(
          switch (glyph) {
            QuickGlyph.folder => LucideIcons.folderOpen,
            QuickGlyph.send => LucideIcons.send,
            QuickGlyph.clipboard => LucideIcons.clipboardList,
            QuickGlyph.network => LucideIcons.radioTower,
          },
          color: ink,
          size: size * .7,
        ),
      );
    }
    return CustomPaint(size: Size.square(size), painter: _Shortcut(glyph));
  }
}

class _Shortcut extends CustomPainter {
  const _Shortcut(this.glyph);
  final QuickGlyph glyph;
  @override
  void paint(Canvas c, Size size) {
    c.scale(size.width / 44);
    void shape(Path path, int from, int to) {
      c.drawPath(
        path,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(from), Color(to)],
          ).createShader(path.getBounds()),
      );
    }

    void rect(double x, double y, double w, double h, double r, int a, int b) {
      shape(
        Path()..addRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(x, y, w, h),
            Radius.circular(r),
          ),
        ),
        a,
        b,
      );
    }

    final stroke = Paint()
      ..color = onAccent
      ..strokeWidth = 2.5
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;
    switch (glyph) {
      case QuickGlyph.folder:
        rect(3, 7, 17, 19, 4, 0xffffc64d, 0xffe88b13);
        rect(3, 11, 37, 26, 4, 0xffffb632, 0xffdf7304);
        rect(6, 15, 31, 15, 2, 0xfffffdf8, 0xffffebc0);
        shape(
          Path()
            ..moveTo(3, 33)
            ..lineTo(4.5, 21)
            ..quadraticBezierTo(5, 18, 9, 18)
            ..lineTo(39, 18)
            ..quadraticBezierTo(42, 18, 41.5, 22)
            ..lineTo(39.5, 34)
            ..quadraticBezierTo(39, 37, 36, 37)
            ..lineTo(7, 37)
            ..quadraticBezierTo(3, 37, 3, 33),
          0xffffe889,
          0xffffad13,
        );
      case QuickGlyph.send:
        shape(
          Path()
            ..moveTo(16, 25)
            ..lineTo(38, 7)
            ..lineTo(22, 33)
            ..lineTo(17, 39)
            ..close(),
          0xff87deff,
          0xff1758d7,
        );
        shape(
          Path()
            ..moveTo(5, 18)
            ..lineTo(38, 5)
            ..quadraticBezierTo(42, 4, 41, 8)
            ..lineTo(33, 36)
            ..quadraticBezierTo(32, 39, 29, 37)
            ..lineTo(19, 29)
            ..lineTo(35, 11)
            ..lineTo(16, 25)
            ..lineTo(5, 22)
            ..quadraticBezierTo(1, 20, 5, 18),
          0xff62dfff,
          0xff1659f6,
        );
      case QuickGlyph.clipboard:
        rect(7, 6, 30, 34, 6, 0xffc39aff, 0xff7551ea);
        rect(11, 10, 22, 26, 3, 0xffffffff, 0xffe2d6ff);
        rect(15, 4, 14, 8, 3, 0xffb399ff, 0xff683de0);
        for (int i = 0; i < 3; i++) {
          final y = 18.0 + 6 * i;
          c.drawLine(
            Offset(16, y),
            Offset(i == 2 ? 23 : 28, y),
            stroke..color = const Color(0xff8764ec),
          );
        }
      case QuickGlyph.network:
        shape(
          Path()..addOval(const Rect.fromLTWH(3, 3, 38, 38)),
          0xff47e4cf,
          0xff069786,
        );
        for (final r in [7.0, 12.0]) {
          for (final angle in [-.88, math.pi - .88]) {
            c.drawArc(
              Rect.fromCircle(center: const Offset(22, 22), radius: r),
              angle,
              1.76,
              false,
              stroke,
            );
          }
        }
        c.drawCircle(const Offset(22, 22), 3.2, Paint()..color = onAccent);
    }
  }

  @override
  bool shouldRepaint(_Shortcut old) => glyph != old.glyph;
}
