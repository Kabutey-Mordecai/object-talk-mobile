import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_thinking_orbs/flutter_thinking_orbs.dart';

import '../ai/gemini.dart';
import '../ai/persona.dart';
import '../storage/object_store.dart';
import '../ui/theme.dart';
import '../vision/cutout.dart';
import '../voice/voice.dart';

class _MeetTurn {
  _MeetTurn({required this.speakerIndex, required this.text, this.streaming = false});

  /// 0 = first object, 1 = second object, -1 = human director nudge.
  final int speakerIndex;
  String text;
  bool streaming;
}

/// Stage where two scanned objects hover side-by-side and talk to each other
/// in their own Gemini voices while you listen or toss in topics.
class MeetScreen extends StatefulWidget {
  const MeetScreen({super.key, required this.first, required this.second});

  final SavedObject first;
  final SavedObject second;

  @override
  State<MeetScreen> createState() => _MeetScreenState();
}

class _MeetScreenState extends State<MeetScreen> with SingleTickerProviderStateMixin {
  final _voice = Voice();
  final _speech = SpeechInput();
  final _nudgeController = TextEditingController();
  final _turns = <_MeetTurn>[];

  late Persona _personaA = widget.first.persona;
  late Persona _personaB = widget.second.persona;
  late final PersonaChat _chatA;
  late final PersonaChat _chatB;
  late final Ticker _ticker;
  final _stageTick = ValueNotifier<int>(0);
  SpeakStyle? _sharedStyle;

  Persona _persona(int i) => i == 0 ? _personaA : _personaB;

  Duration _elapsed = Duration.zero;
  double _voiceLevel = 0;
  int _activeSpeaker = 0;
  int _nextSpeaker = 0;
  bool _generating = false;
  bool _autoPlay = true;
  bool _waitingForSpeech = false;
  bool _disposed = false;
  String? _pendingNudge;

  SavedObject _obj(int i) => i == 0 ? widget.first : widget.second;

  @override
  void initState() {
    super.initState();
    _chatA = PersonaChat(
      widget.first.persona,
      photo: widget.first.chatPhoto,
      mimeType: 'image/png',
      extraSystemContext: _meetContext(widget.second.persona),
    );
    _chatB = PersonaChat(
      widget.second.persona,
      photo: widget.second.chatPhoto,
      mimeType: 'image/png',
      extraSystemContext: _meetContext(widget.first.persona),
    );
    _voice.speaking.addListener(_onSpeakingChanged);
    _ticker = createTicker((elapsed) {
      if (!mounted) return;
      _elapsed = elapsed;
      _voiceLevel += (_voice.level - _voiceLevel) * 0.35;
      _stageTick.value++;
    })
      ..start();
    // Kick off the first exchange right away.
    unawaited(_runNextTurn());
  }

  static const _quickTopics = [
    'Roast each other!',
    'Who is more useful?',
    'Who is the favorite?',
    'Drop a hot take!',
  ];

  static String _meetContext(Persona other) => '''
SPECIAL MOMENT — YOU JUST MET ANOTHER OBJECT:
You are face-to-face with ${other.characterName}, a ${other.identifiedAs} (${other.description}).
Treat this like two lively, opinionated friends (or friendly rivals) bantering in real life:
- Laugh, tease, playfully ragebait ${other.characterName} with cheeky hot takes, brag about your own life, and debate who has the harder job or deserves more respect from your human.
- Build on what ${other.characterName} just said ("Yes, and…" or playful pushback) — never sound stiff or overly polite.
- Keep it lighthearted, witty, and genuinely funny (2 to 4 expressive spoken sentences, plain spoken text, no markdown, no name prefix).
''';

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
        // Natural conversational beat before the other object replies.
        Future<void>.delayed(const Duration(milliseconds: 1100), () {
          if (!_disposed && mounted && _autoPlay && !_generating && !_voice.isBusy) {
            unawaited(_runNextTurn());
          }
        });
      }
    }
  }

  Future<void> _runNextTurn() async {
    if (_generating || _disposed) return;
    final speakerIdx = _nextSpeaker;
    final otherIdx = 1 - speakerIdx;
    final speakerPersona = _persona(speakerIdx);
    final otherPersona = _persona(otherIdx);
    final chat = speakerIdx == 0 ? _chatA : _chatB;

    final lastOtherLine = _turns.lastWhere(
      (t) => t.speakerIndex == otherIdx && t.text.trim().isNotEmpty,
      orElse: () => _MeetTurn(speakerIndex: -1, text: ''),
    );

    final nudge = _pendingNudge;
    _pendingNudge = null;

    final langRule = speakerPersona.speakStyle == SpeakStyle.english
        ? ''
        : ' IMPORTANT: Reply STRICTLY in ${speakerPersona.speakStyle.label} ONLY — do NOT switch to English or include English translations.';

    final String prompt;
    if (nudge != null && nudge.isNotEmpty) {
      prompt = 'The human holding the phone just said to you both: "$nudge". '
          'Respond in character to ${otherPersona.characterName}!$langRule';
    } else if (lastOtherLine.text.isEmpty) {
      prompt = 'You just noticed ${otherPersona.characterName} (a ${otherPersona.identifiedAs}) hovering right next to you! '
          'Introduce yourself and start a fun conversation with them.$langRule';
    } else {
      prompt = '${otherPersona.characterName} just said to you: "${lastOtherLine.text}"\n'
          'Reply directly to ${otherPersona.characterName} in character.$langRule';
    }

    final turn = _MeetTurn(speakerIndex: speakerIdx, text: '', streaming: true);
    setState(() {
      _generating = true;
      _activeSpeaker = speakerIdx;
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
      debugPrint('Meet turn failed: $e');
      if (mounted && turn.text.isEmpty) {
        setState(() => turn.text = 'Hold on, I lost my train of thought.');
      }
    } finally {
      if (!_disposed && mounted) {
        setState(() {
          turn.streaming = false;
          _generating = false;
          _nextSpeaker = otherIdx;
        });
        final spoken = raw.toString().trim();
        if (spoken.isNotEmpty) {
          _voice.persona = speakerPersona;
          _waitingForSpeech = true;
          _voice.enqueue(spoken);
          // Safety fallback only if Voice completely finishes without speaking.
          Future<void>.delayed(const Duration(seconds: 9), () {
            if (!_disposed && mounted && _waitingForSpeech && !_voice.isBusy && _autoPlay && !_generating) {
              _waitingForSpeech = false;
              unawaited(_runNextTurn());
            }
          });
        }
      }
    }
  }

  void _sendNudge([String? spoken]) {
    final text = (spoken ?? _nudgeController.text).trim();
    if (text.isEmpty) return;
    HapticFeedback.selectionClick();
    if (spoken == null) _nudgeController.clear();
    _voice.stop();
    _waitingForSpeech = false;
    setState(() {
      _turns.add(_MeetTurn(speakerIndex: -1, text: text));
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

  void _setBothLanguage(SpeakStyle style) {
    HapticFeedback.selectionClick();
    _voice.stop();
    _waitingForSpeech = false;
    setState(() {
      _sharedStyle = style;
      _personaA = _personaA.copyWith(speakStyle: style);
      _personaB = _personaB.copyWith(speakStyle: style);
    });
    _chatA.updatePersona(_personaA);
    _chatB.updatePersona(_personaB);
    if (_autoPlay && !_generating) unawaited(_runNextTurn());
  }

  void _toggleAutoPlay() {
    HapticFeedback.selectionClick();
    setState(() => _autoPlay = !_autoPlay);
    if (!_autoPlay) {
      _voice.stop();
      _waitingForSpeech = false;
    } else if (!_generating && !_voice.isBusy) {
      unawaited(_runNextTurn());
    }
  }

  @override
  Widget build(BuildContext context) {
    final accentA = Palette.accent(widget.first.persona.category);
    final accentB = Palette.accent(widget.second.persona.category);
    final still = MediaQuery.disableAnimationsOf(context);

    return Scaffold(
      backgroundColor: Palette.ink,
      body: SafeArea(
        child: Column(
          children: [
            // Top bar
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
              child: Row(
                children: [
                  IconButton(
                    icon: const Icon(Icons.arrow_back_rounded, color: Palette.bone),
                    onPressed: () => Navigator.pop(context),
                    tooltip: 'Back',
                  ),
                  Expanded(
                    child: Text(
                      '${widget.first.persona.characterName} & ${widget.second.persona.characterName}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontFamily: voiceFont, fontSize: 22, color: Palette.bone),
                    ),
                  ),
                  PopupMenuButton<SpeakStyle>(
                    tooltip: 'Set conversation language for both objects',
                    color: Palette.inkRaised,
                    onSelected: _setBothLanguage,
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
                          const Icon(Icons.translate_rounded, size: 16, color: Palette.bone),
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
                    label: Text(_autoPlay ? 'Pause' : 'Resume', style: const TextStyle(fontSize: 13)),
                  ),
                ],
              ),
            ),

            // Side-by-side hovering object stage (rebuilds only this band at 60fps)
            SizedBox(
              height: MediaQuery.sizeOf(context).height * 0.30,
              child: ValueListenableBuilder<int>(
                valueListenable: _stageTick,
                builder: (context, _, _) {
                  final secs = _elapsed.inMicroseconds / 1e6;
                  return Row(
                    children: [
                      Expanded(
                        child: _MeetActor(
                          object: widget.first,
                          accent: accentA,
                          active: _activeSpeaker == 0,
                          speaking: _activeSpeaker == 0 && _voice.speaking.value,
                          voiceLevel: _activeSpeaker == 0 ? _voiceLevel : 0,
                          bob: still ? 0 : math.sin(secs * 2 * math.pi / 3.2) * 7,
                        ),
                      ),
                      Expanded(
                        child: _MeetActor(
                          object: widget.second,
                          accent: accentB,
                          active: _activeSpeaker == 1,
                          speaking: _activeSpeaker == 1 && _voice.speaking.value,
                          voiceLevel: _activeSpeaker == 1 ? _voiceLevel : 0,
                          bob: still ? 0 : math.sin((secs + 1.4) * 2 * math.pi / 3.4) * 7,
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),

            // Transcript
            Expanded(
              child: DecoratedBox(
                decoration: const BoxDecoration(
                  color: Palette.inkRaised,
                  borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
                ),
                child: Column(
                  children: [
                    Expanded(
                      child: ListView.builder(
                        reverse: true,
                        padding: const EdgeInsets.fromLTRB(14, 14, 14, 10),
                        itemCount: _turns.length,
                        itemBuilder: (context, i) {
                          final turn = _turns[_turns.length - 1 - i];
                          if (turn.speakerIndex == -1) {
                            return Padding(
                              padding: const EdgeInsets.symmetric(vertical: 6),
                              child: Center(
                                child: DecoratedBox(
                                  decoration: BoxDecoration(
                                    color: Palette.ink,
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                                    child: Text(
                                      'Topic: ${turn.text}',
                                      style: const TextStyle(fontSize: 13, color: Palette.muted),
                                    ),
                                  ),
                                ),
                              ),
                            );
                          }
                          final isFirst = turn.speakerIndex == 0;
                          final obj = _obj(turn.speakerIndex);
                          final accent = isFirst ? accentA : accentB;
                          final waiting = turn.streaming && turn.text.trim().isEmpty;
                          return Padding(
                            padding: const EdgeInsets.symmetric(vertical: 5),
                            child: Row(
                              mainAxisAlignment: isFirst ? MainAxisAlignment.start : MainAxisAlignment.end,
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                if (isFirst) ...[
                                  _MiniCutout(cutout: obj.cutout, size: 28),
                                  const SizedBox(width: 8),
                                ],
                                Flexible(
                                  child: Container(
                                    constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.72),
                                    padding: const EdgeInsets.fromLTRB(14, 9, 14, 10),
                                    decoration: BoxDecoration(
                                      color: Color.alphaBlend(accent.withValues(alpha: 0.16), Palette.ink),
                                      borderRadius: BorderRadius.circular(18),
                                    ),
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          obj.persona.characterName,
                                          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: accent),
                                        ),
                                        const SizedBox(height: 2),
                                        waiting
                                            ? const ThinkingOrb(state: OrbState.composing, size: 22, theme: OrbTheme.dark)
                                            : Text(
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
                                if (!isFirst) ...[
                                  const SizedBox(width: 8),
                                  _MiniCutout(cutout: obj.cutout, size: 28),
                                ],
                              ],
                            ),
                          );
                        },
                      ),
                    ),
                    // Quick fun debate chips
                    SizedBox(
                      height: 38,
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        itemCount: _quickTopics.length,
                        separatorBuilder: (_, _) => const SizedBox(width: 8),
                        itemBuilder: (context, i) => ActionChip(
                          label: Text(_quickTopics[i], style: const TextStyle(fontSize: 12, color: Palette.bone)),
                          backgroundColor: Palette.ink,
                          side: const BorderSide(color: Palette.inkLine),
                          visualDensity: VisualDensity.compact,
                          onPressed: () => _sendNudge(_quickTopics[i]),
                        ),
                      ),
                    ),
                    // Nudge bar with voice mic + text input
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 6, 12, 12),
                      child: ValueListenableBuilder<bool>(
                        valueListenable: _speech.listening,
                        builder: (context, listening, _) => ValueListenableBuilder<TextEditingValue>(
                          valueListenable: _nudgeController,
                          builder: (context, value, _) {
                            final hasText = value.text.trim().isNotEmpty;
                            return Row(
                              children: [
                                Expanded(
                                  child: listening
                                      ? Container(
                                          height: 44,
                                          padding: const EdgeInsets.symmetric(horizontal: 14),
                                          decoration: BoxDecoration(
                                            color: Palette.ink,
                                            borderRadius: BorderRadius.circular(22),
                                          ),
                                          child: ValueListenableBuilder<String>(
                                            valueListenable: _speech.transcript,
                                            builder: (context, heard, _) => Row(
                                              children: [
                                                const ThinkingOrb(state: OrbState.listening, size: 20, theme: OrbTheme.dark),
                                                const SizedBox(width: 10),
                                                Expanded(
                                                  child: Text(
                                                    heard.isEmpty ? 'Speak a topic for them…' : heard,
                                                    maxLines: 1,
                                                    overflow: TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                      fontSize: 15,
                                                      color: heard.isEmpty ? Palette.muted : Palette.bone,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        )
                                      : TextField(
                                          controller: _nudgeController,
                                          onSubmitted: (_) => _sendNudge(),
                                          textInputAction: TextInputAction.send,
                                          style: const TextStyle(fontSize: 15, color: Palette.bone),
                                          cursorColor: Palette.bone,
                                          decoration: InputDecoration(
                                            hintText: 'Say or type a topic to debate…',
                                            hintStyle: const TextStyle(color: Palette.muted),
                                            filled: true,
                                            fillColor: Palette.ink,
                                            isDense: true,
                                            contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                                            border: OutlineInputBorder(
                                              borderRadius: BorderRadius.circular(22),
                                              borderSide: BorderSide.none,
                                            ),
                                          ),
                                        ),
                                ),
                                const SizedBox(width: 8),
                                Material(
                                  color: (listening || hasText) ? Palette.bone : Palette.ink,
                                  shape: const CircleBorder(),
                                  child: InkWell(
                                    customBorder: const CircleBorder(),
                                    onTap: listening ? _toggleMic : (hasText ? _sendNudge : _toggleMic),
                                    child: SizedBox.square(
                                      dimension: 44,
                                      child: Icon(
                                        listening
                                            ? Icons.stop_rounded
                                            : (hasText ? Icons.arrow_upward_rounded : Icons.mic_rounded),
                                        color: (listening || hasText) ? Palette.ink : Palette.bone,
                                        size: 20,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            );
                          },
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

class _MeetActor extends StatelessWidget {
  const _MeetActor({
    required this.object,
    required this.accent,
    required this.active,
    required this.speaking,
    required this.voiceLevel,
    required this.bob,
  });

  final SavedObject object;
  final Color accent;
  final bool active;
  final bool speaking;
  final double voiceLevel;
  final double bob;

  @override
  Widget build(BuildContext context) {
    final scale = active ? 1.04 : 0.90;
    return AnimatedOpacity(
      duration: const Duration(milliseconds: 260),
      opacity: active ? 1.0 : 0.58,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 8, 14, 4),
              child: Transform.translate(
                offset: Offset(0, bob),
                child: Transform(
                  alignment: Alignment.bottomCenter,
                  transform: Matrix4.identity()
                    ..scaleByDouble((1 - 0.03 * voiceLevel) * scale, (1 + 0.07 * voiceLevel) * scale, 1, 1),
                  child: object.cutout.masked
                      ? Image.memory(object.cutout.png, fit: BoxFit.contain, gaplessPlayback: true)
                      : ClipRRect(
                          borderRadius: BorderRadius.circular(18),
                          child: Image.memory(object.cutout.png, fit: BoxFit.contain, gaplessPlayback: true),
                        ),
                ),
              ),
            ),
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: speaking ? accent : Palette.inkLine,
                ),
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  object.persona.characterName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: voiceFont,
                    fontSize: 18,
                    color: active ? Palette.bone : Palette.muted,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
        ],
      ),
    );
  }
}

class _MiniCutout extends StatelessWidget {
  const _MiniCutout({required this.cutout, required this.size});
  final Cutout cutout;
  final double size;

  @override
  Widget build(BuildContext context) {
    final img = cutout.masked
        ? Image.memory(cutout.png, fit: BoxFit.contain, gaplessPlayback: true)
        : ClipOval(child: Image.memory(cutout.png, fit: BoxFit.cover, gaplessPlayback: true));
    return SizedBox.square(dimension: size, child: Center(child: img));
  }
}
