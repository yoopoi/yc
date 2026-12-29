import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:http/http.dart' as http;
import 'package:video_player/video_player.dart';

import '../../photo_formats.dart';
import '../../ui/kit.dart' as ui;
import 'camera_preview_stub.dart' if (dart.library.io) 'camera_preview.dart';
import 'captions.dart';
import 'transfer.dart';

part 'photo.dart';
part 'player.dart';

const _darkCanvas = Color(0xff0a0e16);
const _lightCanvas = Color(0xfff5f8fc);
const _photos = {
  'jpg',
  'jpeg',
  'jfif',
  'png',
  'apng',
  'gif',
  'webp',
  'bmp',
  'ico',
  'avif',
  ...cameraExtensions,
  'svg',
};
const _movies = {
  'mp4',
  'm4v',
  'webm',
  'mov',
  'mkv',
  'avi',
  'mpeg',
  'mpg',
  '3gp',
  '3gpp',
};
const _audio = {'mp3', 'aac', 'm4a', 'wav', 'ogg', 'opus', 'flac'};

String _extension(String name) {
  final dot = name.lastIndexOf('.');
  return dot < 0 ? '' : name.substring(dot + 1).toLowerCase();
}

/// This is a routing hint. Exact codec support depends on the platform.
bool supportsMedia(String name) {
  final ext = _extension(name);
  return _photos.contains(ext) || _movies.contains(ext) || _audio.contains(ext);
}

/// Windows has no registered video_player backend. Hand off only playable
/// attachments, leaving photos, GIFs and TypeScript (.ts) in the viewer.
bool isWindowsPlaybackFile(String name) {
  final ext = _extension(name);
  return _movies.contains(ext) ||
      _audio.contains(ext) ||
      ext == 'wmv' ||
      ext == 'm2ts';
}

/// The caller supplies a scoped URL from the local streaming service.
class MediaView extends StatefulWidget {
  const MediaView({
    super.key,
    required this.name,
    required this.url,
    this.subtitleUrl,
    this.onPhotoSwipe,
  });

  final String name;
  final String url;
  final String? subtitleUrl;
  final ValueChanged<bool>? onPhotoSwipe;

  @override
  State<MediaView> createState() => _MediaViewState();
}

class _MediaViewState extends State<MediaView> {
  int _attempt = 0;

  void _retry() => setState(() => _attempt++);

  @override
  Widget build(BuildContext context) {
    MediaQuery.platformBrightnessOf(context);
    final ext = _extension(widget.name);
    return ColoredBox(
      color: ui.darkMode ? _darkCanvas : _lightCanvas,
      child: DefaultTextStyle(
        style: ui.style(),
        child: KeyedSubtree(
          key: ValueKey((widget.url, ext, widget.subtitleUrl, _attempt)),
          child: _photos.contains(ext)
              ? _Photo(widget, ext, _retry)
              : _Player(widget, _audio.contains(ext), _retry),
        ),
      ),
    );
  }
}

class _Action extends StatelessWidget {
  const _Action(
    this.label,
    this.onPressed, {
    this.icon,
    this.text,
    this.active = false,
  });
  final String label;
  final VoidCallback onPressed;
  final IconData? icon;
  final String? text;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final color = active ? ui.blue : ui.ink;
    return Semantics(
      label: label,
      button: true,
      onTap: onPressed,
      excludeSemantics: true,
      child: CupertinoButton(
        minimumSize: const Size.square(48),
        padding: const EdgeInsets.symmetric(horizontal: 6),
        onPressed: onPressed,
        child: icon == null
            ? Text(
                text ?? label,
                style: TextStyle(
                  color: color,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              )
            : Icon(icon, color: color, size: 23),
      ),
    );
  }
}

class _Failure extends StatelessWidget {
  const _Failure(this.message, this.retry);

  final String message;
  final VoidCallback retry;

  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            CupertinoIcons.exclamationmark_triangle,
            size: 30,
            color: ui.blue,
          ),
          const SizedBox(height: 14),
          Text(message, textAlign: TextAlign.center),
          const SizedBox(height: 18),
          CupertinoButton(
            minimumSize: const Size(104, 48),
            color: ui.actionFill,
            padding: EdgeInsets.zero,
            onPressed: retry,
            child: const Text(
              '重新加载',
              style: TextStyle(fontSize: 14, color: ui.onAccent),
            ),
          ),
        ],
      ),
    ),
  );
}

class _Loading extends StatelessWidget {
  const _Loading([this.progress]);
  final double? progress;

  @override
  Widget build(BuildContext context) {
    MediaQuery.platformBrightnessOf(context);
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          CupertinoActivityIndicator(color: ui.ink, radius: 12),
          if (progress != null)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text('${(progress! * 100).round()}%'),
            ),
        ],
      ),
    );
  }
}
