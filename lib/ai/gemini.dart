
import 'dart:async';

import 'package:firebase_ai/firebase_ai.dart';
import 'package:flutter/foundation.dart';

import 'persona.dart';

/// Firebase AI Logic for every AI call: identification, in-character chat and
/// Gemini text-to-speech. Auth is Firebase Auth + App Check, so no API key
/// ships in the app and there is no custom backend.
/// Chat & vision models in order of preference. `gemini-3.8-flash` first for
/// the richest, wittiest character personas (matching the original codelab),
/// with `gemini-3.5-flash-lite` as a fallback if 3.8 hits free-tier rate limits.
@visibleForTesting
const chatModels = ['gemini-3.8-flash', 'gemini-3.5-flash-lite'];

/// TTS models in order of preference. 3.1 first because it accepts a spoken-style
/// direction prefix (so character accents and tone come through without being
/// read aloud); 2.5 preview TTS and 3.8 stay as fallbacks.
@visibleForTesting
const ttsModels = [
  'gemini-3.1-flash-tts-preview',
  'gemini-2.5-flash-preview-tts',
  'gemini-3.8-flash-tts',
  'gemini-3.8-flash-lite-tts',
];

/// Whether [model] takes a delivery direction in the text, rather than
/// reading its whole input aloud (3.8 does the latter).
bool _takesDirection(String model) => model.startsWith('gemini-3.1') || model.startsWith('gemini-2.5');

/// Builds the text input sent to [modelName] for [persona].
@visibleForTesting
String ttsPromptForModel(String modelName, String text, Persona persona) => _takesDirection(modelName)
    ? 'Say this as ${persona.characterName}, in a ${persona.voiceDirection} voice, '
        'casually, like talking to a friend:\n$text'
    : text;

/// The TTS model in use once one has worked, for logs and the smoke test.
String? get ttsModel => _tts?.$2;

/// Cached (backend, model, expiresAt) pair. Primary models cache indefinitely
/// (`expiresAt == null`); fallback models expire after [_fallbackTtl] so the
/// session automatically recovers once a transient free-tier rate limit clears.
(FirebaseAI, String, DateTime?)? _chatBackend;
final _exhaustedChatModels = <String>{};
const _fallbackTtl = Duration(minutes: 2);
const _identifyTimeout = Duration(seconds: 22);

(FirebaseAI, String)? _activeChatBackend() {
  final cached = _chatBackend;
  if (cached == null) return null;
  if (cached.$3 != null && DateTime.now().isAfter(cached.$3!)) {
    _chatBackend = null;
    return null;
  }
  return (cached.$1, cached.$2);
}

/// Backends in order: Gemini Developer API (works on free Spark plan) first,
/// then Agent Platform / Vertex AI (Blaze plan) unless already known disabled.
bool _agentPlatformDisabled = false;
List<FirebaseAI> get _backends => [
      FirebaseAI.googleAI(),
      if (!_agentPlatformDisabled) FirebaseAI.agentPlatform(),
    ];

void _noteBackendError(FirebaseAI ai, Object e) {
  final msg = e.toString().toLowerCase();
  if (msg.contains('agent platform api has not been used') || msg.contains('aiplatform.googleapis.com')) {
    _agentPlatformDisabled = true;
  }
}

/// Gemini 3.5 Flash Lite supports `minimal` thinking for fastest chat replies;
/// `gemini-3.8-flash` requires at least `low`.
ThinkingConfig? _thinkingFor(String modelName) {
  if (modelName.startsWith('gemini-3.5')) {
    return ThinkingConfig.withThinkingLevel(ThinkingLevel.minimal);
  }
  if (modelName.startsWith('gemini-3')) {
    return ThinkingConfig.withThinkingLevel(ThinkingLevel.low);
  }
  return null;
}

/// A reply that goes quiet this long is treated as dropped, not left spinning.
const _replyStall = Duration(seconds: 25);

/// Identify the object in [image] and cast its character.
/// Throws [NotIdentifiedException] or [PersonaFormatException].
Future<Persona> identifyObject(
  Uint8List image, {
  required String mimeType,
  SpeakStyle speakStyle = SpeakStyle.english,
}) async {
  Future<Persona> run(FirebaseAI ai, String modelName) async {
    final model = ai.generativeModel(
      model: modelName,
      generationConfig: GenerationConfig(
        // Warm enough for an original character, cool enough for valid JSON.
        temperature: 0.9,
        maxOutputTokens: 1200,
        responseMimeType: 'application/json',
        thinkingConfig: _thinkingFor(modelName),
      ),
    );
    final clock = Stopwatch()..start();
    final response = await model.generateContent([
      Content.multi([TextPart(identificationPromptFor(speakStyle)), InlineDataPart(mimeType, image)]),
    ]).timeout(_identifyTimeout);
    debugPrint('timing identify ($modelName): ${clock.elapsedMilliseconds} ms');
    final text = response.text;
    if (text == null || text.isEmpty) {
      throw const PersonaFormatException('empty identification response');
    }
    return parsePersona(text, speakStyle: speakStyle);
  }

  if (_activeChatBackend() case (final ai, final modelName)) {
    if (!_exhaustedChatModels.contains(modelName)) {
      try {
        return await run(ai, modelName);
      } catch (e) {
        _noteBackendError(ai, e);
        if (_isDailyQuotaError(e)) _exhaustedChatModels.add(modelName);
        _chatBackend = null;
        debugPrint('Cached identify $modelName failed ($e); failing over');
      }
    } else {
      _chatBackend = null;
    }
  }

  Object? firstError;
  for (final ai in _backends) {
    for (final modelName in chatModels) {
      if (_exhaustedChatModels.contains(modelName)) continue;
      try {
        final persona = await run(ai, modelName);
        final isPrimary = modelName == chatModels.first;
        _chatBackend = (ai, modelName, isPrimary ? null : DateTime.now().add(_fallbackTtl));
        debugPrint('Identify/Chat using $modelName');
        return persona;
      } catch (e) {
        if (e is NotIdentifiedException || e is PersonaFormatException) rethrow;
        _noteBackendError(ai, e);
        if (_isDailyQuotaError(e)) _exhaustedChatModels.add(modelName);
        debugPrint('Identify $modelName unavailable: $e');
        firstError ??= e;
      }
    }
  }
  throw firstError ?? StateError('No Gemini vision model is available right now.');
}

/// One persona conversation. The [ChatSession] holds the history, opening with
/// the photo so the object can talk about what it actually looks like.
class PersonaChat {
  PersonaChat(
    Persona persona, {
    required Uint8List photo,
    required String mimeType,
    List<({bool fromUser, String text})> priorMessages = const [],
    String? extraSystemContext,
  })  : _photo = photo,
        _mimeType = mimeType,
        _persona = persona,
        _extraSystemContext = extraSystemContext {
    final (ai, modelName) = _activeChatBackend() ??
        (
          FirebaseAI.googleAI(),
          chatModels.where((m) => !_exhaustedChatModels.contains(m)).firstOrNull ?? chatModels.first,
        );
    _aiInstance = ai;
    _modelName = modelName;
    _session = _createSession(
      persona,
      ai: ai,
      modelName: modelName,
      photo: photo,
      mimeType: mimeType,
      extraSystemContext: extraSystemContext,
      priorTurns: _toContentTurns(priorMessages),
    );
  }

  final Uint8List _photo;
  final String _mimeType;
  final String? _extraSystemContext;
  Persona _persona;
  late FirebaseAI _aiInstance;
  late String _modelName;
  late ChatSession _session;

  static List<Content> _toContentTurns(List<({bool fromUser, String text})> messages) {
    // Skip the opening greeting (already seeded as the first model turn) and
    // keep strictly alternating user -> model pairs so Gemini accepts history.
    final out = <Content>[];
    var expectUser = true;
    for (final m in messages) {
      if (m.text.trim().isEmpty) continue;
      if (m.fromUser != expectUser) continue;
      out.add(m.fromUser ? Content.text(m.text) : Content.model([TextPart(m.text)]));
      expectUser = !expectUser;
    }
    // History passed to startChat should end on a model turn.
    if (out.isNotEmpty && !expectUser) out.removeLast();
    return out;
  }

  static ChatSession _createSession(
    Persona persona, {
    required FirebaseAI ai,
    required String modelName,
    required Uint8List photo,
    required String mimeType,
    String? extraSystemContext,
    List<Content>? priorTurns,
  }) {
    final instruction = extraSystemContext == null
        ? persona.systemPrompt
        : '${persona.systemPrompt}\n\n$extraSystemContext';
    return ai
        .generativeModel(
          model: modelName,
          generationConfig: GenerationConfig(
            temperature: 0.95,
            maxOutputTokens: 600,
            thinkingConfig: _thinkingFor(modelName),
          ),
          systemInstruction: Content.system(instruction),
        )
        .startChat(history: [
      // History must open with a user turn and alternate. Visual details from
      // the photo are already in systemInstruction (observations + description),
      // so keeping chat history text-only avoids re-uploading PNG bytes every turn.
      Content.text('You have just come alive in front of me. Say hello.'),
      Content.model([TextPart(persona.greeting)]),
      ...?priorTurns,
    ]);
  }

  List<Content> _priorTurns() {
    final history = _session.history.toList();
    final turns = history.length > 2 ? history.sublist(2) : const <Content>[];
    // Ensure history ends on a model turn before re-seeding startChat.
    if (turns.isNotEmpty && turns.last.role == 'user') {
      return turns.sublist(0, turns.length - 1);
    }
    return turns;
  }

  /// Rebuild the chat session with updated persona details (e.g. age,
  /// personality, or speaking language/style) while keeping history intact.
  void updatePersona(Persona updated) {
    final promptChanged = updated.ageEstimate != _persona.ageEstimate ||
        updated.personality != _persona.personality ||
        updated.speakStyle != _persona.speakStyle;
    _persona = updated;
    if (!promptChanged) return;
    _session = _createSession(
      updated,
      ai: _aiInstance,
      modelName: _modelName,
      photo: _photo,
      mimeType: _mimeType,
      extraSystemContext: _extraSystemContext,
      priorTurns: _priorTurns(),
    );
  }

  /// Streams reply text chunks for [message], automatically failing over to
  /// backup models in [chatModels] if the active model hits a rate limit or
  /// overload before emitting any text.
  Stream<String> reply(String message) async* {
    // If another chat session already failed over to a faster working model
    // (e.g. when gemini-3.8-flash is overloaded), adopt it immediately instead
    // of waiting for another timeout.
    final active = _activeChatBackend();
    if (active != null && active.$2 != _modelName) {
      _aiInstance = active.$1;
      _modelName = active.$2;
      _session = _createSession(
        _persona,
        ai: _aiInstance,
        modelName: _modelName,
        photo: _photo,
        mimeType: _mimeType,
        extraSystemContext: _extraSystemContext,
        priorTurns: _priorTurns(),
      );
    }
    final tried = <String>{};
    while (true) {
      tried.add(_modelName);
      final clock = Stopwatch()..start();
      var emitted = false;
      try {
        await for (final r in _session.sendMessageStream(Content.text(message)).timeout(_replyStall)) {
          final t = r.text ?? '';
          if (t.isEmpty) continue;
          if (!emitted) debugPrint('timing chat ($_modelName) first chunk: ${clock.elapsedMilliseconds} ms');
          emitted = true;
          yield t;
        }
        return;
      } catch (e) {
        _noteBackendError(_aiInstance, e);
        if (_isDailyQuotaError(e)) _exhaustedChatModels.add(_modelName);
        final nextModel = chatModels
            .where((m) => !tried.contains(m) && !_exhaustedChatModels.contains(m))
            .firstOrNull;
        if (emitted || nextModel == null) rethrow;
        debugPrint('Chat $_modelName failed ($e); failing over to $nextModel');
        _modelName = nextModel;
        final isPrimary = nextModel == chatModels.first;
        _chatBackend = (_aiInstance, nextModel, isPrimary ? null : DateTime.now().add(_fallbackTtl));
        _session = _createSession(
          _persona,
          ai: _aiInstance,
          modelName: nextModel,
          photo: _photo,
          mimeType: _mimeType,
          extraSystemContext: _extraSystemContext,
          priorTurns: _priorTurns(),
        );
      }
    }
  }
}

/// Mono 16-bit PCM from Gemini TTS.
class Speech {
  const Speech(this.pcm, this.sampleRate);
  final Uint8List pcm;
  final int sampleRate;
}

/// Normalise TTS output to raw 16-bit mono PCM. Older TTS models return
/// headerless PCM (`audio/L16;rate=24000`); Gemini 3.8 and Khaya AI return WAV
/// containers (16-bit PCM or 32-bit IEEE float).
Speech speechFromAudio(Uint8List bytes, String mimeType) {
  final header = String.fromCharCodes(bytes.take(4));
  if (header == 'RIFF' && bytes.length > 44) {
    final view = ByteData.sublistView(bytes);
    final audioFormat = view.getUint16(20, Endian.little);
    final rate = view.getUint32(24, Endian.little);
    final bitsPerSample = view.getUint16(34, Endian.little);
    // Walk the chunks to "data"; headers are not always exactly 44 bytes.
    var at = 12;
    while (at + 8 <= bytes.length) {
      final id = String.fromCharCodes(bytes.sublist(at, at + 4));
      final size = view.getUint32(at + 4, Endian.little);
      if (id == 'data') {
        final data = Uint8List.sublistView(bytes, at + 8, (at + 8 + size).clamp(0, bytes.length));
        if (audioFormat == 3 && bitsPerSample == 32) {
          // Convert 32-bit IEEE float WAV (e.g. Khaya AI) to 16-bit linear PCM.
          final count = data.length ~/ 4;
          final pcm16 = Uint8List(count * 2);
          final inView = ByteData.sublistView(data);
          final outView = ByteData.sublistView(pcm16);
          for (var i = 0; i < count; i++) {
            final sample = inView.getFloat32(i * 4, Endian.little).clamp(-1.0, 1.0);
            outView.setInt16(i * 2, (sample * 32767).round(), Endian.little);
          }
          return Speech(pcm16, rate);
        }
        return Speech(data, rate);
      }
      at += 8 + size + (size.isOdd ? 1 : 0);
    }
  }
  final rate = int.tryParse(RegExp(r'rate=(\d+)').firstMatch(mimeType)?.group(1) ?? '') ?? 24000;
  return Speech(bytes, rate);
}

// The first (backend, model) pair that produced audio, with TTL for fallbacks.
(FirebaseAI, String, DateTime?)? _tts;
final _exhaustedTtsModels = <String>{};
DateTime? _ttsUnavailableUntil;
const _ttsAttemptTimeout = Duration(seconds: 10);
const _ttsCooldown = Duration(minutes: 2);

(FirebaseAI, String)? _activeTts() {
  final cached = _tts;
  if (cached == null) return null;
  if (cached.$3 != null && DateTime.now().isAfter(cached.$3!)) {
    _tts = null;
    return null;
  }
  return (cached.$1, cached.$2);
}

bool _isDailyQuotaError(Object e) {
  final msg = e.toString().toLowerCase();
  return msg.contains('requests per day') || (msg.contains('quota exceeded') && msg.contains('retry in'));
}

/// Speak [text] in [persona]'s voice and accent with Gemini TTS. `<laugh>`-style
/// tags in [text] are performed rather than read.
Future<Speech> synthesize(String text, Persona persona) async {
  // If cloud TTS recently failed across all models, fail fast so Voice falls
  // back to pre-warmed device TTS until cooldown expires.
  if (_ttsUnavailableUntil != null && DateTime.now().isBefore(_ttsUnavailableUntil!)) {
    throw StateError('Cloud TTS cooling down; using device TTS');
  }

  Future<Speech> run(FirebaseAI ai, String modelName) async {
    final model = ai.generativeModel(
      model: modelName,
      generationConfig: GenerationConfig(
        responseModalities: [ResponseModalities.audio],
        speechConfig: SpeechConfig(voiceName: persona.voiceName),
      ),
    );
    final clock = Stopwatch()..start();
    final response = await model
        .generateContent([Content.text(ttsPromptForModel(modelName, text, persona))])
        .timeout(_ttsAttemptTimeout);
    debugPrint('timing tts ($modelName): ${clock.elapsedMilliseconds} ms for ${text.length} chars');
    final audio = response.inlineDataParts.where((p) => p.mimeType.startsWith('audio/')).firstOrNull;
    if (audio == null) throw const PersonaFormatException('TTS returned no audio');
    return speechFromAudio(audio.bytes, audio.mimeType);
  }

  if (_activeTts() case (final ai, final modelName)) {
    try {
      return await run(ai, modelName);
    } catch (e) {
      if (_isDailyQuotaError(e)) _exhaustedTtsModels.add(modelName);
      _tts = null;
      debugPrint('Cached TTS $modelName failed: $e');
    }
  }

  // Try TTS models sequentially (skipping models already known to have hit
  // their daily free-tier cap in 0 ms) so we never burn quota on 4 models at
  // once and give working Gemini TTS models a full 10s to synthesize studio audio.
  final errors = <String>[];
  for (final ai in _backends) {
    for (final modelName in ttsModels) {
      if (_exhaustedTtsModels.contains(modelName)) continue;
      try {
        final speech = await run(ai, modelName);
        final isPrimary = modelName == ttsModels.first;
        _tts = (ai, modelName, isPrimary ? null : DateTime.now().add(_fallbackTtl));
        _ttsUnavailableUntil = null;
        debugPrint('TTS using $modelName');
        return speech;
      } catch (e) {
        _noteBackendError(ai, e);
        if (_isDailyQuotaError(e)) _exhaustedTtsModels.add(modelName);
        debugPrint('TTS $modelName unavailable: $e');
        errors.add('$modelName: $e');
      }
    }
  }
  _ttsUnavailableUntil = DateTime.now().add(_ttsCooldown);
  throw StateError('No TTS model worked. ${errors.join(' | ')}');
}
