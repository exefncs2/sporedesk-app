import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;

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
  p720f45('720p 45fps', '720p', 1280, 45, 2500),
  p720f60('720p 60fps', '720p60', 1280, 60, 3200),
  p1080f45('1080p 45fps', '1080p', 1920, 45, 4200);

  const _StreamPreset(
    this.label,
    this.shortLabel,
    this.width,
    this.fps,
    this.bitrateKbps,
  );
  final String label;
  final String shortLabel;
  final int width;
  final int fps;
  final int bitrateKbps;
}

enum _ControlMode {
  trackpad('觸控板', Icons.touch_app_rounded),
  zoom('縮放', Icons.zoom_in_rounded);

  const _ControlMode(this.label, this.icon);
  final String label;
  final IconData icon;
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

class _RemoteDesktopPageState extends State<RemoteDesktopPage>
    with WidgetsBindingObserver {
  static const MethodChannel _screenChannel =
      MethodChannel('tw.felix.sporedesk/screen');
  bool _wasPaused = false;

  int? _textureId;
  int _videoW = 1920;
  int _videoH = 1080;
  int _lastDecodedFrames = 0;
  int _fps = 0;
  String _encoderTier = '';
  Timer? _fpsTimer;

  bool _connecting = true;
  bool _disposed = false;

  // StarDesk 風格操控狀態
  _ControlMode _controlMode = _ControlMode.trackpad;
  bool _audioMuted = false;
  bool _toolbarExpanded = false;
  bool _showMousePill = false;
  bool _showSettings = false;
  bool _showKeyboard = false;
  bool _keepScreenOn = true;
  bool _leftHolding = false;
  bool _longPressDragging = false;
  Offset? _lastLongPressPos;

  // 可拖曳懸浮球位置（預設右上角）
  Offset? _fabPos;

  _StreamPreset _preset = _StreamPreset.p1080f45;
  double _mouseSpeed = 1.35;

  // 觸控板累積與雙指右鍵偵測
  double _accDx = 0;
  double _accDy = 0;
  double _accScroll = 0;
  int _lastPointerCount = 0;
  DateTime _lastMoveSent = DateTime.fromMillisecondsSinceEpoch(0);

  int _activePointers = 0;
  int _maxPointersInGesture = 0;
  DateTime? _gestureStartTime;
  double _gestureTotalMove = 0;

  // 人性化打字控制器
  final TextEditingController _typeCtrl = TextEditingController();
  final FocusNode _typeFocus = FocusNode();
  bool _autoEnterOnSubmit = false;

  String? _error;
  String? _toastText;
  Timer? _toastTimer;
  bool _confirmSleep = false;
  Timer? _confirmSleepTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    SystemChrome.setPreferredOrientations(const [
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    _setKeepScreenOn(true);
    _screenChannel.setMethodCallHandler(_handleNativeCallback);
    _connectAndStream();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_disposed || !mounted) return;
    if (state == AppLifecycleState.paused) {
      _wasPaused = true;
    } else if (state == AppLifecycleState.resumed && _wasPaused) {
      _wasPaused = false;
      if (_error != null) {
        _showToast('從休眠喚醒，正在自動重連...');
        _connectAndStream();
      } else if (!_connecting) {
        // 手機休眠喚醒後音訊路由可能重置，自動重啟音訊串流確保有聲
        _startAudio();
      }
    }
  }

  Future<dynamic> _handleNativeCallback(MethodCall call) async {
    if (call.method == 'onH264Ended' && !_disposed && mounted) {
      final msg = call.arguments?.toString() ?? 'H.264 串流中斷';
      setState(() => _error = msg);
    } else if (call.method == 'onAudioEnded' && !_disposed && mounted) {
      _showToast('音訊串流已中斷');
    }
    return null;
  }

  Future<void> _setKeepScreenOn(bool enable) async {
    try {
      await _screenChannel.invokeMethod('setKeepScreenOn', {'enable': enable});
    } catch (_) {}
  }

  Future<void> _startAudio() async {
    try {
      await _screenChannel.invokeMethod('startAudio');
      await _screenChannel.invokeMethod('setAudioMuted', {'muted': _audioMuted});
    } catch (_) {
      // 主機端若尚未升級音訊支援，不影響影像串流
    }
  }

  Future<void> _stopAudio() async {
    try {
      await _screenChannel.invokeMethod('stopAudio');
    } catch (_) {}
  }

  Future<void> _toggleMute() async {
    final next = !_audioMuted;
    setState(() => _audioMuted = next);
    try {
      await _screenChannel.invokeMethod('setAudioMuted', {'muted': next});
    } catch (_) {}
    _showToast(next ? '已靜音' : '已開啟遠端聲音');
  }

  void _showToast(String msg) {
    _toastTimer?.cancel();
    if (!mounted) return;
    setState(() => _toastText = msg);
    _toastTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _toastText = null);
    });
  }

  Future<void> _connectAndStream() async {
    setState(() {
      _connecting = true;
      _error = null;
    });
    try {
      await _spawnSessionConnect(widget.hostId, widget.phonePriv);
      if (_disposed || !mounted) return;
      await _startH264();
      await _startAudio();
      if (_disposed || !mounted) return;
      setState(() => _connecting = false);
      _startFpsMonitor();
    } catch (e) {
      if (!_disposed && mounted) {
        setState(() {
          _connecting = false;
          _error = '連線失敗：$e';
        });
      }
    }
  }

  Future<void> _startH264() async {
    final res = await _screenChannel.invokeMapMethod<String, dynamic>(
      'startH264',
      {
        'width': _preset.width,
        'fps': _preset.fps,
        'bitrateKbps': _preset.bitrateKbps,
      },
    );
    if (res == null || _disposed || !mounted) return;
    setState(() {
      _textureId = (res['textureId'] as num).toInt();
      _videoW = (res['width'] as num).toInt();
      _videoH = (res['height'] as num).toInt();
      _encoderTier = '';
      _error = null;
    });
  }

  String get _shortTierBadge {
    if (_encoderTier.contains('GPU')) return 'GPU';
    if (_encoderTier == 'CPU') return 'CPU';
    return 'H264';
  }

  String get _detailTierLabel {
    switch (_encoderTier) {
      case 'GPU':
        return 'CPU濾幀+GPU硬編';
      case 'GL+GPU':
        return 'GL縮放+GPU硬編';
      case 'CPU+GPU':
        return 'CPU縮放+GPU硬編';
      case 'CPU':
        return 'CPU軟編保底';
      default:
        return 'H.264';
    }
  }

  void _startFpsMonitor() {
    _fpsTimer?.cancel();
    _lastDecodedFrames = 0;
    _fpsTimer = Timer.periodic(const Duration(seconds: 1), (_) async {
      if (_disposed || !mounted) return;
      try {
        final total =
            await _screenChannel.invokeMethod<int>('getH264Frames') ?? 0;
        final tier =
            await _screenChannel.invokeMethod<String>('getEncoderTier') ?? '';
        final delta = total - _lastDecodedFrames;
        _lastDecodedFrames = total;
        if (mounted) {
          setState(() {
            _fps = delta.clamp(0, 120);
            if (tier.isNotEmpty) _encoderTier = tier;
          });
        }
      } catch (_) {}
    });
  }

  Future<void> _switchPreset(_StreamPreset next) async {
    setState(() {
      _preset = next;
      _showSettings = false;
    });
    _showToast('切換畫質：${next.label}');
    try {
      await _startH264();
      await _startAudio();
    } catch (e) {
      if (mounted) setState(() => _error = '切換畫質失敗：$e');
    }
  }

  Future<void> _sendInput({
    required int actionType,
    int a = 0,
    int b = 0,
    String text = '',
  }) async {
    if (_disposed) return;
    try {
      await _spawnSessionInput(actionType, a, b, text);
    } catch (_) {}
  }

  // ── 觸控板模式（StarDesk 風格：帶加速曲線、雙指右鍵、雙指滾輪、長按拖曳）──

  void _onRawPointerDown(PointerDownEvent e) {
    _activePointers++;
    if (_activePointers == 1) {
      _maxPointersInGesture = 1;
      _gestureStartTime = DateTime.now();
      _gestureTotalMove = 0;
    } else if (_activePointers > _maxPointersInGesture) {
      _maxPointersInGesture = _activePointers;
    }
  }

  void _onRawPointerMove(PointerMoveEvent e) {
    _gestureTotalMove += e.delta.distance;
  }

  void _onRawPointerUp(PointerUpEvent e) {
    _activePointers = (_activePointers - 1).clamp(0, 10);
    if (_activePointers == 0 && _controlMode == _ControlMode.trackpad) {
      final elapsed = _gestureStartTime == null
          ? 999
          : DateTime.now().difference(_gestureStartTime!).inMilliseconds;
      // 雙指輕點（未明顯移動且在 280ms 內放開）→ 右鍵點擊
      if (_maxPointersInGesture == 2 &&
          elapsed < 280 &&
          _gestureTotalMove < 28) {
        HapticFeedback.selectionClick();
        _sendInput(actionType: 6, a: 1, b: 0);
        _showToast('右鍵');
      }
      _maxPointersInGesture = 0;
      _gestureStartTime = null;
      _gestureTotalMove = 0;
    }
  }

  void _handleTrackpadScaleStart(ScaleStartDetails details) {
    _lastPointerCount = details.pointerCount;
    _accDx = 0;
    _accDy = 0;
    _accScroll = 0;
  }

  void _handleTrackpadScaleUpdate(ScaleUpdateDetails details) {
    if (details.pointerCount != _lastPointerCount) {
      _lastPointerCount = details.pointerCount;
      _accDx = 0;
      _accDy = 0;
      _accScroll = 0;
      return;
    }
    if (details.pointerCount >= 2) {
      // 雙指上下滑動 → 平滑滾輪
      _accScroll += details.focalPointDelta.dy;
      if (_accScroll.abs() >= 18) {
        final steps = (-_accScroll / 18).truncate().clamp(-6, 6);
        _accScroll = 0;
        if (steps != 0) {
          _sendInput(actionType: 2, a: steps);
        }
      }
      return;
    }

    // 單指相對游標移動（自然加速曲線 + 零延遲 mouseMoveFast 通道）
    final rawDx = details.focalPointDelta.dx;
    final rawDy = details.focalPointDelta.dy;
    if (rawDx.abs() > 45 || rawDy.abs() > 45) return;

    final speed = math.sqrt(rawDx * rawDx + rawDy * rawDy);
    final accel = 1.0 + (speed / 24.0).clamp(0.0, 1.25);
    _accDx += rawDx * _mouseSpeed * accel;
    _accDy += rawDy * _mouseSpeed * accel;

    final now = DateTime.now();
    if (now.difference(_lastMoveSent).inMilliseconds >= 16) {
      final dx = _accDx.round().clamp(-64, 64);
      final dy = _accDy.round().clamp(-64, 64);
      if (dx != 0 || dy != 0) {
        _accDx = 0;
        _accDy = 0;
        _lastMoveSent = now;
        SporeDeskFfi.instance.mouseMoveFast(dx, dy);
      }
    }
  }

  void _handleTrackpadScaleEnd(ScaleEndDetails details) {
    final dx = _accDx.round().clamp(-64, 64);
    final dy = _accDy.round().clamp(-64, 64);
    _accDx = 0;
    _accDy = 0;
    _accScroll = 0;
    if (dx != 0 || dy != 0) {
      SporeDeskFfi.instance.mouseMoveFast(dx, dy);
    }
  }

  void _handleLongPressStart(LongPressStartDetails details) {
    if (_controlMode != _ControlMode.trackpad) return;
    HapticFeedback.mediumImpact();
    _longPressDragging = true;
    _lastLongPressPos = details.localPosition;
    _sendInput(actionType: 6, a: 0, b: 1); // 左鍵按下
    _showToast('拖曳中（放開即釋放）');
  }

  void _handleLongPressMoveUpdate(LongPressMoveUpdateDetails details) {
    if (!_longPressDragging || _lastLongPressPos == null) return;
    final delta = details.localPosition - _lastLongPressPos!;
    _lastLongPressPos = details.localPosition;
    final dx = (delta.dx * _mouseSpeed * 1.2).round().clamp(-64, 64);
    final dy = (delta.dy * _mouseSpeed * 1.2).round().clamp(-64, 64);
    if (dx != 0 || dy != 0) {
      SporeDeskFfi.instance.mouseMoveFast(dx, dy);
    }
  }

  void _handleLongPressEnd(LongPressEndDetails details) {
    if (!_longPressDragging) return;
    _longPressDragging = false;
    _lastLongPressPos = null;
    _sendInput(actionType: 6, a: 0, b: 2); // 左鍵放開
  }

  void _toggleLeftHold() {
    final next = !_leftHolding;
    setState(() => _leftHolding = next);
    _sendInput(actionType: 6, a: 0, b: next ? 1 : 2);
    _showToast(next ? '左鍵按住中（滑動拖曳）' : '已放開左鍵');
  }

  void _toggleKeyboard() {
    setState(() {
      _showKeyboard = !_showKeyboard;
      if (_showKeyboard) {
        _showSettings = false;
        _toolbarExpanded = false;
      }
    });
    if (_showKeyboard) {
      Future.delayed(const Duration(milliseconds: 60), () {
        if (mounted) _typeFocus.requestFocus();
      });
    } else {
      _typeFocus.unfocus();
    }
  }

  Future<void> _submitTypeText({bool sendEnter = false}) async {
    final text = _typeCtrl.text;
    if (text.isNotEmpty) {
      _typeCtrl.clear();
      await _sendInput(actionType: 3, text: text);
    }
    if (sendEnter || _autoEnterOnSubmit) {
      await _sendInput(actionType: 4, a: 0); // Enter
    }
  }

  void _cycleControlMode() {
    final next = _controlMode == _ControlMode.trackpad
        ? _ControlMode.zoom
        : _ControlMode.trackpad;
    setState(() => _controlMode = next);
    final hint = next == _ControlMode.trackpad
        ? '觸控板模式（滑動移游標／雙指輕點右鍵／雙指滾輪）'
        : '縮放檢視模式（雙指放大 4.5x 看小字）';
    _showToast(hint);
  }

  Future<void> _closeAndPop() async {
    if (_leftHolding) {
      await _sendInput(actionType: 6, a: 0, b: 2);
      _leftHolding = false;
    }
    if (mounted) Navigator.of(context).pop();
  }

  @override
  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _fpsTimer?.cancel();
    _toastTimer?.cancel();
    _confirmSleepTimer?.cancel();
    _screenChannel.setMethodCallHandler(null);
    _setKeepScreenOn(false);
    _stopAudio();
    _screenChannel.invokeMethod('stopH264').catchError((_) {});
    _spawnSessionClose().catchError((_) {});
    _typeCtrl.dispose();
    _typeFocus.dispose();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setPreferredOrientations(const [
      DeviceOrientation.portraitUp,
    ]);
    super.dispose();
  }

  // ── 畫面區 ──

  Widget _buildVideoSurface() {
    final aspect = _videoW > 0 && _videoH > 0 ? _videoW / _videoH : 16 / 9;

    if (_connecting) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(color: Color(0xFF38BDF8)),
            SizedBox(height: 12),
            Text(
              '正在建立加密通道與影音串流...',
              style: TextStyle(color: Colors.white70, fontSize: 13),
            ),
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
        child: Text(
          '初始化硬體解碼畫面中...',
          style: TextStyle(color: Colors.white70),
        ),
      );
    }

    if (_controlMode == _ControlMode.zoom) {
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

    // 預設：觸控板模式（全螢幕任意處皆可當觸控板）
    return Listener(
      onPointerDown: _onRawPointerDown,
      onPointerMove: _onRawPointerMove,
      onPointerUp: _onRawPointerUp,
      child: GestureDetector(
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
              child: Texture(
                textureId: tid,
                filterQuality: FilterQuality.medium,
              ),
            ),
          ),
        ),
      ),
    );
  }

  // ── StarDesk 風格可拖曳懸浮球 ──

  Widget _buildFloatingBall(Size screenSize) {
    final pos = _fabPos ?? Offset(screenSize.width - 66, 18);
    return Positioned(
      left: pos.dx.clamp(8, screenSize.width - 56),
      top: pos.dy.clamp(8, screenSize.height - 56),
      child: GestureDetector(
        onPanUpdate: (d) {
          setState(() {
            final cur = _fabPos ?? pos;
            _fabPos = Offset(
              (cur.dx + d.delta.dx).clamp(8, screenSize.width - 56),
              (cur.dy + d.delta.dy).clamp(8, screenSize.height - 56),
            );
          });
        },
        onTap: () {
          setState(() {
            _toolbarExpanded = !_toolbarExpanded;
            if (!_toolbarExpanded) _showSettings = false;
          });
        },
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          width: 48,
          height: 48,
          decoration: BoxDecoration(
            color: _toolbarExpanded
                ? const Color(0xE60EA5E9)
                : const Color(0xB30F172A),
            shape: BoxShape.circle,
            border: Border.all(
              color: _toolbarExpanded
                  ? const Color(0xFF7DD3FC)
                  : (_encoderTier == 'CPU'
                      ? const Color(0x99FBBF24)
                      : const Color(0x8834D399)),
              width: 1.3,
            ),
            boxShadow: const [
              BoxShadow(color: Colors.black54, blurRadius: 8),
            ],
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (_toolbarExpanded)
                const Icon(Icons.close_rounded, size: 18, color: Colors.white)
              else
                Text(
                  _shortTierBadge,
                  style: TextStyle(
                    fontSize: 9.5,
                    fontWeight: FontWeight.w800,
                    color: _encoderTier == 'CPU'
                        ? const Color(0xFFFCD34D)
                        : const Color(0xFF38BDF8),
                  ),
                ),
              Text(
                (_fps <= 3 && _lastDecodedFrames > 0 && _error == null)
                    ? '省流'
                    : '$_fps',
                style: TextStyle(
                  fontSize: 9.5,
                  fontWeight: FontWeight.w700,
                  color: _error != null
                      ? const Color(0xFFFCA5A5)
                      : const Color(0xFF6EE7B7),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ── StarDesk 風格半透明頂部工具列 ──

  Widget _buildFloatingToolbar() {
    return Positioned(
      top: 14,
      left: 0,
      right: 0,
      child: Center(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: const Color(0xDC0B1220),
            borderRadius: BorderRadius.circular(28),
            border: Border.all(color: Colors.white12),
            boxShadow: const [
              BoxShadow(color: Colors.black54, blurRadius: 16),
            ],
          ),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _ToolPill(
                  icon: _controlMode.icon,
                  label: '模式:${_controlMode.label}',
                  active: true,
                  activeColor: _controlMode == _ControlMode.trackpad
                      ? const Color(0xFF0369A1)
                      : const Color(0xFF7C3AED),
                  onTap: _cycleControlMode,
                ),
                const SizedBox(width: 6),
                _ToolPill(
                  icon: _audioMuted
                      ? Icons.volume_off_rounded
                      : Icons.volume_up_rounded,
                  label: _audioMuted ? '靜音' : '聲音',
                  active: !_audioMuted,
                  activeColor: const Color(0xFF059669),
                  onTap: _toggleMute,
                ),
                const SizedBox(width: 6),
                _ToolPill(
                  icon: Icons.keyboard_rounded,
                  label: '鍵盤',
                  active: _showKeyboard,
                  onTap: _toggleKeyboard,
                ),
                const SizedBox(width: 6),
                _ToolPill(
                  icon: Icons.mouse_rounded,
                  label: '滑鼠鍵',
                  active: _showMousePill,
                  onTap: () => setState(() => _showMousePill = !_showMousePill),
                ),
                const SizedBox(width: 6),
                _ToolPill(
                  icon: Icons.settings_rounded,
                  label: '${_preset.shortLabel}·$_shortTierBadge',
                  active: _showSettings,
                  onTap: () => setState(() => _showSettings = !_showSettings),
                ),
                const SizedBox(width: 6),
                _ToolPill(
                  icon: Icons.power_settings_new_rounded,
                  label: '離開',
                  danger: true,
                  onTap: _closeAndPop,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ── 可選半透明浮動滑鼠小膠囊（左下角，需要時才開）──

  Widget _buildFloatingMousePill() {
    return Positioned(
      left: 14,
      bottom: _showKeyboard ? 104 : 18,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
        decoration: BoxDecoration(
          color: const Color(0xB80F172A),
          borderRadius: BorderRadius.circular(22),
          border: Border.all(color: Colors.white12),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _MiniMouseBtn(
              label: '左鍵',
              onTap: () => _sendInput(actionType: 6, a: 0, b: 0),
            ),
            const SizedBox(width: 5),
            _MiniMouseBtn(
              label: _leftHolding ? '放開' : '拖曳',
              active: _leftHolding,
              onTap: _toggleLeftHold,
            ),
            const SizedBox(width: 5),
            _MiniMouseBtn(
              label: '中鍵',
              onTap: () => _sendInput(actionType: 6, a: 2, b: 0),
            ),
            const SizedBox(width: 5),
            _MiniMouseBtn(
              label: '右鍵',
              onTap: () => _sendInput(actionType: 6, a: 1, b: 0),
            ),
          ],
        ),
      ),
    );
  }

  // ── StarDesk 風格人性化打字與快捷鍵列 ──

  Widget _buildKeyboardBar() {
    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      child: Container(
        padding: const EdgeInsets.fromLTRB(10, 6, 10, 8),
        decoration: const BoxDecoration(
          color: Color(0xEE0B1220),
          border: Border(top: BorderSide(color: Colors.white12)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 第一排：桌機常用功能快捷鍵列（橫向滑動）
            SizedBox(
              height: 30,
              child: ListView(
                scrollDirection: Axis.horizontal,
                children: [
                  _KeyChip('Esc', () => _sendInput(actionType: 4, a: 2)),
                  _KeyChip('Tab', () => _sendInput(actionType: 4, a: 8)),
                  _KeyChip('Win', () => _sendInput(actionType: 4, a: 7)),
                  _KeyChip('Ctrl+C', () => _sendInput(actionType: 4, a: 4)),
                  _KeyChip('Ctrl+V', () => _sendInput(actionType: 4, a: 5)),
                  _KeyChip('Ctrl+Z', () => _sendInput(actionType: 4, a: 9)),
                  _KeyChip('Ctrl+A', () => _sendInput(actionType: 4, a: 10)),
                  _KeyChip('Alt+Tab', () => _sendInput(actionType: 4, a: 6)),
                  _KeyChip('←', () => _sendInput(actionType: 4, a: 13)),
                  _KeyChip('↑', () => _sendInput(actionType: 4, a: 11)),
                  _KeyChip('↓', () => _sendInput(actionType: 4, a: 12)),
                  _KeyChip('→', () => _sendInput(actionType: 4, a: 14)),
                  _KeyChip('Enter', () => _sendInput(actionType: 4, a: 0)),
                  _KeyChip('⌫', () => _sendInput(actionType: 4, a: 1)),
                ],
              ),
            ),
            const SizedBox(height: 6),
            // 第二排：原生系統鍵盤輸入列（支援中文注音／英文直接送出）
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _typeCtrl,
                    focusNode: _typeFocus,
                    style: const TextStyle(color: Colors.white, fontSize: 14),
                    textInputAction: TextInputAction.send,
                    decoration: InputDecoration(
                      hintText: '直接打字（中英文皆可），按送出即時輸入至電腦...',
                      hintStyle:
                          const TextStyle(color: Colors.white38, fontSize: 12),
                      isDense: true,
                      filled: true,
                      fillColor: const Color(0xFF1E293B),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 9,
                      ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: BorderSide.none,
                      ),
                    ),
                    onSubmitted: (_) {
                      _submitTypeText(sendEnter: _autoEnterOnSubmit);
                      _typeFocus.requestFocus();
                    },
                  ),
                ),
                const SizedBox(width: 6),
                InkWell(
                  onTap: () =>
                      setState(() => _autoEnterOnSubmit = !_autoEnterOnSubmit),
                  borderRadius: BorderRadius.circular(8),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: _autoEnterOnSubmit
                          ? const Color(0xFF0284C7)
                          : const Color(0xFF1E293B),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Text(
                      '+⏎',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                FilledButton(
                  onPressed: () {
                    _submitTypeText();
                    _typeFocus.requestFocus();
                  },
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFF0EA5E9),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                    minimumSize: Size.zero,
                  ),
                  child: const Text('送出', style: TextStyle(fontSize: 13)),
                ),
                const SizedBox(width: 4),
                IconButton(
                  onPressed: _toggleKeyboard,
                  icon: const Icon(
                    Icons.keyboard_hide_rounded,
                    color: Colors.white70,
                    size: 20,
                  ),
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  // ── 設定面板（畫質 / 游標靈敏度 / 常亮 / 休眠）──

  Widget _buildSettingsSheet() {
    return Positioned(
      top: 66,
      right: 16,
      child: Container(
        width: 270,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: const Color(0xF00B1220),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: Colors.white12),
          boxShadow: const [BoxShadow(color: Colors.black54, blurRadius: 20)],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                const Text(
                  '串流與操控設定',
                  style: TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w700,
                    fontSize: 13,
                  ),
                ),
                const Spacer(),
                Text(
                  (_fps <= 3 && _lastDecodedFrames > 0 && _error == null)
                      ? '靜止省流 · $_detailTierLabel'
                      : '$_fps fps · $_detailTierLabel',
                  style: TextStyle(
                    color: _encoderTier == 'CPU'
                        ? const Color(0xFFFCD34D)
                        : const Color(0xFF34D399),
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            const Text(
              '畫質預設',
              style: TextStyle(color: Colors.white60, fontSize: 11),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: _StreamPreset.values.map((p) {
                final selected = p == _preset;
                return ChoiceChip(
                  label: Text(p.label, style: const TextStyle(fontSize: 11)),
                  selected: selected,
                  onSelected: (_) => _switchPreset(p),
                  visualDensity: VisualDensity.compact,
                  selectedColor: const Color(0xFF0284C7),
                  backgroundColor: const Color(0xFF1E293B),
                  labelStyle: TextStyle(
                    color: selected ? Colors.white : Colors.white70,
                  ),
                );
              }).toList(),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                const Text(
                  '游標靈敏度',
                  style: TextStyle(color: Colors.white60, fontSize: 11),
                ),
                const Spacer(),
                Text(
                  '${_mouseSpeed.toStringAsFixed(2)}x',
                  style: const TextStyle(color: Colors.white, fontSize: 11),
                ),
              ],
            ),
            SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 3,
                thumbShape:
                    const RoundSliderThumbShape(enabledThumbRadius: 7),
              ),
              child: Slider(
                value: _mouseSpeed,
                min: 0.6,
                max: 2.5,
                activeColor: const Color(0xFF38BDF8),
                onChanged: (v) => setState(() => _mouseSpeed = v),
              ),
            ),
            Row(
              children: [
                const Text(
                  '保持螢幕常亮',
                  style: TextStyle(color: Colors.white70, fontSize: 12),
                ),
                const Spacer(),
                Switch(
                  value: _keepScreenOn,
                  activeThumbColor: const Color(0xFF38BDF8),
                  onChanged: (v) {
                    setState(() => _keepScreenOn = v);
                    _setKeepScreenOn(v);
                  },
                ),
              ],
            ),
            const Divider(color: Colors.white12, height: 14),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: () {
                  if (!_confirmSleep) {
                    setState(() => _confirmSleep = true);
                    _confirmSleepTimer?.cancel();
                    _confirmSleepTimer = Timer(const Duration(seconds: 3), () {
                      if (mounted) setState(() => _confirmSleep = false);
                    });
                    _showToast('無遠端喚醒設備，請再點一次確認睡眠');
                    return;
                  }
                  _confirmSleepTimer?.cancel();
                  setState(() => _confirmSleep = false);
                  _sendInput(actionType: 4, a: 3);
                  _showToast('已送出主機輕度睡眠指令');
                },
                icon: const Icon(Icons.bedtime_rounded, size: 16),
                label: Text(
                  _confirmSleep ? '再點一次確認進入睡眠' : '讓主機進入輕度睡眠',
                  style: const TextStyle(fontSize: 12),
                ),
                style: OutlinedButton.styleFrom(
                  foregroundColor: _confirmSleep
                      ? const Color(0xFFFCA5A5)
                      : const Color(0xFFFCD34D),
                  side: BorderSide(
                    color: _confirmSleep
                        ? const Color(0x99EF4444)
                        : const Color(0x55FCD34D),
                  ),
                  visualDensity: VisualDensity.compact,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final screenSize = MediaQuery.of(context).size;
    return Scaffold(
      backgroundColor: Colors.black,
      resizeToAvoidBottomInset: true,
      body: Stack(
        children: [
          // 1. 全螢幕無黑邊遠端畫面
          Positioned.fill(child: _buildVideoSurface()),

          // 2. 可選半透明浮動滑鼠鍵（左下）
          if (_showMousePill) _buildFloatingMousePill(),

          // 3. 展開的 StarDesk 風格頂部浮動工具列
          if (_toolbarExpanded) _buildFloatingToolbar(),

          // 4. 設定面板
          if (_showSettings) _buildSettingsSheet(),

          // 5. 人性化打字與快捷鍵列
          if (_showKeyboard) _buildKeyboardBar(),

          // 6. 可自由拖曳懸浮控制球
          _buildFloatingBall(screenSize),

          // 7. 輕量浮動提示（Toast）
          if (_toastText != null)
            Positioned(
              bottom: _showKeyboard ? 112 : 24,
              left: 0,
              right: 0,
              child: IgnorePointer(
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 7,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xCC0F172A),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: Colors.white12),
                    ),
                    child: Text(
                      _toastText!,
                      style: const TextStyle(color: Colors.white, fontSize: 12),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _ToolPill extends StatelessWidget {
  const _ToolPill({
    required this.icon,
    required this.label,
    required this.onTap,
    this.active = false,
    this.danger = false,
    this.activeColor = const Color(0xFF0284C7),
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool active;
  final bool danger;
  final Color activeColor;

  @override
  Widget build(BuildContext context) {
    final bg = danger
        ? const Color(0xCCDC2626)
        : active
            ? activeColor
            : const Color(0xFF1E293B);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(18),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(18),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 15, color: Colors.white),
            const SizedBox(width: 4),
            Text(
              label,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MiniMouseBtn extends StatelessWidget {
  const _MiniMouseBtn({
    required this.label,
    required this.onTap,
    this.active = false,
  });

  final String label;
  final VoidCallback onTap;
  final bool active;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
        decoration: BoxDecoration(
          color: active ? const Color(0xFFD97706) : const Color(0xFF1E293B),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Text(
          label,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}

class _KeyChip extends StatelessWidget {
  const _KeyChip(this.label, this.onTap);

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(7),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(
            color: const Color(0xFF1E293B),
            borderRadius: BorderRadius.circular(7),
            border: Border.all(color: Colors.white12),
          ),
          alignment: Alignment.center,
          child: Text(
            label,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ),
    );
  }
}
