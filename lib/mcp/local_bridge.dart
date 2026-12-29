import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../bridge/windows_store.dart';
import '../engine/mesh.dart' show fingerprint, makeIdentity, validId;
import '../engine/storage.dart' show randomKey;

typedef _Json = Map<String, dynamic>;

const _maxRequest = 1024 * 1024;
const _maxResponse = 8 * 1024 * 1024;
const _offline = FormatException('请打开硬传 Windows 客户端，并在设置中开启 MCP。');
const _path = '/mcp/call';

WindowsStore _bridgeStore(Directory? directory) {
  if (!Platform.isWindows) {
    throw const FormatException('此连接仅适用于 Windows 桌面端。');
  }
  return WindowsStore(
    directory:
        directory ??
        Directory(p.join(Platform.environment['APPDATA']!, 'SyncDesk', 'Mcp')),
  );
}

Future<_Json> _read(Stream<List<int>> stream, int maximum) async {
  final buffer = BytesBuilder(copy: false);
  await for (final chunk in stream) {
    if (buffer.length + chunk.length > maximum) {
      throw const FormatException('本机接口消息过大。');
    }
    buffer.add(chunk);
  }
  final data = jsonDecode(utf8.decode(buffer.takeBytes()));
  if (data is! _Json) throw const FormatException('本机接口消息格式无效。');
  return data;
}

bool _authorized(String? header, String token) {
  final expected = 'Bearer $token';
  if (header == null || header.length != expected.length) return false;
  int mismatch = 0;
  for (int i = 0; i < expected.length; i++) {
    mismatch |= header.codeUnitAt(i) ^ expected.codeUnitAt(i);
  }
  return mismatch == 0;
}

/// Separate from discovery and the peer API. The callback accepts only the
/// MCP tool registry. Neither the device identity nor its keys are reused.
final class LocalBridgeHost {
  LocalBridgeHost({required this.invoke, Directory? directory})
    : _store = _bridgeStore(directory);

  final Future<Map<String, dynamic>> Function(String, Map<String, dynamic>)
  invoke;
  final WindowsStore _store;
  HttpServer? _server;
  String? _descriptor;
  Future<void>? _starting;
  int _busy = 0;

  Future<void> start() => _starting ??= _start();

  Future<void> _start() async {
    final identity = await Isolate.run(makeIdentity);
    final cert = identity['cert'] as String;
    final pin = fingerprint(
      base64.decode(
        const LineSplitter()
            .convert(cert)
            .where((s) => !s.startsWith('-'))
            .join(),
      ),
    );
    final token = randomKey();
    final context = SecurityContext(withTrustedRoots: false)
      ..useCertificateChainBytes(utf8.encode(cert))
      ..usePrivateKeyBytes(utf8.encode(identity['key']));
    final server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      context,
      backlog: 16,
    );
    _server = server;
    server
      ..idleTimeout = const Duration(seconds: 5)
      ..serverHeader = null
      ..listen(
        (request) => _handle(request, server, token),
        onError: (Object _) {},
      );
    try {
      final descriptor = jsonEncode({
        'version': 1,
        'port': server.port,
        'pin': pin,
        'token': token,
      });
      await _store.save(descriptor);
      _descriptor = descriptor;
    } catch (_) {
      _server = null;
      await server.close(force: true);
      rethrow;
    }
  }

  Future<void> _handle(
    HttpRequest request,
    HttpServer server,
    String token,
  ) async {
    final response = request.response;
    response.persistentConnection = false;
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    try {
      final headers = request.headers;
      if (_server != server ||
          request.connectionInfo?.remoteAddress.isLoopback != true ||
          request.method != 'POST' ||
          request.uri.toString() != _path ||
          headers.value('host') != '127.0.0.1:${server.port}' ||
          headers['origin'] != null ||
          headers['referer'] != null ||
          headers['sec-fetch-site'] != null ||
          headers['cookie'] != null ||
          !_authorized(headers.value('authorization'), token)) {
        response.statusCode = HttpStatus.forbidden;
        return;
      }
      if (request.contentLength <= 0 ||
          request.contentLength > _maxRequest ||
          headers.contentType?.mimeType != 'application/json' ||
          headers['content-encoding'] != null) {
        response.statusCode = HttpStatus.badRequest;
        return;
      }
      if (_busy >= 8) {
        response.statusCode = HttpStatus.tooManyRequests;
        return;
      }
      _busy++;
      try {
        final message = await _read(
          request,
          _maxRequest,
        ).timeout(const Duration(seconds: 5));
        final tool = message['tool'], args = message['args'];
        if (_server != server ||
            tool is! String ||
            tool.isEmpty ||
            tool.length > 128 ||
            args is! _Json) {
          response.statusCode = HttpStatus.badRequest;
          return;
        }
        List<int> reply;
        try {
          final result = await invoke(tool, args);
          reply = utf8.encode(jsonEncode({'result': result}));
        } on FormatException catch (e) {
          reply = utf8.encode(jsonEncode({'error': e.message}));
        } catch (_) {
          reply = utf8.encode(jsonEncode({'error': '硬传工具执行失败。'}));
        }
        if (reply.length > _maxResponse) {
          reply = utf8.encode(jsonEncode({'error': '结果过大，请缩小查询范围。'}));
        }
        response.headers.contentType = ContentType.json;
        response.contentLength = reply.length;
        response.add(reply);
      } finally {
        _busy--;
      }
    } catch (_) {
      response.statusCode = HttpStatus.badRequest;
    } finally {
      try {
        await response.close();
      } catch (_) {
        // A disconnected stdio client has no response channel.
      }
    }
  }

  Future<void> close() async {
    await _starting?.catchError((Object _) {});
    final server = _server;
    final own = _descriptor;
    _server = null;
    _descriptor = null;
    await server?.close(force: true);
    try {
      if (own != null && await _store.load() == own) {
        await _store.save('{}');
      }
    } finally {
      _starting = null;
    }
  }
}

final class LocalBridgeClient {
  LocalBridgeClient({Directory? directory})
    : _settings = _bridgeStore(directory);
  final WindowsStore _settings;

  Future<Map<String, dynamic>> call(
    String tool,
    Map<String, dynamic> args,
  ) async {
    final payload = utf8.encode(jsonEncode({'tool': tool, 'args': args}));
    if (payload.length > _maxRequest) {
      throw const FormatException('请求过大，请减少消息内容或附件数量。');
    }
    final descriptor = await _settings.load();
    if (descriptor == null) throw _offline;
    final data = jsonDecode(descriptor);
    if (data is! _Json || data['version'] != 1) throw _offline;
    final port = data['port'], pin = data['pin'], token = data['token'];
    if (port is! int ||
        port < 1 ||
        port > 65535 ||
        !validId(pin) ||
        !validId(token)) {
      throw _offline;
    }
    final uri = Uri(
      scheme: 'https',
      host: '127.0.0.1',
      port: port,
      path: _path,
    );
    final client = HttpClient(context: SecurityContext(withTrustedRoots: false))
      ..findProxy = ((_) => 'DIRECT')
      ..autoUncompress = false
      ..connectionTimeout = const Duration(seconds: 4);
    // A stale port can be rebound. Complete TLS and verify the exact process
    // certificate before handing a socket to HTTP, including on trusted chains.
    client.connectionFactory = (_, _, _) async {
      final socket = await SecureSocket.connect(
        InternetAddress.loopbackIPv4,
        port,
        context: SecurityContext(withTrustedRoots: false),
        onBadCertificate: (cert) => fingerprint(cert.der) == pin,
        timeout: const Duration(seconds: 4),
      );
      final cert = socket.peerCertificate;
      if (cert == null || fingerprint(cert.der) != pin) {
        socket.destroy();
        throw _offline;
      }
      return ConnectionTask.fromSocket(
        Future<Socket>.value(socket),
        socket.destroy,
      );
    };
    try {
      final request = await client
          .postUrl(uri)
          .timeout(const Duration(seconds: 6));
      request
        ..followRedirects = false
        ..persistentConnection = false
        ..contentLength = payload.length;
      request.headers.contentType = ContentType.json;
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      request.add(payload);
      final response = await request.close().timeout(
        const Duration(seconds: 60),
      );
      if (response.statusCode == HttpStatus.tooManyRequests) {
        throw const FormatException('本机客户端繁忙，请稍后再试。');
      }
      if (response.statusCode != HttpStatus.ok ||
          response.contentLength <= 0 ||
          response.contentLength > _maxResponse) {
        throw _offline;
      }
      final message = await _read(
        response,
        _maxResponse,
      ).timeout(const Duration(seconds: 10));
      if (message['error'] is String) throw FormatException(message['error']);
      if (message['result'] is! _Json) throw _offline;
      return message['result'] as _Json;
    } on TimeoutException {
      throw const FormatException('本机请求超时，请先检查执行结果再重试。');
    } on IOException {
      throw _offline;
    } finally {
      client.close(force: true);
    }
  }
}
