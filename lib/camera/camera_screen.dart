import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:ar_flutter_plugin_2/ar_flutter_plugin.dart';
import 'package:ar_flutter_plugin_2/datatypes/config_planedetection.dart';
import 'package:ar_flutter_plugin_2/managers/ar_anchor_manager.dart';
import 'package:ar_flutter_plugin_2/managers/ar_location_manager.dart';
import 'package:ar_flutter_plugin_2/managers/ar_object_manager.dart';
import 'package:ar_flutter_plugin_2/managers/ar_session_manager.dart';
import 'package:firebase_ai/firebase_ai.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_thinking_orbs/flutter_thinking_orbs.dart';

import '../ai/gemini.dart';
import '../ai/persona.dart';
import '../auth/auth.dart';
import '../conversation/conversation.dart';
import '../conversation/conversation_panel.dart';
import '../storage/object_store.dart';
import '../ui/orb.dart';
import '../ui/splash.dart';
import '../ui/theme.dart';
import '../vision/cutout.dart';
import '../voice/voice.dart';
import 'meet_screen.dart';
import 'object_stage.dart';

enum _Phase { ready, live, identifying, talking }

/// The space above the conversation panel the object hovers in.
const _hoverBand = (0.08, 0.56);

/// After sign-in: the live camera until you scan; then the camera shuts off,
/// the frame freezes and the object lifts out of it to talk.
class CameraScreen extends StatefulWidget {
  const CameraScreen({super.key});

  @override
  State<CameraScreen> createState() => _CameraScreenState();
}

class _CameraScreenState extends State<CameraScreen> with WidgetsBindingObserver {
  ARSessionManager? _session;
  final _voice = Voice();
  final _store = ObjectStore();
  List<SavedObject> _saved = const [];
  String? _activeSavedId;
  _Phase _phase = _Phase.ready;
  bool _cameraReady = false;
  String? _error;

  /// The frozen frame (screen resolution, capped) once a scan starts.
  Uint8List? _frame;
  Cutout? _cutout;

  /// Whether the frozen frame is bright under the reticle, so the searching
  /// orb draws in dark ink instead of vanishing into a white scene.
  bool _brightScene = false;
  Conversation? _conversation;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_refreshSaved(syncCloud: true));
  }

  Future<void> _refreshSaved({bool syncCloud = false}) async {
    final items = await _store.loadAll();
    if (mounted) setState(() => _saved = items);
    if (syncCloud) {
      final synced = await _store.syncFromCloud();
      if (mounted) setState(() => _saved = synced);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _conversation?.dispose();
    _voice.dispose();
    _releaseSession(_session);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _voice.stop();
  }

  /// On Android, removing the ARView already runs the plugin's native dispose;
  /// calling it as well destroys Filament's engine twice and segfaults.
  Future<void> _releaseSession(ARSessionManager? session) async {
    if (session == null || defaultTargetPlatform == TargetPlatform.android) return;
    await session.dispose();
  }

  void _onARViewCreated(
    ARSessionManager session,
    ARObjectManager objects,
    ARAnchorManager anchors,
    ARLocationManager location,
  ) {
    // The AR view is only the live viewfinder now: no planes, no taps.
    session.onInitialize(showAnimatedGuide: false, showPlanes: false, showFeaturePoints: false, handleTaps: false);
    objects.onInitialize();
    session.onError = (e) => debugPrint('AR error: $e');
    _session = session;
    if (mounted && !_cameraReady) setState(() => _cameraReady = true);
  }

  void _openCamera() {
    HapticFeedback.selectionClick();
    setState(() {
      _cameraReady = false;
      _error = null;
      _phase = _Phase.live;
    });
  }

  Future<void> _scan() async {
    final session = _session;
    if (session == null || _phase != _Phase.live) return;
    HapticFeedback.mediumImpact();

    final Uint8List full, small, chatPhoto;
    try {
      (full, small, chatPhoto) = await _captureFrame(session);
    } catch (e) {
      debugPrint('Capture failed: $e');
      setState(() => _error = 'Couldn’t grab the frame. Try again.');
      return;
    }

    // Freeze on the captured frame and shut the camera off: everything from
    // here works on the still, so there is no reason to keep ARKit running.
    _session = null;
    await _releaseSession(session);
    var bright = false;
    try {
      bright = await isBrightCentre(chatPhoto);
    } catch (e) {
      debugPrint('Could not measure frame brightness: $e');
    }
    if (!mounted) return;
    setState(() {
      _brightScene = bright;
      _frame = full;
      _phase = _Phase.identifying;
      _error = null;
    });

    try {
      final persona = await identifyObject(small, mimeType: 'image/png');
      _voice.persona = persona;
      final savedId = ObjectStore.newId();
      final chat = PersonaChat(persona, photo: chatPhoto, mimeType: 'image/png');
      late final Conversation conversation;
      conversation = Conversation(
        persona,
        _voice,
        reply: chat.reply,
        onPersonaChanged: (updated) {
          _voice.persona = updated;
          chat.updatePersona(updated);
        },
        onSavedStateChanged: () {
          unawaited(_store.updateMeta(savedId, conversation.persona, conversation.messages).then((_) => _refreshSaved()));
        },
      );
      // Start synthesizing the greeting while the cutout is being made.
      conversation.speakGreeting();
      final cutout = await cutOut(full, persona.box);
      if (!mounted) {
        conversation.dispose();
        return;
      }
      unawaited(
        _store
            .save(SavedObject(
              id: savedId,
              persona: persona,
              cutout: cutout,
              frame: full,
              chatPhoto: chatPhoto,
              turns: [SavedTurn(fromUser: false, text: displayText(persona.greeting))],
              updatedAt: DateTime.now(),
            ))
            .then((_) => _refreshSaved()),
      );
      HapticFeedback.lightImpact();
      setState(() {
        _activeSavedId = savedId;
        _cutout = cutout;
        _conversation = conversation;
        _phase = _Phase.talking;
      });
    } catch (e) {
      debugPrint('Scan failed: $e');
      await _voice.stop();
      if (mounted) {
        setState(() {
          _frame = null;
          _cameraReady = false;
          _phase = _Phase.live;
          _error = _describe(e);
        });
      }
    }
  }

  /// The AR frame at up to 1280 px (cutout), 768 px (identification) and
  /// 256 px (kept in the chat history so every turn uploads quickly).
  static Future<(Uint8List, Uint8List, Uint8List)> _captureFrame(ARSessionManager session) async {
    final shot = await session.snapshot();
    if (shot is! MemoryImage) throw StateError('Snapshot was not in memory');
    final [full, small, chatPhoto] = await Future.wait([
      _resized(shot.bytes, 1280),
      _resized(shot.bytes, 768),
      _resized(shot.bytes, 256),
    ]);
    return (full, small, chatPhoto);
  }

  static Future<Uint8List> _resized(Uint8List bytes, int longSide) async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    final descriptor = await ui.ImageDescriptor.encoded(buffer);
    final scale = math.min(1.0, longSide / math.max(descriptor.width, descriptor.height));
    final codec = await descriptor.instantiateCodec(
      targetWidth: (descriptor.width * scale).round(),
      targetHeight: (descriptor.height * scale).round(),
    );
    final image = (await codec.getNextFrame()).image;
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    codec.dispose();
    descriptor.dispose();
    buffer.dispose();
    if (png == null) throw StateError('Could not encode the frame');
    return png.buffer.asUint8List();
  }

  static String _describe(Object e) => switch (e) {
        NotIdentifiedException() => 'Couldn’t quite make that out. Fill the frame with one object and try again.',
        PersonaFormatException() => 'That one went quiet on me. Try scanning it again.',
        FirebaseAIException(:final message) when message.contains('PERMISSION_DENIED') =>
          'The AI service refused the request. Check Firebase AI Logic and App Check for this app.',
        FirebaseAIException(:final message) when message.contains('Quota exceeded') || message.contains('overloaded') =>
          'Gemini is busy or rate-limited on the free tier. Wait a moment and try again.',
        FirebaseAIException() => 'The AI service is having trouble right now. Try again in a moment.',
        _ => 'Something went wrong. Check your connection and try again.',
      };

  Future<void> _openSaved(SavedObject item) async {
    HapticFeedback.selectionClick();
    await _voice.stop();
    _voice.persona = item.persona;
    final prior = item.turns.map((t) => (fromUser: t.fromUser, text: t.text)).toList();
    final chat = PersonaChat(
      item.persona,
      photo: item.chatPhoto,
      mimeType: 'image/png',
      priorMessages: prior,
    );
    late final Conversation conversation;
    conversation = Conversation(
      item.persona,
      _voice,
      reply: chat.reply,
      initialMessages: item.turns.map((t) => Message(fromUser: t.fromUser, text: t.text)).toList(),
      onPersonaChanged: (updated) {
        _voice.persona = updated;
        chat.updatePersona(updated);
      },
      onSavedStateChanged: () {
        unawaited(_store.updateMeta(item.id, conversation.persona, conversation.messages).then((_) => _refreshSaved()));
      },
    );
    if (!mounted) {
      conversation.dispose();
      return;
    }
    setState(() {
      _activeSavedId = item.id;
      _frame = item.frame;
      _cutout = item.cutout;
      _conversation = conversation;
      _error = null;
      _phase = _Phase.talking;
    });
  }

  Future<void> _deleteSaved(SavedObject item) async {
    await _store.delete(item.id);
    if (_activeSavedId == item.id) _activeSavedId = null;
    await _refreshSaved();
  }

  Future<void> _openMeetPicker() async {
    if (_saved.length < 2) return;
    HapticFeedback.selectionClick();
    final picked = await showModalBottomSheet<(SavedObject, SavedObject)>(
      context: context,
      backgroundColor: Palette.ink,
      showDragHandle: true,
      builder: (sheetContext) => _MeetPickerSheet(objects: _saved),
    );
    if (picked == null || !mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute<void>(builder: (_) => MeetScreen(first: picked.$1, second: picked.$2)),
    );
  }

  Future<void> _goHome() async {
    HapticFeedback.selectionClick();
    await _voice.stop();
    final old = _conversation;
    final session = _session;
    _session = null;
    await _releaseSession(session);
    if (!mounted) return;
    setState(() {
      _conversation = null;
      _cutout = null;
      _frame = null;
      _activeSavedId = null;
      _cameraReady = false;
      _phase = _Phase.ready;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => old?.dispose());
    unawaited(_refreshSaved());
  }

  Future<void> _newScan() async {
    HapticFeedback.selectionClick();
    await _voice.stop();
    final old = _conversation;
    if (!mounted) return;
    setState(() {
      _conversation = null;
      _cutout = null;
      _frame = null;
      _activeSavedId = null;
      _cameraReady = false;
      _phase = _Phase.live;
    });
    // The panel still listens until this frame rebuilds without it.
    WidgetsBinding.instance.addPostFrameCallback((_) => old?.dispose());
  }

  Future<void> _signOut() async {
    await _newScan();
    await Auth.signOut();
  }

  @override
  Widget build(BuildContext context) {
    final frame = _frame, cutout = _cutout, conversation = _conversation;
    return Scaffold(
      backgroundColor: Colors.black,
      resizeToAvoidBottomInset: false,
      body: Stack(
        fit: StackFit.expand,
        children: [
          if (_phase == _Phase.ready)
            _ReadyHome(
              saved: _saved,
              onStart: _openCamera,
              onOpenSaved: _openSaved,
              onDeleteSaved: _deleteSaved,
              onMeet: _saved.length >= 2 ? _openMeetPicker : null,
            )
          else if (_phase == _Phase.live)
            ARView(
              onARViewCreated: _onARViewCreated,
              planeDetectionConfig: PlaneDetectionConfig.none,
              permissionPromptDescription: 'Object Talk needs the camera to see the objects you want to talk to.',
              permissionPromptButtonText: 'Allow camera',
            )
          else if (frame != null && cutout != null)
            ObjectStage(frame: frame, cutout: cutout, level: () => _voice.level, hoverBand: _hoverBand)
          else if (frame != null)
            Image.memory(frame, fit: BoxFit.cover, gaplessPlayback: true),
          if (_phase == _Phase.live || _phase == _Phase.identifying) ...[
            IgnorePointer(child: _Reticle(identifying: _phase == _Phase.identifying, brightScene: _brightScene)),
            Positioned(
              left: 24,
              right: 24,
              bottom: 0,
              child: SafeArea(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _Caption(
                      text: _error ??
                          (_phase == _Phase.identifying
                              ? 'Looking closely…'
                              : (!_cameraReady ? 'Starting camera…' : 'Point at one thing. Tap to wake it up.')),
                      warn: _error != null,
                    ),
                    const SizedBox(height: 22),
                    _Shutter(busy: _phase == _Phase.identifying || !_cameraReady, onPressed: _scan),
                    const SizedBox(height: 18),
                  ],
                ),
              ),
            ),
          ],
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (_phase == _Phase.talking) ...[
                    _ChromeButton(label: 'Scan again', onTap: _newScan),
                    const SizedBox(width: 8),
                    _ChromeButton(label: 'Saved', icon: Icons.collections_bookmark_rounded, onTap: _goHome),
                  ] else if (_phase == _Phase.live && _saved.isNotEmpty)
                    _ChromeButton(label: 'Saved', icon: Icons.collections_bookmark_rounded, onTap: _goHome),
                  const Spacer(),
                  _AccountButton(onSignOut: _signOut),
                ],
              ),
            ),
          ),
          if (conversation != null)
            ConversationPanel(
              conversation: conversation,
              speaking: _voice.speaking,
              voiceProblem: _voice.problem,
              topFraction: _hoverBand.$2,
              avatar: cutout,
            ),
        ],
      ),
    );
  }
}

/// Rounded corner brackets framing the scan area. They breathe slowly while
/// waiting and close in, holding a searching orb, while identifying.
class _Reticle extends StatefulWidget {
  const _Reticle({required this.identifying, required this.brightScene});
  final bool identifying;
  final bool brightScene;

  @override
  State<_Reticle> createState() => _ReticleState();
}

class _ReticleState extends State<_Reticle> with SingleTickerProviderStateMixin {
  late final _breath = AnimationController(vsync: this, duration: const Duration(milliseconds: 2600))
    ..repeat(reverse: true);

  @override
  void dispose() {
    _breath.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final side = math.min(MediaQuery.sizeOf(context).width * 0.68, 300.0);
    final still = MediaQuery.disableAnimationsOf(context);
    return Center(
      child: TweenAnimationBuilder<double>(
        tween: Tween(end: widget.identifying ? 0.84 : 1),
        duration: const Duration(milliseconds: 420),
        curve: Curves.easeInOutCubic,
        builder: (context, closing, _) => AnimatedBuilder(
          animation: _breath,
          builder: (context, _) {
            final breathe =
                widget.identifying || still ? 1.0 : 1 - 0.025 * Curves.easeInOut.transform(_breath.value);
            final s = side * closing * breathe;
            return CustomPaint(
              size: Size.square(s),
              painter: _BracketPainter(),
              child: SizedBox.square(
                dimension: s,
                child: widget.identifying
                    ? Center(
                        child: ThinkingOrb(
                          state: OrbState.searching,
                          size: 72,
                          theme: widget.brightScene ? OrbTheme.light : OrbTheme.dark,
                          semanticLabel: 'Identifying object',
                        ),
                      )
                    : null,
              ),
            );
          },
        ),
      ),
    );
  }
}

class _BracketPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Palette.bone.withValues(alpha: 0.92)
      ..strokeWidth = 3.5
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    final arm = size.width * 0.16;
    const r = 14.0;
    final w = size.width, h = size.height;
    final corners = [
      for (final (x, y, dx, dy) in [(0.0, 0.0, 1.0, 1.0), (w, 0.0, -1.0, 1.0), (0.0, h, 1.0, -1.0), (w, h, -1.0, -1.0)])
        Path()
          ..moveTo(x, y + dy * arm)
          ..lineTo(x, y + dy * r)
          ..quadraticBezierTo(x, y, x + dx * r, y)
          ..lineTo(x + dx * arm, y),
    ];
    // An ink keyline under the bone stroke keeps the corners on a bright
    // scene; on a dark one it disappears into the picture.
    for (final c in corners) {
      canvas.drawPath(c, _keyline(paint.strokeWidth));
    }
    for (final c in corners) {
      canvas.drawPath(c, paint);
    }
  }

  @override
  bool shouldRepaint(_BracketPainter old) => false;
}

class _Caption extends StatelessWidget {
  const _Caption({required this.text, required this.warn});
  final String text;
  final bool warn;

  @override
  Widget build(BuildContext context) {
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 220),
      child: DecoratedBox(
        key: ValueKey(text),
        decoration: BoxDecoration(color: Palette.ink.withValues(alpha: 0.8), borderRadius: BorderRadius.circular(14)),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: Text(
            text,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 15, height: 1.35, color: warn ? Palette.warn : Palette.bone),
          ),
        ),
      ),
    );
  }
}

/// Ink edge drawn under bone chrome over the camera image: tight (1.5 px each
/// side), no blur, so it reads as an edge rather than a glow.
const _keylineInk = Color(0x5C14110F);

Paint _keyline(double strokeWidth) => Paint()
  ..color = _keylineInk
  ..strokeWidth = strokeWidth + 3
  ..strokeCap = StrokeCap.round
  ..style = PaintingStyle.stroke;

/// Camera-style shutter. While busy the ring turns into a travelling arc.
class _Shutter extends StatefulWidget {
  const _Shutter({required this.busy, required this.onPressed});
  final bool busy;
  final VoidCallback onPressed;

  @override
  State<_Shutter> createState() => _ShutterState();
}

class _ShutterState extends State<_Shutter> with SingleTickerProviderStateMixin {
  late final _spin = AnimationController(vsync: this, duration: const Duration(milliseconds: 1100));
  bool _pressed = false;

  @override
  void didUpdateWidget(_Shutter old) {
    super.didUpdateWidget(old);
    widget.busy ? _spin.repeat() : _spin.stop();
  }

  @override
  void dispose() {
    _spin.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: widget.busy ? 'Identifying object' : 'Scan object',
      child: GestureDetector(
        onTapDown: (_) => setState(() => _pressed = true),
        onTapCancel: () => setState(() => _pressed = false),
        onTapUp: (_) => setState(() => _pressed = false),
        onTap: widget.busy ? null : widget.onPressed,
        child: AnimatedBuilder(
          animation: _spin,
          builder: (context, _) => CustomPaint(
            size: const Size.square(78),
            painter: _ShutterPainter(busy: widget.busy, turn: _spin.value, pressed: _pressed),
          ),
        ),
      ),
    );
  }
}

class _ShutterPainter extends CustomPainter {
  _ShutterPainter({required this.busy, required this.turn, required this.pressed});
  final bool busy;
  final double turn;
  final bool pressed;

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final ring = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 4
      ..strokeCap = StrokeCap.round;
    final rect = Rect.fromCircle(center: c, radius: size.width / 2 - 2);
    // Keylines first (see _keyline), so the ring and disc read on a bright scene.
    canvas.drawCircle(c, size.width / 2 - 2, _keyline(ring.strokeWidth));
    if (busy) {
      canvas.drawCircle(c, size.width / 2 - 2, ring..color = Palette.bone.withValues(alpha: 0.25));
      canvas.drawArc(rect, turn * 2 * math.pi, math.pi * 0.6, false, ring..color = Palette.bone);
    } else {
      canvas.drawCircle(c, size.width / 2 - 2, ring..color = Palette.bone);
    }
    // The inner disc dips when pressed and shrinks to a dot while busy.
    final inner = busy ? 10.0 : (pressed ? size.width / 2 - 12 : size.width / 2 - 9);
    canvas.drawCircle(c, inner + 1.5, Paint()..color = _keylineInk);
    canvas.drawCircle(c, inner, Paint()..color = Palette.bone);
  }

  @override
  bool shouldRepaint(_ShutterPainter old) => old.busy != busy || old.turn != turn || old.pressed != pressed;
}

/// Small solid control over the photo.
class _ChromeButton extends StatelessWidget {
  const _ChromeButton({
    required this.label,
    required this.onTap,
    this.icon = Icons.center_focus_strong_rounded,
  });
  final String label;
  final VoidCallback onTap;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Palette.ink.withValues(alpha: 0.82),
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        child: SizedBox(
          height: 42,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 16, 0),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 18, color: Palette.bone),
                const SizedBox(width: 8),
                Text(label, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: Palette.bone)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Profile photo (or a plain mark) opening a small account sheet.
class _AccountButton extends StatelessWidget {
  const _AccountButton({required this.onSignOut});
  final Future<void> Function() onSignOut;

  @override
  Widget build(BuildContext context) {
    final user = FirebaseAuth.instance.currentUser;
    final photo = user?.photoURL;
    return Semantics(
      button: true,
      label: 'Account',
      child: GestureDetector(
        onTap: () => _showSheet(context, user),
        child: Container(
          width: 42,
          height: 42,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: Palette.ink.withValues(alpha: 0.82),
            image: photo == null ? null : DecorationImage(image: NetworkImage(photo), fit: BoxFit.cover),
          ),
          child: photo == null ? const Icon(Icons.person_rounded, color: Palette.bone, size: 22) : null,
        ),
      ),
    );
  }

  void _showSheet(BuildContext context, User? user) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Palette.ink,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(user?.displayName ?? 'Signed in',
                  style: const TextStyle(fontFamily: voiceFont, fontSize: 28, color: Palette.bone)),
              if (user?.email != null) ...[
                const SizedBox(height: 4),
                Text(user!.email!, style: const TextStyle(fontSize: 15, color: Palette.muted)),
              ],
              const SizedBox(height: 24),
              SizedBox(
                width: double.infinity,
                height: 52,
                child: TextButton(
                  style: TextButton.styleFrom(
                    backgroundColor: Palette.inkRaised,
                    foregroundColor: Palette.bone,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                  ),
                  onPressed: () {
                    Navigator.pop(sheetContext);
                    onSignOut();
                  },
                  child: const Text('Sign out', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Fast, lightweight home screen shown on launch so the app opens immediately
/// without blocking on ARCore/camera initialization until the user taps Scan.
/// Also displays previously scanned objects ("Remember objects") and a button
/// to let two saved objects meet and talk to each other.
class _ReadyHome extends StatelessWidget {
  const _ReadyHome({
    required this.saved,
    required this.onStart,
    required this.onOpenSaved,
    required this.onDeleteSaved,
    required this.onMeet,
  });

  final List<SavedObject> saved;
  final VoidCallback onStart;
  final void Function(SavedObject) onOpenSaved;
  final void Function(SavedObject) onDeleteSaved;
  final VoidCallback? onMeet;

  @override
  Widget build(BuildContext context) {
    final user = FirebaseAuth.instance.currentUser;
    final firstName = user?.displayName?.trim().split(' ').firstOrNull;
    return ColoredBox(
      color: Palette.ink,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 54, 24, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (saved.isEmpty)
                Expanded(
                  child: Center(
                    child: CustomPaint(
                      size: const Size.square(170),
                      painter: OrbPainter(color: splashOrbColor, look: const Offset(0.2, -0.15)),
                    ),
                  ),
                )
              else ...[
                Text(
                  firstName != null && firstName.isNotEmpty ? 'Welcome back, $firstName' : 'Your Objects',
                  style: const TextStyle(fontFamily: voiceFont, fontSize: 34, height: 1.12, color: Palette.bone),
                ),
                const SizedBox(height: 6),
                const Text(
                  'Tap any object to pick up where you left off, or hold to remove.',
                  style: TextStyle(fontSize: 14, color: Palette.muted),
                ),
                const SizedBox(height: 16),
                Expanded(
                  child: GridView.builder(
                    itemCount: saved.length,
                    gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: 2,
                      mainAxisSpacing: 12,
                      crossAxisSpacing: 12,
                      childAspectRatio: 0.92,
                    ),
                    itemBuilder: (context, i) {
                      final item = saved[i];
                      final accent = Palette.accent(item.persona.category);
                      return Material(
                        color: Palette.inkRaised,
                        borderRadius: BorderRadius.circular(18),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(18),
                          onTap: () => onOpenSaved(item),
                          onLongPress: () => _confirmDelete(context, item),
                          child: Padding(
                            padding: const EdgeInsets.all(12),
                            child: Column(
                              children: [
                                Expanded(
                                  child: item.cutout.masked
                                      ? Image.memory(item.cutout.png, fit: BoxFit.contain, gaplessPlayback: true)
                                      : ClipRRect(
                                          borderRadius: BorderRadius.circular(12),
                                          child: Image.memory(item.cutout.png, fit: BoxFit.cover, gaplessPlayback: true),
                                        ),
                                ),
                                const SizedBox(height: 8),
                                Text(
                                  item.persona.characterName,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontFamily: voiceFont, fontSize: 19, color: Palette.bone),
                                ),
                                Text(
                                  item.persona.identifiedAs,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 12, color: accent),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
                const SizedBox(height: 14),
              ],
              if (saved.isEmpty) ...[
                Text(
                  firstName != null && firstName.isNotEmpty ? 'Ready, $firstName?' : 'Ready to wake\nsomething up?',
                  style: const TextStyle(fontFamily: voiceFont, fontSize: 38, height: 1.12, color: Palette.bone),
                ),
                const SizedBox(height: 12),
                const Text(
                  'Open the camera, point at any everyday object, and tap the shutter to hear it speak.',
                  style: TextStyle(fontSize: 16, height: 1.45, color: Palette.muted),
                ),
                const SizedBox(height: 28),
              ],
              if (onMeet != null) ...[
                SizedBox(
                  width: double.infinity,
                  height: 52,
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Palette.bone,
                      side: const BorderSide(color: Palette.inkLine),
                      backgroundColor: Palette.inkRaised,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                    ),
                    onPressed: onMeet,
                    icon: const Icon(Icons.forum_rounded, size: 20),
                    label: const Text(
                      'Let two objects meet',
                      style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
              ],
              SizedBox(
                width: double.infinity,
                height: 56,
                child: TextButton.icon(
                  style: TextButton.styleFrom(
                    backgroundColor: Palette.bone,
                    foregroundColor: Palette.ink,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                  ),
                  onPressed: onStart,
                  icon: const Icon(Icons.camera_alt_rounded, size: 22),
                  label: const Text(
                    'Scan an object',
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _confirmDelete(BuildContext context, SavedObject item) {
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: Palette.inkRaised,
        title: Text('Forget ${item.persona.characterName}?', style: const TextStyle(color: Palette.bone)),
        content: Text(
          'This removes ${item.persona.characterName} and your past chat from this device.',
          style: const TextStyle(color: Palette.muted),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('Cancel')),
          TextButton(
            onPressed: () {
              Navigator.pop(dialogContext);
              onDeleteSaved(item);
            },
            child: const Text('Remove', style: TextStyle(color: Palette.warn)),
          ),
        ],
      ),
    );
  }
}

class _MeetPickerSheet extends StatefulWidget {
  const _MeetPickerSheet({required this.objects});
  final List<SavedObject> objects;

  @override
  State<_MeetPickerSheet> createState() => _MeetPickerSheetState();
}

class _MeetPickerSheetState extends State<_MeetPickerSheet> {
  final _selected = <SavedObject>[];

  void _toggle(SavedObject obj) {
    HapticFeedback.selectionClick();
    setState(() {
      if (_selected.contains(obj)) {
        _selected.remove(obj);
      } else if (_selected.length < 2) {
        _selected.add(obj);
      } else {
        _selected[1] = obj;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Pick two objects to meet',
              style: TextStyle(fontFamily: voiceFont, fontSize: 26, color: Palette.bone),
            ),
            const SizedBox(height: 4),
            const Text(
              'They’ll hover side-by-side and talk to each other in their own voices.',
              style: TextStyle(fontSize: 14, color: Palette.muted),
            ),
            const SizedBox(height: 14),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 260),
              child: ListView.separated(
                shrinkWrap: true,
                itemCount: widget.objects.length,
                separatorBuilder: (_, _) => const SizedBox(height: 8),
                itemBuilder: (context, i) {
                  final obj = widget.objects[i];
                  final picked = _selected.contains(obj);
                  final accent = Palette.accent(obj.persona.category);
                  return Material(
                    color: picked ? Color.alphaBlend(accent.withValues(alpha: 0.22), Palette.inkRaised) : Palette.inkRaised,
                    borderRadius: BorderRadius.circular(14),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(14),
                      onTap: () => _toggle(obj),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        child: Row(
                          children: [
                            SizedBox.square(
                              dimension: 38,
                              child: obj.cutout.masked
                                  ? Image.memory(obj.cutout.png, fit: BoxFit.contain)
                                  : ClipOval(child: Image.memory(obj.cutout.png, fit: BoxFit.cover)),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    obj.persona.characterName,
                                    style: const TextStyle(fontFamily: voiceFont, fontSize: 19, color: Palette.bone),
                                  ),
                                  Text(
                                    '${obj.persona.identifiedAs} · ${obj.persona.voiceName}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 12, color: accent),
                                  ),
                                ],
                              ),
                            ),
                            Icon(
                              picked ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                              color: picked ? accent : Palette.muted,
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
            const SizedBox(height: 16),
            SizedBox(
              width: double.infinity,
              height: 52,
              child: TextButton(
                style: TextButton.styleFrom(
                  backgroundColor: _selected.length == 2 ? Palette.bone : Palette.inkLine,
                  foregroundColor: _selected.length == 2 ? Palette.ink : Palette.muted,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                ),
                onPressed: _selected.length == 2 ? () => Navigator.pop(context, (_selected[0], _selected[1])) : null,
                child: Text(
                  _selected.length == 2
                      ? 'Start ${_selected[0].persona.characterName} & ${_selected[1].persona.characterName}'
                      : 'Select ${2 - _selected.length} more',
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
