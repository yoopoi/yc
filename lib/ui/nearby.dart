import 'dart:async';
import 'dart:convert';
import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'kit.dart';

typedef Data = Map<String, dynamic>;

/// A stable certificate ID breaks a tie, so the two devices make the same decision.
String? hotspotOwner(Data a, Data b) {
  final choices = [
    if (a['host'] == true && b['join'] == true) a,
    if (b['host'] == true && a['join'] == true) b,
  ];
  int score(Data d) =>
      (d['charging'] == true ? 101 : 0) + (d['battery'] as int).clamp(0, 100);
  choices.sort((x, y) {
    final order = score(y).compareTo(score(x));
    return order == 0 ? (x['id'] as String).compareTo(y['id']) : order;
  });
  return choices.firstOrNull?['id'];
}

class NearbyPage extends StatefulWidget {
  const NearbyPage({super.key, required this.me, required this.call});
  final Data me;
  final Future<Data> Function(String, Data) call;
  @override
  State<NearbyPage> createState() => _Nearby();
}

class _Nearby extends State<NearbyPage> {
  static const native = MethodChannel('syncdesk/native');
  static const wifi = MethodChannel('syncdesk/hotspot');
  Timer? timer;
  Data radio = {}, local = {}, peer = {};
  bool busy = false,
      started = false,
      asked = false,
      accepted = false,
      working = false,
      keep = false,
      finished = false;
  String step = '请在两台手机上进入此页面。先让一台手机可被发现，另一台搜索并选择它。';
  String? error, owner;
  bool issued = false;
  String get self => widget.me['id'];
  bool get host => owner == self;
  bool get connected => radio['connected'] != null;
  void refresh() {
    if (mounted) setState(() {});
  }

  Future<Data> status() async =>
      await wifi.invokeMapMethod<String, dynamic>('status') ?? {};
  @override
  void initState() {
    super.initState();
    guard(() async {
      final current = await status();
      if (current['hosting'] == true || current['joined'] == true) {
        keep = true;
        finished = true;
        step = '临时 Wi-Fi 正在使用。返回设备列表后仍可传输。';
      }
    });
  }

  Future<void> guard(Future<void> Function() work) async {
    if (busy || !mounted) return;
    busy = true;
    error = null;
    refresh();
    try {
      await work();
    } catch (e) {
      error = switch (e) {
        PlatformException() => e.message ?? '蓝牙不可用',
        FormatException() => e.message,
        _ => '连接未成功，请返回后重试',
      };
      if (!finished) {
        if (issued) await widget.call('endPin', {});
        issued = false;
        asked = false;
        accepted = false;
        owner = null;
        peer = {};
        radio = {};
        timer?.cancel();
        started = false;
        await native.invokeMethod('btStop');
        step = '连接已停止，可重新搜索蓝牙设备。';
        await wifi.invokeMethod('stop');
        working = false;
      }
    } finally {
      busy = false;
      refresh();
    }
  }

  Future<void> start() async {
    local = {
      ...?(await wifi.invokeMapMethod<String, dynamic>('capabilities')),
      'id': self,
    };
    await native.invokeMethod('btStart');
    started = true;
    timer?.cancel();
    timer = Timer.periodic(
      const Duration(milliseconds: 750),
      (_) => guard(poll),
    );
  }

  Future<void> send(String op, [Data args = const {}]) =>
      native.invokeMethod('btSend', {
        'data': jsonEncode({'v': 1, 'op': op, ...args}),
      });
  Future<void> poll() async {
    final before = connected;
    final session = radio['session'];
    radio = await native.invokeMapMethod<String, dynamic>('btState') ?? {};
    if (issued && host && await verified()) {
      await widget.call('endPin', {});
      success();
      return;
    }
    if (before && session != radio['session']) {
      throw const FormatException('蓝牙连接已切换，需重新确认。');
    }
    if (!connected) {
      if (before && !finished) {
        throw const FormatException('蓝牙连接已断开，请重新发起连接');
      }
      if (radio['error'] != null) error = radio['error'];
      return;
    }
    if (!before) {
      step = '已建立蓝牙连接，正在比较两台手机的网络能力和电量。';
      await send('hello', local);
    }
    for (final msg in radio['messages'] as List) {
      final m = jsonDecode(msg) as Data;
      if (m['v'] != 1) continue;
      if (m['op'] == 'hello' && peer.isEmpty) {
        if (m['id'] == self ||
            !RegExp(r'^[0-9a-f]{64}$').hasMatch(m['id']) ||
            m['battery'] is! int) {
          throw const FormatException('设备信息无效');
        }
        peer = m;
        owner = hotspotOwner(local, peer);
        if (owner == null) {
          throw const FormatException('两台设备无法自动建立热点，可改用系统蓝牙网络共享。');
        }
        step = '${host ? '本机' : '对方'}将创建临时 Wi-Fi。双方确认后会互相授权读取共享目录。';
      } else if (m['op'] == 'agree' && owner != null && m['owner'] == owner) {
        accepted = true;
      } else if (asked && accepted && !host && m['op'] == 'join' && !working) {
        working = true;
        step = '请在安卓系统弹窗中确认加入临时 Wi-Fi。';
        refresh();
        await wifi.invokeMethod('join', {
          'ssid': m['ssid'],
          'password': m['password'],
          'security': m['security'],
        });
        if (!mounted) return;
        await widget.call('refresh', {});
        await send('ready');
        step = '热点已连接，等待校验设备指纹。';
      } else if (asked && accepted && host && working && m['op'] == 'ready') {
        await widget.call('refresh', {});
        final code = await widget.call('pin', {'expected': peer['id']});
        issued = true;
        await send('pair', {'code': code['pin'], 'ip': (await status())['ip']});
        step = '对方已加入临时网络，正在配对。';
      } else if (asked && accepted && !host && working && m['op'] == 'pair') {
        await completePair(m);
        try {
          await send('complete');
        } catch (_) {
          /* Host also verifies authenticated device state. */
        }
        success();
      } else if (host && issued && m['op'] == 'complete' && await verified()) {
        await widget.call('endPin', {});
        success();
      }
    }
    if (host && asked && accepted && !working && !finished) {
      working = true;
      step = '正在创建临时 Wi-Fi，请允许附近设备访问。';
      refresh();
      final credentials = await wifi.invokeMapMethod<String, dynamic>('create');
      if (!mounted) return;
      await send('join', credentials!);
      step = '已发送临时网络参数，等待另一台手机加入。';
    }
  }

  Future<bool> verified() async {
    final state = await widget.call('state', {});
    return state['pin'] == null &&
        (state['devices'] as List).any(
          (d) =>
              d['id'] == peer['id'] &&
              d['paired'] == true &&
              d['online'] == true,
        );
  }

  Future<void> completePair(Data msg) async {
    final addr = (await status())['ip'] ?? msg['ip'];
    for (int i = 0; i < 10 && mounted; i++) {
      await widget.call('refresh', {});
      if (addr != null && i % 3 == 0) {
        try {
          final p = await widget.call('probe', {'ip': addr});
          if (p['device'] != peer['id']) {
            throw const FormatException('热点设备指纹不同');
          }
        } catch (_) {
          /* UDP discovery can still locate the pinned identity. */
        }
      }
      final devices = (await widget.call('state', {}))['devices'] as List;
      if (devices.any((d) => d['id'] == peer['id'] && d['via'] == null)) {
        await widget.call('pair', {'device': peer['id'], 'pin': msg['code']});
        return;
      }
      await Future.delayed(const Duration(seconds: 1));
    }
    throw const FormatException('未找到匹配的热点设备，未授权共享。');
  }

  void success() {
    keep = true;
    finished = true;
    timer?.cancel();
    step = '连接成功，可返回设备列表浏览和发送文件。';
  }

  Future<void> stop() async {
    timer?.cancel();
    await native.invokeMethod('btStop');
    await wifi.invokeMethod('stop');
    if (mounted) Navigator.pop(context, false);
  }

  @override
  void dispose() {
    timer?.cancel();
    unawaited(native.invokeMethod('btStop'));
    if (!keep) {
      unawaited(wifi.invokeMethod('stop'));
    }
    if (host && working && !finished) unawaited(widget.call('endPin', {}));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => CupertinoPageScaffold(
    child: SafeArea(
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Row(
            children: [
              iconBtn(
                LucideIcons.chevronLeft,
                '返回',
                () => Navigator.pop(context, finished),
              ),
              txt('手机直连', bold: true, size: 21),
            ],
          ),
          space,
          Center(child: DeviceArt(phone: true, width: 137)),
          space,
          Text(step, textAlign: TextAlign.center, style: style(15)),
          space,
          if (error != null) ...[Text(error!, style: style(14, red)), gap],
          if (finished) ...[
            button(
              LucideIcons.folderOpen,
              '查看设备',
              () => Navigator.pop(context, true),
              primary: true,
            ),
            gap,
            button(LucideIcons.unplug, '断开临时 Wi-Fi', stop, color: red),
          ] else if (!connected) ...[
            if (!busy) ...[
              button(
                LucideIcons.bluetoothSearching,
                started ? '重新搜索' : '搜索蓝牙设备',
                () => guard(start),
                primary: true,
              ),
              gap,
              if (started)
                button(
                  LucideIcons.radio,
                  '让此手机可被发现',
                  () => guard(() async {
                    await native.invokeMethod('btVisible');
                  }),
                ),
            ],
            space,
            if (radio['scanning'] == true ||
                radio['connecting'] == true ||
                busy)
              CupertinoActivityIndicator(color: sub, animating: !reduceMotion),
            for (final p in radio['devices'] ?? [])
              tile(
                LucideIcons.smartphone,
                p['name'] ?? '蓝牙设备',
                '${p['address']}  ${p['paired'] == true ? '已配对' : ''}',
                () => guard(() async {
                  await native.invokeMethod('btConnect', {
                    'address': p['address'],
                  });
                }),
              ),
          ] else ...[
            tile(
              LucideIcons.bluetoothConnected,
              radio['connected'],
              peer.isEmpty
                  ? '协商中'
                  : '电量 ${peer["battery"]}%  ·  指纹 ${peer['id'].substring(0, 12)}',
              null,
            ),
            gap,
            if (!asked && owner != null)
              button(
                LucideIcons.link,
                '同意连接并共享',
                () => guard(() async {
                  await send('agree', {'owner': owner});
                  asked = true;
                  step = '等待对方确认连接。';
                }),
                primary: true,
              )
            else
              CupertinoActivityIndicator(color: sub, animating: !reduceMotion),
            space,
            button(LucideIcons.x, '取消连接', stop),
          ],
        ],
      ),
    ),
  );
}
