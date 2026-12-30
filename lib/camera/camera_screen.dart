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
import '../storage/meeting_store.dart';
import '../storage/object_store.dart';
import '../ui/theme.dart';
import '../ui/voice_studio_sheet.dart';
import '../video/video_exporter.dart';
import '../vision/cutout.dart';
import '../voice/voice.dart';
import 'meet_screen.dart';
import 'object_stage.dart';
import 'ready_home.dart';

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
  final _meetingStore = MeetingStore();
  List<SavedObject> _saved = const [];
  List<SavedMeeting> _meetings = const [];
  String? _activeSavedId;
  SpeakStyle _speakStyle = SpeakStyle.ghanaPidgin;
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
  final _soloClips = <RecordedTurnClip>[];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _voice.onClipPlayed = (pcm, sampleRate, envelope) {
      final conv = _conversation;
      if (conv == null) return;
      final latest = conv.messages.where((m) => !m.fromUser && m.text.trim().isNotEmpty).lastOrNull;
      if (latest == null) return;
      _soloClips.add(RecordedTurnClip(
        speakerIndex: 0,
        text: latest.text,
        pcm: pcm,
        sampleRate: sampleRate,
        envelope: envelope,
      ));
      if (_soloClips.length > 16) _soloClips.removeAt(0);
    };
    unawaited(_refreshSaved(syncCloud: true));
  }

  Future<void> _refreshSaved({bool syncCloud = false}) async {
    final [items, meetings] = await Future.wait([
      _store.loadAll(includePhotos: false),
      _meetingStore.loadAll(),
    ]);
    if (mounted) {
      setState(() {
        _saved = items as List<SavedObject>;
        _meetings = meetings as List<SavedMeeting>;
      });
    }
    if (syncCloud) {
      final synced = await _store.syncFromCloud(includePhotos: false);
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
    // Allow an object to finish speaking if you glance away from the app;
    // incoming phone calls still pause immediately via AudioSession.
    if (state == AppLifecycleState.detached) {
      _voice.stop();
    }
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
      final persona = await identifyObject(small, mimeType: 'image/png', speakStyle: _speakStyle);
      await _voice.stop();
      _voice.persona = persona;
      final savedId = ObjectStore.newId();
      final chat = PersonaChat(persona, photo: chatPhoto, mimeType: 'image/png');
      late final Conversation conversation;
      conversation = Conversation(
        persona,
        _voice,
        reply: chat.reply,
        singleCallSpeech: true,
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
        _soloClips.clear();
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

  /// The AR frame at up to 960 px (cutout — ML Kit internally scales to 512px),
  /// 768 px (identification) and 256 px (kept in chat history for fast turns).
  static Future<(Uint8List, Uint8List, Uint8List)> _captureFrame(ARSessionManager session) async {
    final shot = await session.snapshot();
    if (shot is! MemoryImage) throw StateError('Snapshot was not in memory');
    final [full, small, chatPhoto] = await Future.wait([
      _resized(shot.bytes, 960),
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

  Future<void> _openSaved(SavedObject rawItem) async {
    HapticFeedback.selectionClick();
    await _voice.stop();
    final item = await _store.hydrate(rawItem);
    if (!mounted) return;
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
      singleCallSpeech: true,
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
      _soloClips.clear();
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

  Future<void> _updateSavedPersona(SavedObject item, Persona updated) async {
    final msgs = item.turns.map((t) => Message(fromUser: t.fromUser, text: t.text)).toList();
    await _store.updateMeta(item.id, updated, msgs);
    await _refreshSaved();
  }

  Future<void> _openVoiceStudio(SavedObject item) async {
    await _voice.stop();
    if (!mounted) return;
    await showVoiceStudioSheet(
      context,
      persona: item.persona,
      cutout: item.cutout,
      voice: _voice,
      onSave: (updated) => unawaited(_updateSavedPersona(item, updated)),
    );
  }

  Future<void> _openActiveVoiceStudio() async {
    final conv = _conversation;
    if (conv == null) return;
    await _voice.stop();
    if (!mounted) return;
    await showVoiceStudioSheet(
      context,
      persona: conv.persona,
      cutout: _cutout,
      voice: _voice,
      onSave: conv.updatePersona,
    );
  }

  Future<void> _exportSoloVideo() async {
    final conv = _conversation;
    final cutout = _cutout;
    if (conv == null || cutout == null) return;
    if (_soloClips.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('Let the object speak a cloud voice line first to export a video!'),
      ));
      return;
    }
    await _voice.stop();
    if (!mounted) return;
    showVideoExportDialog(context);
    ({String path, bool gallerySaved})? exported;
    try {
      exported = await exportGroupVideo(
        personas: [conv.persona],
        cutouts: [cutout],
        clips: List<RecordedTurnClip>.of(_soloClips),
        vibeLabel: '${conv.persona.identifiedAs} · ${conv.persona.speakStyle.label}',
      );
    } catch (e) {
      debugPrint('Solo video export failed: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Video export failed: $e')));
      }
    } finally {
      if (mounted) Navigator.of(context, rootNavigator: true).pop();
    }
    if (!mounted || exported == null) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(
        exported.gallerySaved
            ? 'Video saved to Gallery → Movies/Object Talk!'
            : 'Video exported (Gallery copy failed).',
      ),
    ));
    await shareExistingVideo(exported.path, conv.persona.characterName);
  }

  Future<void> _openMeetPicker() async {
    if (_saved.length < 2) return;
    HapticFeedback.selectionClick();
    await _voice.stop();
    if (!mounted) return;
    final picked = await showModalBottomSheet<({List<SavedObject> participants, SquadVibe vibe})>(
      context: context,
      backgroundColor: Palette.ink,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetContext) => MeetPickerSheet(objects: _saved),
    );
    if (picked == null || picked.participants.length < 2 || !mounted) return;
    final hydrated = await Future.wait(picked.participants.map(_store.hydrate));
    if (!mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute<void>(builder: (_) => MeetScreen(participants: hydrated, vibe: picked.vibe)),
    );
    unawaited(_refreshSaved());
  }

  Future<void> _startDailyChallenge(SquadVibe vibe, String prompt) async {
    if (_saved.length < 2) return;
    HapticFeedback.mediumImpact();
    await _voice.stop();
    if (!mounted) return;
    final squad = _saved.take(4).toList();
    final hydrated = await Future.wait(squad.map(_store.hydrate));
    if (!mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => MeetScreen(participants: hydrated, vibe: vibe, initialTopic: prompt),
      ),
    );
    unawaited(_refreshSaved());
  }

  Future<void> _openSavedMeeting(SavedMeeting meeting) async {
    HapticFeedback.selectionClick();
    await _voice.stop();
    final byId = {for (final o in _saved) o.id: o};
    final matched = [
      for (final id in meeting.participantIds)
        if (byId[id] != null) byId[id]!,
    ];
    if (matched.length < 2) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Some objects from this meeting were removed.'),
        ));
      }
      return;
    }
    final hydrated = await Future.wait(matched.map(_store.hydrate));
    if (!mounted) return;
    final vibe = SquadVibe.values.firstWhere(
      (v) => v.name == meeting.vibeName,
      orElse: () => SquadVibe.rivals,
    );
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => MeetScreen(participants: hydrated, vibe: vibe, initialMeeting: meeting),
      ),
    );
    unawaited(_refreshSaved());
  }

  Future<void> _downloadMeetingVideo(SavedMeeting meeting) async {
    HapticFeedback.mediumImpact();
    // If an up-to-date MP4 already exists (covering every recorded clip),
    // save to Gallery & share immediately.
    if (meeting.videoUpToDate) {
      final path = meeting.videoPath!;
      final saved = await saveVideoToGallery(path);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(saved ? 'Video saved to Gallery → Movies/Object Talk!' : 'Sharing saved video…'),
        ));
      }
      await shareExistingVideo(path, meeting.title);
      return;
    }

    // Otherwise render a fresh MP4 from the meeting's saved audio clips (includes
    // all new banter turns added after reopening!).
    final clips = await _meetingStore.loadClips(meeting.id);
    if (clips.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Open this meeting and let them speak a line first to export a video.'),
        ));
      }
      return;
    }
    final byId = {for (final o in _saved) o.id: o};
    final matched = [
      for (final id in meeting.participantIds)
        if (byId[id] != null) byId[id]!,
    ];
    if (matched.length < 2) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Some objects from this meeting were removed.'),
        ));
      }
      return;
    }
    final hydrated = await Future.wait(matched.map(_store.hydrate));
    if (!mounted) return;
    final personas = hydrated.map((p) => p.persona).toList();
    final picked = await showHighlightPickerSheet(
      context,
      clips: clips,
      personas: personas,
    );
    if (!mounted || picked == null || picked.clips.isEmpty) return;
    showVideoExportDialog(context);
    ({String path, bool gallerySaved})? exported;
    try {
      exported = await exportGroupVideo(
        personas: personas,
        cutouts: hydrated.map((p) => p.cutout).toList(),
        clips: picked.clips,
        vibeLabel: meeting.vibeLabel,
        mvpIndex: meeting.mvpIndex,
      );
      if (picked.isFull) {
        await _meetingStore.save(SavedMeeting(
          id: meeting.id,
          title: meeting.title,
          vibeName: meeting.vibeName,
          vibeLabel: meeting.vibeLabel,
          participantIds: meeting.participantIds,
          participantNames: meeting.participantNames,
          turns: meeting.turns,
          updatedAt: meeting.updatedAt,
          videoPath: exported.path,
          clipCount: clips.length,
          videoClipCount: clips.length,
          mvpIndex: meeting.mvpIndex,
          spiceName: meeting.spiceName,
          sharedStyleName: meeting.sharedStyleName,
        ));
        unawaited(_refreshSaved());
      }
    } catch (e) {
      debugPrint('Export saved meeting video failed: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Video export failed: $e')));
      }
    } finally {
      if (mounted) Navigator.of(context, rootNavigator: true).pop();
    }
    if (!mounted || exported == null) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(
        exported.gallerySaved
            ? 'Video saved to Gallery → Movies/Object Talk!'
            : 'Video exported (Gallery copy failed).',
      ),
    ));
    await shareExistingVideo(exported.path, meeting.title);
  }

  Future<void> _deleteMeeting(SavedMeeting meeting) async {
    await _meetingStore.delete(meeting.id);
    unawaited(_refreshSaved());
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
    return PopScope(
      canPop: _phase == _Phase.ready,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        unawaited(_goHome());
      },
      child: Scaffold(
      backgroundColor: Colors.black,
      resizeToAvoidBottomInset: false,
      body: Stack(
        fit: StackFit.expand,
        children: [
          if (_phase == _Phase.ready)
            ReadyHome(
              saved: _saved,
              meetings: _meetings,
              speakStyle: _speakStyle,
              onStyleChanged: (s) => setState(() => _speakStyle = s),
              onStart: _openCamera,
              onOpenSaved: _openSaved,
              onDeleteSaved: _deleteSaved,
              onUpdateSaved: _updateSavedPersona,
              onOpenVoiceStudio: _openVoiceStudio,
              onMeet: _saved.length >= 2 ? _openMeetPicker : null,
              onStartChallenge: _saved.length >= 2 ? _startDailyChallenge : null,
              onOpenMeeting: _openSavedMeeting,
              onDownloadMeetingVideo: _downloadMeetingVideo,
              onDeleteMeeting: _deleteMeeting,
              onSignOut: _signOut,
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
          if (_phase != _Phase.ready)
            SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (_phase == _Phase.talking) ...[
                      _ChromeButton(label: 'Scan again', onTap: _newScan),
                      const SizedBox(width: 8),
                      _ChromeButton(label: 'Home', icon: Icons.home_rounded, onTap: _goHome),
                    ] else if (_phase == _Phase.live)
                      _ChromeButton(label: 'Home', icon: Icons.home_rounded, onTap: _goHome),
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
              activeEngine: _voice.activeEngine,
              voiceProblem: _voice.problem,
              topFraction: _hoverBand.$2,
              avatar: cutout,
              onExportVideo: _exportSoloVideo,
              onOpenVoiceStudio: _openActiveVoiceStudio,
            ),
        ],
      ),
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
