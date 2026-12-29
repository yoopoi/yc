import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/bridge/windows_photo.dart';

void main() {
  if (!Platform.isWindows) return;
  const bin = String.fromEnvironment('SYNCDESK_TEST_PHOTO_BIN');
  const fixtures = String.fromEnvironment('SYNCDESK_TEST_PHOTO_FIXTURES');
  late Directory staging;
  setUp(() async {
    staging = await Directory.systemTemp.createTemp('hardphoto-');
  });
  tearDown(() async {
    await staging.delete(recursive: true);
  });

  Future<(int, int)> dimensions(Uint8List? bytes) async {
    expect(bytes, isNotNull);
    final codec = await ui.instantiateImageCodec(bytes!);
    final frame = await codec.getNextFrame();
    final size = (frame.image.width, frame.image.height);
    frame.image.dispose();
    codec.dispose();
    return size;
  }

  test('rejects arbitrary files, nested folders and malformed input', () async {
    final original = File(p.join(staging.path, 'original.heic'));
    await original.writeAsBytes([0, 1, 2, 3]);
    expect(await windowsPhotoPreview(original, 0), isNull);
    expect(await windowsPhotoPreview(original, 512), isNull);
    final logo = File('assets/brand/syncdesk.png');
    final wrong = await logo.copy(p.join(staging.path, 'other.png'));
    expect(await windowsPhotoPreview(wrong, 512), isNull);
    final nested = await Directory(
      p.join(staging.path, 'hardphoto-nested'),
    ).create();
    final file = await logo.copy(p.join(nested.path, 'original.png'));
    expect(await windowsPhotoPreview(file, 512), isNull);
  });

  test('the bundled WIC reader produces a bounded, readable JPEG', () async {
    final logo = await File(
      'assets/brand/syncdesk.png',
    ).copy(p.join(staging.path, 'original.png'));
    final data = await windowsPhotoPreview(logo, 128);
    expect(data?.take(2), [0xff, 0xd8]);
    expect(await dimensions(data), (128, 128));
  }, skip: bin.isEmpty);

  // Optional AndroidX fixtures on a host with the corresponding Windows codecs.
  if (bin.isNotEmpty && fixtures.isNotEmpty) {
    for (final sample in [
      'heic_with_exif.heic',
      'dng_with_exif_with_xmp.dng',
    ]) {
      test('the installed Windows codec previews $sample', () async {
        final file = await File(
          p.join(fixtures, sample),
        ).copy(p.join(staging.path, 'original${p.extension(sample)}'));
        final (w, h) = await dimensions(await windowsPhotoPreview(file, 384));
        expect(w, inInclusiveRange(1, 384));
        expect(h, inInclusiveRange(1, 384));
      });
    }
  }
}
