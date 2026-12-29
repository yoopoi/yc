import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/storage.dart';
import 'package:sync_everything/engine/thumbnail_store.dart';

import 'drop_fixture.dart';

const _image =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=';

class _Device extends DropNode {
  _Device(super.root, super.platform);
  int decoded = 0;
  String get cache => '${root.path}-cache';
  Completer<void>? block;
  @override
  Future<dynamic> native(String op, Json args) async {
    if (op == 'info') {
      return {...(await super.native(op, args) as Json), 'thumbRoot': cache};
    }
    if (op == 'thumbnail') {
      expect(args['size'], 192);
      expect(p.isWithin(root.path, args['path']), isTrue);
      decoded++;
      await block?.future;
      return _image;
    }
    return super.native(op, args);
  }
}

void main() {
  late Directory box;
  late _Device pc, phone;
  setUp(() async {
    box = await Directory.systemTemp.createTemp('syncdesk-covers-');
    pc = _Device(Directory(p.join(box.path, 'pc')), 'Windows');
    phone = _Device(Directory(p.join(box.path, 'phone')), 'Android');
    await Future.wait([pc.start(), phone.start()]);
  });
  tearDown(() async {
    await Future.wait([pc.desk.stop(), phone.desk.stop()]);
    final target = await box.resolveSymbolicLinks();
    if (p.isWithin(await Directory.systemTemp.resolveSymbolicLinks(), target) &&
        p.basename(target).startsWith('syncdesk-covers-')) {
      await box.delete(recursive: true);
    }
  });
  Future<Json> request(String path) async => {
    'device': pc.id,
    'shareId': pc.desk.settings['shareId'],
    ...(await pc.desk.entries(pc.id, '')).singleWhere((e) => e['path'] == path),
  };
  test(
    'peer gets only a rendition; disk cache survives restart, handles changed bytes and revocation',
    () async {
      final file = await pc.file('lake.jpg').writeAsString('test content');
      await phone.pair(pc);
      final a = await request('lake.jpg');
      final first = await Future.wait(
        List.generate(10, (_) => phone.desk.call('thumbnail', a)),
      );
      expect(first.every((v) => v.length == 1 && v['data'] == _image), isTrue);
      expect(pc.decoded, 1);
      expect((await phone.desk.snapshot())['thumbnailCount'], 1);
      expect(await phone.root.list().isEmpty, isTrue);
      expect(phone.desk.saved, isEmpty);
      await pc.desk.stop();
      await pc.start();
      expect((await pc.desk.call('thumbnail', a))['data'], _image);
      expect(pc.decoded, 1);
      await phone.desk.call('clearThumbnails');
      expect((await phone.desk.snapshot())['thumbnailBytes'], 0);
      await file.writeAsString('new');
      expect(await pc.desk.call('thumbnail', a), isEmpty);
      final b = await request('lake.jpg');
      await pc.desk.call('thumbnail', b);
      expect(pc.decoded, 2);
      await pc.desk.call('thumbnail', {...b, 'stamp': 'f' * 64});
      expect(pc.decoded, 3);
      expect((await pc.desk.snapshot())['thumbnailCount'], 1);
      await phone.desk.call('forget', {'device': pc.id});
      await expectLater(phone.desk.call('thumbnail', b), throwsFormatException);
    },
  );
  test(
    'prevents path escapes, stale shares, and caching results across a mutation',
    () async {
      final file = await pc.file('asset.mp4').writeAsString('video');
      final a = await request('asset.mp4');
      for (final invalid in [
        {'path': '../hidden.pdf'},
        {'path': '.syncdesk-trash/hidden.jpg'},
        {'shareId': 'old'},
      ]) {
        await expectLater(
          pc.desk.call('thumbnail', {...a, ...invalid}),
          throwsFormatException,
        );
      }
      pc.nextRoot = Directory(pc.cache);
      await expectLater(pc.desk.call('root'), throwsFormatException);
      pc.block = Completer<void>();
      final reading = pc.desk.call('thumbnail', a);
      await awaitDrop(() async => pc.decoded == 1);
      await file.writeAsString('some other bytes');
      pc.block!.complete();
      expect(await reading, isEmpty);
      expect((await pc.desk.snapshot())['thumbnailCount'], 0);
    },
  );
  test(
    'LRU evicts the oldest untouched item and honors its byte limit',
    () async {
      final cache = ThumbnailStore(limit: 3, capacity: 256);
      await cache.open('${box.path}/lru', pc.root);
      addTearDown(cache.close);
      for (final key in ['a', 'b', 'c']) {
        cache.write(key, pc.id, {'item': key});
      }
      expect(cache.read('a')?['item'], 'a');
      cache.write('d', pc.id, {'item': 'd'});
      expect(cache.read('b'), isNull);
      expect(cache.read('a'), isNotNull);
      cache.write('e', pc.id, {'item': 'e' * 220});
      expect(cache.bytes, lessThanOrEqualTo(256));
      cache.clear(pc.id);
      expect(cache.count, 0);
      cache.close();
    },
  );

  test(
    'real Office text, sheet cells, slide order, embedded image and invalid packages',
    () async {
      Future<Json> cover(
        String name,
        Map<String, String> parts, {
        bool withImage = false,
      }) async {
        final zip = Archive();
        parts.forEach((k, v) => zip.addFile(ArchiveFile.string(k, v)));
        if (withImage) {
          zip.addFile(
            ArchiveFile.bytes('docProps/thumbnail.png', base64Decode(_image)),
          );
        }
        await pc.file(name).writeAsBytes(ZipEncoder().encodeBytes(zip));
        final a = await request(name);
        return phone.desk.call('thumbnail', a);
      }

      await phone.pair(pc);
      final word = await cover('日记.docx', {
        'word/document.xml':
            '<document><body><p><t>风景</t></p><p><t>今天天气很好</t></p></body></document>',
      });
      expect(word['lines'], ['风景', '今天天气很好']);
      final slide = await cover('首张.pptx', {
        'ppt/presentation.xml':
            '<presentation xmlns:r="rel"><sldId r:id="first"/></presentation>',
        'ppt/_rels/presentation.xml.rels':
            '<Relationships><Relationship Id="first" Target="slides/slide2.xml"/></Relationships>',
        'ppt/slides/slide1.xml': '<sld><p><t>other page</t></p></sld>',
        'ppt/slides/slide2.xml': '<sld><p><t>First slide</t></p></sld>',
      });
      expect(slide['lines'], ['First slide']);
      final sheet = await cover('工作表.xlsx', {
        'xl/workbook.xml': '<workbook><sheet name="表"/></workbook>',
        'xl/worksheets/sheet1.xml':
            '<worksheet><row><c t="inlineStr"><t>合计</t></c><c r="C1"><v>15</v></c></row></worksheet>',
      });
      expect(sheet['lines'], ['合计\t\t15']);
      expect((await cover('封面.docx', {}, withImage: true))['data'], _image);
      expect(await cover('空白.pptx', {}), isEmpty);
      expect(pc.decoded, 0);
    },
  );
}
