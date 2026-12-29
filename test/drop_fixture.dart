import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/desk.dart';
import 'package:sync_everything/engine/storage.dart';

const dropToken = '6fac4497-3a13-4070-b98e-2b10285e0423';

class DropEndpoint extends Desk {
  DropEndpoint(super.native) : super(testing: true, port: 0);
  bool disconnectUploads = false, loseCommitResponse = false;
  int failReads = 0;
  Completer<void>? reading;
  @override
  Future<Json> remote(String key, String op, [Json? args]) async {
    final result = await super.remote(key, op, args);
    if (loseCommitResponse && op == 'resume' && args?['action'] == 'replace') {
      loseCommitResponse = false;
      throw const SocketException('simulated loss of final acknowledgement');
    }
    return result;
  }

  Completer<void>? gate;
  int activeUploads = 0;
  @override
  Future<HttpClientResponse> request(
    String key,
    String op, {
    Json? data,
    String? path,
    String? range,
    Stream<List<int>>? stream,
    int? length,
    bool head = false,
    Map<String, String>? headers,
  }) async {
    if (op == 'file') {
      await reading?.future;
      if (failReads > 0) {
        failReads--;
        throw const SocketException('Simulated reconnect');
      }
    }
    if (disconnectUploads && op == 'upload') {
      throw const SocketException('Test link disconnected');
    }
    if (op == 'upload' && gate != null) {
      activeUploads++;
      try {
        await gate!.future;
      } finally {
        activeUploads--;
      }
    }
    return super.request(
      key,
      op,
      data: data,
      path: path,
      range: range,
      stream: stream,
      length: length,
      head: head,
      headers: headers,
    );
  }
}

class DropNode {
  DropNode(this.root, this.platform);
  final Directory root;
  final String platform;
  late DropEndpoint desk;
  String get id => desk.id;
  final tokens = <String, List<String>>{};
  final exports = <String, String>{};
  Directory? nextRoot;
  String? saved;
  Future<dynamic> native(String op, Json args) async {
    switch (op) {
      case 'info':
        return {
          'platform': platform,
          'name': p.basename(root.path),
          'root': root.path,
        };
      case 'interfaces':
        return <Json>[];
      case 'stats':
        return <String, dynamic>{};
      case 'save':
        saved = args['data'];
        return null;
      case 'load':
        return saved;
      case 'pickRoot':
        return nextRoot?.path;
      case 'claimExport':
        return exports.remove(args['token']);
      case 'claimDrop':
        return tokens.remove(args['token']) ??
            (throw const FormatException('过期'));
      default:
        throw UnsupportedError(op);
    }
  }

  Future<void> start() async {
    desk = DropEndpoint(native);
    await desk.start();
  }

  File file(String path) => File(p.join(root.path, path));
  Directory dir(String path) => Directory(p.join(root.path, path));
  Future<void> pair(DropNode peer) async {
    desk.notice(peer.desk.hello, '127.0.0.1');
    await desk.pair(peer.id, peer.desk.issuePin());
    await Future.wait([desk.check(peer.id), peer.desk.check(id)]);
  }

  Future<void> grant(DropNode writer) async {
    await desk.call('grant', {'device': writer.id, 'write': true});
    await awaitDrop(() async {
      await writer.desk.check(id);
      return writer.desk.peers[id]?['stats']?['writable'] == true;
    });
  }

  Future<Json> external(List<String> paths, DropNode target, String folder) {
    tokens[dropToken] = paths;
    return desk.call('dropTransfer', {
      'to': target.id,
      'folder': folder,
      'token': dropToken,
    });
  }

  Future<Json> internal(
    DropNode source,
    String path,
    DropNode target,
    String folder,
  ) async {
    final parent = path.contains('/')
        ? path.substring(0, path.lastIndexOf('/'))
        : '';
    final item = (await desk.entries(
      source.id,
      parent,
    )).singleWhere((i) => i['path'] == path);
    return desk.call('dropTransfer', {
      'to': target.id,
      'folder': folder,
      'items': [
        {'device': source.id, ...item},
      ],
    });
  }

  Future<List<Json>> tasks() async =>
      List<Json>.from((await desk.snapshot())['tasks']);
  Future<void> complete(Json batch, {String state = 'complete'}) async {
    await awaitDrop(() async {
      final group = (await tasks())
          .where((t) => t['batch'] == batch['batch'])
          .toList();
      if (group.length != batch['count'] ||
          group.any(
            (t) => !['complete', 'cancelled', 'error'].contains(t['state']),
          )) {
        return false;
      }
      for (final t in group) {
        expect(t['state'], state, reason: '$t');
        if (state == 'complete') expect(t['done'], t['total']);
      }
      return true;
    });
  }
}

Future<void> awaitDrop(Future<bool> Function() check) async {
  final clock = Stopwatch()..start();
  while (!await check()) {
    if (clock.elapsed > const Duration(seconds: 12)) {
      fail('transfer did not settle');
    }
    await Future<void>.delayed(const Duration(milliseconds: 30));
  }
}
