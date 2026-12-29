import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sync_everything/viewers/media/captions.dart';
import 'package:sync_everything/viewers/media/media.dart';
import 'package:sync_everything/viewers/media/transfer.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

const _url = 'http://127.0.0.1:18477/preview';

class _Platform extends VideoPlayerPlatform {
  Duration position = Duration.zero;
  int seeks = 0;
  double speed = 1;
  bool playing = false;
  bool released = false;

  @override
  Future<void> init() async {}

  @override
  Future<int> createWithOptions(VideoCreationOptions options) async {
    expect(options.dataSource.uri, _url);
    expect(options.dataSource.sourceType, DataSourceType.network);
    return 1;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => Stream.value(
    VideoEvent(
      eventType: VideoEventType.initialized,
      duration: const Duration(minutes: 2),
      size: const Size(1920, 1080),
    ),
  );

  @override
  Future<void> play(int playerId) async => playing = true;

  @override
  Future<void> pause(int playerId) async => playing = false;

  @override
  Future<void> setLooping(int playerId, bool looping) async {}

  @override
  Future<void> setVolume(int playerId, double volume) async {}

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async =>
      this.speed = speed;

  @override
  Future<void> seekTo(int playerId, Duration position) async {
    seeks++;
    this.position = position;
  }

  @override
  Future<Duration> getPosition(int playerId) async => position;

  @override
  Widget buildViewWithOptions(VideoViewOptions options) =>
      const SizedBox.expand();

  @override
  Future<void> dispose(int playerId) async => released = true;
}

Widget _phone(String name, {String? subtitle}) => CupertinoApp(
  home: Center(
    child: SizedBox(
      width: 320,
      height: 480,
      child: MediaView(name: name, url: _url, subtitleUrl: subtitle),
    ),
  ),
);

void main() {
  test('route media separately from code files', () {
    for (final name in [
      'demo.001.JPG',
      '会话.GIF',
      'a.svg',
      'a.mov',
      'a.mkv',
      'a.mp3',
    ]) {
      expect(supportsMedia(name), isTrue);
    }
    for (final name in ['foo.ts', 'gif', '.readme', 'movie.mp4.tmp']) {
      expect(supportsMedia(name), isFalse);
    }
  });

  test('Windows hands off only audio and video attachments', () {
    for (final name in [
      '电影.1080p.MP4',
      '音乐.flac',
      'video.mkv',
      'clip.WMV',
      'demo.m2ts',
    ]) {
      expect(isWindowsPlaybackFile(name), isTrue);
    }
    for (final name in [
      '图片.jpg',
      '贴图.GIF',
      'main.ts',
      'video.mp4.exe',
      'script.sh',
      'demo.pdf',
    ]) {
      expect(isWindowsPlaybackFile(name), isFalse);
    }
  });

  test('SRT times, multiline text, overlaps and backwards seeking', () {
    final track = SubtitleTrack.parse(
      '1\r\n00:00:01,400 --> 00:00:05,100\r\n<i>你好</i>\r\n再见\r\n\r\n'
      '2\r\n00:00:02,020 --> 00:00:03,000\r\n&lt;B&gt;\r\n',
    );
    expect(track.at(const Duration(seconds: 4)), '你好\n再见');
    expect(track.at(const Duration(milliseconds: 2020)), '你好\n再见\n<B>');
    expect(track.at(const Duration(milliseconds: 1399)), '');
    expect(track.at(const Duration(milliseconds: 5100)), '');
  });

  test('WebVTT metadata, UTF16 BOM, bad timestamps and empty tracks', () {
    const source =
        'WEBVTT\n\nNOTE\n00:00.000 --> 00:01.000\nIgnore\n\n'
        'A\n00:00.500 --> 00:03.000 align:start\nA &amp; B\n\n'
        '01:11.000 --> 01:02.000\nBad interval';
    final data = Uint8List.fromList([
      255,
      254,
      for (final c in source.codeUnits) ...[c, 0],
    ]);
    final track = SubtitleTrack.fromBytes(data);
    expect(track.at(const Duration(milliseconds: 500)), 'A & B');
    expect(
      () => SubtitleTrack.parse('00:99.000 --> 00:99.100\nNo'),
      throwsFormatException,
    );
  });

  test('ignore EXIF data and stuffed bytes in progressive JPEG scans', () {
    final prefix = [
      255,
      216,
      255,
      225,
      0,
      6,
      255,
      218,
      255,
      217,
      255,
      194,
      0,
      2,
      255,
      218,
      0,
      2,
      10,
      255,
      0,
      1,
      255,
      208,
      5,
    ];
    expect(jpegPreview(Uint8List.fromList(prefix)), isNull);
    final bytes = Uint8List.fromList([...prefix, 255, 196, 0, 12]);
    expect(jpegPreview(bytes), [...prefix, 255, 217]);
    expect(bytes[prefix.length + 1], 196);
    bytes[11] = 192;
    expect(jpegPreview(bytes), isNull);
  });

  test('reject remote images and entity expansion in SVG', () {
    for (final svg in [
      '<svg><image href="https://example.com/f.png"/></svg>',
      '<!ENTITY a "x"><svg>&a;</svg>',
      '<svg><use xlink:href="other.svg#shape"/></svg>',
    ]) {
      expect(() => safeSvg(utf8.encode(svg)), throwsFormatException);
    }
    const local = '<svg><use href="#shape"/></svg>';
    expect(safeSvg(utf8.encode(local)), local);
  });

  test(
    'bounded streams, including truncated and unknown-length transfers',
    () async {
      MockClient source(int? size) => MockClient.streaming(
        (_, _) async => http.StreamedResponse(
          Stream.fromIterable([
            [0, 1],
            [2, 3],
          ]),
          200,
          contentLength: size,
        ),
      );
      expect(await readMedia(source(4), _url, maxBytes: 4), [0, 1, 2, 3]);
      expect(await readMedia(source(null), _url, maxBytes: 4), [0, 1, 2, 3]);
      for (final size in [6, 3, 5]) {
        await expectLater(
          readMedia(source(size), _url, maxBytes: 5),
          throwsFormatException,
        );
      }
      await expectLater(
        readMedia(source(null), _url, maxBytes: 3),
        throwsFormatException,
      );
    },
  );

  testWidgets(
    'video controls seek, change speed, toggle captions and dispose',
    (tester) async {
      final previous = VideoPlayerPlatform.instance;
      final platform = _Platform();
      VideoPlayerPlatform.instance = platform;
      addTearDown(() => VideoPlayerPlatform.instance = previous);
      await http.runWithClient(
        () async {
          await tester.pumpWidget(_phone('movie.mp4', subtitle: '$_url.vtt'));
          await tester.runAsync(() => Future<void>.delayed(Duration.zero));
          await tester.pumpAndSettle();
          expect(find.text('02:00'), findsOneWidget);
          await tester.tap(find.byIcon(CupertinoIcons.play_fill));
          await tester.pump();
          expect(platform.playing, isTrue);
          await tester.tap(find.text('1×'));
          await tester.pump();
          expect(platform.speed, 1.25);
          await tester.tap(find.byIcon(CupertinoIcons.goforward_10));
          await tester.pumpAndSettle();
          expect(platform.position, const Duration(seconds: 10));
          expect(find.text('字幕测试'), findsOneWidget);
          await tester.tap(find.byIcon(CupertinoIcons.captions_bubble));
          await tester.pumpAndSettle();
          await tester.tap(find.text('字幕开'));
          await tester.pump();
          expect(find.text('字幕测试'), findsNothing);
          final timeline = find.bySemanticsLabel('播放进度');
          await tester.tap(timeline);
          await tester.pumpAndSettle();
          expect(platform.position, const Duration(minutes: 1));
          final count = platform.seeks;
          await tester.drag(timeline, const Offset(60, 0));
          await tester.pumpAndSettle();
          expect(platform.position, greaterThan(const Duration(minutes: 1)));
          expect(platform.seeks, count + 1);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(() => Future<void>.delayed(Duration.zero));
          await tester.pump();
          expect(platform.released, isTrue);
        },
        () => MockClient(
          (request) async => http.Response.bytes(
            utf8.encode('WEBVTT\n\n00:10.000 --> 00:12.000\n字幕测试'),
            200,
          ),
        ),
      );
    },
  );

  testWidgets('image zoom, rotation and animated image controls', (
    tester,
  ) async {
    await http.runWithClient(
      () async {
        await tester.pumpWidget(_phone('demo.gif'));
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pumpAndSettle();
        await tester.tap(find.byIcon(CupertinoIcons.zoom_in));
        await tester.pump();
        expect(find.text('150%'), findsOneWidget);
        await tester.tap(find.byIcon(CupertinoIcons.rotate_right));
        await tester.pump();
        expect(find.text('100%'), findsOneWidget);
        expect(
          tester.widget<RotatedBox>(find.byType(RotatedBox)).quarterTurns,
          1,
        );
        await tester.tap(find.byIcon(CupertinoIcons.pause_fill));
        await tester.pump();
        expect(find.byIcon(CupertinoIcons.play_fill), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
      },
      () => MockClient(
        (_) async => http.Response.bytes(
          base64Decode('R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=='),
          200,
        ),
      ),
    );
  });
}
