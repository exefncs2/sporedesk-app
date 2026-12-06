import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import 'remote_desktop_page.dart';
import 'services/key_vault.dart';
import 'services/sporedesk_ffi.dart';
import 'services/wol_service.dart';

/// 頂層靜態函式供 Isolate.run 呼叫，避免閉包隱式捕獲 State/this 導致 SendPort.send() 報錯。
Uint8List _runPairInIsolate(String qrUri, Uint8List phonePriv, String label) {
  return SporeDeskFfi.instance.pair(
    qrUri: qrUri,
    phonePriv: phonePriv,
    deviceLabel: label,
  );
}

String _runCmdInIsolate(Uint8List hostId, Uint8List phonePriv, int cmdId) {
  return SporeDeskFfi.instance.sendCommand(
    hostId: hostId,
    phonePriv: phonePriv,
    cmdId: cmdId,
  );
}

Future<Uint8List> _spawnPair(String qrUri, Uint8List phonePriv, String label) {
  return Isolate.run(() => _runPairInIsolate(qrUri, phonePriv, label));
}

String _runVaultSearchInIsolate(
  Uint8List hostId,
  Uint8List phonePriv,
  String query,
) {
  return SporeDeskFfi.instance.vaultSearch(
    hostId: hostId,
    phonePriv: phonePriv,
    query: query,
  );
}

Future<String> _spawnVaultSearch(
  Uint8List hostId,
  Uint8List phonePriv,
  String query,
) {
  return Isolate.run(() => _runVaultSearchInIsolate(hostId, phonePriv, query));
}

Future<String> _spawnCmd(Uint8List hostId, Uint8List phonePriv, int cmdId) {
  return Isolate.run(() => _runCmdInIsolate(hostId, phonePriv, cmdId));
}

void main() {
  runApp(const SporeDeskApp());
}

class SporeDeskApp extends StatelessWidget {
  const SporeDeskApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '孢控 SporeDesk',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.dark,
      darkTheme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF10B981),
          brightness: Brightness.dark,
          surface: const Color(0xFF0F172A),
        ),
        scaffoldBackgroundColor: const Color(0xFF0B1120),
      ),
      home: const SporeDeskHomePage(),
    );
  }
}

class SporeDeskHomePage extends StatefulWidget {
  const SporeDeskHomePage({super.key});

  @override
  State<SporeDeskHomePage> createState() => _SporeDeskHomePageState();
}

class _SporeDeskHomePageState extends State<SporeDeskHomePage> {
  final KeyVault _vault = KeyVault();
  final TextEditingController _qrCtrl = TextEditingController();
  final TextEditingController _vaultQueryCtrl = TextEditingController();

  Uint8List? _phonePriv;
  String _phoneFp = '初始化中...';
  BoundHostInfo? _boundHost;
  String _wolMac = WolService.defaultMac;
  String _logOutput = '免填 IP、免插線：請先點「掃描電腦 QR Code」綁定唯一金鑰';
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _initVault();
  }

  @override
  void dispose() {
    _qrCtrl.dispose();
    _vaultQueryCtrl.dispose();
    super.dispose();
  }

  Future<void> _initVault() async {
    try {
      final kp = await _vault.ensurePhoneKeypair();
      final bound = await _vault.loadBoundHost();
      final savedMac = await _vault.loadWolMac();
      if (!mounted) return;
      setState(() {
        _phonePriv = kp.priv;
        _phoneFp = kp.fingerprint;
        _boundHost = bound;
        if (savedMac != null && savedMac.isNotEmpty) {
          _wolMac = savedMac;
        }
        if (bound != null) {
          _logOutput = '已鎖定主機 ${bound.hostFingerprint}，換任何 Wi-Fi / 5G 皆可驗證指紋後直連';
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _logOutput = '初始化失敗：$e');
    }
  }

  Future<void> _sendWolWake() async {
    if (_wolMac.trim().isEmpty) {
      await _editWolMacDialog();
      if (_wolMac.trim().isEmpty) return;
    }
    setState(() {
      _busy = true;
      _logOutput = '正在廣播網路喚醒封包至 $_wolMac...';
    });
    try {
      await WolService.sendMagicPacket(_wolMac);
      if (!mounted) return;
      setState(() {
        _logOutput = '已送出 Wake-on-LAN 魔術封包（$_wolMac）× 3，請稍候 2~5 秒主機從睡眠喚醒後即可直連';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _logOutput = '網路喚醒失敗：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _editWolMacDialog() async {
    final ctrl = TextEditingController(text: _wolMac);
    final saved = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('設定喚醒主機 MAC 位址'),
        content: TextField(
          controller: ctrl,
          decoration: const InputDecoration(
            labelText: '有線網卡 MAC',
            hintText: 'AA:BB:CC:DD:EE:FF',
          ),
          autofocus: true,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('儲存'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (saved == null || saved.isEmpty) return;
    if (WolService.parseMac(saved) == null) {
      if (!mounted) return;
      setState(() => _logOutput = 'MAC 位址格式無效：$saved（範例：AA:BB:CC:DD:EE:FF）');
      return;
    }
    final normalized = saved.replaceAll('-', ':').toUpperCase();
    await _vault.saveWolMac(normalized);
    if (!mounted) return;
    setState(() {
      _wolMac = normalized;
      _logOutput = '已更新喚醒主機 MAC：$normalized';
    });
  }

  Future<void> _openQrScanner() async {
    final scanned = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => const _QrScanPage()),
    );
    if (scanned != null && scanned.isNotEmpty) {
      await _runPairWithUri(scanned);
    }
  }

  Future<void> _runPairWithUri(String qrUri) async {
    final priv = _phonePriv;
    if (priv == null || _busy) return;
    final cleanUri = qrUri.trim();
    if (cleanUri.isEmpty) return;

    setState(() {
      _busy = true;
      _logOutput = '正在透過 iroh 跨網加密配對中...';
    });
    try {
      final authed = await _vault.requireDeviceAuth('驗證指紋以綁定孢控主機（舊手機將立即失效）');
      if (!authed) {
        setState(() => _logOutput = '生物辨識未通過，已取消配對');
        return;
      }
      final privCopy = Uint8List.fromList(priv);
      final hostId = await _spawnPair(cleanUri, privCopy, 'Pixel-9a');
      await _vault.saveBoundHost(hostId);
      final updated = await _vault.loadBoundHost();
      if (!mounted) return;
      setState(() {
        _boundHost = updated;
        _qrCtrl.clear();
        _logOutput =
            '跨網加密配對成功！\n已鎖定主機指紋：${updated?.hostFingerprint}\n之後換任何 Wi-Fi / 5G 皆免重掃直接連線';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _logOutput = '配對失敗：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _runCommand(int cmdId, String label) async {
    final priv = _phonePriv;
    final host = _boundHost;
    if (priv == null || host == null || _busy) {
      setState(() => _logOutput = '尚未完成配對，請先掃描電腦 QR Code');
      return;
    }

    setState(() {
      _busy = true;
      _logOutput = '[$label] 透過 iroh QUIC 跨網連線中...';
    });
    try {
      final authed = await _vault.requireDeviceAuth('驗證指紋以執行「$label」');
      if (!authed) {
        setState(() => _logOutput = '生物辨識未通過，已攔截連線');
        return;
      }
      final hostIdCopy = Uint8List.fromList(host.hostId);
      final privCopy = Uint8List.fromList(priv);
      final reply = await _spawnCmd(hostIdCopy, privCopy, cmdId);
      if (!mounted) return;
      setState(() => _logOutput = '[$label]\n$reply');
    } catch (e) {
      if (!mounted) return;
      setState(() => _logOutput = '[$label 失敗]\n$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _runQuickQuery(String payload, String label) async {
    final bound = _boundHost;
    final priv = _phonePriv;
    if (bound == null || priv == null || _busy) return;
    setState(() {
      _busy = true;
      _logOutput = '正在透過加密通道執行「$label」...';
    });
    try {
      final hostCopy = Uint8List.fromList(bound.hostId);
      final privCopy = Uint8List.fromList(priv);
      final reply = await _spawnVaultSearch(hostCopy, privCopy, payload);
      if (!mounted) return;
      setState(() => _logOutput = reply);
    } catch (e) {
      if (!mounted) return;
      setState(() => _logOutput = '$label 失敗：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _runVaultSearch() async {
    final priv = _phonePriv;
    final host = _boundHost;
    final q = _vaultQueryCtrl.text.trim();
    if (priv == null || host == null || _busy) {
      setState(() => _logOutput = '尚未完成配對，請先掃描電腦 QR Code');
      return;
    }
    if (q.isEmpty) {
      setState(() => _logOutput = '請輸入孢庫搜尋關鍵字或 #標籤（例如 #security-alert）');
      return;
    }
    setState(() {
      _busy = true;
      _logOutput = '[孢庫秒搜] 跨網查詢「$q」中...';
    });
    try {
      final authed = await _vault.requireDeviceAuth('驗證指紋以檢索孢庫（SporeVault）');
      if (!authed) {
        setState(() => _logOutput = '生物辨識未通過，已攔截查詢');
        return;
      }
      final reply = await _spawnVaultSearch(
        Uint8List.fromList(host.hostId),
        Uint8List.fromList(priv),
        q,
      );
      if (!mounted) return;
      setState(() => _logOutput = reply);
    } catch (e) {
      if (!mounted) return;
      setState(() => _logOutput = '[孢庫查詢失敗]\n$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openRemoteDesktop() async {
    final priv = _phonePriv;
    final host = _boundHost;
    if (priv == null || host == null || _busy) {
      setState(() => _logOutput = '尚未完成配對，請先掃描電腦 QR Code');
      return;
    }

    setState(() {
      _busy = true;
      _logOutput = '[遠端桌面] 等待指紋驗證...';
    });
    try {
      final authed = await _vault.requireDeviceAuth('驗證指紋以開啟電腦遠端桌面');
      if (!authed) {
        if (!mounted) return;
        setState(() => _logOutput = '生物辨識未通過，已取消開啟遠端桌面');
        return;
      }
      final hostIdCopy = Uint8List.fromList(host.hostId);
      final privCopy = Uint8List.fromList(priv);
      if (!mounted) return;
      setState(() => _busy = false);
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => RemoteDesktopPage(
            hostId: hostIdCopy,
            phonePriv: privCopy,
            hostFingerprint: host.hostFingerprint,
          ),
        ),
      );
      if (!mounted) return;
      setState(() => _logOutput = '已安全結束遠端桌面連線並釋放通道');
    } catch (e) {
      if (!mounted) return;
      setState(() => _logOutput = '[遠端桌面開啟失敗]\n$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _showManualPairDialog() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1E293B),
        title: const Text('手動輸入配對碼', style: TextStyle(fontSize: 16)),
        content: TextField(
          controller: _qrCtrl,
          decoration: const InputDecoration(
            hintText: 'sporedesk://i1/...',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              Navigator.of(ctx).pop();
              _runPairWithUri(_qrCtrl.text);
            },
            child: const Text('綁定'),
          ),
        ],
      ),
    );
  }

  Future<void> _showIdentityDialog() async {
    final bound = _boundHost;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1E293B),
        title: const Text('硬體身分與加密資訊', style: TextStyle(fontSize: 16)),
        content: Text(
          '本機公鑰指紋：\n$_phoneFp\n\n'
          '已綁定主機：\n${bound?.hostFingerprint ?? "尚未配對"}\n\n'
          '協定：iroh QUIC + postcard 純二進位 + 0x00 歸零 + 指紋驗證',
          style: const TextStyle(fontSize: 13, height: 1.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('關閉'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bound = _boundHost;
    return Scaffold(
      appBar: AppBar(
        backgroundColor: const Color(0xFF0B1120),
        elevation: 0,
        title: Row(
          children: [
            Container(
              width: 10,
              height: 10,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: bound != null
                    ? const Color(0xFF10B981)
                    : const Color(0xFFFBBF24),
              ),
            ),
            const SizedBox(width: 10),
            const Text(
              '孢控 SporeDesk',
              style: TextStyle(fontWeight: FontWeight.w700, fontSize: 18),
            ),
          ],
        ),
        actions: [
          PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert_rounded),
            tooltip: '裝置綁定與設定',
            onSelected: (val) {
              if (val == 'qr') _openQrScanner();
              if (val == 'manual') _showManualPairDialog();
              if (val == 'info') _showIdentityDialog();
            },
            itemBuilder: (_) => const [
              PopupMenuItem(
                value: 'qr',
                child: Row(
                  children: [
                    Icon(Icons.qr_code_scanner_rounded, size: 18),
                    SizedBox(width: 10),
                    Text('掃描 QR Code 綁定主機'),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'manual',
                child: Row(
                  children: [
                    Icon(Icons.key_rounded, size: 18),
                    SizedBox(width: 10),
                    Text('手動貼上配對碼'),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'info',
                child: Row(
                  children: [
                    Icon(Icons.fingerprint_rounded, size: 18),
                    SizedBox(width: 10),
                    Text('檢視硬體公鑰指紋'),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: const Color(0xFF131C31),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: bound != null
                    ? const Color(0xFF10B981).withValues(alpha: 0.35)
                    : const Color(0xFFFBBF24).withValues(alpha: 0.35),
              ),
            ),
            child: Row(
              children: [
                Icon(
                  bound != null ? Icons.verified_user_rounded : Icons.link_off_rounded,
                  size: 18,
                  color: bound != null
                      ? const Color(0xFF34D399)
                      : const Color(0xFFFBBF24),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    bound != null
                        ? '已鎖定主機 ${bound.hostFingerprint} · 免 IP 加密'
                        : '尚未配對主機，請點右上角「⋮」掃描 QR Code',
                    style: const TextStyle(fontSize: 12.5, color: Color(0xFFE2E8F0)),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          if (bound != null)
            Container(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(16),
                gradient: const LinearGradient(
                  colors: [Color(0xFF10B981), Color(0xFF059669)],
                ),
                boxShadow: [
                  BoxShadow(
                    color: const Color(0xFF10B981).withValues(alpha: 0.28),
                    blurRadius: 16,
                    offset: const Offset(0, 6),
                  ),
                ],
              ),
              child: FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: Colors.transparent,
                  shadowColor: Colors.transparent,
                  foregroundColor: const Color(0xFF022C22),
                  padding: const EdgeInsets.symmetric(vertical: 18),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                  ),
                ),
                onPressed: _busy ? null : _openRemoteDesktop,
                icon: const Icon(Icons.desktop_windows_rounded, size: 22),
                label: const Text(
                  '進入遠端桌面',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
                ),
              ),
            )
          else
            FilledButton.icon(
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 16),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
              ),
              onPressed: _busy ? null : _openQrScanner,
              icon: const Icon(Icons.qr_code_scanner_rounded),
              label: const Text('掃描電腦 QR Code 綁定主機'),
            ),
          const SizedBox(height: 16),
          const Text(
            '快捷控制',
            style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: Color(0xFF94A3B8)),
          ),
          const SizedBox(height: 8),
          GridView.count(
            crossAxisCount: 2,
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            mainAxisSpacing: 8,
            crossAxisSpacing: 8,
            childAspectRatio: 3.1,
            children: [
              FilledButton.tonalIcon(
                onPressed: _busy ? null : () => _runCommand(4, '孢子戰情總覽'),
                icon: const Icon(Icons.hub_rounded, size: 18),
                label: const Text('孢子總覽'),
              ),
              FilledButton.tonalIcon(
                onPressed: _busy ? null : () => _runCommand(5, '孢盾即時巡檢'),
                icon: const Icon(Icons.shield_outlined, size: 18),
                label: const Text('孢盾巡檢'),
              ),
              OutlinedButton.icon(
                onPressed: _busy ? null : () => _runCommand(2, 'PODMAN_PS'),
                icon: const Icon(Icons.dns_outlined, size: 18),
                label: const Text('Podman 容器'),
              ),
              OutlinedButton.icon(
                onPressed: _busy ? null : () => _runCommand(0, 'PING'),
                icon: const Icon(Icons.bolt_rounded, size: 18),
                label: const Text('連線測速'),
              ),
              FilledButton.tonalIcon(
                onPressed: _busy ? null : _sendWolWake,
                icon: const Icon(Icons.power_settings_new_rounded, size: 18),
                label: const Text('喚醒睡眠主機'),
              ),
              OutlinedButton.icon(
                onPressed: _busy ? null : _editWolMacDialog,
                icon: const Icon(Icons.settings_ethernet_rounded, size: 18),
                label: const Text('喚醒 MAC'),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Card(
            color: const Color(0xFF1E293B),
            margin: EdgeInsets.zero,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    '遠端檢索（電腦檔案 / 孢庫記憶）',
                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: _vaultQueryCtrl,
                    decoration: const InputDecoration(
                      isDense: true,
                      hintText: '輸入檔名、副檔名 (.rs/.md) 或記憶關鍵字...',
                      border: OutlineInputBorder(),
                    ),
                    onSubmitted: (_) => _runQuickQuery(
                      '@file ${_vaultQueryCtrl.text.trim()}',
                      '本機檔案搜尋',
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: _busy
                              ? null
                              : () => _runQuickQuery(
                                  '@file ${_vaultQueryCtrl.text.trim()}',
                                  '本機檔案搜尋',
                                ),
                          icon: const Icon(Icons.folder_open_rounded, size: 18),
                          label: const Text('搜電腦檔案'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: FilledButton.tonalIcon(
                          onPressed: _busy ? null : _runVaultSearch,
                          icon: const Icon(Icons.memory_rounded, size: 18),
                          label: const Text('搜孢庫記憶'),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: const Color(0xFF020617),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: Colors.white12),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_busy)
                  const Padding(
                    padding: EdgeInsets.only(right: 10, top: 2),
                    child: SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  ),
                Expanded(
                  child: SelectableText(
                    _logOutput,
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 12.5),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _QrScanPage extends StatefulWidget {
  const _QrScanPage();

  @override
  State<_QrScanPage> createState() => _QrScanPageState();
}

class _QrScanPageState extends State<_QrScanPage> {
  bool _handled = false;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('掃描電腦端配對 QR Code')),
      body: MobileScanner(
        onDetect: (capture) {
          if (_handled) return;
          for (final barcode in capture.barcodes) {
            final raw = barcode.rawValue;
            if (raw != null && raw.startsWith('sporedesk://i1/')) {
              _handled = true;
              Navigator.of(context).pop(raw);
              break;
            }
          }
        },
      ),
    );
  }
}
