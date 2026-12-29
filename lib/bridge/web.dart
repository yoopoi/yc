import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

typedef Json = Map<String, dynamic>;
final _client = http.Client();
final _key = Uri.base.fragment;
Future<void> initialize() async {
  final font = FontLoader('SyncUI');
  try {
    font.addFont(
      _client
          .readBytes(Uri.base.resolve('/system-font'))
          .then((bytes) => ByteData.sublistView(bytes)),
    );
    await font.load();
  } catch (_) {}
}

Future<Json> invoke(String op, [Json args = const {}]) async {
  final response = await _client.post(
    Uri.base.resolve('/rpc'),
    headers: {'X-Session': _key, 'Content-Type': 'application/json'},
    body: jsonEncode({'op': op, 'args': args}),
  );
  final data = jsonDecode(utf8.decode(response.bodyBytes)) as Json;
  if (data['error'] != null) throw FormatException(data['error']);
  return data;
}
