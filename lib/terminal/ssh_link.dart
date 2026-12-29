import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:basic_utils/basic_utils.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:xterm/xterm.dart';

typedef TerminalCall =
    Future<Map<String, dynamic>> Function(String, Map<String, dynamic>);

/// The paired channel supplies a connected socket. SSH does not dial another
/// port or select a different network interface.
class _BoundSocket implements SSHSocket {
  _BoundSocket(this.socket);
  final Socket socket;
  @override
  Stream<Uint8List> get stream => socket;
  @override
  StreamSink<List<int>> get sink => socket;
  @override
  Future<void> get done => socket.done;
  @override
  Future<void> close() async => socket.close();
  @override
  Future<void> flush() => socket.flush();
  @override
  void destroy() => socket.destroy();
}

String connectionError(Object error) => switch (error) {
  FormatException() => error.message,
  SSHHostkeyError() => '终端主机指纹不一致，已阻止连接。',
  SSHAuthFailError() => '本次终端连接凭据已失效，请重新连接。',
  SSHHandshakeError() => '无法建立加密终端，请更新电脑端后重试。',
  SSHChannelRequestError() || SSHChannelOpenError() => '电脑拒绝了交互式终端请求。',
  TimeoutException() => '远程终端连接超时，请重试。',
  SocketException() || SSHSocketError() => '电脑连接已中断，请检查网络后重试。',
  _ => '终端连接中断，请重新连接。',
};

SSHKeyPair _newIdentity() {
  final pair = CryptoUtils.generateEcKeyPair(curve: 'prime256v1');
  final pem = CryptoUtils.encodeEcPrivateKeyToPem(
    pair.privateKey as ECPrivateKey,
  );
  return SSHKeyPair.fromPem(pem).single;
}

/// Match the complete OpenSSH fingerprint received over the paired channel.
bool matchesTerminalHost(String expected, Uint8List supplied) =>
    RegExp(r'^SHA256:[A-Za-z0-9+/]{43}$').hasMatch(expected) &&
    supplied.length == expected.length &&
    ascii.decode(supplied, allowInvalid: true) == expected;

/// Android IMEs can insert clipboard text without a paste shortcut. Guard
/// both text entry paths and leave explicit terminal key events intact.
class ShellTerminal extends Terminal {
  ShellTerminal() : super(maxLines: 3000);

  static final _control = RegExp(
    r'[\x00-\x1f\x7f-\x9f\u2028-\u202e\u2066-\u2069]',
  );
  void Function()? onRejectedInput;

  bool _allowed(String text) {
    if (text.length <= 8192 && !_control.hasMatch(text)) return true;
    onRejectedInput?.call();
    return false;
  }

  @override
  void paste(String text) {
    if (_allowed(text)) super.paste(text);
  }

  @override
  void textInput(String text) {
    if (_allowed(text)) super.textInput(text);
  }
}

class SshLink {
  final terminal = ShellTerminal();
  static final _random = Random.secure();
  final sessionId = List.generate(
    32,
    (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  bool _closed = false, _started = false;
  SSHClient? _client;
  Socket? _tunnel;
  Future<void> Function()? _stop;

  Future<SSHKeyPair> createIdentity() => Isolate.run(_newIdentity);

  Future<int?> run({
    required String deviceId,
    required TerminalCall call,
    required void Function() onReady,
  }) async {
    if (_started || _closed) throw const FormatException('请重新连接终端。');
    _started = true;
    final target = {'device': deviceId, 'session': sessionId};
    try {
      final identity = await createIdentity();
      if (_closed) return null;
      _stop = () async {
        await call('terminalStop', target);
      };
      final response = await call('terminalConnect', {
        ...target,
        'publicKey': base64.encode(identity.toPublicKey().encode()),
      });
      final tunnel = response['socket'];
      if (tunnel is! Socket) throw const FormatException('电脑未建立终端连接。');
      if (_closed) {
        tunnel.destroy();
        return null;
      }
      _tunnel = tunnel;
      final fingerprint = response['fingerprint'];
      if (fingerprint is! String || fingerprint.isEmpty) {
        throw SSHHostkeyError('Missing host fingerprint');
      }
      final client = _client = SSHClient(
        _BoundSocket(tunnel),
        username: 'syncdesk',
        identities: [identity],
        preferredAuthMethods: const [SSHAuthMethod.publicKey],
        handshakeTimeout: const Duration(seconds: 15),
        authTimeout: const Duration(seconds: 15),
        onVerifyHostKey: (_, actual) =>
            !_closed && matchesTerminalHost(fingerprint, actual),
      );
      try {
        await client.authenticated;
      } on SSHAuthAbortError catch (error) {
        // dartssh2 wraps host key refusal in a generic authentication abort.
        throw error.reason ?? error;
      }
      if (_closed) return null;
      final session = await client
          .shell(
            pty: SSHPtyConfig(
              width: terminal.viewWidth,
              height: terminal.viewHeight,
            ),
          )
          .timeout(const Duration(seconds: 12));
      if (_closed) return null;
      terminal.onResize = (w, h, x, y) {
        if (client.isClosed || w < 1 || h < 1) return;
        try {
          session.resizeTerminal(w, h, x, y);
        } on SSHError {
          close();
        }
      };
      terminal.onOutput = (data) {
        if (!client.isClosed) session.write(utf8.encode(data));
      };
      onReady();
      Future<void> pump(Stream<Uint8List> stream) => stream
          .cast<List<int>>()
          .transform(const Utf8Decoder(allowMalformed: true))
          .forEach((text) {
            if (!_closed) terminal.write(text);
          });
      await Future.wait([
        pump(session.stdout),
        pump(session.stderr),
        session.done,
      ], eagerError: true);
      return session.exitCode;
    } finally {
      close();
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    terminal.onResize = null;
    terminal.onOutput = null;
    terminal.onRejectedInput = null;
    _client?.close().ignore();
    _client = null;
    _tunnel?.destroy();
    _tunnel = null;
    _stop?.call().ignore();
    _stop = null;
  }
}
