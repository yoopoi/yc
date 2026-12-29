import 'dart:math' as math;
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:lucide_icons_flutter/lucide_icons.dart';
import '../photo_formats.dart';

part 'artwork.dart';

final appearance = ValueNotifier<String>('system');
bool get darkMode =>
    !paperMode &&
    switch (appearance.value) {
      'dark' => true,
      'light' => false,
      _ =>
        WidgetsBinding.instance.platformDispatcher.platformBrightness ==
            Brightness.dark,
    };
Color adaptive(int light, int dark) => Color(darkMode ? dark : light);

final display = ValueNotifier((eink: false, power: false));
bool get paperMode => display.value.eink;
bool get reduceMotion => paperMode || display.value.power;

class DisplaySurface extends StatelessWidget {
  const DisplaySurface({super.key, required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: display,
    builder: (c, prefs, _) {
      final media = MediaQuery.of(c);
      return MediaQuery(
        data: media.copyWith(
          platformBrightness: darkMode ? Brightness.dark : Brightness.light,
          disableAnimations:
              media.disableAnimations || prefs.eink || prefs.power,
          highContrast: media.highContrast || prefs.eink,
          boldText: media.boldText || prefs.eink,
        ),
        child: ColorFiltered(
          colorFilter: prefs.eink
              ? const ColorFilter.matrix([
                  .32,
                  1.07,
                  .11,
                  0,
                  -85,
                  .32,
                  1.07,
                  .11,
                  0,
                  -85,
                  .32,
                  1.07,
                  .11,
                  0,
                  -85,
                  0,
                  0,
                  0,
                  1,
                  0,
                ])
              : const ColorFilter.mode(Color(0x00000000), BlendMode.srcOver),
          child: child,
        ),
      );
    },
  );
}

// "white" is the sheet surface. Filled buttons and saturated file
// badges use their own invariant foreground instead.
const onAccent = Color(0xffffffff);
Color get actionFill => adaptive(0xff1765de, 0xff2166da);
Color get blue => adaptive(0xff1766db, 0xff83b5ff);
Color get ink => adaptive(0xff17263e, 0xffe8eff9);
Color get sub => adaptive(0xff5c6c83, 0xffa6b6ca);
Color get edge => adaptive(0xffe1e8f1, 0xff304056);
Color get mist => adaptive(0xfff5f8fc, 0xff1b2738);
Color get white => adaptive(0xffffffff, 0xff101722);
Color get canvasTone => paperMode ? white : adaptive(0xfff4f7fc, 0xff101722);
Color get sheetTone => paperMode ? white : adaptive(0xffffffff, 0xff182333);
Color get pale => adaptive(0xffeaf3ff, 0xff203958);
Color get green => adaptive(0xff0c9466, 0xff52dbab);
Color get red => adaptive(0xffc63741, 0xffff888d);
const gap = SizedBox(width: 10, height: 10);
const space = SizedBox(width: 18, height: 18);
const tiny = SizedBox(width: 5, height: 5);
Widget get line => ColoredBox(
  color: paperMode ? ink : edge,
  child: const SizedBox(height: 1, width: double.infinity),
);
TextStyle style([
  double size = 14,
  Color? color,
  FontWeight weight = FontWeight.w400,
]) => TextStyle(
  fontFamily: kIsWeb ? 'SyncUI' : null,
  fontSize: paperMode ? math.max(13.0, size) : size,
  color: paperMode && color != onAccent ? ink : (color ?? ink),
  fontWeight: paperMode && weight == FontWeight.w400 ? FontWeight.w500 : weight,
  height: 1.4,
  letterSpacing: 0,
);
Widget txt(
  String s, {
  Color? c,
  double size = 14,
  bool bold = false,
  int lines = 1,
}) => Text(
  s,
  maxLines: lines,
  overflow: TextOverflow.ellipsis,
  style: style(size, c, bold ? FontWeight.w600 : FontWeight.w400),
);
String bytes(num? value) {
  if (value == null) return '—';
  double s = value.toDouble();
  int i = 0;
  while (s >= 1024 && i < 4) {
    s /= 1024;
    i++;
  }
  return '${s.toStringAsFixed(i == 0 || s > 100 ? 0 : 1)} ${["B", "KB", "MB", "GB", "TB"][i]}';
}

String when(int? time) {
  if (time == null) return '—';
  final d = DateTime.fromMillisecondsSinceEpoch(time).toLocal();
  String n(int v) => v.toString().padLeft(2, '0');
  final date = DateUtilsLocal.same(d, DateTime.now())
      ? '今天'
      : '${d.year}/${n(d.month)}/${n(d.day)}';
  return '$date ${n(d.hour)}:${n(d.minute)}';
}

abstract final class DateUtilsLocal {
  static bool same(DateTime a, DateTime b) =>
      a.year == b.year && a.month == b.month && a.day == b.day;
}

BoxDecoration box({Color? color, double r = 12, bool border = true}) =>
    BoxDecoration(
      color: color ?? white,
      borderRadius: BorderRadius.circular(r),
      border: border ? Border.all(color: paperMode ? ink : edge) : null,
    );

class Hit extends StatefulWidget {
  const Hit(
    this.child,
    this.action, {
    super.key,
    this.hover,
    this.hint,
    this.radius = 9,
    this.secondary,
  });
  final Widget child;
  final VoidCallback? action, secondary;
  final Color? hover;
  final double radius;
  final String? hint;
  @override
  State<Hit> createState() => _Hit();
}

class _Hit extends State<Hit> {
  bool over = false, down = false, focused = false;
  @override
  Widget build(BuildContext context) {
    final enabled = widget.action != null;
    return Semantics(
      button: true,
      label: widget.hint,
      enabled: widget.action != null,
      child: FocusableActionDetector(
        enabled: enabled,
        mouseCursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
        onShowHoverHighlight: (v) => setState(() => over = v),
        onShowFocusHighlight: (v) {
          setState(() => focused = v);
          if (v) {
            Scrollable.ensureVisible(context, alignment: .5);
          }
        },
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              widget.action?.call();
              return null;
            },
          ),
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.action,
          onSecondaryTap: widget.secondary,
          // A mouse press can pause before a drag. Reserve the desktop
          // context menu for the secondary button.
          onLongPress: kIsWeb ? null : widget.secondary,
          onTapDown: (_) => setState(() => down = true),
          onTapUp: (_) => setState(() => down = false),
          onTapCancel: () => setState(() => down = false),
          child: AnimatedContainer(
            duration: reduceMotion
                ? Duration.zero
                : const Duration(milliseconds: 100),
            foregroundDecoration: focused && enabled
                ? BoxDecoration(
                    border: Border.all(color: paperMode ? ink : blue, width: 2),
                    borderRadius: BorderRadius.circular(widget.radius),
                  )
                : null,
            // BoxDecoration.lerp fades a null fill using only the tint's
            // alpha. Interpolating from transparent black also darkens RGB.
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(widget.radius),
              color: down && enabled
                  ? (widget.hover ?? adaptive(0xffdfeaff, 0xff2b507e))
                  : over && enabled
                  ? widget.hover ?? pale
                  : null,
            ),
            child: widget.child,
          ),
        ),
      ),
    );
  }
}

Widget hoverTip(String label, Widget child) => RawTooltip(
  semanticsTooltip: null,
  hoverDelay: const Duration(milliseconds: 480),
  triggerMode: TooltipTriggerMode.manual,
  ignorePointer: true,
  tooltipBuilder: (context, animation) => FadeTransition(
    opacity: animation,
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: box(r: 7, color: sheetTone),
      child: txt(label, size: 12),
    ),
  ),
  child: child,
);
Widget iconBtn(
  IconData icon,
  String name,
  VoidCallback? action, {
  Color? c,
  bool small = false,
}) {
  final hit = Hit(
    SizedBox.square(
      dimension: small ? 36 : 48,
      child: Icon(
        icon,
        size: small ? 17 : 20,
        color: action == null ? adaptive(0xffb1bdcd, 0xff55667f) : c ?? sub,
      ),
    ),
    action,
    hint: name,
  );
  return hoverTip(name, hit);
}

Widget button(
  IconData icon,
  String title,
  VoidCallback? action, {
  bool primary = false,
  Color? color,
  bool compact = false,
}) {
  final c = color ?? (primary ? onAccent : blue);
  return DecoratedBox(
    decoration: box(
      color: primary ? (paperMode ? ink : actionFill) : white,
      r: 9,
      border: !primary,
    ),
    child: Hit(
      Container(
        constraints: BoxConstraints(minHeight: compact ? 37 : 48),
        padding: const EdgeInsets.symmetric(horizontal: 14),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 17, color: c),
            const SizedBox(width: 8),
            Flexible(child: txt(title, c: c, size: 13, bold: true)),
          ],
        ),
      ),
      action,
      hover: primary
          ? (paperMode ? ink : adaptive(0xff145ed0, 0xff1b58be))
          : mist,
    ),
  );
}

Widget section(String title, {Widget? action}) => Row(
  children: [
    Expanded(child: txt(title, size: 17, bold: true)),
    ?action,
  ],
);
Widget statusDot(bool online) => Container(
  width: 8,
  height: 8,
  decoration: BoxDecoration(
    shape: BoxShape.circle,
    color: paperMode
        ? (online ? ink : white)
        : online
        ? green
        : const Color(0xffa8b5c6),
    border: paperMode ? Border.all(color: ink) : null,
  ),
);
Widget bar(double fraction, {Color? color}) => ClipRRect(
  borderRadius: BorderRadius.circular(8),
  child: ColoredBox(
    color: paperMode
        ? const Color(0xffc6c6c6)
        : adaptive(0xffe4ecf6, 0xff34465e),
    child: Align(
      alignment: Alignment.centerLeft,
      child: FractionallySizedBox(
        widthFactor: fraction.clamp(0, 1),
        child: ColoredBox(
          color: paperMode ? ink : color ?? blue,
          child: const SizedBox(height: 5),
        ),
      ),
    ),
  ),
);
Widget tile(
  IconData icon,
  String title,
  String? subtitle,
  VoidCallback? action, {
  Widget? end,
  Color? color,
  int titleLines = 1,
}) => Hit(
  Padding(
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
    child: Row(
      children: [
        Container(
          width: 36,
          height: 36,
          decoration: box(
            color: (color ?? blue).withValues(alpha: darkMode ? .16 : .09),
            border: false,
            r: 9,
          ),
          child: Icon(icon, color: color ?? blue, size: 18),
        ),
        gap,
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              txt(title, bold: true, lines: titleLines),
              if (subtitle != null) ...[
                const SizedBox(height: 3),
                txt(subtitle, c: sub, size: 12, lines: 4),
              ],
            ],
          ),
        ),
        tiny,
        end ??
            (action != null
                ? Icon(LucideIcons.chevronRight, size: 16, color: sub)
                : const SizedBox.shrink()),
      ],
    ),
  ),
  action,
);

Widget brand(double size) => Image.asset(
  'assets/brand/syncdesk.png',
  width: size,
  height: size,
  filterQuality: FilterQuality.medium,
  excludeFromSemantics: true,
);

class DeviceArt extends StatelessWidget {
  const DeviceArt({super.key, this.phone = false, this.width = 140});
  final bool phone;
  final double width;
  @override
  Widget build(BuildContext context) => paperMode
      ? SizedBox(
          width: width,
          height: width * .79,
          child: Icon(
            phone ? LucideIcons.smartphone : LucideIcons.monitor,
            color: ink,
            size: width * .52,
          ),
        )
      : CustomPaint(size: Size(width, width * .79), painter: _Device(phone));
}

class _Device extends CustomPainter {
  const _Device(this.phone);
  final bool phone;
  @override
  void paint(Canvas c, Size size) {
    c.scale(size.width / 172);
    c.drawOval(
      const Rect.fromLTWH(23, 119, 128, 6),
      Paint()
        ..color = const Color(0x22204c9f)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4),
    );
    final body = phone
        ? const Rect.fromLTWH(55, 6, 62, 118)
        : const Rect.fromLTWH(9, 11, 154, 96);
    final corners = phone ? 13.0 : 7.0;
    void fill(Rect r, double round, List<Color> colors) {
      c.drawRRect(
        RRect.fromRectAndRadius(r, Radius.circular(round)),
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: colors,
          ).createShader(r),
      );
    }

    if (!phone) {
      fill(const Rect.fromLTWH(74, 100, 24, 20), 2, [
        const Color(0xff72849b),
        const Color(0xffd3dfea),
      ]);
      fill(const Rect.fromLTWH(56, 118, 60, 4), 2, [
        const Color(0xff7a92b2),
        const Color(0xffcfdaec),
      ]);
    }
    fill(body, corners, [
      const Color(0xff677d99),
      const Color(0xff223657),
      const Color(0xff081832),
    ]);
    final screen = body.deflate(3.8);
    fill(screen, corners - 3, [
      const Color(0xffb4f0ff),
      const Color(0xff6ac7fc),
      const Color(0xff226bf2),
    ]);
    c.save();
    c.clipRRect(RRect.fromRectAndRadius(screen, Radius.circular(corners - 3)));
    c.translate(screen.left, screen.top);
    c.scale(screen.width / 148, screen.height / 90);
    for (var i = 0; i < 6; i++) {
      final d = i * 8.0;
      final wave = Path()
        ..moveTo(-20, 76 + d)
        ..cubicTo(50, 96 - d, 42 + d, -65 + d, 105 + d, 24 + d)
        ..cubicTo(134, 60 + d, 153, 20 + d, 175, 8 + d)
        ..lineTo(180, 145)
        ..lineTo(-30, 145)
        ..close();
      final rect = Rect.fromLTWH(0, d, 125, 80);
      c.drawPath(
        wave,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: i.isEven
                ? [
                    const Color(0xffddfbff),
                    const Color(0xff2e9bff),
                    const Color(0xff1641d2),
                  ]
                : [
                    const Color(0xff49baff),
                    const Color(0xff194ce3),
                    const Color(0xff1925ae),
                  ],
          ).createShader(rect),
      );
    }
    c.restore();
    if (phone) {
      c.drawCircle(
        const Offset(86, 14),
        2,
        Paint()..color = const Color(0xff17263e),
      );
      fill(const Rect.fromLTWH(76, 115, 20, 2), 1, [onAccent, onAccent]);
    } else {
      fill(const Rect.fromLTWH(13, 97, 146, 6), 1, [
        const Color(0xffd9efff),
        const Color(0xffc2dafa),
      ]);
      for (var i = 0; i < 6; i++) {
        fill(Rect.fromLTWH(69 + i * 6, 98.5, 3, 3), .6, [
          i == 2 ? const Color(0xffffb62a) : blue,
          i == 4 ? green : blue,
        ]);
      }
    }
  }

  @override
  bool shouldRepaint(_Device old) => phone != old.phone;
}

class FileArt extends StatelessWidget {
  const FileArt(
    this.file, {
    super.key,
    this.size = 38,
    this.faded = false,
    this.progress,
    this.thumbnail,
  });
  final Widget? thumbnail;
  final Map file;
  final double size;
  final double? progress;
  final bool faded;
  @override
  Widget build(BuildContext context) {
    final ext = file['name'].toString().toLowerCase().split('.').last;
    final (icon, color) = switch (ext) {
      'jpg' ||
      'jpeg' ||
      'png' ||
      'gif' ||
      'svg' ||
      'webp' => (LucideIcons.image, adaptive(0xff8a62ed, 0xffb99aff)),
      _ when cameraExtensions.contains(ext) => (
        LucideIcons.image,
        adaptive(0xff8a62ed, 0xffb99aff),
      ),
      'mp4' ||
      'mov' ||
      'avi' ||
      'mkv' ||
      'webm' => (LucideIcons.film, adaptive(0xffe45688, 0xffff91bb)),
      'doc' || 'docx' || 'md' => (LucideIcons.fileText, blue),
      'xls' ||
      'xlsx' ||
      'csv' => (LucideIcons.sheet, adaptive(0xff12986b, 0xff54d4ab)),
      'ppt' ||
      'pptx' ||
      'pdf' => (LucideIcons.presentation, adaptive(0xffeb633c, 0xffff9976)),
      'zip' ||
      'rar' ||
      '7z' => (LucideIcons.fileArchive, adaptive(0xffb78219, 0xffe9bb61)),
      'mp3' ||
      'wav' ||
      'flac' => (LucideIcons.music, adaptive(0xffd54776, 0xfffa8bb5)),
      'apk' => (LucideIcons.package, green),
      'py' ||
      'dart' ||
      'js' ||
      'ts' ||
      'java' ||
      'cpp' ||
      'c' ||
      'json' ||
      'html' => (LucideIcons.fileCode2, adaptive(0xff397aac, 0xff84bbef)),
      _ => (LucideIcons.file, sub),
    };
    return SizedBox.square(
      dimension: size,
      child: Stack(
        alignment: Alignment.center,
        children: [
          Opacity(
            opacity: faded && !paperMode ? (thumbnail == null ? .52 : .84) : 1,
            child:
                thumbnail ??
                (paperMode
                    ? Icon(
                        file["dir"] == true ? LucideIcons.folder : icon,
                        size: size * .8,
                        color: ink,
                      )
                    : file['dir'] == true
                    ? CustomPaint(
                        size: Size.square(size),
                        painter: const _Folder(),
                      )
                    : Container(
                        width: size * .82,
                        height: size * .97,
                        decoration: box(
                          color: color.withValues(alpha: .11),
                          border: false,
                          r: size * .16,
                        ),
                        child: Icon(icon, size: size * .57, color: color),
                      )),
          ),
          if (progress != null)
            CustomPaint(
              size: Size.square(size * .68),
              painter: _Ring(progress!, darkMode),
            ),
        ],
      ),
    );
  }
}

class _Folder extends CustomPainter {
  const _Folder();
  @override
  void paint(Canvas c, Size s) {
    c.scale(s.width / 40);
    c.drawRRect(
      RRect.fromLTRBR(1, 6, 19, 17, const Radius.circular(3)),
      Paint()..color = const Color(0xffffa713),
    );
    c.drawRRect(
      RRect.fromLTRBR(1, 9, 39, 34, const Radius.circular(3)),
      Paint()..color = const Color(0xffffb42b),
    );
    c.drawRRect(
      RRect.fromLTRBR(4, 12, 36, 29, const Radius.circular(2)),
      Paint()..color = onAccent,
    );
    const r = Rect.fromLTWH(1, 14, 38, 21);
    c.drawRRect(
      RRect.fromRectAndRadius(r, const Radius.circular(3)),
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xffffdd69), Color(0xffffbe32)],
        ).createShader(r),
    );
  }

  @override
  bool shouldRepaint(_Folder old) => false;
}

class _Ring extends CustomPainter {
  const _Ring(this.value, this.dark);
  final bool dark;
  final double value;
  @override
  void paint(Canvas c, Size s) {
    final rect = (Offset.zero & s).deflate(1.5);
    c.drawOval(rect, Paint()..color = white);
    final p = Paint()
      ..strokeWidth = 3
      ..style = PaintingStyle.stroke
      ..color = edge;
    c.drawOval(rect, p);
    c.drawArc(
      rect,
      -math.pi / 2,
      2 * math.pi * value.clamp(.02, 1),
      false,
      p
        ..color = blue
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(_Ring old) => value != old.value || dark != old.dark;
}
