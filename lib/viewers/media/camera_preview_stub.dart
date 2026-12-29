import 'dart:typed_data';
import 'package:http/http.dart' as http;
import 'transfer.dart';

Future<({Uint8List bytes, bool embedded})> cameraPreview(
  http.Client client,
  String url,
  String extension, {
  void Function(double)? onProgress,
  bool Function()? cancelled,
}) async => (
  bytes: await readMedia(
    client,
    url,
    maxBytes: 48 * 1024 * 1024,
    onProgress: onProgress,
  ),
  embedded: false,
);
