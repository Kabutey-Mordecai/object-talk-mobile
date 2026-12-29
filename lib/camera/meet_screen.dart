import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_thinking_orbs/flutter_thinking_orbs.dart';

import '../ai/gemini.dart';
import '../ai/persona.dart';
import '../storage/object_store.dart';
import '../ui/quote_card.dart';
import '../ui/theme.dart';
import '../vision/cutout.dart';
import '../voice/khaya_tts.dart';
import '../voice/voice.dart';
import '../voice/yarn_tts.dart';

class _GroupTurn {
  _GroupTurn({required this.speakerIndex, required this.text, this.streaming = false});

  /// 0..N-1 = participant index, -1 = human host nudge.
  final int speakerIndex;
  String text;
  bool streaming;
}

/// Group chat stage where 2 to 4 scanned objects hover together and banter,
/// form alliances, roast each other, and debate in distinct voices while you
/// moderate via voice, text, or by tapping any object to pass the mic.
class MeetScreen extends StatefulWidget {
  const MeetScreen({super.key, required this.participants});

  final List<SavedObject> participants;

  @override
  State<MeetScreen> createState() => _MeetScreenState();
}

class _MeetScreenState extends State<MeetScreen> with SingleTickerProviderStateMixin {
  static const _maxAutoTurns = 12;

  final _voice = Voice();
  final _speech = SpeechInput();
  final _nudgeController = TextEditingController();
  final _turns = <_GroupTurn>[];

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
  int _autoTurnsSinceHuman = 0;
  bool _generating = false;
  bool _autoPlay = true;
  bool _autoPausedByLimit = false;
  bool _waitingForSpeech = false;
  bool _disposed = false;
  String? _pendingNudge;
  SpeakStyle? _sharedStyle;

  int get _count => widget.participants.length;

  @override
  void initState() {
    super.initState();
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
      _stageTick.value++;
    })
      ..start();
    unawaited(_runNextTurn());
  }

  static const _partyModes = <({String label, String prompt})>[
    (label: 'Roast Circle', prompt: 'Everyone gang up and playfully roast one object in the room!'),
    (label: 'House Courtroom', prompt: 'Put one object on trial for being the laziest in the house!'),
    (label: 'Who’s the Favorite?', prompt: 'Debate who the human actually loves most!'),
    (label: 'Drop a Secret', prompt: 'Reveal an embarrassing secret about what you have seen in this house!'),
  ];

  String _groupContext(int selfIndex) {
    final others = <String>[];
    for (var i = 0; i < _count; i++) {
      if (i == selfIndex) continue;
      final p = _personas[i];
      others.add('${p.characterName} (${p.identifiedAs}: ${p.description})');
    }
    return '''
SPECIAL MOMENT — GROUP CHAT WITH OTHER OBJECTS IN THE ROOM:
You are hanging out live with ${others.join('; ')}.
Treat this like a lively, hilarious group of friends / friendly rivals bantering in real life:
- React to what the others in the room just said — form cheeky alliances, playfully ragebait or roast someone by name, defend yourself, or jump in with a hot take.
- Keep it witty, warm, and genuinely funny (2 to 3 punchy spoken sentences, plain spoken text, no markdown, no name prefix).
''';
  }

  @override
  void dispose() {
    _disposed = true;
    _voice.speaking.removeListener(_onSpeakingChanged);
    _ticker.dispose();
    _stageTick.dispose();
    _speech.dispose();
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
        // Calm 1.3 s conversational beat so 3–4 objects respect free-tier RPM.
        Future<void>.delayed(const Duration(milliseconds: 1300), () {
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

  Future<void> _runNextTurn() async {
    if (_generating || _disposed) return;
    final speakerIdx = _forcedNextSpeaker ?? _nextSpeaker;
    _forcedNextSpeaker = null;

    final speakerPersona = _personas[speakerIdx];
    final chat = _chats[speakerIdx];
    final othersNames = [
      for (var i = 0; i < _count; i++)
        if (i != speakerIdx) _personas[i].characterName,
    ].join(', ');

    final nudge = _pendingNudge;
    _pendingNudge = null;
    final transcript = _recentTranscript(speakerIdx);

    final langRule = speakerPersona.speakStyle == SpeakStyle.english
        ? ''
        : ' IMPORTANT: Reply STRICTLY in ${speakerPersona.speakStyle.label} ONLY — do NOT switch to English or include English translations.';

    final String prompt;
    if (nudge != null && nudge.isNotEmpty) {
      prompt = transcript.isEmpty
          ? 'The human host just threw a topic to the group ($othersNames and you): "$nudge". Kick off the reaction in character!$langRule'
          : 'Recent group chat:\n$transcript\n\nThe human host just said: "$nudge". Jump in and reply in character!$langRule';
    } else if (transcript.isEmpty) {
      prompt = 'You just noticed $othersNames hovering right next to you in a group chat! '
          'Introduce yourself and kick off a fun, cheeky conversation with the room.$langRule';
    } else {
      prompt = 'Here is what the room just said:\n$transcript\n\n'
          'Jump in as ${speakerPersona.characterName} — react directly to them in character!$langRule';
    }

    final turn = _GroupTurn(speakerIndex: speakerIdx, text: '', streaming: true);
    setState(() {
      _generating = true;
      _activeSpeaker = speakerIdx;
      _autoPausedByLimit = false;
      _turns.add(turn);
    });

    final raw = StringBuffer();
    try {
      await for (final chunk in chat.reply(prompt)) {
        if (_disposed) return;
        raw.write(chunk);
        setState(() => turn.text = displayText(raw.toString()));
      }
    } catch (e) {
      debugPrint('Group turn failed: $e');
      if (mounted && turn.text.isEmpty) {
        setState(() => turn.text = 'Hold on, I lost my train of thought.');
      }
    } finally {
      if (!_disposed && mounted) {
        setState(() {
          turn.streaming = false;
          _generating = false;
          _nextSpeaker = (speakerIdx + 1) % _count;
          _autoTurnsSinceHuman++;
        });
        final spoken = raw.toString().trim();
        if (spoken.isNotEmpty) {
          _speakAs(speakerIdx, spoken, triggerNext: true);
          // Safety fallback only if Voice completely finishes without speaking.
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

  void _speakAs(int speakerIdx, String text, {required bool triggerNext}) {
    _voice
      ..persona = _personas[speakerIdx]
      ..yarnVoiceOverride = _yarnVoices[speakerIdx]
      ..khayaSpeakerOverride = _khayaSpeakers[speakerIdx];
    _waitingForSpeech = triggerNext;
    _voice.enqueue(text);
  }

  void _passMicTo(int index) {
    if (_disposed || _generating) return;
    HapticFeedback.selectionClick();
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
    } else if (!_generating && !_voice.isBusy) {
      unawaited(_runNextTurn());
    }
  }

  String get _roomTitle {
    if (_count == 2) return '${_personas[0].characterName} & ${_personas[1].characterName}';
    return '${_personas[0].characterName}, ${_personas[1].characterName} +${_count - 2}';
  }

  Widget _buildStage(bool still) {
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
          voiceLevel: _activeSpeaker == i ? _voiceLevel : 0,
          bob: still ? 0 : math.sin((secs + i * 0.9) * 2 * math.pi / (3.1 + i * 0.15)) * 6,
          onTap: () => _passMicTo(i),
        ),
      );
    }

    if (_count <= 3) {
      return Row(children: [for (var i = 0; i < _count; i++) actor(i)]);
    }
    return Column(
      children: [
        Expanded(child: Row(children: [actor(0), actor(1)])),
        Expanded(child: Row(children: [actor(2), actor(3)])),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final still = MediaQuery.disableAnimationsOf(context);
    final stageHeight = MediaQuery.sizeOf(context).height * (_count == 4 ? 0.34 : 0.28);

    return Scaffold(
      backgroundColor: Palette.ink,
      body: SafeArea(
        child: Column(
          children: [
            // Top bar
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 8, 12, 4),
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
                            engine.isEmpty ? 'Tap any object to pass the mic' : 'Tap to pass mic · $engine',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 11, color: Palette.muted),
                          ),
                        ),
                      ],
                    ),
                  ),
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
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                      decoration: BoxDecoration(
                        color: Palette.inkRaised,
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.translate_rounded, size: 15, color: Palette.bone),
                          const SizedBox(width: 4),
                          Text(
                            _sharedStyle?.label ?? 'Lang',
                            style: const TextStyle(fontSize: 12, color: Palette.bone),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      backgroundColor: Palette.inkRaised,
                      foregroundColor: Palette.bone,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                    ),
                    onPressed: _toggleAutoPlay,
                    icon: Icon(_autoPlay ? Icons.pause_rounded : Icons.play_arrow_rounded, size: 18),
                    label: Text(
                      _autoPlay ? 'Pause' : (_autoPausedByLimit ? 'Keep going' : 'Resume'),
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                ],
              ),
            ),

            // Hovering N-object stage (rebuilds only this band at 60fps)
            SizedBox(
              height: stageHeight,
              child: ValueListenableBuilder<int>(
                valueListenable: _stageTick,
                builder: (_, _, _) => _buildStage(still),
              ),
            ),

            // Group transcript (tap any bubble to replay, long-press to share)
            Expanded(
              child: ListView.builder(
                reverse: true,
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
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
                            'You: ${turn.text}',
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
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 5),
                    child: Align(
                      alignment: alignRight ? Alignment.centerRight : Alignment.centerLeft,
                      child: ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.80),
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
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        '${p.characterName} · ${p.speakStyle.label}',
                                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: accent),
                                      ),
                                    ],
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

            // 1-tap Group Party Mode chips
            SizedBox(
              height: 36,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                itemCount: _partyModes.length,
                separatorBuilder: (_, _) => const SizedBox(width: 8),
                itemBuilder: (_, i) {
                  final mode = _partyModes[i];
                  return ActionChip(
                    backgroundColor: Palette.inkRaised,
                    side: const BorderSide(color: Palette.inkLine),
                    label: Text(mode.label, style: const TextStyle(fontSize: 12, color: Palette.bone)),
                    onPressed: () => _sendNudge(mode.prompt),
                  );
                },
              ),
            ),
            const SizedBox(height: 6),

            // Human moderator voice + text composer
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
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
    required this.voiceLevel,
    required this.bob,
    required this.onTap,
  });

  final SavedObject object;
  final Persona persona;
  final Color accent;
  final bool compact;
  final bool active;
  final bool speaking;
  final double voiceLevel;
  final double bob;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scale = active ? 1.0 + voiceLevel * 0.09 : 0.88;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: AnimatedOpacity(
        duration: const Duration(milliseconds: 220),
        opacity: active ? 1.0 : 0.56,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: compact ? 4 : 8, vertical: 2),
          child: Column(
            children: [
              Expanded(
                child: Transform.translate(
                  offset: Offset(0, bob),
                  child: Transform.scale(
                    scale: scale,
                    child: _CutoutView(cutout: object.cutout, accent: accent, glowing: speaking),
                  ),
                ),
              ),
              const SizedBox(height: 3),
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
                speaking ? 'speaking…' : persona.speakStyle.label,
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
