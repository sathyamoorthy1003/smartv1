import 'dart:async';
import 'dart:math';
import 'dart:ui';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'pairing_screen.dart';
import '../main.dart' show fanModeNotifier;

class DashboardScreen extends StatefulWidget {
  final String deviceId;
  const DashboardScreen({super.key, required this.deviceId});
  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends State<DashboardScreen>
    with TickerProviderStateMixin {
  // ── Theme colors (same across themes for consistent glassmorphism) ─────────
  static const _accent = Color(0xFFFF6B00);
  static const _green = Color(0xFF10B981);
  static const _red = Color(0xFFEF4444);
  static const _cyan = Color(0xFF06B6D4);
  static const _yellow = Color(0xFFF59E0B);
  static const _purple = Color(0xFF8B5CF6);
  static const _blue = Color(0xFF3B82F6);
  static const _teal = Color(0xFF14B8A6);

  // ── State ─────────────────────────────────────────────────────────────────
  String _mode = 'AUTO';
  bool _fanRunning = false;
  double _temp = 0;
  int _speed = 0;
  String _mist = 'OFF';
  bool _lightOn = false;
  bool _swingMode = false;
  String _direction = 'CENTER';
  bool _pirL = false, _pirC = false, _pirR = false;
  int _uptime = 0;
  bool _online = false;
  String? _cmdError;

  // Local-only: tracks which direction endpoints are selected for manual swing
  final Set<String> _selectedDirs = {};
  double? _localMist;
  // Cooldowns to ignore Firestore updates for a brief period after user commands
  DateTime? _mistCmdTime;
  DateTime? _modeCooldown;
  DateTime? _fanCooldown;
  DateTime? _lightCooldown;
  DateTime? _swingCooldown;
  int _lastNonZeroLevel = 1;

  bool _isCooldown(DateTime? time) {
    if (time == null) return false;
    return DateTime.now().difference(time).inMilliseconds < 2500;
  }

  StreamSubscription<DocumentSnapshot>? _sub;
  late AnimationController _pulseCtrl;
  late AnimationController _fanCtrl;
  bool _cmdInProgress = false;

  DocumentReference get _ref =>
      FirebaseFirestore.instance.collection('devices').doc(widget.deviceId);

  // ── Lifecycle ─────────────────────────────────────────────────────────────
  @override
  void initState() {
    super.initState();
    _pulseCtrl = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 2),
    )..repeat(reverse: true);
    _fanCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 800),
    )..repeat();

    _sub = _ref.snapshots().listen(
      (snap) {
        if (!mounted || !snap.exists) return;
        final d = snap.data() as Map<String, dynamic>? ?? {};
        final s = (d['status'] as Map<String, dynamic>?) ?? {};
        if (!mounted) return;
        setState(() {
          if (!_isCooldown(_modeCooldown)) {
            _mode = (s['mode'] as String?) ?? 'AUTO';
          }
          if (!_isCooldown(_fanCooldown)) {
            _fanRunning = (s['fanRunning'] as bool?) ?? false;
            _speed = (s['speed'] as num?)?.toInt() ?? 0;
            final lvl = _speedToLevel();
            if (lvl != '0') {
              _lastNonZeroLevel = int.parse(lvl);
            }
          }
          // Only update mist from Firestore if not in cooldown period
          final newMist = (s['mistState'] as String?) ?? 'OFF';
          if (!_isCooldown(_mistCmdTime)) {
            _mist = newMist;
          }
          if (!_isCooldown(_lightCooldown)) {
            _lightOn = (s['lightOn'] as bool?) ?? false;
          }
          if (!_isCooldown(_swingCooldown)) {
            _swingMode = (s['swingMode'] as bool?) ?? false;
            _direction = (s['direction'] as String?) ?? 'CENTER';
            // Sync swing selection if mode is AUTO
            if (_mode == 'AUTO') _selectedDirs.clear();
          }

          _temp = (s['temperature'] as num?)?.toDouble() ?? 0.0;
          _pirL = (s['pirL'] as bool?) ?? false;
          _pirC = (s['pirC'] as bool?) ?? false;
          _pirR = (s['pirR'] as bool?) ?? false;
          _uptime = (s['uptime'] as num?)?.toInt() ?? 0;
          _online = true;
        });
        // Update global theme notifier
        fanModeNotifier.value = _mode;
      },
      onError: (e) {
        if (!mounted) return;
        setState(() {
          _online = false;
        });
      },
    );
  }

  @override
  void dispose() {
    _sub?.cancel();
    _pulseCtrl.dispose();
    _fanCtrl.dispose();
    super.dispose();
  }

  // ── Command helper ─────────────────────────────────────────────────────────
  // Fire-and-forget: writes the command to Firestore and returns immediately.
  // _cmdInProgress is true only during the brief Firestore write (~200ms).
  // The ESP32 polls Firestore every 500ms and picks it up on the next poll.
  // Firestore Command helper with handshaking:
  // Writes the command to Firestore, then waits for the ESP32 to process it
  // (processed: true) before completing. This prevents sequential commands
  // from overwriting each other.
  Future<void> _cmd(String type, {bool haptic = true}) async {
    if (!mounted) return;
    if (haptic) HapticFeedback.lightImpact();
    setState(() {
      _cmdInProgress = true;
      _cmdError = null;
    });
    try {
      // 1. Write the new command to Firestore
      await _ref.update({
        'command': {
          'type': type,
          'timestamp': FieldValue.serverTimestamp(),
          'processed': false,
        },
      });

      // 2. Wait until the ESP32 acknowledges processing the command
      final completer = Completer<void>();
      StreamSubscription<DocumentSnapshot>? tempSub;

      // Fallback timeout in case the ESP32 is offline or slow
      final timeoutTimer = Timer(const Duration(milliseconds: 3000), () {
        if (!completer.isCompleted) {
          tempSub?.cancel();
          completer.complete();
        }
      });

      tempSub = _ref.snapshots().listen((snap) {
        if (snap.exists) {
          final data = snap.data() as Map<String, dynamic>? ?? {};
          final command = data['command'] as Map<String, dynamic>? ?? {};
          final processed = command['processed'] as bool? ?? true;
          final lastType = command['type'] as String? ?? '';
          if (processed && lastType == type) {
            timeoutTimer.cancel();
            tempSub?.cancel();
            if (!completer.isCompleted) completer.complete();
          }
        }
      });

      await completer.future;
    } catch (e) {
      if (mounted) setState(() => _cmdError = 'Command failed: $e');
    } finally {
      if (mounted) setState(() => _cmdInProgress = false);
    }
  }

  Future<void> _unpair() async {
    try {
      await _ref.update({'ownerId': FieldValue.delete(), 'paired': false});
    } catch (_) {}
    if (mounted) {
      Navigator.of(context).pushAndRemoveUntil(
        MaterialPageRoute(builder: (_) => const PairingScreen()),
        (_) => false,
      );
    }
  }

  // ── Helpers ────────────────────────────────────────────────────────────────
  Color _modeColor(String m) => switch (m) {
    'MANUAL' => _accent,
    'TRAVEL' => _blue,
    'OFFICE' => _teal,
    'NIGHT' => _purple,
    _ => _green,
  };

  String _uptimeStr() {
    if (_uptime >= 3600)
      return '${_uptime ~/ 3600}h ${(_uptime % 3600) ~/ 60}m';
    if (_uptime >= 60) return '${_uptime ~/ 60}m ${_uptime % 60}s';
    return '${_uptime}s';
  }

  double _getMistSliderValue() {
    if (_mist == 'LOW') return 1.0;
    if (_mist == 'ALL') return 2.0;
    return 0.0;
  }

  void _setMistFromSlider(double val) {
    final target = val.round();
    final current = _mist == 'LOW' ? 1 : (_mist == 'ALL' ? 2 : 0);
    if (target == current) return;

    setState(() {
      _mistCmdTime = DateTime.now();
      _mist = target == 0 ? 'OFF' : (target == 1 ? 'LOW' : 'ALL');
    });

    if (target == 0) {
      _cmd('MIST_OFF');
    } else if (target == 2) {
      _cmd('MIST_ON');
    } else if (target == 1) {
      if (current == 0) {
        _cmd('MIST+');
      } else {
        _cmd('MIST-');
      }
    }
  }

  Future<void> _transitionSpeed(
    int targetLevel, {
    required bool wasRunning,
    required bool wasAuto,
    required int wasLevel,
  }) async {
    // Ensure we are in MANUAL mode
    if (wasAuto) {
      await _cmd('MANUAL', haptic: false);
      await Future.delayed(const Duration(milliseconds: 300));
    }

    if (targetLevel == 0) {
      await _cmd('FAN_OFF', haptic: false);
      return;
    }

    if (!wasRunning) {
      await _cmd('FAN_ON', haptic: false);
      await Future.delayed(const Duration(milliseconds: 300));
    }

    // Calculate how many SPEED+ or SPEED- commands to send based on ESP32's last level
    int currentLvl = wasLevel;
    if (currentLvl == 0) {
      currentLvl = _lastNonZeroLevel;
    }

    int diff = targetLevel - currentLvl;
    if (diff > 0) {
      for (int i = 0; i < diff; i++) {
        await _cmd('SPEED+', haptic: false);
        if (i < diff - 1) {
          await Future.delayed(const Duration(milliseconds: 300));
        }
      }
    } else if (diff < 0) {
      for (int i = 0; i < -diff; i++) {
        await _cmd('SPEED-', haptic: false);
        if (i < -diff - 1) {
          await Future.delayed(const Duration(milliseconds: 300));
        }
      }
    }
  }

  Future<void> _toggleFanPower() async {
    HapticFeedback.mediumImpact();
    final wasRunning = _fanRunning;
    final wasAuto = _mode == 'AUTO';
    final wasLevelStr = _speedToLevel();
    final wasLevel = int.parse(wasLevelStr);

    setState(() {
      _fanCooldown = DateTime.now();
      _fanRunning = !wasRunning;
      if (!wasRunning) {
        _speed = 160; // Default to level 1
        _mode = 'MANUAL';
        _modeCooldown = DateTime.now();
        _lastNonZeroLevel = 1;
      } else {
        _speed = 0;
      }
    });

    if (wasRunning) {
      await _transitionSpeed(
        0,
        wasRunning: wasRunning,
        wasAuto: wasAuto,
        wasLevel: wasLevel,
      );
    } else {
      await _transitionSpeed(
        1,
        wasRunning: wasRunning,
        wasAuto: wasAuto,
        wasLevel: wasLevel,
      );
    }
  }

  Future<void> _adjustSpeed(String dir) async {
    HapticFeedback.lightImpact();
    final wasAuto = _mode == 'AUTO';
    final wasRunning = _fanRunning;
    final wasLevelStr = _speedToLevel();
    final wasLevel = int.parse(wasLevelStr);

    int targetLevel = 1;
    if (wasRunning) {
      if (dir == 'SPEED+') {
        targetLevel = (wasLevel + 1).clamp(1, 3);
      } else {
        targetLevel = (wasLevel - 1).clamp(1, 3);
      }
    }

    setState(() {
      _modeCooldown = DateTime.now();
      _mode = 'MANUAL';

      _fanCooldown = DateTime.now();
      if (!wasRunning) {
        _fanRunning = true;
        _speed = 160;
        _lastNonZeroLevel = 1;
      } else {
        _speed = targetLevel == 1 ? 160 : (targetLevel == 2 ? 200 : 255);
        _lastNonZeroLevel = targetLevel;
      }
    });

    await _transitionSpeed(
      targetLevel,
      wasRunning: wasRunning,
      wasAuto: wasAuto,
      wasLevel: wasLevel,
    );
  }

  Future<void> _cycleSpeed() async {
    HapticFeedback.lightImpact();
    final wasRunning = _fanRunning;
    final wasAuto = _mode == 'AUTO';
    final wasLevelStr = _speedToLevel();
    final wasLevel = int.parse(wasLevelStr);

    int targetLevel = 1;
    if (wasRunning) {
      if (wasLevel == 1) {
        targetLevel = 2;
      } else if (wasLevel == 2) {
        targetLevel = 3;
      } else {
        targetLevel = 0; // OFF
      }
    }

    setState(() {
      _modeCooldown = DateTime.now();
      _mode = 'MANUAL';

      _fanCooldown = DateTime.now();
      if (!wasRunning) {
        _fanRunning = true;
        _speed = 160;
        _lastNonZeroLevel = 1;
      } else {
        if (targetLevel == 0) {
          _fanRunning = false;
          _speed = 0;
        } else {
          _speed = targetLevel == 1 ? 160 : (targetLevel == 2 ? 200 : 255);
          _lastNonZeroLevel = targetLevel;
        }
      }
    });

    await _transitionSpeed(
      targetLevel,
      wasRunning: wasRunning,
      wasAuto: wasAuto,
      wasLevel: wasLevel,
    );
  }

  String _speedToLevel() {
    if (_speed >= 255) return '3';
    if (_speed >= 200) return '2';
    if (_speed >= 160) return '1';
    return '0';
  }

  Duration _fanSpinDuration() {
    if (_speed >= 255) return const Duration(milliseconds: 350);
    if (_speed >= 200) return const Duration(milliseconds: 550);
    if (_speed >= 160) return const Duration(milliseconds: 800);
    return const Duration(milliseconds: 1000);
  }

  // Glassmorphic Container Helper
  Widget _glassContainer({
    required Widget child,
    EdgeInsetsGeometry? padding,
    EdgeInsetsGeometry? margin,
    double borderRadius = 20,
    Border? border,
    Color? color,
    List<BoxShadow>? shadow,
    double? width,
    double? height,
  }) {
    return Container(
      width: width,
      height: height,
      margin: margin,
      decoration: BoxDecoration(
        color: color ?? Colors.black.withOpacity(0.30),
        // container of mist
        borderRadius: BorderRadius.circular(borderRadius),
        border:
            border ??
            Border.all(color: Colors.white.withOpacity(0.9), width: 1.0),
        // container
        boxShadow:
            shadow ??
            [
              BoxShadow(
                color: Colors.black.withOpacity(0.1),
                blurRadius: 10,
                offset: const Offset(0, 4),
              ),
            ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(borderRadius),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 12.0, sigmaY: 12.0),
          child: Padding(
            padding: padding ?? const EdgeInsets.all(12),
            child: child,
          ),
        ),
      ),
    );
  }

  // ── BUILD ──────────────────────────────────────────────────────────────────
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF080C18),
      body: Stack(
        children: [
          // Background Image
          Positioned.fill(
            child: Image.asset(
              'assets/images/living_room_bg.png',
              fit: BoxFit.cover,
            ),
          ),
          // Blur overlay
          Positioned.fill(
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 6.0, sigmaY: 6.0),
              child: Container(color: Colors.black.withOpacity(0.25)),
            ),
          ),
          // Content
          SafeArea(
            child: SingleChildScrollView(
              physics: const ClampingScrollPhysics(),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _buildHeader(),
                    if (_cmdError != null) ...[
                      const SizedBox(height: 6),
                      _buildErrorBanner(),
                    ],
                    const SizedBox(height: 10),
                    _buildSpeedGauge(),
                    const SizedBox(height: 10),
                    _buildQuickStatusRow(),
                    const SizedBox(height: 10),
                    Center(child: _buildCentralKnob()),
                    const SizedBox(height: 10),
                    Center(child: _buildStatusBar()),
                    const SizedBox(height: 10),
                    _buildModeCapsulesRow(),
                    const SizedBox(height: 10),
                    _buildControlPanels(),
                    const SizedBox(height: 10),
                    _buildSlidersAndSwitches(),
                    const SizedBox(height: 12),
                    _buildUnpairBtn(),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  // ── Header ────────────────────────────────────────────────────────────────
  Widget _buildHeader() {
    return _glassContainer(
      borderRadius: 24,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Row(
        children: [
          // Wind icon with metallic look
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: LinearGradient(
                colors: [
                  Colors.grey[300]!,
                  Colors.grey[600]!,
                  Colors.grey[400]!,
                ],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
              boxShadow: const [
                BoxShadow(
                  color: Colors.black26,
                  blurRadius: 4,
                  offset: Offset(0, 2),
                ),
              ],
            ),
            child: const Icon(Icons.air, color: Colors.white, size: 22),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Smart Fan',
                  style: TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                    fontSize: 18,
                    letterSpacing: 0.5,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  'Device : ${widget.deviceId}',
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: Colors.white.withOpacity(0.6),
                    fontSize: 11,
                  ),
                ),
              ],
            ),
          ),
          // Pulse connection indicator
          AnimatedBuilder(
            animation: _pulseCtrl,
            builder: (context, child) => Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: _online
                    ? Color.lerp(
                        _green.withOpacity(0.5),
                        _green,
                        _pulseCtrl.value,
                      )!
                    : _red,
                boxShadow: [
                  BoxShadow(
                    color: (_online ? _green : _red).withOpacity(0.8),
                    blurRadius: 6,
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 12),
          // Toggle badge (MANUAL / AUTO)
          Container(
            padding: const EdgeInsets.all(2),
            decoration: BoxDecoration(
              color: Colors.black.withOpacity(0.2),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: Colors.white12),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _buildHeaderToggleBtn('MANUAL', _mode != 'AUTO'),
                _buildHeaderToggleBtn('AUTO', _mode == 'AUTO'),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHeaderToggleBtn(String label, bool active) {
    return GestureDetector(
      onTap: () {
        HapticFeedback.lightImpact();
        _cmd(label == 'AUTO' ? 'AUTO' : 'MANUAL');
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: active ? Colors.white.withOpacity(0.1) : Colors.transparent,
          borderRadius: BorderRadius.circular(15),
          border: active ? Border.all(color: _accent, width: 1.0) : null,
        ),
        child: Text(
          label,
          style: TextStyle(
            color: active ? Colors.white : Colors.white60,
            fontSize: 9,
            fontWeight: FontWeight.bold,
          ),
        ),
      ),
    );
  }

  // ── Error banner ──────────────────────────────────────────────────────────
  Widget _buildErrorBanner() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: _red.withOpacity(0.2),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: _red.withOpacity(0.5)),
      ),
      child: Row(
        children: [
          const Icon(Icons.error_outline, color: _red, size: 16),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _cmdError!,
              style: const TextStyle(color: _red, fontSize: 11),
            ),
          ),
          GestureDetector(
            onTap: () => setState(() => _cmdError = null),
            child: const Icon(Icons.close, color: _red, size: 16),
          ),
        ],
      ),
    );
  }

  // ── Circular Gauge / Speedometer ──────────────────────────────────────────
  Widget _buildSpeedGauge() {
    final speedPct = (_speed / 255.0).clamp(0.0, 1.0);
    final tempPct = ((_temp - 15.0) / 30.0).clamp(0.0, 1.0);

    return Center(
      child: GestureDetector(
        onTap: _cycleSpeed,
        child: SizedBox(
          width: 170,
          height: 170,
          child: Stack(
            alignment: Alignment.center,
            children: [
              CustomPaint(
                size: const Size(170, 170),
                painter: SpeedGaugePainter(
                  speedPct: speedPct,
                  tempPct: tempPct,
                ),
              ),
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _temp.toStringAsFixed(1),
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 32,
                          fontWeight: FontWeight.bold,
                          letterSpacing: -1,
                        ),
                      ),
                      const Padding(
                        padding: EdgeInsets.only(top: 4, left: 1),
                        child: Text(
                          '°C',
                          style: TextStyle(
                            color: Colors.white70,
                            fontSize: 13,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 1),
                  Text(
                    'PWM SPEED: $_speed',
                    style: const TextStyle(
                      color: Colors.white70,
                      fontSize: 10,
                      fontWeight: FontWeight.bold,
                      letterSpacing: 0.5,
                    ),
                  ),
                ],
              ),
              // Start Label
              Positioned(
                left: 28,
                bottom: 22,
                child: Text(
                  '0',
                  style: TextStyle(
                    color: Colors.white.withOpacity(0.5),
                    fontSize: 9,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              // Middle Label
              Positioned(
                top: 20,
                child: Text(
                  '30',
                  style: TextStyle(
                    color: Colors.white.withOpacity(0.5),
                    fontSize: 9,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              // End Label
              Positioned(
                right: 28,
                bottom: 22,
                child: Text(
                  '160',
                  style: TextStyle(
                    color: Colors.white.withOpacity(0.5),
                    fontSize: 9,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ── Quick Status Row ──────────────────────────────────────────────────────
  Widget _buildQuickStatusRow() {
    final mistProgress = _mist == 'LOW' ? 0.5 : (_mist == 'ALL' ? 1.0 : 0.0);
    final lightProgress = _lightOn ? 1.0 : 0.0;
    final swingProgress = _swingMode ? 1.0 : 0.0;

    return Row(
      children: [
        _buildStatusTile('Mist', _mist, Icons.water_drop, mistProgress, _cyan),
        const SizedBox(width: 10),
        _buildStatusTile(
          'Light',
          _lightOn ? 'ON' : 'OFF',
          _lightOn ? Icons.lightbulb : Icons.lightbulb_outline,
          lightProgress,
          _yellow,
        ),
        const SizedBox(width: 10),
        _buildStatusTile(
          'Swing',
          _swingMode ? 'ON' : 'OFF',
          Icons.sync,
          swingProgress,
          _green,
        ),
      ],
    );
  }

  Widget _buildStatusTile(
    String title,
    String value,
    IconData icon,
    double progress,
    Color activeColor,
  ) {
    return Expanded(
      child: _glassContainer(
        borderRadius: 16,
        padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: Colors.white, size: 24),
            const SizedBox(height: 6),
            Text(
              title,
              style: TextStyle(
                color: Colors.white.withOpacity(0.7),
                // mist upper part
                fontSize: 12,
                fontWeight: FontWeight.w500,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              value,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 14,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 10),
            // Progress Track
            Container(
              width: 36,
              height: 6,
              decoration: BoxDecoration(
                color: Colors.greenAccent,
                borderRadius: BorderRadius.circular(3),
              ),
              child: Stack(
                children: [
                  AnimatedPositioned(
                    duration: const Duration(milliseconds: 250),
                    left: progress * 24, // max left offset: 36 - 12 = 24
                    child: Container(
                      width: 12,
                      height: 6,
                      decoration: BoxDecoration(
                        color: activeColor,
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ── Central Fan Spinner Knob ──────────────────────────────────────────────
  Widget _buildCentralKnob() {
    return GestureDetector(
      onTap: _cycleSpeed, // cycle speed: OFF → 1 → 2 → 3 → OFF
      child: Container(
        width: 140,
        height: 140,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: Colors.black.withOpacity(0.18),
          border: Border.all(color: Colors.white.withOpacity(0.15), width: 6),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withOpacity(0.2),
              blurRadius: 12,
              offset: const Offset(0, 6),
            ),
          ],
        ),
        child: Stack(
          alignment: Alignment.center,
          children: [
            // Status text on rim
            Positioned(
              top: 10,
              child: Text(
                'FAN: ${_fanRunning ? "ON" : "OFF"}',
                style: TextStyle(
                  color: _fanRunning ? _green : Colors.white60,
                  fontSize: 11,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
            Positioned(
              right: 10,
              top: 48,
              child: Transform.rotate(
                angle: 0.5,
                child: Text(
                  'SPD: ${_speedToLevel()}',
                  style: const TextStyle(
                    color: Colors.white70,
                    fontSize: 10,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ),
            // Metallic Knob Center
            Container(
              width: 85,
              height: 85,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(
                  colors: [
                    Colors.white.withOpacity(0.95),
                    Colors.grey[400]!.withOpacity(0.85),
                    Colors.grey[600]!.withOpacity(0.75),
                  ],
                  center: const Alignment(-0.25, -0.25),
                  radius: 0.75,
                ),
                boxShadow: const [
                  BoxShadow(
                    color: Colors.black38,
                    blurRadius: 6,
                    offset: Offset(0, 3),
                  ),
                ],
              ),
              child: Center(
                child: AnimatedBuilder(
                  animation: _fanCtrl,
                  builder: (context, child) {
                    // Adjust spin speed dynamically
                    final targetDur = _fanSpinDuration();
                    if (_fanCtrl.duration != targetDur && _fanRunning) {
                      _fanCtrl.duration = targetDur;
                      if (!_fanCtrl.isAnimating) _fanCtrl.repeat();
                    }
                    if (!_fanRunning && _fanCtrl.isAnimating) {
                      _fanCtrl.stop();
                    } else if (_fanRunning && !_fanCtrl.isAnimating) {
                      _fanCtrl.repeat();
                    }
                    final angle = _fanRunning ? _fanCtrl.value * 2 * pi : 0.0;
                    return Transform.rotate(
                      angle: angle,
                      child: RotatingFanSymbol(size: 38, color: Colors.black),
                    );
                  },
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ── Status Detail Bar ─────────────────────────────────────────────────────
  Widget _buildStatusBar() {
    return _glassContainer(
      borderRadius: 14,
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
      child: Text(
        '${_fanRunning ? "Fan Running" : "Fan Idle"}  |  $_direction  |  Uptime: ${_uptimeStr()}',
        style: const TextStyle(
          color: Colors.white,
          fontSize: 12,
          fontWeight: FontWeight.w500,
        ),
        textAlign: TextAlign.center,
      ),
    );
  }

  // ── Mode Capsules Grid/Row ────────────────────────────────────────────────
  Widget _buildModeCapsulesRow() {
    return Row(
      children: [
        _buildModeCapsule('AUTO', _accent),
        _buildModeCapsule('MANUAL', _accent),
        _buildModeCapsule('TRAVEL', _accent),
        _buildModeCapsule('OFFICE', _accent),
        _buildModeCapsule('NIGHT', _accent),
      ],
    );
  }

  Widget _buildModeCapsule(String modeName, Color activeColor) {
    final active = _mode == modeName;
    return Expanded(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 3),
        child: GestureDetector(
          onTap: () {
            HapticFeedback.lightImpact();
            setState(() {
              _mode = modeName;
              _modeCooldown = DateTime.now();
              if (modeName == 'AUTO') {
                _selectedDirs.clear();
              }
            });
            _cmd(modeName, haptic: false);
          },
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 10),
            decoration: BoxDecoration(
              color: active
                  ? Colors.white.withOpacity(0.12)
                  : Colors.white.withOpacity(0.04),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: active ? activeColor : Colors.white.withOpacity(0.9),
                width: active ? 1.5 : 1.0,
              ),
              boxShadow: active
                  ? [
                      BoxShadow(
                        color: activeColor.withOpacity(0.35),
                        blurRadius: 8,
                      ),
                    ]
                  : [],
            ),
            child: Center(
              child: Text(
                modeName,
                style: TextStyle(
                  color: active ? Colors.white : Colors.white.withOpacity(0.9),
                  // auto,manual,travel,office,night
                  fontSize: 8.5,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  // ── Control Panels Row (Directional Hex + PIR Monitors) ───────────────────
  Widget _buildControlPanels() {
    return Row(
      children: [
        Expanded(flex: 11, child: _buildDirectionPanel()),
        const SizedBox(width: 8),
        Expanded(flex: 9, child: _buildPirPanel()),
      ],
    );
  }

  // Direction Control (Stepper adjustments)
  Widget _buildDirectionPanel() {
    final en = _mode != 'AUTO';
    return _glassContainer(
      borderRadius: 16,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          // Speed decrease arrow button (leftmost)
          GestureDetector(
            onTap: en ? () => _adjustSpeed('SPEED-') : null,
            child: Container(
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                color: Colors.white.withOpacity(0.05),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.white12),
              ),
              child: Icon(
                Icons.chevron_left,
                color: en ? Colors.white : Colors.white30,
                size: 20,
              ),
            ),
          ),
          const SizedBox(width: 8),
          // Hex L, C, R
          _buildHexagonButton(
            'L',
            _direction == 'LEFT' || _selectedDirs.contains('LEFT'),
            _cyan,
            () => _toggleDirectionSelection('LEFT'),
          ),
          const SizedBox(width: 4),
          _buildHexagonButton(
            'C',
            _direction == 'CENTER' || _selectedDirs.contains('CENTER'),
            _green,
            () => _toggleDirectionSelection('CENTER'),
          ),
          const SizedBox(width: 4),
          _buildHexagonButton(
            'R',
            _direction == 'RIGHT' || _selectedDirs.contains('RIGHT'),
            _cyan,
            () => _toggleDirectionSelection('RIGHT'),
          ),
          const SizedBox(width: 8),
          // Speed increase arrow button (rightmost)
          GestureDetector(
            onTap: en ? () => _adjustSpeed('SPEED+') : null,
            child: Container(
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                color: Colors.white.withOpacity(0.05),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.white12),
              ),
              child: Icon(
                Icons.chevron_right,
                color: en ? Colors.white : Colors.white30,
                size: 20,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHexagonButton(
    String label,
    bool active,
    Color activeColor,
    VoidCallback onTap,
  ) {
    return GestureDetector(
      onTap: () {
        HapticFeedback.lightImpact();
        onTap();
      },
      child: CustomPaint(
        size: const Size(36, 36),
        painter: HexagonPainter(
          fill: active
              ? activeColor.withOpacity(0.3)
              : Colors.white.withOpacity(0.05),
          stroke: active ? activeColor : Colors.white.withOpacity(0.15),
        ),
        child: SizedBox(
          width: 36,
          height: 36,
          child: Center(
            child: Text(
              label,
              style: TextStyle(
                color: active ? Colors.white : Colors.white70.withOpacity(0.9),
                fontWeight: FontWeight.bold,
                fontSize: 13,
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _toggleDirectionSelection(String lbl) {
    if (_mode == 'AUTO') return;

    setState(() {
      _swingCooldown = DateTime.now();
      if (_selectedDirs.contains(lbl)) {
        _selectedDirs.remove(lbl);
      } else {
        if (_selectedDirs.length < 2) {
          _selectedDirs.add(lbl);
        } else {
          _selectedDirs.clear();
          _selectedDirs.add(lbl);
        }
      }

      // Optimistically update direction representation
      if (_selectedDirs.length == 2) {
        final haL = _selectedDirs.contains('LEFT');
        final haC = _selectedDirs.contains('CENTER');
        final haR = _selectedDirs.contains('RIGHT');
        if (haL && haR)
          _direction = 'SWING';
        else if (haL && haC)
          _direction = 'L-C';
        else if (haR && haC)
          _direction = 'R-C';
        _swingMode = true;
      } else if (_selectedDirs.length == 1) {
        final dir = _selectedDirs.first;
        _direction = dir == 'LEFT'
            ? 'LEFT'
            : (dir == 'RIGHT' ? 'RIGHT' : 'CENTER');
        _swingMode = false;
      } else {
        _direction = 'CENTER';
        _swingMode = false;
      }
    });

    if (_selectedDirs.length == 2) {
      final haL = _selectedDirs.contains('LEFT');
      final haC = _selectedDirs.contains('CENTER');
      final haR = _selectedDirs.contains('RIGHT');
      if (haL && haR) {
        _cmd('SWING_LR', haptic: false);
      } else if (haL && haC) {
        _cmd('SWING_LC', haptic: false);
      } else if (haR && haC) {
        _cmd('SWING_RC', haptic: false);
      }
    } else if (_selectedDirs.length == 1) {
      final dir = _selectedDirs.first;
      if (dir == 'LEFT') {
        _cmd('DIR_LEFT', haptic: false);
      } else if (dir == 'CENTER') {
        _cmd('DIR_CENTER', haptic: false);
      } else if (dir == 'RIGHT') {
        _cmd('DIR_RIGHT', haptic: false);
      }
    } else {
      _cmd('SWING_OFF', haptic: false);
    }
  }

  // PIR sensors monitor
  Widget _buildPirPanel() {
    return _glassContainer(
      borderRadius: 16,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 14),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceAround,
        children: [
          const Icon(Icons.sensors, color: Colors.white70, size: 20),
          _buildPirIndicator('L', _pirL),
          _buildPirIndicator('C', _pirC),
          _buildPirIndicator('R', _pirR),
        ],
      ),
    );
  }

  Widget _buildPirIndicator(String label, bool active) {
    return Container(
      width: 24,
      height: 24,
      decoration: BoxDecoration(
        color: active
            ? _green.withOpacity(0.3)
            : Colors.white.withOpacity(0.04),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: active ? _green : Colors.white.withOpacity(0.12),
        ),
        boxShadow: active
            ? [BoxShadow(color: _green.withOpacity(0.35), blurRadius: 6)]
            : [],
      ),
      child: Center(
        child: Text(
          label,
          style: TextStyle(
            color: active ? Colors.white : Colors.white60.withOpacity(1),
            fontWeight: FontWeight.bold,
            fontSize: 12,
          ),
        ),
      ),
    );
  }

  // ── Bottom Sliders and Switches (Row layout) ──────────────────────────────
  Widget _buildSlidersAndSwitches() {
    return Row(
      children: [
        // Mist control
        Expanded(flex: 9, child: _buildMistControlSlider()),
        const SizedBox(width: 8),
        // Light control
        Expanded(flex: 5, child: _buildLightControlSwitch()),
        const SizedBox(width: 8),
        // Swing Dial toggle
        Expanded(flex: 4, child: Center(child: _buildSwingDialButton())),
      ],
    );
  }

  Widget _buildMistControlSlider() {
    final value = _localMist ?? _getMistSliderValue();
    return _glassContainer(
      borderRadius: 16,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Mist Control',
            style: TextStyle(
              color: Colors.white70,
              fontSize: 10,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 4),
          SliderTheme(
            data: SliderThemeData(
              trackHeight: 6,
              activeTrackColor: _cyan,
              inactiveTrackColor: Colors.white12,
              thumbColor: Colors.white,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
              overlayColor: _cyan.withOpacity(0.2),
              valueIndicatorColor: _cyan,
              activeTickMarkColor: Colors.transparent,
              inactiveTickMarkColor: Colors.transparent,
            ),
            child: Slider(
              value: value,
              min: 0,
              max: 2,
              divisions: 2,
              onChanged: (val) {
                HapticFeedback.selectionClick();
                setState(() {
                  _localMist = val;
                });
              },
              onChangeEnd: (val) {
                HapticFeedback.lightImpact();
                _setMistFromSlider(val);
                setState(() {
                  _localMist = null;
                });
              },
            ),
          ),
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 4),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  'OFF',
                  style: TextStyle(
                    color: Colors.white60,
                    fontSize: 8,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                Text(
                  'LOW',
                  style: TextStyle(
                    color: Colors.white60,
                    fontSize: 8,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                Text(
                  'ALL',
                  style: TextStyle(
                    color: Colors.white60,
                    fontSize: 8,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLightControlSwitch() {
    return _glassContainer(
      borderRadius: 16,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Light',
            style: TextStyle(
              color: Colors.white70,
              fontSize: 10,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 8),
          Center(
            child: GestureDetector(
              onTap: () {
                HapticFeedback.lightImpact();
                final wasOn = _lightOn;
                setState(() {
                  _lightCooldown = DateTime.now();
                  _lightOn = !wasOn;
                });
                _cmd(wasOn ? 'LIGHT_OFF' : 'LIGHT_ON', haptic: false);
              },
              child: Container(
                width: 52,
                height: 26,
                decoration: BoxDecoration(
                  color: _lightOn
                      ? _yellow.withOpacity(0.35)
                      : Colors.black.withOpacity(0.2),
                  borderRadius: BorderRadius.circular(13),
                  border: Border.all(
                    color: _lightOn ? _yellow.withOpacity(0.7) : Colors.white12,
                  ),
                ),
                child: Stack(
                  children: [
                    AnimatedPositioned(
                      duration: const Duration(milliseconds: 250),
                      left: _lightOn ? 28 : 2,
                      top: 2,
                      child: Container(
                        width: 20,
                        height: 20,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          gradient: RadialGradient(
                            colors: [Colors.white, Colors.grey[400]!],
                          ),
                          boxShadow: const [
                            BoxShadow(
                              color: Colors.black26,
                              blurRadius: 2,
                              offset: Offset(0, 1),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Center(
            child: Text(
              _lightOn ? 'ON' : 'OFF',
              style: TextStyle(
                color: _lightOn ? _yellow : Colors.white60,
                fontSize: 9,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSwingDialButton() {
    final active = _swingMode;
    return GestureDetector(
      onTap: () {
        HapticFeedback.lightImpact();
        final wasSwing = _swingMode;
        setState(() {
          _swingCooldown = DateTime.now();
          _swingMode = !wasSwing;
          _direction = !wasSwing ? 'SWING' : 'CENTER';
        });
        _cmd('SWING_TOGGLE', haptic: false);
      },
      child: Container(
        width: 68,
        height: 68,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: active
              ? _cyan.withOpacity(0.25)
              : Colors.white.withOpacity(0.06),
          border: Border.all(
            color: active ? _cyan : Colors.white.withOpacity(0.15),
            width: 1.5,
          ),
          boxShadow: active
              ? [BoxShadow(color: _cyan.withOpacity(0.35), blurRadius: 8)]
              : [],
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.toys, color: active ? _cyan : Colors.white, size: 20),
            const SizedBox(height: 3),
            const Text(
              'Swing',
              style: TextStyle(
                color: Colors.white,
                fontSize: 9,
                fontWeight: FontWeight.bold,
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ── Unpair button ─────────────────────────────────────────────────────────
  Widget _buildUnpairBtn() {
    return Center(
      child: TextButton.icon(
        onPressed: () => showDialog(
          context: context,
          builder: (ctx) => AlertDialog(
            backgroundColor: Colors.grey[900]?.withOpacity(0.95),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
            ),
            title: const Text(
              'Unpair Device?',
              style: TextStyle(color: Colors.white),
            ),
            content: Text(
              'This will disconnect your phone from Smart Fan.',
              style: TextStyle(color: Colors.white.withOpacity(0.8)),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(
                  'Cancel',
                  style: TextStyle(color: Colors.white.withOpacity(0.6)),
                ),
              ),
              TextButton(
                onPressed: () {
                  Navigator.pop(ctx);
                  _unpair();
                },
                child: const Text(
                  'Unpair',
                  style: TextStyle(color: Colors.redAccent),
                ),
              ),
            ],
          ),
        ),
        icon: const Icon(Icons.link_off, size: 14, color: Colors.white60),
        label: const Text(
          'Unpair Device',
          style: TextStyle(color: Colors.white60, fontSize: 11),
        ),
      ),
    );
  }
}

// ── CUSTOM PAINTERS ─────────────────────────────────────────────────────────

// Hexagon Shape Painter
class HexagonPainter extends CustomPainter {
  final Color fill;
  final Color stroke;
  final double strokeWidth;
  HexagonPainter({
    required this.fill,
    required this.stroke,
    this.strokeWidth = 1.0,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final paintFill = Paint()
      ..color = fill
      ..style = PaintingStyle.fill;
    final paintStroke = Paint()
      ..color = stroke
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;

    final path = Path();
    final w = size.width;
    final h = size.height;
    path.moveTo(w * 0.28, 0);
    path.lineTo(w * 0.72, 0);
    path.lineTo(w, h * 0.5);
    path.lineTo(w * 0.72, h);
    path.lineTo(w * 0.28, h);
    path.lineTo(0, h * 0.5);
    path.close();

    canvas.drawPath(path, paintFill);
    canvas.drawPath(path, paintStroke);
  }

  @override
  bool shouldRepaint(covariant HexagonPainter oldDelegate) {
    return oldDelegate.fill != fill || oldDelegate.stroke != stroke;
  }
}

// Speedometer Gauge Arc Painter
class SpeedGaugePainter extends CustomPainter {
  final double speedPct; // 0.0 to 1.0
  final double tempPct; // 0.0 to 1.0
  SpeedGaugePainter({required this.speedPct, required this.tempPct});

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = size.width / 2 - 12;

    final paintTrack = Paint()
      ..color = Colors.white.withOpacity(0.08)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 4
      ..strokeCap = StrokeCap.round;

    final paintActive = Paint()
      ..shader = const SweepGradient(
        colors: [Color(0xFFFFA726), Color(0xFFFF6D00)],
        startAngle: 3 * pi / 4,
        endAngle: 9 * pi / 4,
      ).createShader(Rect.fromCircle(center: center, radius: radius))
      ..style = PaintingStyle.stroke
      ..strokeWidth = 6
      ..strokeCap = StrokeCap.round;

    // Start angle: 135 deg (3 * pi / 4), Sweep angle: 270 deg (3 * pi / 2)
    const startAngle = 3 * pi / 4;
    const sweepAngle = 3 * pi / 2;

    canvas.drawArc(
      Rect.fromCircle(center: center, radius: radius),
      startAngle,
      sweepAngle,
      false,
      paintTrack,
    );

    if (speedPct > 0) {
      canvas.drawArc(
        Rect.fromCircle(center: center, radius: radius),
        startAngle,
        sweepAngle * speedPct,
        false,
        paintActive,
      );
    }

    // Ticks
    final tickPaint = Paint()
      ..color = Colors.white.withOpacity(0.2)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2;

    const totalTicks = 40;
    for (int i = 0; i <= totalTicks; i++) {
      final angle = startAngle + (sweepAngle * (i / totalTicks));
      final innerRadius = radius - 8;
      final outerRadius = radius - (i % 5 == 0 ? 14 : 10);

      final startOffset = Offset(
        center.dx + innerRadius * cos(angle),
        center.dy + innerRadius * sin(angle),
      );
      final endOffset = Offset(
        center.dx + outerRadius * cos(angle),
        center.dy + outerRadius * sin(angle),
      );

      canvas.drawLine(startOffset, endOffset, tickPaint);
    }
  }

  @override
  bool shouldRepaint(covariant SpeedGaugePainter oldDelegate) {
    return oldDelegate.speedPct != speedPct || oldDelegate.tempPct != tempPct;
  }
}

// ── CUSTOM ROTATING FAN SYMBOL ──────────────────────────────────────────────
class RotatingFanSymbol extends StatelessWidget {
  final double size;
  final Color color;

  const RotatingFanSymbol({super.key, required this.size, required this.color});

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: Size(size, size),
      painter: FanIconPainter(color: color),
    );
  }
}

class FanIconPainter extends CustomPainter {
  final Color color;
  FanIconPainter({required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;

    final center = Offset(size.width / 2, size.height / 2);
    final radius = size.width / 2;

    // Draw center hub circle
    canvas.drawCircle(center, radius * 0.18, paint);

    // Draw 3 blades
    for (int i = 0; i < 3; i++) {
      final double angle = i * 2 * pi / 3;
      canvas.save();
      canvas.translate(center.dx, center.dy);
      canvas.rotate(angle);

      final path = Path();
      // Draw a single curved aerodynamic blade
      path.moveTo(0, -radius * 0.1);
      path.cubicTo(
        radius * 0.35,
        -radius * 0.22,
        radius * 0.8,
        -radius * 0.35,
        radius * 0.9,
        0,
      );
      path.cubicTo(
        radius * 0.75,
        radius * 0.35,
        radius * 0.3,
        radius * 0.2,
        0,
        radius * 0.1,
      );
      path.close();

      canvas.drawPath(path, paint);
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(covariant FanIconPainter oldDelegate) =>
      oldDelegate.color != color;
}
