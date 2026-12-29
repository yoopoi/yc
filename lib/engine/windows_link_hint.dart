import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

// Windows SDK netioapi.h, MIB_IPNET_ROW2. Only the IPv4 arm of the
// 28-byte SOCKADDR_INET union is used, with its address in network order.
final class _Neighbor extends Struct {
  @Uint16()
  external int family;
  @Uint16()
  external int port;
  @Array(4)
  external Array<Uint8> ip;
  @Array(20)
  external Array<Uint8> unused;
  @Uint32()
  external int index;
  @Uint64()
  external int luid;
  @Array(32)
  external Array<Uint8> mac;
  @Uint32()
  external int length;
  @Int32()
  external int state;
  @Uint8()
  external int flags;
  @Uint32()
  external int reachabilityTime;
}

// Top-level initialization is lazy, so other platforms never load the DLL.
final _getNeighbor = DynamicLibrary.open('iphlpapi.dll')
    .lookupFunction<
      Uint32 Function(Pointer<_Neighbor>),
      int Function(Pointer<_Neighbor>)
    >('GetIpNetEntry2');

/// A modified EUI-64 is only a routing hint. The caller still has to bind
/// the local scope and verify the previously paired certificate.
String? eui64LinkHint(List<int> mac) {
  if (mac.length != 6 ||
      mac.any((n) => n < 0 || n > 255) ||
      mac.first.isOdd ||
      // Zero and the Android redacted address 02:00:00:00:00:00.
      (mac.first == 0 || mac.first == 2) && mac.skip(1).every((n) => n == 0)) {
    return null;
  }
  final bytes = Uint8List(16)
    ..[0] = 0xfe
    ..[1] = 0x80
    ..setRange(8, 11, mac)
    ..[11] = 0xff
    ..[12] = 0xfe
    ..setRange(13, 16, mac, 3);
  bytes[8] ^= 2;
  return InternetAddress.fromRawAddress(bytes).address;
}

/// Read one existing local neighbor entry for a paired IPv4 endpoint.
/// GetIpNetEntry2 does not enumerate neighbors or request address resolution.
String? windowsLinkHint(String ipv4, int interfaceIndex) {
  if (!Platform.isWindows ||
      interfaceIndex <= 0 ||
      interfaceIndex >= 0xffffffff) {
    return null;
  }
  final ip = InternetAddress.tryParse(ipv4);
  if (ip == null || ip.type != InternetAddressType.IPv4) return null;
  final bytes = ip.rawAddress;
  if (bytes[0] == 0 || ip.isLoopback || bytes[0] >= 224) return null;
  try {
    return using((arena) {
      final ptr = arena<_Neighbor>();
      final row = ptr.ref;
      row.family = 2; // AF_INET
      row.index = interfaceIndex;
      for (var i = 0; i < 4; i++) {
        row.ip[i] = bytes[i];
      }
      if (_getNeighbor(ptr) != 0 ||
          row.family != 2 ||
          row.index != interfaceIndex ||
          row.length != 6 ||
          // NL_NEIGHBOR_STATE: Probe through Permanent have a known address.
          row.state < 2 ||
          row.state > 6 ||
          row.flags & 2 != 0) {
        return null;
      }
      return eui64LinkHint([for (var i = 0; i < 6; i++) row.mac[i]]);
    });
  } on Object {
    return null;
  }
}
