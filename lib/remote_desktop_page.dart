import 'dart:async';
import 'dart:isolate';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'services/sporedesk_ffi.dart';

void _runSessionConnectInIsolate(Uint8List hostId, Uint8List phonePriv) {
  SporeDeskFfi.instance.sessionConnect(hostId: hostId, phonePriv: phonePriv);
}

void _runSessionInputInIsolate(int actionType, int a, int b, String text) {
  SporeDeskFfi.instance.sessionInput(
    actionType: actionType,
    a: a,
    b: b,
    text: text,
  );
}

void _runSessionCloseInIsolate() {
  SporeDeskFfi.instance.sessionClose();
}

Future<void> _spawnSessionConnect(Uint8List hostId, Uint8List phonePriv) {
  return Isolate.run(() => _runSessionConnectInIsolate(hostId, phonePriv));
}

Future<void> _spawnSessionInput(int actionType, int a, int b, String text) {
  return Isolate.run(() => _runSessionInputInIsolate(actionType, a, b, text));
}

Future<void> _spawnSessionClose() {
  return Isolate.run(_runSessionCloseInIsolate);
}

enum _StreamPreset {
  p720f45('720p 45fps', 1280, 45, 2500),
  p720f60('720p 60fps', 1280, 60, 3200),
  p1080f45('1080p 45fps', 1920, 45, 4200);

  const _StreamPreset(this.label, this.width, this.fps, this.bitrateKbps);
  final String label;
  final int width;
  final int fps;
  final int bitrateKbps;
}

class RemoteDesktopPage extends StatefulWidget {
  const RemoteDesktopPage({
    super.key,
    required this.hostId,
    required this.phonePriv,
    required this.hostFingerprint,
  });

  final Uint8List hostId;
  final Uint8List phonePriv;
  final String hostFingerprint;

  @override
  State<RemoteDesktopPage> createState() => _RemoteDesktopPageState();
}

class _RemoteDesktopPageState extends State<RemoteDesktopPage> {
  static const MethodChannel _screenChannel =
      MethodChannel('tw.felix.sporedesk/screen');

  int? _textureId;
  int _videoW = 1280;
  int _videoH = 720;
  int _lastDecodedFrames = 0;
  int _fps = 0;
  Timer? _fpsTimer;

  bool _connecting = true;
  bool _disposed = false;
  bool _zoomMode = false; // 預設自然操控模式；開啟後可雙指 4.5x 縮放檢視小字
  bool _leftHolding = false;
  bool _longPressDragging = false;
  Offset? _lastLongPressPos;
  bool _showTypeBar = false;
  bool _keepScreenOn = true;
  bool _menuOpen = false;
  _StreamPreset _preset = _StreamPreset.p720f45;
  double _mouseSpeed = 1.3;

  double _accDx = 0;
  double _accDy = 0;
  double _accScroll = 0;
  int _lastPointerCount = 0;
  DateTime _lastMoveSent = DateTime.fromMillisecondsSinceEpoch(0);

  final TextEditingController _typeCtrl = TextEditingController();
  final FocusNode _typeFocus = FocusNode();

  String? _error;
  String? _toastText;
  Timer? _toastTimer;

  @override
  void initState() {
    super.initState();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    SystemChrome.setPreferredOrientations(const [
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    _setKeepScreenOn(true);
    _screenChannel.setMethodCallHandler(_handleNativeCallback);
    _connectAndStream();
  }

  Future<dynamic> _handleNativeCallback(MethodCall call) async {
    if (call.method == 'onH264Ended' && !_disposed && mounted) {
      final msg = call.arguments?.toString() ?? 'H.264 串流中斷';
      setState(() => _error = msg);
    }
    return null;
  }

  Future<void> _setKeepScreenOn(bool enable) async {
    _keepScreenOn = enable;
    try {
      await _screenChannel.invokeMethod<void>('setKeepScreenOn', {'enable': enable});
    } catch (_) {}
  }

  @override
  void dispose() {
    _disposed = true;
    _fpsTimer?.cancel();
    _toastTimer?.cancel();
    _typeCtrl.dispose();
    _typeFocus.dispose();
    _screenChannel.setMethodCallHandler(null);
    _screenChannel.invokeMethod<void>('stopH264').catchError((_) {});
    _setKeepScreenOn(false);
    if (_leftHolding) {
      _spawnSessionInput(6, 0, 2, '');
    }
    _spawnSessionClose();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setPreferredOrientations(const [
      DeviceOrientation.portraitUp,
      DeviceOrientation.portraitDown,
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    super.dispose();
  }

  void _showToast(String msg) {
    if (!mounted) return;
    _toastTimer?.cancel();
    setState(() => _toastText = msg);
    _toastTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted) setState(() => _toastText = null);
    });
  }

  Future<void> _startH264Pipeline() async {
    final res = await _screenChannel.invokeMapMethod<String, dynamic>(
      'startH264',
      {
        'width': _preset.width,
        'fps': _preset.fps,
        'bitrateKbps': _preset.bitrateKbps,
      },
    );
    if (_disposed || !mounted) return;
    if (res == null || res['textureId'] == null) {
      throw StateError('無法建立 Android MediaCodec 硬體解碼表面');
    }
    setState(() {
      _textureId = (res['textureId'] as num).toInt();
      _videoW = (res['width'] as num?)?.toInt() ?? _preset.width;
      _videoH = (res['height'] as num?)?.toInt() ?? 720;
      _lastDecodedFrames = 0;
      _fps = 0;
      _error = null;
    });
    _startFpsMonitor();
  }

  void _startFpsMonitor() {
    _fpsTimer?.cancel();
    _fpsTimer = Timer.periodic(const Duration(seconds: 1), (_) async {
      if (_disposed || !mounted) return;
      try {
        final total =
            await _screenChannel.invokeMethod<int>('getH264Frames') ?? 0;
        if (_disposed || !mounted) return;
        final delta = (total - _lastDecodedFrames).clamp(0, 120);
        _lastDecodedFrames = total;
        setState(() => _fps = delta);
      } catch (_) {}
    });
  }

  Future<void> _connectAndStream() async {
    _fpsTimer?.cancel();
    setState(() {
      _connecting = true;
      _error = null;
    });
    try {
      await _spawnSessionConnect(
        Uint8List.fromList(widget.hostId),
        Uint8List.fromList(widget.phonePriv),
      );
      if (_disposed || !mounted) return;
      await _startH264Pipeline();
      if (_disposed || !mounted) return;
      setState(() => _connecting = false);
      _showToast('H.264 硬體解碼已就緒（${_preset.label}）');
    } catch (e) {
      if (_disposed || !mounted) return;
      setState(() {
        _connecting = false;
        _error = '$e';
      });
    }
  }

  Future<void> _selectPreset(_StreamPreset next) async {
    setState(() {
      _preset = next;
      _menuOpen = false;
    });
    _showToast('切換串流：${next.label}');
    try {
      await _startH264Pipeline();
    } catch (e) {
      _showToast('切換失敗：$e');
    }
  }

  Future<void> _sendInput({
    required int actionType,
    int a = 0,
    int b = 0,
    String text = '',
    String? toast,
  }) async {
    if (_connecting) return;
    if (toast != null) _showToast(toast);
    try {
      await _spawnSessionInput(actionType, a, b, text);
    } catch (e) {
      _showToast('操作失敗：$e');
    }
  }

  void _handleTrackpadScaleStart(ScaleStartDetails d) {
    _lastPointerCount = d.pointerCount;
    _accScroll = 0;
  }

  void _handleTrackpadScaleEnd(ScaleEndDetails d) {
    final dx = _accDx.round();
    final dy = _accDy.round();
    if (dx != 0 || dy != 0) {
      _accDx = 0;
      _accDy = 0;
      SporeDeskFfi.instance.mouseMoveFast(dx, dy);
    }
    _lastPointerCount = 0;
    _accScroll = 0;
  }

  void _handleTrackpadScaleUpdate(ScaleUpdateDetails d) {
    if (_connecting) return;
    if (d.pointerCount != _lastPointerCount) {
      _lastPointerCount = d.pointerCount;
      _accScroll = 0;
      return;
    }
    final delta = d.focalPointDelta;
    if (delta.dx.abs() > 45 || delta.dy.abs() > 45) return;

    if (d.pointerCount >= 2) {
      _accScroll += delta.dy;
      const step = 22.0;
      if (_accScroll.abs() >= step) {
        final ticks = (_accScroll / step).truncate();
        _accScroll -= ticks * step;
        if (ticks != 0) {
          _spawnSessionInput(2, ticks.clamp(-4, 4), 0, '');
        }
      }
      return;
    }

    _accDx += delta.dx * _mouseSpeed;
    _accDy += delta.dy * _mouseSpeed;
    final now = DateTime.now();
    if (now.difference(_lastMoveSent).inMilliseconds >= 16) {
      final dx = _accDx.round().clamp(-48, 48);
      final dy = _accDy.round().clamp(-48, 48);
      if (dx != 0 || dy != 0) {
        _accDx = 0;
        _accDy = 0;
        _lastMoveSent = now;
        SporeDeskFfi.instance.mouseMoveFast(dx, dy);
      }
    }
  }

  Future<void> _toggleLeftHold() async {
    final next = !_leftHolding;
    setState(() => _leftHolding = next);
    await _sendInput(
      actionType: 6,
      a: 0,
      b: next ? 1 : 2,
      toast: next ? '按住左鍵拖曳中' : '已放開左鍵',
    );
  }

  void _cycleMouseSpeed() {
    setState(() {
      if (_mouseSpeed < 1.2) {
        _mouseSpeed = 1.3;
      } else if (_mouseSpeed < 1.8) {
        _mouseSpeed = 2.0;
      } else {
        _mouseSpeed = 0.9;
      }
    });
    _showToast('滑鼠靈敏度 ${_mouseSpeed.toStringAsFixed(1)}x');
  }

  void _handleLongPressStart(LongPressStartDetails d) {
    if (_connecting) return;
    _longPressDragging = true;
    _lastLongPressPos = d.localPosition;
    if (!_leftHolding) {
      setState(() => _leftHolding = true);
      _sendInput(actionType: 6, a: 0, b: 1, toast: '按住左鍵拖曳中（放開即釋放）');
    }
  }

  void _handleLongPressMoveUpdate(LongPressMoveUpdateDetails d) {
    if (_connecting || !_longPressDragging) return;
    final prev = _lastLongPressPos;
    _lastLongPressPos = d.localPosition;
    if (prev == null) return;
    final delta = d.localPosition - prev;
    if (delta.dx.abs() > 80 || delta.dy.abs() > 80) return;
    _accDx += delta.dx * _mouseSpeed;
    _accDy += delta.dy * _mouseSpeed;
    final now = DateTime.now();
    if (now.difference(_lastMoveSent).inMilliseconds >= 16) {
      final dx = _accDx.round();
      final dy = _accDy.round();
      if (dx != 0 || dy != 0) {
        _accDx -= dx;
        _accDy -= dy;
        _lastMoveSent = now;
        SporeDeskFfi.instance.mouseMoveFast(dx, dy);
      }
    }
  }

  void _handleLongPressEnd(LongPressEndDetails d) {
    if (!_longPressDragging) return;
    _longPressDragging = false;
    _lastLongPressPos = null;
    final dx = _accDx.round();
    final dy = _accDy.round();
    if (dx != 0 || dy != 0) {
      _accDx = 0;
      _accDy = 0;
      SporeDeskFfi.instance.mouseMoveFast(dx, dy);
    }
    if (_leftHolding) {
      setState(() => _leftHolding = false);
      _sendInput(actionType: 6, a: 0, b: 2, toast: '已放開左鍵');
    }
  }

  Future<void> _submitTypeBar({required bool withEnter}) async {
    final text = _typeCtrl.text;
    if (text.isEmpty) {
      if (withEnter) {
        await _sendInput(actionType: 4, a: 0, toast: 'Enter');
      }
      return;
    }
    _typeCtrl.clear();
    await _sendInput(
      actionType: 3,
      text: text,
      toast: withEnter ? '已貼上並送出' : '已貼上（${text.length} 字）',
    );
    if (withEnter) {
      await Future<void>.delayed(const Duration(milliseconds: 120));
      await _sendInput(actionType: 4, a: 0);
    }
  }

  void _toggleTypeBar() {
    setState(() {
      _showTypeBar = !_showTypeBar;
      _menuOpen = false;
    });
    if (_showTypeBar) {
      Future<void>.delayed(const Duration(milliseconds: 60), () {
        if (mounted) _typeFocus.requestFocus();
      });
    } else {
      _typeFocus.unfocus();
    }
  }

  Future<void> _confirmLightSleep() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('讓電腦進入輕度休眠？'),
        content: const Text('將觸發 Bazzite 輕度休眠（light-sleep.sh），螢幕會關閉。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFFEF4444)),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('確定休眠'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await _sendInput(actionType: 4, a: 3, toast: '已發送輕度休眠指令');
    }
  }

  Widget _buildCenterVideo() {
    final aspect = (_videoW > 0 && _videoH > 0) ? _videoW / _videoH : 16 / 9;
    if (_connecting) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(color: Color(0xFF10B981)),
            SizedBox(height: 12),
            Text('正在啟動 H.264 硬體解碼串流...', style: TextStyle(color: Colors.white70)),
          ],
        ),
      );
    }
    if (_error != null && _textureId == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Color(0xFFFCA5A5)),
              ),
              const SizedBox(height: 12),
              FilledButton.icon(
                onPressed: _connectAndStream,
                icon: const Icon(Icons.refresh_rounded),
                label: const Text('重試連線'),
              ),
            ],
          ),
        ),
      );
    }
    final tid = _textureId;
    if (tid == null) {
      return const Center(
        child: Text('初始化硬體解碼畫面中...', style: TextStyle(color: Colors.white70)),
      );
    }

    if (!_zoomMode) {
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onScaleStart: _handleTrackpadScaleStart,
        onScaleUpdate: _handleTrackpadScaleUpdate,
        onScaleEnd: _handleTrackpadScaleEnd,
        onTap: () => _sendInput(actionType: 6, a: 0, b: 0),
        onDoubleTap: () => _sendInput(actionType: 6, a: 0, b: 3),
        onLongPressStart: _handleLongPressStart,
        onLongPressMoveUpdate: _handleLongPressMoveUpdate,
        onLongPressEnd: _handleLongPressEnd,
        child: SizedBox.expand(
          child: Center(
            child: AspectRatio(
              aspectRatio: aspect,
              child: Texture(textureId: tid, filterQuality: FilterQuality.medium),
            ),
          ),
        ),
      );
    }

    return Center(
      child: InteractiveViewer(
        minScale: 1.0,
        maxScale: 4.5,
        child: AspectRatio(
          aspectRatio: aspect,
          child: Texture(textureId: tid, filterQuality: FilterQuality.medium),
        ),
      ),
    );
  }

  /// 左側黑邊控制器：專責滑鼠按鍵與模式切換（完全不佔用中間 16:9 桌面畫面）
  Widget _buildLeftRail() {
    return Container(
      width: 62,
      color: Colors.black,
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 6),
      child: Column(
        children: [
          Expanded(
            child: _SideRailBtn(
              label: '左鍵',
              icon: Icons.mouse_outlined,
              onTap: () => _sendInput(actionType: 6, a: 0, b: 0),
            ),
          ),
          const SizedBox(height: 6),
          Expanded(
            child: _SideRailBtn(
              label: _leftHolding ? '放開' : '拖曳',
              icon: Icons.pan_tool_alt_outlined,
              active: _leftHolding,
              activeColor: const Color(0xFFD97706),
              onTap: _toggleLeftHold,
            ),
          ),
          const SizedBox(height: 6),
          Expanded(
            child: _SideRailBtn(
              label: '中鍵',
              icon: Icons.radio_button_checked_rounded,
              onTap: () => _sendInput(actionType: 6, a: 2, b: 0),
            ),
          ),
          const SizedBox(height: 6),
          Expanded(
            child: _SideRailBtn(
              label: '右鍵',
              icon: Icons.ads_click_rounded,
              onTap: () => _sendInput(actionType: 6, a: 1, b: 0),
            ),
          ),
          const SizedBox(height: 6),
          Expanded(
            child: _SideRailBtn(
              label: _zoomMode ? '檢視中' : '放大鏡',
              icon: _zoomMode ? Icons.zoom_out_map_rounded : Icons.zoom_in_rounded,
              active: _zoomMode,
              onTap: () {
                setState(() => _zoomMode = !_zoomMode);
                _showToast(_zoomMode ? '縮放檢視模式（雙指放大看小字）' : '滑鼠操控模式（滑動移游標／輕點左鍵／長按拖曳）');
              },
            ),
          ),
        ],
      ),
    );
  }

  /// 右側黑邊控制器：即時 FPS、打字、Enter、退格、設定選單、退出
  Widget _buildRightRail() {
    return Container(
      width: 62,
      color: Colors.black,
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 6),
      child: Column(
        children: [
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(vertical: 3),
            decoration: BoxDecoration(
              color: const Color(0xFF0F172A),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Column(
              children: [
                Text(
                  '${_fps}fps',
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    color: _error != null
                        ? const Color(0xFFF87171)
                        : const Color(0xFF34D399),
                  ),
                ),
                const Text(
                  'H264',
                  style: TextStyle(fontSize: 8.5, color: Colors.white38),
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          Expanded(
            child: _SideRailBtn(
              label: '打字',
              icon: Icons.keyboard_rounded,
              active: _showTypeBar,
              onTap: _toggleTypeBar,
            ),
          ),
          const SizedBox(height: 6),
          Expanded(
            child: _SideRailBtn(
              label: 'Enter',
              icon: Icons.keyboard_return_rounded,
              onTap: () => _sendInput(actionType: 4, a: 0),
            ),
          ),
          const SizedBox(height: 6),
          Expanded(
            child: _SideRailBtn(
              label: '退格',
              icon: Icons.backspace_outlined,
              onTap: () => _sendInput(actionType: 4, a: 1),
            ),
          ),
          const SizedBox(height: 6),
          Expanded(
            child: _SideRailBtn(
              label: '選單',
              icon: Icons.tune_rounded,
              active: _menuOpen,
              onTap: () => setState(() => _menuOpen = !_menuOpen),
            ),
          ),
          const SizedBox(height: 6),
          SizedBox(
            height: 36,
            child: _SideRailBtn(
              label: '退出',
              icon: Icons.exit_to_app_rounded,
              tint: const Color(0xFFF87171),
              onTap: () => Navigator.of(context).pop(),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final screen = MediaQuery.of(context).size;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          _showToast('已防誤觸側滑返回（結束請點右側「退出」）');
        }
      },
      child: Scaffold(
      backgroundColor: Colors.black,
      resizeToAvoidBottomInset: false,
      body: Stack(
        children: [
          // 主佈局：左黑邊控制器 ｜ 中間 100% 無遮擋 16:9 硬解桌面 ｜ 右黑邊控制器
          Row(
            children: [
              _buildLeftRail(),
              Expanded(child: _buildCenterVideo()),
              _buildRightRail(),
            ],
          ),

          // 中上方輕量浮動提示（自動淡出，不擋輸入）
          if (_toastText != null)
            Positioned(
              top: 8,
              left: 70,
              right: 70,
              child: IgnorePointer(
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                    decoration: BoxDecoration(
                      color: const Color(0xFF0F172A).withValues(alpha: 0.85),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(
                        color: const Color(0xFF10B981).withValues(alpha: 0.4),
                      ),
                    ),
                    child: Text(
                      _toastText!,
                      style: const TextStyle(fontSize: 11.5, color: Colors.white),
                    ),
                  ),
                ),
              ),
            ),

          // 底部超薄一鍵打字條（僅在點右側「打字」時展開，邊看畫面邊打中文，不消失）
          if (_showTypeBar && !_menuOpen)
            Positioned(
              left: 66,
              right: 66,
              bottom: MediaQuery.of(context).viewInsets.bottom + 6,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: const Color(0xFF0F172A).withValues(alpha: 0.94),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: const Color(0xFF10B981).withValues(alpha: 0.6),
                  ),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _typeCtrl,
                        focusNode: _typeFocus,
                        style: const TextStyle(fontSize: 13, color: Colors.white),
                        textInputAction: TextInputAction.send,
                        decoration: const InputDecoration(
                          isDense: true,
                          border: InputBorder.none,
                          hintText: '輸入中英文（先點電腦輸入框再送出）',
                          hintStyle: TextStyle(fontSize: 12, color: Colors.white38),
                        ),
                        onSubmitted: (_) => _submitTypeBar(withEnter: true),
                      ),
                    ),
                    _MiniPill(
                      label: '貼上',
                      onTap: () => _submitTypeBar(withEnter: false),
                    ),
                    const SizedBox(width: 6),
                    _MiniPill(
                      label: '送出↵',
                      active: true,
                      onTap: () => _submitTypeBar(withEnter: true),
                    ),
                    const SizedBox(width: 4),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      onPressed: _toggleTypeBar,
                      icon: const Icon(Icons.keyboard_hide_rounded, size: 18),
                    ),
                  ],
                ),
              ),
            ),

          // 展開後的進階選單（點右側黑邊「選單」開啟）
          if (_menuOpen)
            Positioned.fill(
              child: GestureDetector(
                onTap: () => setState(() => _menuOpen = false),
                child: Container(
                  color: Colors.black.withValues(alpha: 0.5),
                  alignment: Alignment.center,
                  child: GestureDetector(
                    onTap: () {},
                    child: Container(
                      width: (screen.width * 0.72).clamp(320.0, 520.0),
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: const Color(0xFF0F172A).withValues(alpha: 0.95),
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(color: Colors.white12),
                      ),
                      child: SingleChildScrollView(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                const Icon(Icons.bolt_rounded,
                                    size: 18, color: Color(0xFF10B981)),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    '孢控 H.264 硬解設定 · ${widget.hostFingerprint}',
                                    style: const TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  onPressed: () => setState(() => _menuOpen = false),
                                  icon: const Icon(Icons.close_rounded, size: 18),
                                ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            const Text(
                              '串流畫質與幀率',
                              style: TextStyle(fontSize: 11, color: Color(0xFF94A3B8)),
                            ),
                            const SizedBox(height: 6),
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: [
                                for (final p in _StreamPreset.values)
                                  _MenuChip(
                                    icon: Icons.hd_outlined,
                                    label: p.label,
                                    active: _preset == p,
                                    onTap: () => _selectPreset(p),
                                  ),
                                _MenuChip(
                                  icon: Icons.speed_rounded,
                                  label: '靈敏度 ${_mouseSpeed.toStringAsFixed(1)}x',
                                  onTap: _cycleMouseSpeed,
                                ),
                                _MenuChip(
                                  icon: Icons.lock_open_rounded,
                                  label: _keepScreenOn ? '防鎖屏：開' : '防鎖屏：關',
                                  active: _keepScreenOn,
                                  onTap: () {
                                    final next = !_keepScreenOn;
                                    setState(() => _keepScreenOn = next);
                                    _setKeepScreenOn(next);
                                  },
                                ),
                                _MenuChip(
                                  icon: Icons.refresh_rounded,
                                  label: '重連',
                                  onTap: () {
                                    setState(() => _menuOpen = false);
                                    _connectAndStream();
                                  },
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            const Text(
                              '系統快捷鍵',
                              style: TextStyle(fontSize: 11, color: Color(0xFF94A3B8)),
                            ),
                            const SizedBox(height: 6),
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: [
                                _MenuChip(
                                  icon: Icons.close_rounded,
                                  label: 'Esc',
                                  onTap: () => _sendInput(actionType: 4, a: 2, toast: 'Esc'),
                                ),
                                _MenuChip(
                                  icon: Icons.copy_rounded,
                                  label: 'Ctrl+C',
                                  onTap: () =>
                                      _sendInput(actionType: 4, a: 4, toast: 'Ctrl+C'),
                                ),
                                _MenuChip(
                                  icon: Icons.paste_rounded,
                                  label: 'Ctrl+V',
                                  onTap: () =>
                                      _sendInput(actionType: 4, a: 5, toast: 'Ctrl+V'),
                                ),
                                _MenuChip(
                                  icon: Icons.swap_horiz_rounded,
                                  label: 'Alt+Tab',
                                  onTap: () =>
                                      _sendInput(actionType: 4, a: 6, toast: 'Alt+Tab'),
                                ),
                                _MenuChip(
                                  icon: Icons.apps_rounded,
                                  label: 'Super',
                                  onTap: () =>
                                      _sendInput(actionType: 4, a: 7, toast: 'Super'),
                                ),
                                _MenuChip(
                                  icon: Icons.bedtime_outlined,
                                  label: '輕度休眠',
                                  color: const Color(0xFFFBBF24),
                                  onTap: () {
                                    setState(() => _menuOpen = false);
                                    _confirmLightSleep();
                                  },
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    ),
    );
  }
}

class _SideRailBtn extends StatelessWidget {
  const _SideRailBtn({
    required this.label,
    required this.icon,
    required this.onTap,
    this.active = false,
    this.activeColor,
    this.tint,
  });

  final String label;
  final IconData icon;
  final VoidCallback onTap;
  final bool active;
  final Color? activeColor;
  final Color? tint;

  @override
  Widget build(BuildContext context) {
    final bg = active
        ? (activeColor ?? const Color(0xFF10B981))
        : const Color(0xFF111827);
    final fg = active ? Colors.black : (tint ?? Colors.white70);
    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Container(
          width: double.infinity,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: active
                  ? Colors.transparent
                  : Colors.white.withValues(alpha: 0.08),
            ),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 17, color: fg),
              const SizedBox(height: 2),
              Text(
                label,
                style: TextStyle(
                  fontSize: 9.5,
                  fontWeight: FontWeight.w600,
                  color: fg,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MiniPill extends StatelessWidget {
  const _MiniPill({
    required this.label,
    required this.onTap,
    this.active = false,
  });

  final String label;
  final VoidCallback onTap;
  final bool active;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: active ? const Color(0xFF10B981) : Colors.white.withValues(alpha: 0.14),
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: active ? Colors.black : Colors.white,
            ),
          ),
        ),
      ),
    );
  }
}

class _MenuChip extends StatelessWidget {
  const _MenuChip({
    required this.icon,
    required this.label,
    required this.onTap,
    this.active = false,
    this.color,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool active;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final fg = color ?? (active ? const Color(0xFF34D399) : Colors.white);
    return OutlinedButton.icon(
      style: OutlinedButton.styleFrom(
        foregroundColor: fg,
        backgroundColor: active ? const Color(0xFF10B981).withValues(alpha: 0.16) : null,
        side: BorderSide(color: fg.withValues(alpha: 0.35)),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        visualDensity: VisualDensity.compact,
      ),
      onPressed: onTap,
      icon: Icon(icon, size: 15),
      label: Text(label, style: const TextStyle(fontSize: 12)),
    );
  }
}
