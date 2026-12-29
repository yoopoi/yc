import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show kDebugMode, visibleForTesting;
import 'package:flutter/services.dart';

import '../engine/storage.dart';

@visibleForTesting
void Function(String)? debugDrop;

const _channel = MethodChannel('syncdesk/drop');
final _tickets = <String, ({List<String> paths, DateTime expires})>{};
int _serial = 0;

// Never send absolute paths through the view. Only the local engine can
// redeem a short-lived capability, and it validates the files again at use.
List<String> claimDesktopDrop(String token) {
  final ticket = _tickets.remove(token);
  if (ticket == null || !DateTime.now().isBefore(ticket.expires)) {
    throw const FormatException('拖入已失效，请重新拖入');
  }
  return ticket.paths;
}

String _ticket(List<String> paths) {
  final key = randomKey();
  final token =
      '${key.substring(0, 8)}-${key.substring(8, 12)}-'
      '4${key.substring(13, 16)}-8${key.substring(17, 20)}-${key.substring(20, 32)}';
  while (_tickets.length >= 16) {
    _tickets.remove(_tickets.keys.first);
  }
  const ttl = Duration(minutes: 1);
  _tickets[token] = (paths: paths, expires: DateTime.now().add(ttl));
  Timer(ttl, () => _tickets.remove(token));
  return token;
}

void Function() listenDrops(void Function(String) receive) {
  if (kDebugMode) debugDrop = receive;
  final desktop = Platform.isWindows || Platform.isMacOS || Platform.isLinux;
  if (desktop) {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'leave') {
        receive('{"kind":"leave"}');
        return;
      }
      final args = Map<String, Object?>.from(call.arguments as Map);
      final paths = args.remove('paths') as List?;
      if (call.method == 'over') {
        receive(jsonEncode({...args, 'kind': 'over'}));
      } else if (call.method == 'drop') {
        if (paths == null || paths.isEmpty || paths.length > 512) {
          receive('{"kind":"error","error":"请选择 1 到 512 个本地项目"}');
          return;
        }
        args.addAll({'count': paths.length, 'serial': ++_serial});
        receive(jsonEncode({...args, 'kind': 'prepare'}));
        receive(
          jsonEncode({
            ...args,
            'kind': 'drop',
            'token': _ticket(List<String>.from(paths)),
          }),
        );
      }
    });
  }
  return () {
    if (kDebugMode && debugDrop == receive) debugDrop = null;
    if (desktop) {
      _channel.setMethodCallHandler(null);
      _tickets.clear();
    }
  };
}

void sendExport(String data) {}
