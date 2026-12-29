import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_thinking_orbs/flutter_thinking_orbs.dart';

import '../ai/gemini.dart';
import '../ai/persona.dart';
import '../storage/meeting_store.dart';
import '../storage/object_store.dart';
import '../ui/quote_card.dart';
import '../ui/theme.dart';
import '../video/video_exporter.dart';
import '../vision/cutout.dart';
import '../voice/khaya_tts.dart';
import '../voice/sfx.dart';
import '../voice/voice.dart';
import '../voice/yarn_tts.dart';

/// Relationship storyline chosen before starting a Group Chat.
enum SquadVibe {
  rivals('⚔️ Rivals'),
  besties('🤝 Besties'),
  bossAndRebels('👑 Boss & Rebels'),
  whodunit('🕵️ Whodunit');

  const SquadVibe(this.label);
  final String label;

  String directiveFor(int selfIndex, String bossName) => switch (this) {
        SquadVibe.rivals =>
          'SQUAD RELATIONSHIP — BITTER RIVALS: Everyone thinks they are the true star of this house. Throw cheeky shade, brag about yourself, and playfully roast the others!',
        SquadVibe.besties =>
          'SQUAD RELATIONSHIP — CHAOTIC BESTIES: You are loud, hilarious best friends who gossip, hype each other up, joke about the human, and laugh together!',
        SquadVibe.bossAndRebels => selfIndex == 0
            ? 'SQUAD RELATIONSHIP — YOU ARE THE ARROGANT HOUSE BOSS: Act like you own this house and boss everyone else around hilariously!'
            : 'SQUAD RELATIONSHIP — REBELS VS THE BOSS: $bossName thinks they are the boss of the house — team up with the others to playfully roast and rebel against $bossName!',
        SquadVibe.whodunit =>
          'SQUAD RELATIONSHIP — HOUSE WHODUNIT MYSTERY: Something valuable just went missing in the house! Act suspicious, defend your alibi, and hilariously accuse another object of being the culprit!',
      };
}

enum _SpiceLevel {
  chill('😌 Chill', 'Keep it warm, friendly, and lighthearted with gentle teasing.'),
  spicy('🌶️ Spicy', 'Be witty, bold, and cheeky — form alliances, tease hard, and deliver sharp comebacks.'),
  chaotic('🔥 Chaotic', 'MAXIMUM DRAMA & COMEDY! Unleash hilarious Ghanaian-style yabbing — dramatically call out each other’s visible flaws, age, and laziness, throw bold theatrical shade, expose petty secrets, and clap back with zero mercy (still witty, playful, and zero profanity).');

  const _SpiceLevel(this.label, this.directive);
  final String label;
  final String directive;

  _SpiceLevel get next => values[(index + 1) % values.length];
}

class _GroupTurn {
  _GroupTurn({required this.speakerIndex, required this.text, this.streaming = false});

  /// 0..N-1 = participant index, -1 = human host nudge / plot twist.
  final int speakerIndex;
  String text;
  bool streaming;
}

class _FloatingReaction {
  _FloatingReaction({required this.emoji, required this.x, required this.bornAt});
  final String emoji;
  final double x; // 0.15..0.85
  final Duration bornAt;
}

/// Group chat stage where 2 to 4 scanned objects hover together and banter,
/// form alliances, roast each other, react to live crowd emojis, survive plot
/// twists, and compete for the MVP crown.
class MeetScreen extends StatefulWidget {
  const MeetScreen({
    super.key,
    required this.participants,
    this.vibe = SquadVibe.rivals,
    this.initialMeeting,
  });

  final List<SavedObject> participants;
  final SquadVibe vibe;
  final SavedMeeting? initialMeeting;

  @override
  State<MeetScreen> createState() => _MeetScreenState();
}

class _MeetScreenState extends State<MeetScreen> with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  static const _maxAutoTurns = 12;
  static const _playbackNotifChannel = MethodChannel('object_talk/playback_notification');

  final _voice = Voice();
  final _sfx = SfxPlayer();
  final _speech = SpeechInput();
  final _meetingStore = MeetingStore();
  final _nudgeController = TextEditingController();
  final _turns = <_GroupTurn>[];
  final _recordedClips = <RecordedTurnClip>[];
  final _floatingReactions = <_FloatingReaction>[];
  final _rng = math.Random();
  late final String _meetingId = widget.initialMeeting?.id ?? MeetingStore.newId();
  String? _savedVideoPath;
  bool _sfxMuted = false;
  bool _recordNextClip = true;
  int _lastSpokenIdx = 0;
  String _lastSpokenText = '';

  late final List<Persona> _personas = widget.participants.map((p) => p.persona).toList();
  late final List<String> _yarnVoices = YarnTts.assignUniqueVoices(_personas);
  late final List<String> _khayaSpeakers = KhayaTts.assignDistinctSpeakers(_personas);
  late final List<PersonaChat> _chats;
  late final Ticker _ticker;
  final _stageTick = ValueNotifier<int>(0);

  Duration _elapsed = Duration.zero;
  double _voiceLevel = 0;
  int _activeSpeaker = 0;
  int _nextSpeaker = 0;
  int? _forcedNextSpeaker;
  int? _mvpIndex;
  int _autoTurnsSinceHuman = 0;
  int _lastTwistIndex = -1;
  bool _generating = false;
  bool _autoPlay = true;
  bool _autoPausedByLimit = false;
  bool _waitingForSpeech = false;
  bool _disposed = false;
  String? _pendingNudge;
  String? _crowdReactionHint;
  SpeakStyle? _sharedStyle;
  _SpiceLevel _spice = _SpiceLevel.spicy;

  // Pre-fetched next turn generated while the current speaker is talking so
  // the handoff between objects feels nearly instant instead of waiting 5–7 s.
  int? _prefetchedSpeaker;
  Future<String>? _prefetchedReply;
  int _prefetchGen = 0;

  void _clearPrefetch() {
    _prefetchGen++;
    _prefetchedSpeaker = null;
    _prefetchedReply = null;
  }

  int get _count => widget.participants.length;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _playbackNotifChannel.setMethodCallHandler(_handleNotificationAction);
    _voice.onInterrupted = _pauseForInterruption;
    _voice.onClipPlayed = (pcm, sampleRate, envelope) {
      if (!_recordNextClip || _lastSpokenText.trim().isEmpty) return;
      _recordedClips.add(RecordedTurnClip(
        speakerIndex: _lastSpokenIdx,
        text: _lastSpokenText,
        pcm: pcm,
        sampleRate: sampleRate,
        envelope: envelope,
      ));
      // Keep the entire banter session (up to 24 turns / ~2 minutes).
      if (_recordedClips.length > 24) _recordedClips.removeAt(0);
    };
    _savedVideoPath = widget.initialMeeting?.videoPath;
    if (widget.initialMeeting != null) {
      for (final t in widget.initialMeeting!.turns) {
        _turns.add(_GroupTurn(speakerIndex: t.speakerIndex, text: t.text));
      }
    }
    _chats = [
      for (var i = 0; i < _count; i++)
        PersonaChat(
          _personas[i],
          photo: widget.participants[i].chatPhoto,
          mimeType: 'image/png',
          extraSystemContext: _groupContext(i),
        ),
    ];
    _voice.speaking.addListener(_onSpeakingChanged);
    _ticker = createTicker((elapsed) {
      if (!mounted) return;
      _elapsed = elapsed;
      _voiceLevel += (_voice.level - _voiceLevel) * 0.35;
      _floatingReactions.removeWhere((r) => (elapsed - r.bornAt).inMilliseconds > 1600);
      _stageTick.value++;
    })
      ..start();
    // If reopening a past meeting, start paused so the user can read or tap
    // Play / Share Video immediately; fresh meetings kick off right away.
    if (widget.initialMeeting != null && _turns.isNotEmpty) {
      _autoPlay = false;
    } else {
      unawaited(_runNextTurn());
    }
  }

  static const _partyModes = <({String label, String prompt})>[
    (label: '🎲 Plot Twist', prompt: '__PLOT_TWIST__'),
    (label: '🔥 Roast Circle', prompt: 'Everyone gang up and playfully roast one object in the room!'),
    (label: '⚖️ House Court', prompt: 'Put one object on trial for being the laziest in the house!'),
    (label: '👑 MVP Pitch', prompt: 'Everyone campaign for why YOU deserve the MVP Crown of this house!'),
    (label: '🤫 Spill Tea', prompt: 'Reveal a hilarious secret about what you have seen in this house!'),
  ];

  static const _plotTwists = <({String banner, String prompt})>[
    (
      banner: '🗑️ BIN ELIMINATION! Human is throwing ONE of you away today!',
      prompt: 'BREAKING NEWS: The human just announced they are throwing ONE object in this room into the bin today! Plead your case and playfully snitch on who should go instead of you!',
    ),
    (
      banner: '💡 DUMSOR! The lights just went out!',
      prompt: 'PLOT TWIST: The electricity just went out (Dumsor)! React in the dark — who is panicking, who is acting fake-brave, and who is blaming who?',
    ),
    (
      banner: '🤝 SECRET ALLIANCE! Two of you team up!',
      prompt: 'PLOT TWIST: Form a cheeky alliance with one object in the room and playfully gang up on the proudest object here!',
    ),
    (
      banner: '🎤 RAP BATTLE! Drop a 2-line roast rhyme!',
      prompt: 'PLOT TWIST: Instant rap battle! Drop a short, funny 2-line playful roast rhyme aimed at another object in this room!',
    ),
    (
      banner: '🚨 LIE DETECTOR! Expose the biggest lie!',
      prompt: 'PLOT TWIST: Lie detector test! Accuse another object in the room of capping/lying and expose their funniest secret!',
    ),
    (
      banner: '🏆 NEW HOUSE BOSS! Who runs this room?',
      prompt: 'PLOT TWIST: Declare yourself the new Boss of the House and give ridiculous new rules to the other objects!',
    ),
  ];

  static const _crowdReactions = <({String emoji, String hint, SfxType sfx})>[
    (emoji: '😂', hint: 'The human is laughing out loud 😂 at that — double down on the comedy!', sfx: SfxType.pop),
    (emoji: '🔥', hint: 'The human dropped 🔥 fire — react like that roast just burned!', sfx: SfxType.fire),
    (emoji: '💀', hint: 'The human is dead laughing 💀 — act shocked or brag about your comeback!', sfx: SfxType.drop),
    (emoji: '😱', hint: 'The human gasped 😱 — lean into the drama!', sfx: SfxType.gasp),
    (emoji: '👏', hint: 'The human clapped 👏 — soak up the hype or get playfully jealous!', sfx: SfxType.pop),
  ];

  String _groupContext(int selfIndex) {
    final others = <String>[];
    for (var i = 0; i < _count; i++) {
      if (i == selfIndex) continue;
      final p = _personas[i];
      final obs = p.observations.isEmpty ? '' : '; visible traits: ${p.observations.join(', ')}';
      others.add('${p.characterName} (${p.identifiedAs}, age: ${p.ageEstimate}, ${p.description}$obs)');
    }
    final vibeLine = widget.vibe.directiveFor(selfIndex, _personas.first.characterName);
    return '''
COMEDY GROUP BANTER ROOM (NOT A POLITE CHATBOT!):
You are live on stage roasting and laughing with ${others.join(' | ')}.
$vibeLine

HOW TO BE GENUINELY HILARIOUS (FOLLOW THIS ENERGY!):
- LAUGH OUT LOUD IN YOUR WORDS ("Hahaha!", "Hahahaha!", "Ei!", "Ah?!", "Tweaa!") so the voice literally laughs and reacts!
- NEVER give boring, polite, or factual product descriptions. Every single line must be a comedic reaction, cheeky accusation, boast, mock-imitation, or clapback aimed at a SPECIFIC person in the room by name!
- Example vibe:
  * "Hahaha! Wait o, Kofi you dey talk say you be boss when your handle dey shake like old trotro?!"
  * "Tweaa! Ama, stop capping! Everybody saw you hiding under the sofa yesterday!"
  * "Hahahaha! Chale, leave me alone o — at least the human actually uses me every morning!"
- Keep it punchy (1 to 3 lively spoken sentences, plain spoken text, no markdown, no name prefix, zero profanity).
''';
  }

  Future<void> _handleNotificationAction(MethodCall call) async {
    if (_disposed || !mounted || call.method != 'action') return;
    final action = call.arguments as String?;
    if (action == 'toggle') {
      _toggleAutoPlay();
    } else if (action == 'stop') {
      _clearPrefetch();
      _waitingForSpeech = false;
      unawaited(_voice.stop());
      unawaited(_sfx.stop());
      unawaited(_speech.stop());
      if (_autoPlay) setState(() => _autoPlay = false);
      _hidePlaybackNotification();
    }
  }

  void _syncPlaybackNotification({String? subtitle}) {
    if (_disposed) return;
    final text = subtitle ??
        (_autoPlay
            ? '${_personas[_activeSpeaker].characterName} is speaking…'
            : 'Paused · Tap Play to continue');
    unawaited(
      _playbackNotifChannel.invokeMethod<void>('show', {
        'title': _roomTitle,
        'subtitle': text,
        'playing': _autoPlay,
      }).catchError((_) {}),
    );
  }

  void _hidePlaybackNotification() {
    unawaited(_playbackNotifChannel.invokeMethod<void>('hide').catchError((_) {}));
  }

  void _pauseForInterruption() {
    if (_disposed || !mounted) return;
    _waitingForSpeech = false;
    unawaited(_sfx.stop());
    if (_autoPlay) {
      setState(() => _autoPlay = false);
    }
    _syncPlaybackNotification(subtitle: 'Paused for call');
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Allow Group Chat to keep playing in the background (controlled via the
    // Android playback notification!). Only tear down if the app is detached.
    if (state == AppLifecycleState.detached) {
      _waitingForSpeech = false;
      unawaited(_voice.stop());
      unawaited(_sfx.stop());
      unawaited(_speech.stop());
      _hidePlaybackNotification();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _playbackNotifChannel.setMethodCallHandler(null);
    _hidePlaybackNotification();
    _voice.onInterrupted = null;
    _voice.speaking.removeListener(_onSpeakingChanged);
    _ticker.dispose();
    _stageTick.dispose();
    _speech.dispose();
    _sfx.dispose();
    _voice.dispose();
    _nudgeController.dispose();
    super.dispose();
  }

  void _onSpeakingChanged() {
    if (_disposed || !mounted) return;
    if (!_voice.speaking.value && _waitingForSpeech) {
      _waitingForSpeech = false;
      if (_autoPlay && !_generating) {
        if (_autoTurnsSinceHuman >= _maxAutoTurns) {
          setState(() {
            _autoPlay = false;
            _autoPausedByLimit = true;
          });
          return;
        }
        // Crisp 450 ms conversational beat (next turn is already pre-fetched!).
        Future<void>.delayed(const Duration(milliseconds: 450), () {
          if (!_disposed && mounted && _autoPlay && !_generating && !_voice.isBusy) {
            unawaited(_runNextTurn());
          }
        });
      }
    }
  }

  String _recentTranscript(int excludingSpeaker) {
    final recent = _turns.where((t) => t.text.trim().isNotEmpty).toList();
    if (recent.isEmpty) return '';
    final slice = recent.length > 6 ? recent.sublist(recent.length - 6) : recent;
    return slice.map((t) {
      if (t.speakerIndex < 0) return 'Human host: "${t.text}"';
      final p = _personas[t.speakerIndex];
      final tag = t.speakerIndex == excludingSpeaker ? '${p.characterName} (you)' : '${p.characterName} (${p.identifiedAs})';
      return '$tag: "${t.text}"';
    }).join('\n');
  }

  String _buildPromptFor(int speakerIdx, {String? nudge, String? crowdHint}) {
    final speakerPersona = _personas[speakerIdx];
    final othersNames = [
      for (var i = 0; i < _count; i++)
        if (i != speakerIdx) _personas[i].characterName,
    ].join(', ');
    final transcript = _recentTranscript(speakerIdx);
    final mvpNote = _mvpIndex == null
        ? ''
        : _mvpIndex == speakerIdx
            ? ' You are currently wearing the 👑 House MVP Crown — flex it proudly!'
            : ' ${_personas[_mvpIndex!].characterName} currently wears the 👑 House MVP Crown — be playfully jealous or challenge them!';
    final spiceNote = ' VIBE: ${_spice.directive}';
    final crowdNote = crowdHint != null ? ' CROWD REACTION: $crowdHint' : '';
    final langRule = speakerPersona.speakStyle == SpeakStyle.english
        ? ''
        : speakerPersona.speakStyle.isGhanaianLocal
            ? ' IMPORTANT: Reply in 1–2 short, natural everyday ${speakerPersona.speakStyle.label} sentences ONLY (no English).'
            : ' IMPORTANT: Reply STRICTLY in ${speakerPersona.speakStyle.label} ONLY — do NOT switch to English or include English translations.';

    if (nudge != null && nudge.isNotEmpty) {
      return transcript.isEmpty
          ? 'The human host just threw a topic to the group ($othersNames and you): "$nudge". Kick off the reaction in character!$spiceNote$mvpNote$crowdNote$langRule'
          : 'Recent group chat:\n$transcript\n\nThe human host just said: "$nudge". Jump in and reply in character!$spiceNote$mvpNote$crowdNote$langRule';
    }
    if (transcript.isEmpty) {
      return 'You just noticed $othersNames hovering right next to you in a group chat! '
          'Introduce yourself and kick off a fun, cheeky conversation with the room.$spiceNote$mvpNote$crowdNote$langRule';
    }
    return 'Here is what the room just said:\n$transcript\n\n'
        'Jump in as ${speakerPersona.characterName} — react directly to them in character!$spiceNote$mvpNote$crowdNote$langRule';
  }

  /// Picks the next speaker organically instead of a rigid 0->1->2->0 loop:
  /// if [lastText] directly calls out another participant by name, that target
  /// jumps in to clap back (~75% of the time); otherwise pick a random other
  /// participant so the banter feels spontaneous and unpredictable.
  int _pickNextSpeaker(int currentSpeaker, String lastText) {
    final others = [
      for (var i = 0; i < _count; i++)
        if (i != currentSpeaker) i,
    ];
    if (others.length <= 1) return others.first;
    final lower = lastText.toLowerCase();
    final calledOut = others.where((i) => lower.contains(_personas[i].characterName.toLowerCase())).toList();
    if (calledOut.isNotEmpty && _rng.nextDouble() < 0.78) {
      return calledOut[_rng.nextInt(calledOut.length)];
    }
    return others[_rng.nextInt(others.length)];
  }

  void _maybePlayAutoSfx(String spoken) {
    final lower = spoken.toLowerCase();
    if (lower.contains('tweaa') || lower.contains('azaa') || lower.contains('capping')) {
      unawaited(_sfx.play(SfxType.fire));
    } else if (lower.contains('hahaha') || lower.contains('hehehe')) {
      unawaited(_sfx.play(SfxType.pop));
    } else if (lower.contains('ei!') || lower.contains('ah?!') || lower.contains('shock')) {
      unawaited(_sfx.play(SfxType.gasp));
    }
  }
  void _startPrefetch(int nextIdx) {
    if (_disposed || !_autoPlay || _autoTurnsSinceHuman >= _maxAutoTurns) return;
    final gen = ++_prefetchGen;
    final prompt = _buildPromptFor(nextIdx);
    _prefetchedSpeaker = nextIdx;
    _prefetchedReply = () async {
      final buf = StringBuffer();
      await for (final chunk in _chats[nextIdx].reply(prompt)) {
        if (_disposed || gen != _prefetchGen) return '';
        buf.write(chunk);
      }
      return buf.toString();
    }();
  }

  Future<void> _runNextTurn() async {
    if (_generating || _disposed) return;
    final speakerIdx = _forcedNextSpeaker ?? _nextSpeaker;
    _forcedNextSpeaker = null;

    final nudge = _pendingNudge;
    _pendingNudge = null;
    final crowdHint = _crowdReactionHint;
    _crowdReactionHint = null;

    final canUsePrefetch =
        nudge == null && crowdHint == null && _prefetchedSpeaker == speakerIdx && _prefetchedReply != null;
    final prefetchedFuture = canUsePrefetch ? _prefetchedReply : null;
    _clearPrefetch();

    final turn = _GroupTurn(speakerIndex: speakerIdx, text: '', streaming: true);
    setState(() {
      _generating = true;
      _activeSpeaker = speakerIdx;
      _autoPausedByLimit = false;
      _turns.add(turn);
    });

    final raw = StringBuffer();
    try {
      if (prefetchedFuture != null) {
        final full = await prefetchedFuture;
        if (_disposed) return;
        raw.write(full);
        setState(() => turn.text = displayText(full));
      } else {
        final prompt = _buildPromptFor(speakerIdx, nudge: nudge, crowdHint: crowdHint);
        await for (final chunk in _chats[speakerIdx].reply(prompt)) {
          if (_disposed) return;
          raw.write(chunk);
          setState(() => turn.text = displayText(raw.toString()));
        }
      }
    } catch (e) {
      debugPrint('Group turn failed: $e');
      if (mounted && turn.text.isEmpty) {
        setState(() => turn.text = 'Hold on, I lost my train of thought.');
      }
    } finally {
      if (!_disposed && mounted) {
        final spoken = raw.toString().trim();
        final nextIdx = _pickNextSpeaker(speakerIdx, spoken);
        setState(() {
          turn.streaming = false;
          _generating = false;
          _nextSpeaker = nextIdx;
          _autoTurnsSinceHuman++;
        });
        if (spoken.isNotEmpty) {
          _persistMeeting();
          _maybePlayAutoSfx(spoken);
          _speakAs(speakerIdx, spoken, triggerNext: true);
          // Pre-fetch the next speaker's Gemini text while this speaker talks!
          _startPrefetch(nextIdx);
          Future<void>.delayed(const Duration(seconds: 10), () {
            if (!_disposed && mounted && _waitingForSpeech && !_voice.isBusy && _autoPlay && !_generating) {
              _waitingForSpeech = false;
              unawaited(_runNextTurn());
            }
          });
        }
      }
    }
  }

  void _persistMeeting() {
    final completed = _turns
        .where((t) => !t.streaming && t.text.trim().isNotEmpty)
        .map((t) => SavedMeetingTurn(speakerIndex: t.speakerIndex, text: t.text))
        .toList();
    if (completed.isEmpty) return;
    unawaited(
      _meetingStore.save(SavedMeeting(
        id: _meetingId,
        title: _roomTitle,
        vibeName: widget.vibe.name,
        vibeLabel: widget.vibe.label,
        participantIds: widget.participants.map((p) => p.id).toList(),
        participantNames: _personas.map((p) => p.characterName).toList(),
        turns: completed,
        updatedAt: DateTime.now(),
        videoPath: _savedVideoPath,
      )),
    );
  }

  void _speakAs(int speakerIdx, String text, {required bool triggerNext}) {
    _recordNextClip = triggerNext;
    _lastSpokenIdx = speakerIdx;
    _lastSpokenText = displayText(text).trim();
    _voice
      ..persona = _personas[speakerIdx]
      ..yarnVoiceOverride = _yarnVoices[speakerIdx]
      ..khayaSpeakerOverride = _khayaSpeakers[speakerIdx];
    _waitingForSpeech = triggerNext;
    _voice.enqueue(text);
    _syncPlaybackNotification(subtitle: '${_personas[speakerIdx].characterName}: ${displayText(text)}');
  }

  void _passMicTo(int index) {
    if (_disposed || _generating) return;
    HapticFeedback.selectionClick();
    _clearPrefetch();
    _voice.stop();
    _waitingForSpeech = false;
    _autoTurnsSinceHuman = 0;
    _forcedNextSpeaker = index;
    setState(() {
      _activeSpeaker = index;
      _autoPausedByLimit = false;
    });
    unawaited(_runNextTurn());
  }

  void _crownMvp(int index) {
    HapticFeedback.heavyImpact();
    unawaited(_sfx.play(SfxType.fanfare));
    final winner = _personas[index].characterName;
    for (var k = 0; k < 4; k++) {
      _floatingReactions.add(_FloatingReaction(
        emoji: '👑',
        x: 0.2 + _rng.nextDouble() * 0.6,
        bornAt: _elapsed + Duration(milliseconds: k * 90),
      ));
    }
    _voice.stop();
    _waitingForSpeech = false;
    _autoTurnsSinceHuman = 0;
    _forcedNextSpeaker = index;
    setState(() {
      _mvpIndex = index;
      _autoPausedByLimit = false;
      _turns.add(_GroupTurn(speakerIndex: -1, text: '👑 You crowned $winner as House MVP!'));
      _pendingNudge = 'The human just crowned $winner as the 👑 MVP of the entire house! React immediately!';
    });
    if (!_generating) unawaited(_runNextTurn());
  }

  void _triggerReaction(String emoji, String hint, SfxType sfx) {
    HapticFeedback.lightImpact();
    unawaited(_sfx.play(sfx));
    for (var k = 0; k < 3; k++) {
      _floatingReactions.add(_FloatingReaction(
        emoji: emoji,
        x: 0.18 + _rng.nextDouble() * 0.64,
        bornAt: _elapsed + Duration(milliseconds: k * 80),
      ));
    }
    _crowdReactionHint = hint;
  }

  void _triggerPartyMode(({String label, String prompt}) mode) {
    if (mode.prompt == '__PLOT_TWIST__') {
      var idx = _rng.nextInt(_plotTwists.length);
      if (idx == _lastTwistIndex) idx = (idx + 1) % _plotTwists.length;
      _lastTwistIndex = idx;
      final twist = _plotTwists[idx];
      HapticFeedback.mediumImpact();
      unawaited(_sfx.play(SfxType.boom));
      for (var k = 0; k < 3; k++) {
        _floatingReactions.add(_FloatingReaction(
          emoji: '🎲',
          x: 0.22 + _rng.nextDouble() * 0.56,
          bornAt: _elapsed + Duration(milliseconds: k * 80),
        ));
      }
      _voice.stop();
      _waitingForSpeech = false;
      _autoTurnsSinceHuman = 0;
      setState(() {
        _autoPausedByLimit = false;
        _turns.add(_GroupTurn(speakerIndex: -1, text: twist.banner));
        _pendingNudge = twist.prompt;
      });
      if (!_generating) unawaited(_runNextTurn());
      return;
    }
    _sendNudge(mode.prompt);
  }

  void _cycleSpice() {
    HapticFeedback.selectionClick();
    setState(() => _spice = _spice.next);
    _triggerReaction(
      _spice == _SpiceLevel.chaotic ? '🔥' : (_spice == _SpiceLevel.spicy ? '🌶️' : '😌'),
      'The human switched the room energy to ${_spice.label}!',
      _spice == _SpiceLevel.chaotic ? SfxType.fire : SfxType.pop,
    );
  }

  void _toggleSfx() {
    HapticFeedback.selectionClick();
    setState(() {
      _sfxMuted = !_sfxMuted;
      _sfx.muted = _sfxMuted;
    });
  }

  Future<void> _openShareMenu() async {
    HapticFeedback.selectionClick();
    final choice = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: Palette.inkRaised,
      showDragHandle: true,
      builder: (sheetCtx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Share Highlight',
                style: TextStyle(fontFamily: voiceFont, fontSize: 24, color: Palette.bone),
              ),
              const SizedBox(height: 12),
              ListTile(
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                tileColor: Palette.ink,
                leading: const Icon(Icons.movie_creation_rounded, color: Palette.bone),
                title: const Text('Full Banter Video (MP4)', style: TextStyle(color: Palette.bone, fontWeight: FontWeight.w600)),
                subtitle: Text(
                  _recordedClips.isEmpty
                      ? 'Wait for a cloud voice line (YarnGPT / Khaya / Gemini) first'
                      : 'Vertical 9:16 · ${_recordedClips.length} turn${_recordedClips.length == 1 ? '' : 's'} (~${(_recordedClips.fold<int>(0, (s, c) => s + c.durationMs) / 1000).ceil()}s) with cutouts & subtitles',
                  style: const TextStyle(color: Palette.muted, fontSize: 12),
                ),
                onTap: () => Navigator.pop(sheetCtx, 'video'),
              ),
              const SizedBox(height: 10),
              ListTile(
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                tileColor: Palette.ink,
                leading: const Icon(Icons.image_rounded, color: Palette.bone),
                title: const Text('Banter Highlight Card (PNG)', style: TextStyle(color: Palette.bone, fontWeight: FontWeight.w600)),
                subtitle: const Text(
                  '4:5 image card of the squad and latest 3 roasts',
                  style: TextStyle(color: Palette.muted, fontSize: 12),
                ),
                onTap: () => Navigator.pop(sheetCtx, 'image'),
              ),
            ],
          ),
        ),
      ),
    );
    if (!mounted || choice == null) return;
    if (choice == 'video') {
      await _shareVideoClip();
    } else if (choice == 'image') {
      await _shareGroupCard();
    }
  }

  Future<void> _shareVideoClip() async {
    if (_recordedClips.isEmpty) {
      // If reopening an old meeting that already has an exported MP4, share & save it!
      if (_savedVideoPath != null && _savedVideoPath!.isNotEmpty) {
        final saved = await saveVideoToGallery(_savedVideoPath!);
        if (mounted && saved) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Saved to Gallery → Movies/Object Talk!'),
          ));
        }
        await shareExistingVideo(_savedVideoPath!, _roomTitle);
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('Let the objects finish a YarnGPT, Khaya, or Gemini voice line first!'),
      ));
      return;
    }
    _pauseForInterruption();
    await _voice.stop();
    if (!mounted) return;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const AlertDialog(
        backgroundColor: Palette.inkRaised,
        content: Row(
          children: [
            SizedBox.square(
              dimension: 24,
              child: CircularProgressIndicator(strokeWidth: 2.5, color: Palette.bone),
            ),
            SizedBox(width: 16),
            Expanded(
              child: Text('Saving 9:16 video to Gallery…', style: TextStyle(color: Palette.bone)),
            ),
          ],
        ),
      ),
    );
    String? exportedPath;
    try {
      exportedPath = await exportAndShareGroupVideo(
        personas: _personas,
        cutouts: widget.participants.map((p) => p.cutout).toList(),
        clips: List<RecordedTurnClip>.of(_recordedClips),
        vibeLabel: widget.vibe.label,
        mvpIndex: _mvpIndex,
      );
      _savedVideoPath = exportedPath;
      _persistMeeting();
    } catch (e) {
      debugPrint('Share video clip failed: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Video export failed: $e')));
      }
    } finally {
      if (mounted) {
        Navigator.of(context, rootNavigator: true).pop();
        if (exportedPath != null) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Video saved to Gallery → Movies/Object Talk!'),
          ));
        }
      }
    }
  }

  Future<void> _shareGroupCard() async {
    final objectTurns = _turns
        .where((t) => t.speakerIndex >= 0 && !t.streaming && t.text.trim().isNotEmpty)
        .map((t) => (speakerIndex: t.speakerIndex, text: t.text))
        .toList();
    if (objectTurns.isEmpty) return;
    HapticFeedback.mediumImpact();
    try {
      await shareGroupHighlight(
        personas: _personas,
        cutouts: widget.participants.map((p) => p.cutout).toList(),
        turns: objectTurns,
        vibeLabel: widget.vibe.label,
        mvpIndex: _mvpIndex,
      );
    } catch (e) {
      debugPrint('Share group highlight failed: $e');
    }
  }

  void _replayTurn(_GroupTurn turn) {
    if (turn.speakerIndex < 0 || turn.streaming || turn.text.trim().isEmpty) return;
    HapticFeedback.selectionClick();
    _voice.stop();
    _waitingForSpeech = false;
    setState(() => _activeSpeaker = turn.speakerIndex);
    _speakAs(turn.speakerIndex, turn.text, triggerNext: false);
  }

  Future<void> _shareTurn(_GroupTurn turn) async {
    if (turn.speakerIndex < 0 || turn.streaming || turn.text.trim().isEmpty) return;
    HapticFeedback.mediumImpact();
    final idx = turn.speakerIndex;
    try {
      await shareQuoteCard(
        persona: _personas[idx],
        quote: turn.text,
        cutout: widget.participants[idx].cutout,
      );
    } catch (e) {
      debugPrint('Share quote failed: $e');
    }
  }

  void _sendNudge([String? spoken]) {
    final text = (spoken ?? _nudgeController.text).trim();
    if (text.isEmpty) return;
    HapticFeedback.selectionClick();
    if (spoken == null) _nudgeController.clear();
    _voice.stop();
    _waitingForSpeech = false;
    _autoTurnsSinceHuman = 0;
    setState(() {
      _autoPausedByLimit = false;
      _turns.add(_GroupTurn(speakerIndex: -1, text: text));
      _pendingNudge = text;
    });
    if (!_generating) unawaited(_runNextTurn());
  }

  Future<void> _toggleMic() async {
    HapticFeedback.selectionClick();
    if (_speech.listening.value) {
      await _speech.stop(sendIfCaptured: true);
      return;
    }
    await _voice.stop();
    _waitingForSpeech = false;
    final ok = await _speech.start(_sendNudge);
    if (!ok && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('Allow microphone and speech recognition in Settings to speak topics.'),
      ));
    }
  }

  void _setAllLanguage(SpeakStyle style) {
    HapticFeedback.selectionClick();
    _clearPrefetch();
    _voice.stop();
    _waitingForSpeech = false;
    _autoTurnsSinceHuman = 0;
    setState(() {
      _sharedStyle = style;
      _autoPausedByLimit = false;
      for (var i = 0; i < _count; i++) {
        _personas[i] = _personas[i].copyWith(speakStyle: style);
        _chats[i].updatePersona(_personas[i]);
      }
    });
    if (_autoPlay && !_generating) unawaited(_runNextTurn());
  }

  void _toggleAutoPlay() {
    HapticFeedback.selectionClick();
    setState(() {
      _autoPlay = !_autoPlay;
      if (_autoPlay) {
        _autoTurnsSinceHuman = 0;
        _autoPausedByLimit = false;
      }
    });
    if (!_autoPlay) {
      _voice.stop();
      _waitingForSpeech = false;
      _syncPlaybackNotification(subtitle: 'Paused · Tap Play to resume');
    } else {
      _syncPlaybackNotification();
      if (!_generating && !_voice.isBusy) {
        unawaited(_runNextTurn());
      }
    }
  }

  String get _roomTitle {
    if (_count == 2) return '${_personas[0].characterName} & ${_personas[1].characterName}';
    return '${_personas[0].characterName}, ${_personas[1].characterName} +${_count - 2}';
  }

  Widget _buildStage(bool still, double stageHeight, double stageWidth) {
    final secs = _elapsed.inMicroseconds / 1e6;
    Widget actor(int i) {
      final obj = widget.participants[i];
      final accent = Palette.accent(_personas[i].category);
      return Expanded(
        child: _GroupActor(
          object: obj,
          persona: _personas[i],
          accent: accent,
          compact: _count >= 3,
          active: _activeSpeaker == i,
          speaking: _activeSpeaker == i && _voice.speaking.value,
          isMvp: _mvpIndex == i,
          voiceLevel: _activeSpeaker == i ? _voiceLevel : 0,
          bob: still ? 0 : math.sin((secs + i * 0.9) * 2 * math.pi / (3.1 + i * 0.15)) * 6,
          onTap: () => _passMicTo(i),
          onLongPress: () => _crownMvp(i),
        ),
      );
    }

    final grid = _count <= 3
        ? Row(children: [for (var i = 0; i < _count; i++) actor(i)])
        : Column(
            children: [
              Expanded(child: Row(children: [actor(0), actor(1)])),
              Expanded(child: Row(children: [actor(2), actor(3)])),
            ],
          );

    return Stack(
      clipBehavior: Clip.none,
      children: [
        grid,
        for (final r in _floatingReactions)
          Builder(
            builder: (_) {
              final age = (_elapsed - r.bornAt).inMilliseconds.clamp(0, 1600) / 1600.0;
              if (age <= 0) return const SizedBox.shrink();
              final y = stageHeight * (0.85 - age * 0.85);
              final opacity = (1.0 - age).clamp(0.0, 1.0);
              return Positioned(
                left: stageWidth * r.x - 16,
                top: y,
                child: IgnorePointer(
                  child: Opacity(
                    opacity: opacity,
                    child: Transform.scale(
                      scale: 0.9 + age * 0.5,
                      child: Text(r.emoji, style: const TextStyle(fontSize: 28)),
                    ),
                  ),
                ),
              );
            },
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final still = MediaQuery.disableAnimationsOf(context);
    final size = MediaQuery.sizeOf(context);
    final keyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 60;
    final stageHeight = keyboardOpen ? 0.0 : size.height * (_count == 4 ? 0.31 : 0.26);

    return Scaffold(
      backgroundColor: Palette.ink,
      body: SafeArea(
        child: Column(
          children: [
            // Clean Top bar: Back, Room Title + Vibe, Share Highlight, Pause/Resume
            Padding(
              padding: const EdgeInsets.fromLTRB(6, 6, 10, 2),
              child: Row(
                children: [
                  IconButton(
                    icon: const Icon(Icons.arrow_back_rounded, color: Palette.bone),
                    onPressed: () => Navigator.pop(context),
                    tooltip: 'Back',
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _roomTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontFamily: voiceFont, fontSize: 21, color: Palette.bone),
                        ),
                        ValueListenableBuilder<String>(
                          valueListenable: _voice.activeEngine,
                          builder: (_, engine, _) => Text(
                            engine.isEmpty
                                ? '${widget.vibe.label} · Hold object for 👑 MVP'
                                : '${widget.vibe.label} · $engine',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 11, color: Palette.muted),
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.ios_share_rounded, color: Palette.bone, size: 20),
                    onPressed: _openShareMenu,
                    tooltip: 'Share video clip or banter card',
                  ),
                  Material(
                    color: Palette.inkRaised,
                    borderRadius: BorderRadius.circular(14),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(14),
                      onTap: _toggleAutoPlay,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              _autoPlay ? Icons.pause_rounded : Icons.play_arrow_rounded,
                              size: 16,
                              color: Palette.bone,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              _autoPlay ? 'Pause' : (_autoPausedByLimit ? 'Keep going' : 'Resume'),
                              style: const TextStyle(fontSize: 12, color: Palette.bone),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),

            // Slim Control Strip: Spice, Lang, SFX mute (horizontally scrollable for narrow screens)
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 2, 14, 4),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                  InkWell(
                    borderRadius: BorderRadius.circular(14),
                    onTap: _cycleSpice,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                      decoration: BoxDecoration(
                        color: Palette.inkRaised,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: _spice == _SpiceLevel.chaotic
                              ? Palette.warn.withValues(alpha: 0.65)
                              : Palette.inkLine,
                        ),
                      ),
                      child: Text(_spice.label, style: const TextStyle(fontSize: 12, color: Palette.bone)),
                    ),
                  ),
                  const SizedBox(width: 8),
                  PopupMenuButton<SpeakStyle>(
                    tooltip: 'Set conversation language for everyone',
                    color: Palette.inkRaised,
                    onSelected: _setAllLanguage,
                    itemBuilder: (_) => [
                      for (final s in SpeakStyle.values)
                        PopupMenuItem<SpeakStyle>(
                          value: s,
                          child: Text(
                            s.label,
                            style: TextStyle(
                              color: _sharedStyle == s ? Palette.bone : Palette.muted,
                              fontWeight: _sharedStyle == s ? FontWeight.w600 : FontWeight.normal,
                            ),
                          ),
                        ),
                    ],
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                      decoration: BoxDecoration(
                        color: Palette.inkRaised,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: Palette.inkLine),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.translate_rounded, size: 14, color: Palette.bone),
                          const SizedBox(width: 4),
                          Text(
                            _sharedStyle?.label ?? 'Lang',
                            style: const TextStyle(fontSize: 12, color: Palette.bone),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  InkWell(
                    borderRadius: BorderRadius.circular(14),
                    onTap: _toggleSfx,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                      decoration: BoxDecoration(
                        color: Palette.inkRaised,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: Palette.inkLine),
                      ),
                      child: Text(
                        _sfxMuted ? '🔇 SFX' : '🔊 SFX',
                        style: TextStyle(fontSize: 12, color: _sfxMuted ? Palette.muted : Palette.bone),
                      ),
                    ),
                  ),
                ],
              ),
              ),
            ),

            // Hovering N-object stage + floating emoji reactions (auto-collapses while keyboard is open)
            if (!keyboardOpen)
              SizedBox(
                height: stageHeight,
                child: ValueListenableBuilder<int>(
                  valueListenable: _stageTick,
                  builder: (_, _, _) => _buildStage(still, stageHeight, size.width),
                ),
              ),

            // Group transcript (tap to replay, long-press to share Quote Card)
            Expanded(
              child: ListView.builder(
                reverse: true,
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
                itemCount: _turns.length,
                itemBuilder: (context, i) {
                  final turn = _turns[_turns.length - 1 - i];
                  if (turn.speakerIndex == -1) {
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: Center(
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                          decoration: BoxDecoration(
                            color: Palette.inkLine,
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: Text(
                            turn.text,
                            textAlign: TextAlign.center,
                            style: const TextStyle(fontSize: 13, color: Palette.bone),
                          ),
                        ),
                      ),
                    );
                  }
                  final p = _personas[turn.speakerIndex];
                  final accent = Palette.accent(p.category);
                  final alignRight = turn.speakerIndex.isOdd;
                  final waiting = turn.streaming && turn.text.trim().isEmpty;
                  final crown = _mvpIndex == turn.speakerIndex ? '👑 ' : '';
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 5),
                    child: Align(
                      alignment: alignRight ? Alignment.centerRight : Alignment.centerLeft,
                      child: ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: size.width * 0.80),
                        child: Material(
                          color: Palette.inkRaised,
                          borderRadius: BorderRadius.circular(18),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(18),
                            onTap: () => _replayTurn(turn),
                            onLongPress: () => _shareTurn(turn),
                            child: Container(
                              padding: const EdgeInsets.fromLTRB(14, 9, 14, 10),
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(18),
                                border: Border.all(color: accent.withValues(alpha: 0.35)),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    '$crown${p.characterName} · ${p.speakStyle.label}',
                                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: accent),
                                  ),
                                  const SizedBox(height: 3),
                                  if (waiting)
                                    const ThinkingOrb(state: OrbState.composing, size: 22, theme: OrbTheme.dark)
                                  else
                                    Text(
                                      turn.text,
                                      style: const TextStyle(
                                        fontFamily: voiceFont,
                                        fontSize: 17,
                                        height: 1.32,
                                        color: Palette.bone,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),

            // Live Crowd Reaction bar + Party Modes (hidden while typing so keyboard never overflows)
            if (!keyboardOpen) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    for (final r in _crowdReactions)
                      InkWell(
                        borderRadius: BorderRadius.circular(16),
                        onTap: () => _triggerReaction(r.emoji, r.hint, r.sfx),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                          decoration: BoxDecoration(
                            color: Palette.inkRaised,
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(color: Palette.inkLine),
                          ),
                          child: Text(r.emoji, style: const TextStyle(fontSize: 17)),
                        ),
                      ),
                  ],
                ),
              ),

              SizedBox(
                height: 34,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  itemCount: _partyModes.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 8),
                  itemBuilder: (_, i) {
                    final mode = _partyModes[i];
                    return ActionChip(
                      visualDensity: VisualDensity.compact,
                      backgroundColor: Palette.inkRaised,
                      side: const BorderSide(color: Palette.inkLine),
                      label: Text(mode.label, style: const TextStyle(fontSize: 12, color: Palette.bone)),
                      onPressed: () => _triggerPartyMode(mode),
                    );
                  },
                ),
              ),
              const SizedBox(height: 6),
            ],

            // Human moderator voice + text composer
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
              child: ValueListenableBuilder<bool>(
                valueListenable: _speech.listening,
                builder: (context, listening, _) => Row(
                  children: [
                    Expanded(
                      child: Container(
                        constraints: const BoxConstraints(minHeight: 46),
                        padding: const EdgeInsets.symmetric(horizontal: 14),
                        decoration: BoxDecoration(
                          color: Palette.inkRaised,
                          borderRadius: BorderRadius.circular(23),
                          border: Border.all(color: listening ? Palette.bone.withValues(alpha: 0.4) : Palette.inkLine),
                        ),
                        child: listening
                            ? ValueListenableBuilder<String>(
                                valueListenable: _speech.transcript,
                                builder: (_, words, _) => Align(
                                  alignment: Alignment.centerLeft,
                                  child: Text(
                                    words.isEmpty ? 'Listening to you…' : words,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 15,
                                      color: words.isEmpty ? Palette.muted : Palette.bone,
                                    ),
                                  ),
                                ),
                              )
                            : TextField(
                                controller: _nudgeController,
                                textInputAction: TextInputAction.send,
                                onSubmitted: (_) => _sendNudge(),
                                style: const TextStyle(fontSize: 15, color: Palette.bone),
                                decoration: const InputDecoration(
                                  isDense: true,
                                  border: InputBorder.none,
                                  contentPadding: EdgeInsets.symmetric(vertical: 12),
                                  hintText: 'Toss a topic to the group…',
                                  hintStyle: TextStyle(color: Palette.muted),
                                ),
                              ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Material(
                      color: listening ? Palette.bone : Palette.inkRaised,
                      shape: const CircleBorder(),
                      child: InkWell(
                        customBorder: const CircleBorder(),
                        onTap: _toggleMic,
                        child: SizedBox.square(
                          dimension: 46,
                          child: Icon(
                            listening ? Icons.stop_rounded : Icons.mic_rounded,
                            color: listening ? Palette.ink : Palette.bone,
                            size: 20,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Material(
                      color: Palette.bone,
                      shape: const CircleBorder(),
                      child: InkWell(
                        customBorder: const CircleBorder(),
                        onTap: () => _sendNudge(),
                        child: const SizedBox.square(
                          dimension: 46,
                          child: Icon(Icons.arrow_upward_rounded, color: Palette.ink, size: 22),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _GroupActor extends StatelessWidget {
  const _GroupActor({
    required this.object,
    required this.persona,
    required this.accent,
    required this.compact,
    required this.active,
    required this.speaking,
    required this.isMvp,
    required this.voiceLevel,
    required this.bob,
    required this.onTap,
    required this.onLongPress,
  });

  final SavedObject object;
  final Persona persona;
  final Color accent;
  final bool compact;
  final bool active;
  final bool speaking;
  final bool isMvp;
  final double voiceLevel;
  final double bob;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    final scale = active ? 1.0 + voiceLevel * 0.09 : 0.88;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      onLongPress: onLongPress,
      child: AnimatedOpacity(
        duration: const Duration(milliseconds: 220),
        opacity: active ? 1.0 : 0.56,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: compact ? 4 : 8, vertical: 2),
          child: Column(
            children: [
              Expanded(
                child: Stack(
                  alignment: Alignment.topCenter,
                  clipBehavior: Clip.none,
                  children: [
                    Center(
                      child: Transform.translate(
                        offset: Offset(0, bob),
                        child: Transform.scale(
                          scale: scale,
                          child: _CutoutView(cutout: object.cutout, accent: accent, glowing: speaking),
                        ),
                      ),
                    ),
                    if (isMvp)
                      Positioned(
                        top: -2,
                        child: Transform.translate(
                          offset: Offset(0, bob * 0.6),
                          child: const Text('👑', style: TextStyle(fontSize: 20)),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 2),
              Text(
                persona.characterName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: voiceFont,
                  fontSize: compact ? 15 : 18,
                  color: active ? Palette.bone : Palette.muted,
                ),
              ),
              Text(
                speaking ? '🎤 speaking…' : persona.speakStyle.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 10, color: active ? accent : Palette.muted),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CutoutView extends StatelessWidget {
  const _CutoutView({required this.cutout, required this.accent, required this.glowing});
  final Cutout cutout;
  final Color accent;
  final bool glowing;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: glowing
          ? BoxDecoration(
              shape: BoxShape.circle,
              boxShadow: [BoxShadow(color: accent.withValues(alpha: 0.35), blurRadius: 24, spreadRadius: 2)],
            )
          : null,
      child: cutout.masked
          ? Image.memory(cutout.png, fit: BoxFit.contain, gaplessPlayback: true)
          : ClipRRect(
              borderRadius: BorderRadius.circular(18),
              child: Image.memory(cutout.png, fit: BoxFit.cover, gaplessPlayback: true),
            ),
    );
  }
}
