import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:local_auth/local_auth.dart';

import 'sporedesk_ffi.dart';

class BoundHostInfo {
  const BoundHostInfo({
    required this.hostId,
    required this.hostFingerprint,
  });

  final Uint8List hostId;
  final String hostFingerprint;
}

class KeyVault {
  static const _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );
  static const _kPhonePriv = 'sporedesk_iroh_phone_priv_b64';
  static const _kPhonePub = 'sporedesk_iroh_phone_pub_b64';
  static const _kHostId = 'sporedesk_iroh_host_id_b64';
  static const _kWolMac = 'sporedesk_wol_mac';

  final LocalAuthentication _auth = LocalAuthentication();

  /// 強制驗證手機端硬體生物辨識／FIDO（指紋、臉部或系統安全憑證）。
  Future<bool> requireDeviceAuth(String reason) async {
    final supported = await _auth.isDeviceSupported();
    if (!supported) return true;
    return _auth.authenticate(
      localizedReason: reason,
      options: const AuthenticationOptions(
        stickyAuth: true,
        biometricOnly: false,
      ),
    );
  }

  Future<({Uint8List priv, Uint8List pub, String fingerprint})>
      ensurePhoneKeypair() async {
    final privB64 = await _storage.read(key: _kPhonePriv);
    final pubB64 = await _storage.read(key: _kPhonePub);
    if (privB64 != null && pubB64 != null) {
      final priv = base64Decode(privB64);
      final pub = base64Decode(pubB64);
      return (
        priv: priv,
        pub: pub,
        fingerprint: SporeDeskFfi.instance.fingerprint(pub),
      );
    }
    final kp = SporeDeskFfi.instance.generateKeypair();
    await _storage.write(key: _kPhonePriv, value: base64Encode(kp.priv));
    await _storage.write(key: _kPhonePub, value: base64Encode(kp.pub));
    return (
      priv: kp.priv,
      pub: kp.pub,
      fingerprint: SporeDeskFfi.instance.fingerprint(kp.pub),
    );
  }

  Future<void> saveBoundHost(Uint8List hostId) async {
    await _storage.write(key: _kHostId, value: base64Encode(hostId));
  }

  Future<BoundHostInfo?> loadBoundHost() async {
    final idB64 = await _storage.read(key: _kHostId);
    if (idB64 == null) return null;
    final id = base64Decode(idB64);
    if (id.length != 32) return null;
    return BoundHostInfo(
      hostId: id,
      hostFingerprint: SporeDeskFfi.instance.fingerprint(id),
    );
  }

  Future<void> saveWolMac(String mac) async {
    await _storage.write(key: _kWolMac, value: mac.trim().toUpperCase());
  }

  Future<String?> loadWolMac() async {
    return _storage.read(key: _kWolMac);
  }
}
