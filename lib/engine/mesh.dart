import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:basic_utils/basic_utils.dart';
import 'package:crypto/crypto.dart';

import '../platforms.dart';
import 'storage.dart';
import 'windows_link_hint.dart';

part 'contact_link.dart';
part 'discovery.dart';
part 'link_local.dart';
part 'pairing.dart';
part 'relay.dart';
part 'usb_route.dart';

const servicePort = 42372;
const discoveryPort = 42371;
typedef Native = Future<dynamic> Function(String op, Json args);
int get now => DateTime.now().millisecondsSinceEpoch;

Json makeIdentity() {
  final pair = CryptoUtils.generateEcKeyPair();
  final private = pair.privateKey as ECPrivateKey;
  final csr = X509Utils.generateEccCsrPem(
    {'CN': 'SyncDesk'},
    private,
    pair.publicKey as ECPublicKey,
  );
  return {
    'cert': X509Utils.generateSelfSignedCertificate(private, csr, 3650),
    'key': CryptoUtils.encodeEcPrivateKeyToPem(private),
  };
}

String fingerprint(List<int> der) => sha256.convert(der).toString();

bool privateIp(String ip) {
  final a = InternetAddress.tryParse(ip);
  if (a == null || a.type != InternetAddressType.IPv4) return false;
  final b = a.rawAddress;
  return b[0] == 10 ||
      b[0] == 192 && b[1] == 168 ||
      b[0] == 172 && b[1] >= 16 && b[1] <= 31 ||
      b[0] == 100 && b[1] >= 64 && b[1] <= 127 ||
      b[0] == 169 && b[1] == 254;
}

bool validId(dynamic key) =>
    key is String && RegExp(r'^[a-f0-9]{64}$').hasMatch(key);
Uri endpoint(String host, int port, String op, [Map<String, String>? query]) =>
    Uri(
      scheme: 'https',
      host: host.split('%').first,
      port: port,
      path: '/$op',
      queryParameters: query,
    );
Future<Json> body(Stream<List<int>> stream, {int limit = 65536}) async {
  final bytes = <int>[];
  await for (final part in stream.timeout(const Duration(seconds: 20))) {
    if (bytes.length + part.length > limit) throw const FormatException('响应过大');
    bytes.addAll(part);
  }
  return jsonDecode(utf8.decode(bytes)) as Json;
}

void reply(HttpResponse r, Object value) {
  r.headers.contentType = ContentType.json;
  r.write(jsonEncode(value));
}

String cleanName(dynamic s) => s is String && s.length <= 80
    ? s.replaceAll(RegExp(r'[\x00-\x1f\u202a-\u202e]'), '')
    : 'SyncDesk';

abstract class Mesh {
  Mesh(this.native, {this.port = servicePort, this.testing = false});
  final Native native;
  final int port;
  final bool testing;
  final Json settings = {};
  final Map<String, Json> peers = {};
  late final SecurityContext tls;
  late final String id;
  late final String platform;
  String get name => settings['name'];
  bool get bluetooth => settings["bluetooth"] == true;
  bool get usb => settings["wired"] == true;
  bool usesUsb(Json peer) =>
      peer['online'] == true &&
      peer['via'] == null &&
      (usb || _usbLocal(peer['host']) != null);
  bool get wired => usb || bluetooth;
  String? pin;
  final _incomingPairs = <String, _PairInvite>{};
  final _removingContacts = <String>{};
  final _sendingRemovals = <String>{};
  final _inviteRate = <String, List<int>>{};
  _PairInvite? _outgoingPair;
  String? _expectedPeer;
  int pinUntil = 0, attempts = 0;
  bool active = false;
  HttpServer? server;
  int? _boundPort;
  LanDiscovery? _discovery;
  Timer? _discoveryRetry;
  int _discoveryFailures = 0;
  Timer? _networkEvent;
  bool _refreshRequested = false;
  // Android can close a listener before reporting the lost Wi-Fi interface.
  // Reading address or port on that socket would throw even from a heartbeat.
  final _linkServers = <String, ({HttpServer server, String address})>{};
  final _linkProbes = <String>{};
  Timer? _clock;
  int _cadence = 0;
  bool get savingPower =>
      settings['powerSave'] == true || settings['eink'] == true;
  bool get busyTransferring => false;
  void updateCadence() {
    if (!active) return;
    final busy =
        busyTransferring ||
        _tunnels.isNotEmpty ||
        _offering.isNotEmpty ||
        (pin != null && now < pinUntil);
    final seconds = savingPower && !busy ? 9 : 3;
    if (_clock?.isActive == true && _cadence == seconds) return;
    _clock?.cancel();
    _cadence = seconds;
    _clock = Timer.periodic(Duration(seconds: seconds), (_) {
      updateCadence();
      unawaited(refresh());
    });
  }

  List<String> addresses = [];
  List<Json> networks = [];
  final routes = <String, Map<String, int>>{};
  String? get adapter => settings['adapter'];
  static String networkValue(String ip, String mask, {bool broadcast = false}) {
    final a = InternetAddress(ip).rawAddress,
        m = InternetAddress(mask).rawAddress;
    return List.generate(
      4,
      (i) => broadcast ? a[i] | (255 - m[i]) : a[i] & m[i],
    ).join('.');
  }

  bool onBoundNetwork(String ip) {
    if (ip.contains(':')) return _linkFor(ip) != null;
    if (binding == null) return !wired && adapter == null;
    final card = networks.where((e) => e['ip'] == binding).firstOrNull;
    return card != null &&
        networkValue(ip, card['mask']) == networkValue(binding!, card['mask']);
  }

  String? binding;
  String? _warning, _discoveryWarning, _scanWarning;
  String? get warning => _scanWarning ?? _warning ?? _discoveryWarning;
  set warning(String? value) => _warning = value;
  int _tick = 0;
  final _clients = <String, HttpClient>{};
  // Keep one status connection separate from long-running media streams.
  final _reverseControl = <String, HttpClient>{};
  final _checks = <String, Future<void>>{};
  final _pending = <String, Set<void Function()>>{};
  final _probes = <HttpClient>{};
  // An old listener or a late result must not modify a new network session.
  int _generation = 0;
  int _lifecycle = 0;
  String? _networkSignature;
  final _directPorts = <String, Map<String, int>>{};
  final _lastDirect = <String, (String, int)>{};
  Set<String> _usbLocals = {};
  final _beforeUsb = <String, (String, int)>{};
  final _seen = <String, int>{};
  final _tunnels = <_RelayPipe>{};
  final _failedDirect = <String, int>{};
  final _reverseIdle = <String, Map<Socket, Timer>>{};
  final _reverseWaiting = <String, List<Completer<Socket>>>{};
  final _offering = <String, HttpServer?>{};
  final _probingDirect = <String, Future<void>>{};
  bool needsReverse(String key) {
    final peer = peers[key];
    return active &&
        server != null &&
        trusted.containsKey(key) &&
        peer != null &&
        peer['via'] == null &&
        _failedDirect.containsKey(key) &&
        _allowedAddress(peer['host']) &&
        (_reverseIdle[key]?.length ?? 0) < 2 &&
        _reverseCount(key) < _maxReverse;
  }

  final _adverts = <String, Set<String>>{};
  int _opening = 0;
  bool get relayEnabled => settings['relay'] == true;
  Future<void> setRelay(bool enabled) async {
    settings['relay'] = enabled;
    if (!enabled) _closePipes((pipe) => pipe.forwarding);
    await persist();
  }

  List<Json> shareRoutes(String key) {
    if (!relayEnabled || !_direct(key)) return [];
    return [
      for (final e in peers.entries)
        if (e.key != key && _direct(e.key))
          {
            'id': e.key,
            'name': e.value['name'],
            'platform': e.value['platform'],
          },
    ];
  }

  Map<String, dynamic> get trusted => settings['trusted'];
  Json get hello => {
    'id': id,
    'name': name,
    'platform': platform,
    'port': _boundPort ?? port,
  };
  Future<void> _writer = Future.value();
  Future<void> persist() {
    final snap = jsonEncode(settings);
    final result = _writer.then((_) async {
      await native('save', {'data': snap});
    });
    _writer = result.catchError((Object _) {});
    return result;
  }

  Future<void> initNetwork(Json info) async {
    final raw = await native('load', {});
    if (raw != null) settings.addAll(jsonDecode(raw));
    platform = info['platform'];
    settings['name'] ??= cleanName(info['name']);
    settings['trusted'] ??= <String, dynamic>{};
    if (settings['key'] == null) {
      settings.addAll(await Isolate.run(makeIdentity));
      await persist();
    }
    final pem = settings['cert'] as String;
    id = fingerprint(
      base64.decode(
        const LineSplitter()
            .convert(pem)
            .where((s) => !s.startsWith('-'))
            .join()
            .trim(),
      ),
    );
    tls = SecurityContext()
      ..useCertificateChainBytes(utf8.encode(pem))
      ..usePrivateKeyBytes(utf8.encode(settings['key']));
    for (final e in trusted.entries) {
      peers[e.key] = {
        ...Map<String, dynamic>.from(e.value['peer']),
        'online': false,
      };
    }
  }

  Future<void> setActive(bool value) async {
    final lifecycle = ++_lifecycle;
    _refreshTask = null;
    _refreshRequested = false;
    _networkEvent?.cancel();
    _networkEvent = null;
    active = value;
    _clock?.cancel();
    if (!value) {
      pin = null;
      await _unbind();
      return;
    }
    await _resumeContactCleanup();
    if (!active || lifecycle != _lifecycle) return;
    await refresh();
    if (lifecycle == _lifecycle) updateCadence();
  }

  Future<void> _unbind() async {
    onEndpointClosed();
    _generation++;
    _clearPairing();
    _checks.clear();
    _probingDirect.clear();
    _offering.clear();
    for (final client in _probes) {
      client.close(force: true);
    }
    _probes.clear();
    for (final key in _pending.keys.toList()) {
      _cancelPending(key);
    }
    for (final key in _failedDirect.keys.toList()) {
      _resetReverse(key);
    }
    _closePipes((_) => true);
    _adverts.clear();
    _resetDiscoveryRetry();
    _discovery?.close();
    _discovery = null;
    final links = _linkServers.values.toList();
    _linkServers.clear();
    _linkProbes.clear();
    _usbLocals = {};
    _beforeUsb.clear();
    routes.clear();
    _directPorts.clear();
    _seen.clear();
    _tick = 0;
    final old = server;
    server = null;
    _boundPort = null;
    for (final client in _clients.values) {
      client.close(force: true);
    }
    _clients.clear();
    for (final peer in peers.values) {
      peer['online'] = false;
    }
    await old?.close(force: true);
    for (final link in links) {
      await link.server.close(force: true);
    }
  }

  void _cancelPending(String key) {
    for (final cancel in _pending.remove(key) ?? <void Function()>{}) {
      cancel();
    }
  }

  Future<void>? _refreshTask;

  // Connectivity callbacks often arrive in bursts (availability, addresses,
  // routes). Limit work while guaranteeing a refresh even during churn.
  void networkChanged() {
    if (!active || _networkEvent != null) return;
    _networkEvent = Timer(const Duration(milliseconds: 300), () {
      _networkEvent = null;
      unawaited(refreshNow());
    });
  }

  /// The foreground refresh button and network callbacks bypass UDP backoff.
  /// If an older scan is running, wait for one fresh inventory afterwards.
  Future<void> refreshNow() {
    if (!active) return Future.value();
    _networkEvent?.cancel();
    _networkEvent = null;
    _refreshRequested = true;
    return refresh();
  }

  Future<void> refresh() {
    if (!active) return Future.value();
    final lifecycle = _lifecycle;
    return _refreshTask ??= _drainRefresh(lifecycle).whenComplete(() {
      if (_lifecycle == lifecycle) _refreshTask = null;
    });
  }

  Future<void> _drainRefresh(int lifecycle) async {
    do {
      final immediate = _refreshRequested;
      _refreshRequested = false;
      await _refresh(lifecycle, immediate);
    } while (_refreshRequested && active && lifecycle == _lifecycle);
  }

  Future<List<Json>> networkInterfaces() async => testing
      ? []
      : [
          for (final e in await native('interfaces', {}) as List)
            if (privateIp(e['ip'])) Json.from(e),
        ];

  Future<void> _refresh(int lifecycle, bool immediate) async {
    bool current() => active && lifecycle == _lifecycle;
    try {
      final cards = await networkInterfaces();
      if (!testing && current()) await _attachLinkAddresses(cards);
      if (!current()) return;
      final all = cards.map((n) => n['ip'] as String).toList()..sort();
      final usbLocals = await _detectUsb(all);
      String? source;
      if (wired) {
        final selected = List<String>.from(
          await native(bluetooth ? 'bluetooth' : 'usb', {}),
        );
        source = all.where(selected.contains).firstOrNull;
      } else if (adapter != null) {
        source = cards.where((e) => e['name'] == adapter).firstOrNull?['ip'];
      }
      final ips = testing
          ? ['127.0.0.1']
          : (wired || adapter != null)
          ? [?source]
          : all;
      if (!current()) return;
      _scanWarning = null;
      final signature = jsonEncode([
        _networkStamp(cards, source: source),
        usbLocals.toList()..sort(),
      ]);
      if (server != null &&
          _networkSignature != signature &&
          _usbOnlyChange(cards, usbLocals)) {
        await _refreshUsb(cards, usbLocals, ips, signature, current);
        if (!current()) return;
      }
      networks = cards;
      if (server == null ||
          _networkSignature != signature ||
          ips.join(',') != addresses.join(',') ||
          binding != source) {
        await _unbind();
        if (!current()) return;
        _usbLocals = usbLocals;
        _networkSignature = signature;
        binding = source;
        addresses = ips;
        if (!wired && adapter != null && source == null) {
          warning = '指定的网卡不可用，请重新选择';
          return;
        }
        if (bluetooth && source == null) {
          warning = '等待蓝牙个人区域网，请先在系统中建立蓝牙网络共享。';
          return;
        }
        if (wired && source == null) {
          warning = '等待 USB 网络共享，请连接数据线并在手机设置中开启 USB 网络共享。';
          return;
        }
        final bind = testing ? '127.0.0.1' : source ?? '0.0.0.0';
        final next = await HttpServer.bindSecure(bind, port, tls);
        if (!current()) {
          await next.close(force: true);
          return;
        }
        _boundPort = next.port;
        server = next;
        next.idleTimeout = const Duration(seconds: 20);
        next.listen(
          _receive,
          onError: (_) {},
          onDone: () {
            if (!identical(server, next)) return;
            server = null;
            _boundPort = null;
            networkChanged();
          },
        );
        warning = null;
        if (!testing) {
          await _listenOnLinks(cards, current);
          if (!current()) return;
        }
      }
      if (discoveryEnabled) await _ensureDiscovery(current, immediate);
      if (!current()) return;
      broadcast();
      _expirePairing();
      _tick++;
      if (_tick % 3 == 1) _retryContactRemovals();
      peers.removeWhere(
        (key, _) =>
            !trusted.containsKey(key) && now - (_seen[key] ?? 0) > 25000,
      );
      for (final key in trusted.keys.toList()) {
        if (immediate ||
            _tick % 3 == 1 ||
            peers[key]?['online'] == true ||
            now - (_seen[key] ?? 0) < 6500) {
          unawaited(check(key));
        }
      }
    } catch (_) {
      if (current()) {
        _scanWarning = server == null ? '无法启动共享，请检查网络或端口占用' : '暂时无法刷新网络，正在重试。';
      }
    }
  }

  void broadcast() => _discovery?.broadcast();

  // Tests use explicit loopback sockets only, never the production LAN.
  bool get discoveryEnabled => !testing;
  Future<RawDatagramSocket> bindDiscoverySocket(String? local) =>
      RawDatagramSocket.bind(
        local ?? InternetAddress.anyIPv4,
        local == null ? discoveryPort : 0,
        reuseAddress: true,
      );

  void _rememberRoute(String key, String ip, int port) {
    final candidates = routes[key] ??= {};
    final ports = _directPorts[key] ??= {};
    if (!candidates.containsKey(ip) && candidates.length >= 16) {
      final oldest = candidates.keys.first;
      candidates.remove(oldest);
      ports.remove(oldest);
    }
    candidates[ip] = now;
    ports[ip] = port;
  }

  void notice(Json data, String ip) {
    final key = data['id'];
    final port = data['port'];
    if (!active ||
        server == null ||
        !_allowedAddress(ip) ||
        port is! int ||
        port < 1 ||
        port > 65535 ||
        (!testing && port != servicePort) ||
        key == id ||
        !validId(key) ||
        !isSupportedPlatform(data['platform'])) {
      return;
    }
    if (!peers.containsKey(key) && peers.length >= 128) return;
    _seen[key] = now;
    _rememberRoute(key, ip, port);
    final old = peers[key];
    // An invitation is bound to the sender's observed address through the
    // final confirmation. Keep alternate routes for after that exchange.
    if (_outgoingPair?.id == key &&
        _outgoingPair?.status == 'pending' &&
        old != null &&
        old['host'] != ip) {
      return;
    }
    // Do not let the next one-way IPv4 advertisement replace a recently
    // confirmed HTTPS path while the user is pairing the two devices.
    if (!trusted.containsKey(key) &&
        old != null &&
        _linkFor(old['host']) != null &&
        !ip.contains(':') &&
        now - (routes[key]?[old['host']] ?? 0) < 23000) {
      return;
    }
    if (old != null && old['online'] == true && trusted.containsKey(key)) {
      if (old['via'] != null || old['reverse'] == true || _preferUsb(old, ip)) {
        unawaited(_tryDirect(key, ip, port));
      }
      return;
    }
    if (_checks.containsKey(key)) return;
    if (old != null && old['host'] != ip) {
      _clients.remove(key)?.close(force: false);
    }
    if (old?['via'] != null) _clients.remove(key)?.close(force: true);
    if (old?['reverse'] == true) _resetReverse(key);
    peers[key] = {
      'id': key,
      'name': cleanName(data['name']),
      'host': ip,
      'port': port,
      'platform': data['platform'],
      'online': false,
    };
    if (trusted.containsKey(key)) {
      unawaited(check(key));
    } else if (_removals.containsKey(key)) {
      unawaited(_deliverRemoval(key, peers[key]));
    }
  }

  HttpClient _client(String key, {bool heartbeat = false}) {
    final via = peers[key]?['via'] as String?;
    if (!active ||
        server == null ||
        (via != null
            ? !_canRelay(via, key)
            : !_allowedAddress(peers[key]!['host']))) {
      throw const FormatException('设备连接已暂停');
    }
    if (heartbeat && peers[key]?['reverse'] == true) {
      return _reverseControl.putIfAbsent(
        key,
        () => _newClient(key, reverse: true)..maxConnectionsPerHost = 1,
      );
    }
    return _clients.putIfAbsent(
      key,
      () => _newClient(key, via: via, reverse: peers[key]?['reverse'] == true),
    );
  }

  HttpClient _newClient(
    String key, {
    String? via,
    bool reverse = false,
    String? target,
  }) {
    final c = HttpClient(context: SecurityContext(withTrustedRoots: false))
      ..connectionTimeout = const Duration(seconds: 5)
      ..findProxy = ((_) => 'DIRECT')
      ..badCertificateCallback = (cert, host, port) =>
          fingerprint(cert.der) == key;
    final address = target ?? peers[key]?['host'] as String?;
    final source = binding ?? _usbLocal(address);
    if (via != null) {
      c.connectionTimeout = const Duration(seconds: 14);
      c.connectionFactory = (uri, _, _) => _relayConnection(via, key);
    } else if (reverse) {
      c.maxConnectionsPerHost = _maxReverse - 2;
      c.connectionTimeout = const Duration(seconds: 8);
      c.connectionFactory = (uri, _, _) => _nextReverse(key);
    } else {
      final host = address;
      final link = host == null ? null : _linkFor(host);
      if (link != null || source != null) {
        c.connectionFactory = (uri, _, _) => _boundConnection(
          uri,
          link?.address ?? source!,
          (cert) => fingerprint(cert.der) == key,
          destination: link == null ? null : host,
        );
      }
    }
    return c;
  }

  Json _savedPeer(Json peer) {
    return Json.from(peer)
      ..remove('stats')
      ..remove('online')
      ..remove('reverse');
  }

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
    final peer = peers[key];
    final pairing = op == 'pair' || op == 'pair-request';
    if (peer == null || !pairing && !trusted.containsKey(key)) {
      throw const FormatException('请先配对设备');
    }
    if (!active || server == null) throw const FormatException('设备连接已暂停');
    final url = endpoint(
      peer['host'],
      peer['port'],
      op,
      path == null ? null : {'path': path},
    );
    final generation = _generation;
    final stopped = Completer<Never>();
    HttpClientRequest? current;
    StreamIterator<List<int>>? source;
    Timer? idle;
    void abort(Object error, [StackTrace? trace]) {
      if (stopped.isCompleted) return;
      stopped.completeError(error, trace);
      current?.abort(error, trace);
      source?.cancel().ignore();
    }

    void cancel() => abort(const HttpException('网络已切换，请重试'));
    (_pending[key] ??= {}).add(cancel);

    Future<HttpClientResponse> send() async {
      final r = current = await _client(key, heartbeat: op == 'status').openUrl(
        head
            ? 'HEAD'
            : stream != null
            ? 'PUT'
            : data != null
            ? 'POST'
            : 'GET',
        url,
      );
      // done can fail while the producer is paused, before close() is called.
      r.done.then<void>(
        (_) {},
        onError: (Object e, StackTrace s) => abort(e, s),
      );
      if (stopped.isCompleted || generation != _generation) {
        r.abort();
        throw const HttpException('网络已切换，请重试');
      }
      r.followRedirects = false;
      headers?.forEach((name, value) => r.headers.set(name, value));
      r.headers.set('x-peer', id);
      if (!pairing) {
        r.headers.set('authorization', 'Bearer ${trusted[key]['token']}');
      }
      if (range != null) r.headers.set('range', range);
      if (data != null) {
        r.headers.contentType = ContentType.json;
        r.add(utf8.encode(jsonEncode(data)));
      }
      if (stream != null) {
        r.contentLength = length!;
        // Bound queued data and interrupt the producer even if the TCP sink
        // or file stream is stalled. A progressing transfer has no total cap.
        final input = source = StreamIterator(stream);
        int queued = 0, progress = 0, last = -1;
        idle = Timer.periodic(const Duration(seconds: 20), (_) {
          if (last == progress) abort(const HttpException('上传长时间无响应'));
          last = progress;
        });
        while (await input.moveNext()) {
          if (stopped.isCompleted) throw const HttpException('上传已中断');
          final chunk = input.current;
          r.add(chunk);
          progress += chunk.length;
          queued += chunk.length;
          if (queued >= 256 * 1024) {
            await r.flush();
            queued = 0;
          }
        }
        await r.flush();
        idle?.cancel();
        source = null;
      }
      final slow =
          op == 'version' ||
          op == 'resume' ||
          op == 'upload' ||
          op == 'sync-index' ||
          op == 'sync-apply';
      final response = await r.close().timeout(
        slow ? const Duration(minutes: 15) : const Duration(seconds: 20),
      );
      final status = response.statusCode;
      if (status >= 300 && status != 416) {
        final transient =
            status >= 500 || status == 408 || status == 425 || status == 429;
        Json error;
        try {
          error = await body(response);
        } on FormatException {
          if (transient) throw HttpException('设备暂时不可用 ($status)');
          rethrow;
        }
        if (status == 403 &&
            op == 'status' &&
            error['contactRemoval'] is Json) {
          // The response is already complete. Revoking the contact cancels
          // every other request to this peer, but must not interrupt cleanup.
          _pending[key]?.remove(cancel);
          await _acceptRemovalReply(key, peer, error['contactRemoval']);
        }
        final message = error['error']?.toString() ?? '请求失败 ($status)';
        if (transient) throw HttpException(message);
        throw FormatException(message);
      }
      return response;
    }

    try {
      return await Future.any([stopped.future, send()]);
    } catch (error, trace) {
      abort(error, trace);
      rethrow;
    } finally {
      idle?.cancel();
      final active = _pending[key];
      active?.remove(cancel);
      if (active?.isEmpty == true) _pending.remove(key);
    }
  }

  Future<Json> remote(String key, String op, [Json? args]) async =>
      body(await request(key, op, data: args), limit: 32 * 1024 * 1024);

  Future<void> check(String key) {
    if (!active || server == null || !trusted.containsKey(key)) {
      return Future.value();
    }
    final probe = _probingDirect[key];
    if (probe != null) return probe;
    final previous = _checks[key];
    if (previous != null) return previous;
    late final Future<void> current;
    current = _checkRoutes(key, _generation).whenComplete(() {
      if (identical(_checks[key], current)) _checks.remove(key);
    });
    return _checks[key] = current;
  }

  Future<void> _checkRoutes(String key, int generation) async {
    final attempted = <(String?, String, int, bool)>{};
    while (generation == _generation && active && attempted.length < 4) {
      final peer = peers[key];
      if (peer == null || !trusted.containsKey(key)) return;
      final via = peer['via'] as String?;
      final reverse = peer['reverse'] == true;
      final host = peer['host'] as String;
      final port = peer['port'] as int;
      if (!attempted.add((via, host, port, reverse))) return;
      bool unchanged() =>
          identical(peer, peers[key]) &&
          reverse == (peer['reverse'] == true) &&
          peer['host'] == host;
      try {
        final stats = await remote(key, 'status').timeout(_openingTimeout);
        if (generation != _generation || !trusted.containsKey(key)) return;
        if (!unchanged()) continue;
        if (via != null && !_canRelay(via, key)) {
          throw const HttpException('中继已撤回');
        }
        await _recordStatus(key, peer, stats);
        return;
      } catch (_) {
        if (generation != _generation || !trusted.containsKey(key)) return;
        if (!unchanged()) continue;
        peer['online'] = false;
        _cancelPending(key);
        _clients.remove(key)?.close(force: true);
        if (reverse) _resetReverse(key);
        if (via == null) {
          _failedDirect[key] = now;
          _closePipes((p) => p.source == key || p.target == key);
          _learnRoutes(key, null);
          if (_directPorts[key]?[host] == port) {
            routes[key]?.remove(host);
            _directPorts[key]?.remove(host);
          }
        }
        if (attempted.length >= 4 || !_alternate(key, attempted)) return;
      }
    }
  }

  // A failed endpoint is attempted only once per heartbeat. Prefer a fresh
  // local advertisement, then a known good address, then a one-hop route.
  bool _alternate(String key, Set<(String?, String, int, bool)> attempted) {
    final current = peers[key]!;
    final candidates = routes[key] ?? {};
    candidates.removeWhere((ip, stamp) => now - stamp > 20000);
    final previousV4 = trustedIPv4(trusted[key]);
    final links = _savedLinks(key);
    final direct = <(String, int)>{
      // When IPv4 has just failed, prefer an authenticated link-local
      // address before retrying more broadcasts from the same network.
      if (privateIp(current['host']) && links.isNotEmpty)
        (links.first, servicePort),
      for (final ip in candidates.keys.toList().reversed)
        (ip, _directPorts[key]?[ip] ?? servicePort),
      ?_lastDirect[key],
      if (previousV4 != null) (previousV4, servicePort),
      if (previousV4 != null && platform == 'Windows' && !testing)
        for (final host in _windowsHints(previousV4)) (host, servicePort),
      for (final host in links) (host, servicePort),
    };
    for (final (ip, port) in direct) {
      if (!_allowedAddress(ip) || attempted.contains((null, ip, port, false))) {
        continue;
      }
      peers[key] = {...current, 'host': ip, 'port': port, 'online': false}
        ..remove('via')
        ..remove('reverse');
      return true;
    }
    final hubs = _adverts.keys.where((hub) => _canRelay(hub, key)).toList()
      ..sort((a, b) {
        final aPc = isDesktopPlatform(peers[a]?['platform']);
        final bPc = isDesktopPlatform(peers[b]?['platform']);
        return aPc == bPc ? a.compareTo(b) : (aPc ? -1 : 1);
      });
    for (final hub in hubs) {
      final host = peers[hub]!['host'] as String;
      final port = peers[hub]!['port'] as int;
      if (attempted.contains((hub, host, port, false))) continue;
      peers[key] = {
        ...current,
        'host': host,
        'port': port,
        'via': hub,
        'online': false,
      }..remove('reverse');
      return true;
    }
    return false;
  }

  Future<void> _recordStatus(String key, Json peer, Json stats) async {
    final becameOnline = peer['online'] != true;
    final requested = stats.remove('needsReverse') == true;
    final routes = stats.remove('routes');
    peer.addAll({
      'online': true,
      'stats': stats,
      'name': cleanName(stats['name']),
    });
    if (peer['via'] == null && peer['reverse'] != true) {
      final previous = _lastDirect[key];
      if (_usbLocal(peer['host']) != null &&
          previous != null &&
          _usbLocal(previous.$1) == null) {
        _beforeUsb[key] = previous;
      }
      _lastDirect[key] = (peer['host'], peer['port']);
      _failedDirect.remove(key);
      _learnRoutes(key, routes);
      if (requested) unawaited(_offerReverse(key));
    } else if (now - (_failedDirect[key] ?? 0) > 15000) {
      final candidate = _lastDirect[key];
      if (peer['reverse'] == true) {
        unawaited(_tryDirect(key, peer['host'], peer['port']));
      } else if (candidate != null) {
        unawaited(_tryDirect(key, candidate.$1, candidate.$2));
      }
    }
    final record = trusted[key];
    final saved = record['peer'];
    if (becameOnline) onPeerOnline(key);
    // Preserve the most recent authenticated IPv6 endpoint across IPv4,
    // relay and app restarts. A discovery announcement alone cannot set it.
    final link =
        directLinkAddress(peer) ??
        record['lastLink6'] ??
        directLinkAddress(saved);
    final ipv4 = _directIPv4(peer) ?? trustedIPv4(record);
    if (record['lastLink6'] != link ||
        record['lastIPv4'] != ipv4 ||
        saved['host'] != peer['host'] ||
        saved['name'] != peer['name'] ||
        saved['via'] != peer['via'] ||
        saved['port'] != peer['port']) {
      if (link != null) record['lastLink6'] = link;
      if (ipv4 != null) record['lastIPv4'] = ipv4;
      record['peer'] = _savedPeer(peer);
      // A local persistence error does not make the peer unreachable.
      try {
        await persist();
      } catch (_) {
        warning = '更新设备地址失败，请检查本地存储';
      }
    }
  }

  Future<String> probe(String ip) async {
    ip = ip.trim();
    if (!privateIp(ip) || !onBoundNetwork(ip) || !active || server == null) {
      throw const FormatException('请填写局域网或 VPN 的 IPv4 地址');
    }
    String? key;
    final generation = _generation;
    final client = HttpClient(context: SecurityContext(withTrustedRoots: false))
      ..findProxy = ((_) => 'DIRECT')
      ..connectionTimeout = const Duration(seconds: 5)
      ..badCertificateCallback = (c, _, _) {
        key = fingerprint(c.der);
        return true;
      };
    final source = binding;
    if (source != null) {
      client.connectionFactory = (uri, _, _) =>
          _boundConnection(uri, source, (cert) {
            key = fingerprint(cert.der);
            return true;
          });
    }
    _probes.add(client);
    try {
      final q = await client.getUrl(endpoint(ip, servicePort, 'hello'));
      q.followRedirects = false;
      final data = await body(
        await q.close().timeout(const Duration(seconds: 6)),
      );
      if (generation != _generation ||
          data['id'] != key ||
          key == id ||
          data['port'] != servicePort) {
        throw const FormatException('未发现其他设备');
      }
      notice(data, ip);
      if (!peers.containsKey(key)) throw const FormatException('设备不可用');
      return key!;
    } finally {
      _probes.remove(client);
      client.close(force: true);
    }
  }

  String issuePin([String? expected]) {
    _expectedPeer = expected;
    pinUntil = now + 120000;
    attempts = 0;
    pin = Random.secure().nextInt(100000000).toString().padLeft(8, '0');
    updateCadence();
    return pin!;
  }

  Future<void> pair(String key, String code) async {
    final result = await remote(key, 'pair', {'pin': code, ...hello});
    if (!validId(result['token'])) throw const FormatException('配对失败');
    await _trust(key, result['token']);
    await check(key);
  }

  Future<void> _trust(String key, String token, {bool terminal = false}) async {
    if (_contactCleanup.containsKey(key) || _removingContacts.contains(key)) {
      throw const FormatException('正在清理旧配对，请稍后重试');
    }
    final peer = _savedPeer(peers[key]!);
    final previous = trusted[key];
    onEndpointClosed(key);
    final record = <String, dynamic>{
      'token': token,
      'peer': peer,
      'write': false,
      if (terminal && platform == 'Windows' && peer['platform'] == 'Android')
        'terminal': true,
    };
    final removal = _removals.remove(key);
    trusted[key] = record;
    try {
      await persist();
    } catch (_) {
      if (identical(record, trusted[key])) {
        if (removal != null) _removals[key] = removal;
        if (previous == null) {
          trusted.remove(key);
        } else {
          trusted[key] = previous;
        }
      }
      rethrow;
    }
  }

  Future<void> removeContact(String key, {required bool eraseChat}) =>
      _removeContact(key, eraseChat: eraseChat);

  Future<void> onContactRemoved(String key, {required bool eraseChat}) async {}

  Future<void> forget(String key) async {
    _forgetPeer(key);
    await persist();
  }

  void _forgetPeer(String key) {
    onEndpointClosed(key);
    _incomingPairs.remove(key);
    if (_outgoingPair?.id == key) _outgoingPair = null;
    _checks.remove(key);
    _probingDirect.remove(key);
    _cancelPending(key);
    _lastDirect.remove(key);
    _beforeUsb.remove(key);
    routes.remove(key);
    _directPorts.remove(key);
    _seen.remove(key);
    _resetReverse(key);
    _learnRoutes(key, null);
    _closePipes((p) => p.source == key || p.target == key);
    trusted.remove(key);
    peers.remove(key);
    _clients.remove(key)?.close(force: true);
  }

  Future<void> _receive(
    HttpRequest q, {
    String? via,
    String? source,
    String? link,
  }) async {
    final r = q.response;
    try {
      final remote = q.connectionInfo!.remoteAddress;
      final address = link == null ? remote.address : _remoteLink(remote, link);
      if (!active ||
          (via == null ? !_allowedAddress(address) : !_direct(via))) {
        throw const FormatException('来源地址不可用');
      }
      final op = q.uri.path;
      if (op == '/hello' && via == null) {
        if (link != null && q.method == 'POST') {
          final generation = _generation;
          final data = await body(q, limit: 2048);
          if (generation != _generation ||
              _discovery?.acceptsReturn(link, data['reply']) != true ||
              data['target'] != id) {
            throw const FormatException('设备发现请求已失效');
          }
          notice(data, address);
        }
        reply(r, hello);
        return;
      }
      final key = q.headers.value('x-peer');
      if (key == null || !validId(key) || key == id) {
        throw const FormatException('设备未配对');
      }
      if (via != null && key != source) throw const FormatException('中继来源无效');
      if (op == '/contact-remove' || op == '/contact-remove-ack') {
        await _receiveRemoval(q, key, ack: op == '/contact-remove-ack');
        return;
      }
      if (op == '/pair-request') {
        if (via != null || q.method != 'POST') {
          throw const FormatException('请使用设备直连发起配对');
        }
        final generation = _generation;
        final args = await body(q, limit: 4096);
        if (generation != _generation || !active) {
          throw const FormatException('连接已变更');
        }
        reply(r, await _receiveInvite(key, address, args));
        return;
      }
      if (via == key && op == '/pair') throw const FormatException('回连仅限已配对设备');
      if (op == '/pair' && q.method == 'POST') {
        final args = await body(q, limit: 2048);
        if (pin == null ||
            (_expectedPeer != null && key != _expectedPeer) ||
            now >= pinUntil ||
            attempts++ >= 5 ||
            args['pin'] != pin ||
            args['id'] != key ||
            !isSupportedPlatform(args['platform']) ||
            args['port'] != (testing ? args['port'] : servicePort)) {
          throw const FormatException('配对码错误或过期，请重新生成');
        }
        pin = null;
        if (via == null) {
          notice(args, address);
        } else {
          _routePeer(via, args);
        }
        if (!peers.containsKey(key)) throw const FormatException('设备无效');
        final token = randomKey();
        await _trust(key, token);
        reply(r, {'token': token});
        unawaited(check(key));
        return;
      }
      final auth = trusted[key];
      if (auth == null ||
          q.headers.value('authorization') != 'Bearer ${auth['token']}') {
        r.statusCode = 403;
        reply(r, {
          'error': '请重新配对',
          if (auth == null && op == '/status')
            'contactRemoval': ?_removalReply(
              key,
              q.headers.value('authorization'),
            ),
        });
        return;
      }
      if (op == '/relay' || op == '/relay-in') {
        if (via != null) throw const FormatException('不允许多级中继');
        await _upgrade(q, key, address);
        return;
      }
      if (op == '/reverse') {
        if (via != null) throw const FormatException('不能通过中继发起回连');
        await _acceptReverse(q, key, address);
        return;
      }
      if (via == null &&
          peers[key]?['online'] == true &&
          _preferUsb(peers[key]!, address)) {
        // Only one side may hear USB discovery. A new inbound path still
        // needs its own pinned outbound check before replacing Wi-Fi.
        unawaited(_tryDirect(key, address, servicePort));
      } else if (via == null &&
          address != peers[key]?['host'] &&
          peers[key]?['online'] != true &&
          peers[key]?['via'] == null) {
        // The peer reached us from a new address with a valid pairing.
        // Remember it even if another heartbeat is already in flight.
        // Only a successful outbound pinned /status may persist the route.
        if (link != null) _rememberRoute(key, address, servicePort);
        _clients.remove(key)?.close(force: false);
        peers[key]?['host'] = address;
        unawaited(check(key));
      }
      if (via != null && op.startsWith('/terminal-')) {
        throw const FormatException('远程终端仅限已配对设备直连');
      }
      await servePeer(q, key, auth['write'] == true);
    } catch (e) {
      try {
        r.statusCode = 400;
        reply(r, {
          'error': e is FormatException ? e.message : '请求失败，请检查文件和访问权限',
        });
      } catch (_) {}
    } finally {
      try {
        await r.close();
      } catch (_) {}
    }
  }

  void onPeerOnline(String key) {}
  void onEndpointClosed([String? key]) {}
  Future<void> servePeer(HttpRequest request, String key, bool writable);
}
