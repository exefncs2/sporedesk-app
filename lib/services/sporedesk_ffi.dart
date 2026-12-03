import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

typedef _GenKeyNative = Int32 Function(Pointer<Uint8>, Pointer<Uint8>);
typedef _GenKeyDart = int Function(Pointer<Uint8>, Pointer<Uint8>);

typedef _FpNative = Int32 Function(Pointer<Uint8>, Pointer<Uint8>, IntPtr);
typedef _FpDart = int Function(Pointer<Uint8>, Pointer<Uint8>, int);

typedef _PairNative = Int32 Function(
  Pointer<Utf8>,
  Pointer<Uint8>,
  Pointer<Utf8>,
  Pointer<Uint8>,
  Pointer<Uint8>,
  IntPtr,
);
typedef _PairDart = int Function(
  Pointer<Utf8>,
  Pointer<Uint8>,
  Pointer<Utf8>,
  Pointer<Uint8>,
  Pointer<Uint8>,
  int,
);

typedef _SendCmdNative = Int32 Function(
  Pointer<Uint8>,
  Pointer<Uint8>,
  Uint8,
  Pointer<Uint8>,
  IntPtr,
);
typedef _SendCmdDart = int Function(
  Pointer<Uint8>,
  Pointer<Uint8>,
  int,
  Pointer<Uint8>,
  int,
);

typedef _SessionConnectNative = Int32 Function(
  Pointer<Uint8>,
  Pointer<Uint8>,
  Pointer<Uint8>,
  IntPtr,
);
typedef _SessionConnectDart = int Function(
  Pointer<Uint8>,
  Pointer<Uint8>,
  Pointer<Uint8>,
  int,
);

typedef _SessionGrabNative = Int32 Function(
  Uint16,
  Uint8,
  Pointer<Uint16>,
  Pointer<Uint16>,
  Pointer<Uint8>,
  IntPtr,
  Pointer<Uint8>,
  IntPtr,
);
typedef _SessionGrabDart = int Function(
  int,
  int,
  Pointer<Uint16>,
  Pointer<Uint16>,
  Pointer<Uint8>,
  int,
  Pointer<Uint8>,
  int,
);

typedef _SessionInputNative = Int32 Function(
  Uint8,
  Int32,
  Int32,
  Pointer<Utf8>,
  Pointer<Uint8>,
  IntPtr,
);
typedef _SessionInputDart = int Function(
  int,
  int,
  int,
  Pointer<Utf8>,
  Pointer<Uint8>,
  int,
);

typedef _SessionCloseNative = Int32 Function();
typedef _SessionCloseDart = int Function();

typedef _StreamStartNative = Int32 Function(
  Uint16,
  Uint8,
  Pointer<Uint8>,
  IntPtr,
);
typedef _StreamStartDart = int Function(
  int,
  int,
  Pointer<Uint8>,
  int,
);

typedef _StreamPollNative = Int32 Function(
  Uint64,
  Pointer<Uint64>,
  Pointer<Uint16>,
  Pointer<Uint16>,
  Pointer<Uint8>,
  IntPtr,
  Pointer<Uint8>,
  IntPtr,
);
typedef _StreamPollDart = int Function(
  int,
  Pointer<Uint64>,
  Pointer<Uint16>,
  Pointer<Uint16>,
  Pointer<Uint8>,
  int,
  Pointer<Uint8>,
  int,
);

typedef _VaultSearchNative = Int32 Function(
  Pointer<Uint8>,
  Pointer<Uint8>,
  Pointer<Utf8>,
  Pointer<Uint8>,
  IntPtr,
);
typedef _VaultSearchDart = int Function(
  Pointer<Uint8>,
  Pointer<Uint8>,
  Pointer<Utf8>,
  Pointer<Uint8>,
  int,
);

typedef _MouseMoveFastNative = Int32 Function(Int32, Int32);
typedef _MouseMoveFastDart = int Function(int, int);

class PolledFrame {
  const PolledFrame({
    required this.seq,
    required this.width,
    required this.height,
    required this.jpeg,
  });

  final int seq;
  final int width;
  final int height;
  final Uint8List jpeg;
}

class RemoteFrame {
  const RemoteFrame({
    required this.width,
    required this.height,
    required this.jpeg,
  });

  final int width;
  final int height;
  final Uint8List jpeg;
}

class SporeDeskFfi {
  SporeDeskFfi._() {
    final lib = DynamicLibrary.open('libsporedesk_client.so');
    _genKey = lib.lookupFunction<_GenKeyNative, _GenKeyDart>(
      'sporedesk_generate_keypair',
    );
    _fp = lib.lookupFunction<_FpNative, _FpDart>('sporedesk_fingerprint');
    _pair = lib.lookupFunction<_PairNative, _PairDart>('sporedesk_pair');
    _sendCmd = lib.lookupFunction<_SendCmdNative, _SendCmdDart>(
      'sporedesk_send_cmd',
    );
    _sessionConnect =
        lib.lookupFunction<_SessionConnectNative, _SessionConnectDart>(
      'sporedesk_session_connect',
    );
    _sessionGrab = lib.lookupFunction<_SessionGrabNative, _SessionGrabDart>(
      'sporedesk_session_grab_frame',
    );
    _sessionInput = lib.lookupFunction<_SessionInputNative, _SessionInputDart>(
      'sporedesk_session_input',
    );
    _sessionClose = lib.lookupFunction<_SessionCloseNative, _SessionCloseDart>(
      'sporedesk_session_close',
    );
    _streamStart = lib.lookupFunction<_StreamStartNative, _StreamStartDart>(
      'sporedesk_stream_start',
    );
    _streamPoll = lib.lookupFunction<_StreamPollNative, _StreamPollDart>(
      'sporedesk_stream_poll',
    );
    _vaultSearch = lib.lookupFunction<_VaultSearchNative, _VaultSearchDart>(
      'sporedesk_vault_search',
    );
    _mouseMoveFast = lib.lookupFunction<_MouseMoveFastNative, _MouseMoveFastDart>(
      'sporedesk_mouse_move_fast',
    );
  }

  static SporeDeskFfi? _instance;
  static SporeDeskFfi get instance => _instance ??= SporeDeskFfi._();

  late final _GenKeyDart _genKey;
  late final _FpDart _fp;
  late final _PairDart _pair;
  late final _SendCmdDart _sendCmd;
  late final _SessionConnectDart _sessionConnect;
  late final _SessionGrabDart _sessionGrab;
  late final _SessionInputDart _sessionInput;
  late final _SessionCloseDart _sessionClose;
  late final _StreamStartDart _streamStart;
  late final _StreamPollDart _streamPoll;
  late final _VaultSearchDart _vaultSearch;
  late final _MouseMoveFastDart _mouseMoveFast;

  Pointer<Uint8>? _pollBuf;
  Pointer<Uint64>? _pollSeq;
  Pointer<Uint16>? _pollW;
  Pointer<Uint16>? _pollH;
  Pointer<Uint8>? _pollErr;

  ({Uint8List priv, Uint8List pub}) generateKeypair() {
    final privPtr = calloc<Uint8>(32);
    final pubPtr = calloc<Uint8>(32);
    try {
      final rc = _genKey(privPtr, pubPtr);
      if (rc != 0) throw StateError('Rust 金鑰生成失敗（rc=$rc）');
      return (
        priv: Uint8List.fromList(privPtr.asTypedList(32)),
        pub: Uint8List.fromList(pubPtr.asTypedList(32)),
      );
    } finally {
      _wipePtr(privPtr, 32);
      calloc.free(privPtr);
      calloc.free(pubPtr);
    }
  }

  String fingerprint(Uint8List pubKey) {
    final pubPtr = calloc<Uint8>(32);
    final outPtr = calloc<Uint8>(64);
    try {
      pubPtr.asTypedList(32).setAll(0, pubKey);
      final len = _fp(pubPtr, outPtr, 64);
      if (len <= 0) return 'unknown';
      return utf8.decode(outPtr.asTypedList(len));
    } finally {
      calloc.free(pubPtr);
      calloc.free(outPtr);
    }
  }

  /// 跨網免 IP QR 配對，回傳主機 32B Ed25519 公鑰（iroh NodeId）。
  Uint8List pair({
    required String qrUri,
    required Uint8List phonePriv,
    required String deviceLabel,
  }) {
    final qrPtr = qrUri.toNativeUtf8();
    final labelPtr = deviceLabel.toNativeUtf8();
    final privPtr = calloc<Uint8>(32);
    final outHostId = calloc<Uint8>(32);
    final errBuf = calloc<Uint8>(512);
    try {
      privPtr.asTypedList(32).setAll(0, phonePriv);
      final rc = _pair(qrPtr, privPtr, labelPtr, outHostId, errBuf, 512);
      if (rc != 0) {
        final rawErr = errBuf.asTypedList(512);
        final end = rawErr.indexOf(0);
        final msg = utf8.decode(
          end >= 0 ? rawErr.sublist(0, end) : rawErr,
          allowMalformed: true,
        );
        throw StateError(msg.isEmpty ? '配對失敗（rc=$rc）' : msg);
      }
      return Uint8List.fromList(outHostId.asTypedList(32));
    } finally {
      _wipePtr(privPtr, 32);
      calloc.free(qrPtr);
      calloc.free(labelPtr);
      calloc.free(privPtr);
      calloc.free(outHostId);
      calloc.free(errBuf);
    }
  }

  /// 跨網免 IP 發送 1-byte postcard 加密指令（Wi-Fi / 5G 皆可直連）。
  String sendCommand({
    required Uint8List hostId,
    required Uint8List phonePriv,
    required int cmdId,
  }) {
    final hostIdPtr = calloc<Uint8>(32);
    final privPtr = calloc<Uint8>(32);
    final outBuf = calloc<Uint8>(8192);
    try {
      hostIdPtr.asTypedList(32).setAll(0, hostId);
      privPtr.asTypedList(32).setAll(0, phonePriv);
      final rc = _sendCmd(hostIdPtr, privPtr, cmdId, outBuf, 8192);
      if (rc < 0) {
        final errLen = (-rc).clamp(0, 8192);
        final msg = utf8.decode(outBuf.asTypedList(errLen), allowMalformed: true);
        throw StateError(msg.isEmpty ? '指令執行失敗（rc=$rc）' : msg);
      }
      return utf8.decode(outBuf.asTypedList(rc), allowMalformed: true);
    } finally {
      _wipePtr(privPtr, 32);
      _wipePtr(outBuf, 8192);
      calloc.free(hostIdPtr);
      calloc.free(privPtr);
      calloc.free(outBuf);
    }
  }

  /// 建立遠端桌面持久 iroh QUIC 連線。
  void sessionConnect({
    required Uint8List hostId,
    required Uint8List phonePriv,
  }) {
    final hostIdPtr = calloc<Uint8>(32);
    final privPtr = calloc<Uint8>(32);
    final errBuf = calloc<Uint8>(512);
    try {
      hostIdPtr.asTypedList(32).setAll(0, hostId);
      privPtr.asTypedList(32).setAll(0, phonePriv);
      final rc = _sessionConnect(hostIdPtr, privPtr, errBuf, 512);
      if (rc != 0) {
        throw StateError(_readCString(errBuf, 512, '遠端桌面連線失敗（rc=$rc）'));
      }
    } finally {
      _wipePtr(privPtr, 32);
      calloc.free(hostIdPtr);
      calloc.free(privPtr);
      calloc.free(errBuf);
    }
  }

  /// 擷取一張主機 Wayland 桌面 JPEG 影格。
  RemoteFrame sessionGrabFrame({
    int maxWidth = 1280,
    int quality = 65,
  }) {
    const cap = 2 * 1024 * 1024;
    final outW = calloc<Uint16>(1);
    final outH = calloc<Uint16>(1);
    final outBuf = calloc<Uint8>(cap);
    final errBuf = calloc<Uint8>(512);
    try {
      final len = _sessionGrab(
        maxWidth,
        quality,
        outW,
        outH,
        outBuf,
        cap,
        errBuf,
        512,
      );
      if (len < 0) {
        throw StateError(_readCString(errBuf, 512, '擷取畫面失敗（rc=$len）'));
      }
      final w = outW.value;
      final h = outH.value;
      final jpeg = Uint8List.fromList(outBuf.asTypedList(len));
      return RemoteFrame(width: w, height: h, jpeg: jpeg);
    } finally {
      calloc.free(outW);
      calloc.free(outH);
      calloc.free(outBuf);
      calloc.free(errBuf);
    }
  }

  /// 送出遠端輸入：0=左鍵(a=x‰,b=y‰), 1=右鍵, 2=滾輪(a=dy), 3=打字(text), 4=特殊鍵(a=code)。
  void sessionInput({
    required int actionType,
    int a = 0,
    int b = 0,
    String text = '',
  }) {
    final textPtr = text.toNativeUtf8();
    final errBuf = calloc<Uint8>(512);
    try {
      final rc = _sessionInput(actionType, a, b, textPtr, errBuf, 512);
      if (rc != 0) {
        throw StateError(_readCString(errBuf, 512, '遠端輸入失敗（rc=$rc）'));
      }
    } finally {
      calloc.free(textPtr);
      calloc.free(errBuf);
    }
  }

  /// 啟動主機單向連續推流（零 RTT 等待，背景覆蓋最新影格槽位）。
  void streamStart({
    int maxWidth = 960,
    int quality = 52,
  }) {
    final errBuf = calloc<Uint8>(512);
    try {
      final rc = _streamStart(maxWidth, quality, errBuf, 512);
      if (rc != 0) {
        throw StateError(_readCString(errBuf, 512, '啟動推流失敗（rc=$rc）'));
      }
    } finally {
      calloc.free(errBuf);
    }
  }

  /// 純記憶體輪詢最新影格（<0.05ms，無需 Isolate；無新影格回傳 null，推流中斷拋出 StateError）。
  PolledFrame? streamPoll(int lastSeq) {
    const cap = 2 * 1024 * 1024;
    _pollBuf ??= calloc<Uint8>(cap);
    _pollSeq ??= calloc<Uint64>(1);
    _pollW ??= calloc<Uint16>(1);
    _pollH ??= calloc<Uint16>(1);
    _pollErr ??= calloc<Uint8>(512);

    final len = _streamPoll(
      lastSeq,
      _pollSeq!,
      _pollW!,
      _pollH!,
      _pollBuf!,
      cap,
      _pollErr!,
      512,
    );
    if (len == 0) return null;
    if (len < 0) {
      throw StateError(_readCString(_pollErr!, 512, '推流已中斷'));
    }
    return PolledFrame(
      seq: _pollSeq!.value,
      width: _pollW!.value,
      height: _pollH!.value,
      jpeg: Uint8List.fromList(_pollBuf!.asTypedList(len)),
    );
  }

  /// 跨網免 IP 語意搜尋電腦端孢庫（SporeVault 1ms 檢索）。
  String vaultSearch({
    required Uint8List hostId,
    required Uint8List phonePriv,
    required String query,
  }) {
    final hostIdPtr = calloc<Uint8>(32);
    final privPtr = calloc<Uint8>(32);
    final queryPtr = query.toNativeUtf8();
    final outBuf = calloc<Uint8>(8192);
    try {
      hostIdPtr.asTypedList(32).setAll(0, hostId);
      privPtr.asTypedList(32).setAll(0, phonePriv);
      final rc = _vaultSearch(hostIdPtr, privPtr, queryPtr, outBuf, 8192);
      if (rc < 0) {
        final errLen = (-rc).clamp(0, 8192);
        final msg = utf8.decode(outBuf.asTypedList(errLen), allowMalformed: true);
        throw StateError(msg.isEmpty ? '孢庫檢索失敗（rc=$rc）' : msg);
      }
      return utf8.decode(outBuf.asTypedList(rc), allowMalformed: true);
    } finally {
      _wipePtr(privPtr, 32);
      _wipePtr(outBuf, 8192);
      calloc.free(hostIdPtr);
      calloc.free(privPtr);
      calloc.free(queryPtr);
      calloc.free(outBuf);
    }
  }

  /// 零阻塞單向滑鼠移動（<0.01ms，直接進 Rust 背景 QUIC open_uni 射出，免建 Isolate、免等 Ack）。
  void mouseMoveFast(int dx, int dy) {
    _mouseMoveFast(dx, dy);
  }

  /// 安全關閉遠端桌面持久連線。
  void sessionClose() {
    _sessionClose();
  }

  static String _readCString(Pointer<Uint8> ptr, int cap, String fallback) {
    final raw = ptr.asTypedList(cap);
    final end = raw.indexOf(0);
    final msg = utf8.decode(
      end >= 0 ? raw.sublist(0, end) : raw,
      allowMalformed: true,
    );
    return msg.isEmpty ? fallback : msg;
  }

  static void _wipePtr(Pointer<Uint8> ptr, int len) {
    final list = ptr.asTypedList(len);
    for (var i = 0; i < len; i++) {
      list[i] = 0;
    }
  }
}
