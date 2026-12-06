import 'dart:io';
import 'dart:typed_data';

/// Wake-on-LAN（網路喚醒）Magic Packet 發送服務，用於喚醒進入 s2idle／睡眠的區網主機。
class WolService {
  /// 預設留空（避免於公開原始碼硬寫真實網卡硬體識別碼；可透過 `--dart-define=DEFAULT_WOL_MAC=...` 或於 App 內設定並存入安全儲存區）。
  static const String defaultMac = String.fromEnvironment('DEFAULT_WOL_MAC', defaultValue: '');

  /// 驗證並解析 MAC 位址為 6 bytes；格式不合法時回傳 null。
  static Uint8List? parseMac(String raw) {
    final cleaned = raw.trim().replaceAll('-', ':').toUpperCase();
    final parts = cleaned.split(':');
    if (parts.length != 6) return null;
    final bytes = Uint8List(6);
    for (var i = 0; i < 6; i++) {
      if (parts[i].length != 2) return null;
      final v = int.tryParse(parts[i], radix: 16);
      if (v == null || v < 0 || v > 255) return null;
      bytes[i] = v;
    }
    return bytes;
  }

  /// 廣播標準 UDP Port 9 Magic Packet（6x 0xFF + 16x MAC）連發 3 次提高區網喚醒成功率。
  static Future<void> sendMagicPacket(
    String macAddress, {
    String broadcastIp = '255.255.255.255',
    int port = 9,
  }) async {
    final mac = parseMac(macAddress);
    if (mac == null) {
      throw FormatException('MAC 位址格式無效：$macAddress（範例：AA:BB:CC:DD:EE:FF）');
    }

    final packet = Uint8List(6 + 16 * 6);
    for (var i = 0; i < 6; i++) {
      packet[i] = 0xFF;
    }
    for (var i = 0; i < 16; i++) {
      packet.setRange(6 + i * 6, 6 + (i + 1) * 6, mac);
    }

    final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    try {
      socket.broadcastEnabled = true;
      final target = InternetAddress(broadcastIp);
      for (var i = 0; i < 3; i++) {
        socket.send(packet, target, port);
        if (i < 2) {
          await Future<void>.delayed(const Duration(milliseconds: 80));
        }
      }
    } finally {
      socket.close();
    }
  }
}
