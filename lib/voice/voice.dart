import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';
import 'package:speech_to_text/speech_to_text.dart';

import '../ai/gemini.dart';
import '../ai/persona.dart';
import 'khaya_tts.dart';
import 'yarn_tts.dart';

/// Splits streamed text into speakable sentences as they complete.
class SentenceSplitter {
  static const _terminators = {'.', '!', '?', '…'};

  /// Below this a terminator is ignored, so "Mr." or "3.5" don't cut a sentence.
  static const minSentenceLength = 12;

  int _offset = 0;

  void reset() => _offset = 0;

  /// Returns the sentences completed in [text] since the last call. With
  /// [isFinal], any trailing fragment is flushed too.
  List<String> take(String text, {bool isFinal = false}) {
    final out = <String>[];
    if (_offset > text.length) _offset = 0;
    var start = _offset;
    for (var i = _offset; i < text.length; i++) {
      if (!_terminators.contains(text[i])) continue;
      // Mid-stream, the chunk may end inside "3.5"; only whitespace proves a boundary.
      final boundary = i + 1 < text.length ? text[i + 1].trim().isEmpty : isFinal;
      if (boundary && i - start + 1 >= minSentenceLength) {
        out.add(text.substring(start, i + 1).trim());
        start = i + 1;
      }
    }
    _offset = start;
    if (isFinal && start < text.length) {
      out.add(text.substring(start).trim());
      _offset = text.length;
    }
    return out.where((s) => s.isNotEmpty).toList();
  }
}

/// A synthesized line ready to play: either a Gemini WAV clip with loudness
/// envelope, or a fallback native on-device TTS item when cloud TTS is unavailable.
class _QueuedSpeech {
  _QueuedSpeech.clip(Speech speech, {required this.engine})
      : pcm = speech.pcm,
        sampleRate = speech.sampleRate,
        wav = encodeWav(speech.pcm, speech.sampleRate),
        envelope = loudnessEnvelope(speech.pcm, speech.sampleRate),
        fallbackText = null,
        pitch = 1.0,
        rate = 1.0,
        voiceKey = '',
        style = '';

  _QueuedSpeech.fallback(
    this.fallbackText, {
    required this.pitch,
    required this.rate,
    required this.voiceKey,
    required this.style,
  })  : pcm = null,
        sampleRate = 0,
        wav = null,
        envelope = const [],
        engine = 'Device HD';

  final Uint8List? pcm;
  final int sampleRate;
  final Uint8List? wav;
  final List<double> envelope;
  final String? fallbackText;
  final double pitch;
  final double rate;
  final String voiceKey;
  final String style;
  final String engine;
}

const _nativeTtsChannel = MethodChannel('object_talk/tts');

/// Phonetic hints applied ONLY when falling back to Android's offline TTS so
/// Ghanaian/Nigerian Pidgin words aren't mangled by a US/UK offline voice.
@visibleForTesting
String pidginForDeviceTts(String text, SpeakStyle style) {
  if (!style.isPidgin) return text;
  const replacements = <String, String>{
    'chale': 'charlie',
    'charley': 'charlie',
    'herh': 'heh',
    'ei': 'ay',
    'dey': 'day',
    'wey': 'way',
    'abi': 'ah-bee',
    'aswear': 'I swear',
    'abeg': 'ah-beg',
    'wetin': 'weh-tin',
    'wahala': 'wa-ha-la',
    'masa': 'massa',
  };
  return text.replaceAllMapped(RegExp(r'\b[A-Za-z]+\b'), (m) {
    final word = m[0]!;
    return replacements[word.toLowerCase()] ?? word;
  });
}

/// Derive pitch and speech rate for native TTS fallback from [persona]'s age & direction.
({double pitch, double rate}) _nativeVoiceParams(Persona persona) {
  final d = '${persona.voiceDirection} ${persona.ageEstimate} ${persona.voiceName}'.toLowerCase();
  if (['elderly', 'old', 'seventies', 'eighties', 'sixties', 'gravelly', 'algenib', 'gacrux', 'mature', 'antique']
      .any(d.contains)) {
    return (pitch: 0.80, rate: 0.84);
  }
  if (['youthful', 'young', 'teens', 'twenties', 'upbeat', 'bright', 'leda', 'puck', 'zephyr', 'fenrir']
      .any(d.contains)) {
    return (pitch: 1.08, rate: 0.98);
  }
  return (pitch: 0.96, rate: 0.92);
}

/// Envelope resolution: one loudness value per this many milliseconds.
const envelopeStepMs = 30;

/// RMS loudness of 16-bit mono PCM per [envelopeStepMs] window, normalised so
/// the loudest window is 1. Drives the object's talking motion.
List<double> loudnessEnvelope(Uint8List pcm, int sampleRate) {
  final samples = pcm.buffer.asByteData(pcm.offsetInBytes, pcm.lengthInBytes);
  final count = pcm.lengthInBytes ~/ 2;
  final window = math.max(1, sampleRate * envelopeStepMs ~/ 1000);
  final out = <double>[];
  for (var start = 0; start < count; start += window) {
    final end = math.min(count, start + window);
    var sum = 0.0;
    for (var i = start; i < end; i++) {
      final s = samples.getInt16(i * 2, Endian.little) / 32768;
      sum += s * s;
    }
    out.add(math.sqrt(sum / (end - start)));
  }
  final peak = out.fold(0.0, math.max);
  return peak == 0 ? out : out.map((v) => v / peak).toList();
}

/// Wrap raw PCM in a WAV header so the platform player can decode it.
Uint8List encodeWav(Uint8List pcm, int sampleRate) {
  final header = ByteData(44);
  void ascii(int at, String s) {
    for (var i = 0; i < s.length; i++) {
      header.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  header.setUint32(4, 36 + pcm.length, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  header
    ..setUint32(16, 16, Endian.little) // PCM chunk size
    ..setUint16(20, 1, Endian.little) // linear PCM
    ..setUint16(22, 1, Endian.little) // mono
    ..setUint32(24, sampleRate, Endian.little)
    ..setUint32(28, sampleRate * 2, Endian.little) // byte rate
    ..setUint16(32, 2, Endian.little) // block align
    ..setUint16(34, 16, Endian.little); // bits per sample
  ascii(36, 'data');
  header.setUint32(40, pcm.length, Endian.little);
  return (BytesBuilder(copy: false)
        ..add(header.buffer.asUint8List())
        ..add(pcm))
      .toBytes();
}

/// The bits of [Voice] a conversation needs; tests swap in a fake.
abstract interface class Speaker {
  bool get isBusy;
  void enqueue(String line);
  Future<void> stop();
}

/// The object's voice: Gemini TTS, played in order. Each line starts
/// synthesizing the moment it is queued, so the next one is usually ready
/// before the current one finishes.
class Voice implements Speaker {
  final _player = AudioPlayer();
  final _queue = <Future<_QueuedSpeech?>>[];
  List<double> _envelope = const [];
  bool _draining = false;
  bool _nativeSpeaking = false;
  DateTime _nativeStart = DateTime.now();
  int _generation = 0;
  int _clipCounter = 0;
  Persona? _persona;

  /// Optional per-turn overrides used in Group Chat so every participant gets
  /// a strictly unique YarnGPT / Khaya speaker.
  String? yarnVoiceOverride;
  String? khayaSpeakerOverride;

  /// Optional callback fired when the OS interrupts audio (e.g. incoming phone
  /// call or WhatsApp call) so screens like Group Chat can pause auto-play.
  VoidCallback? onInterrupted;

  /// Optional callback fired whenever a cloud WAV clip starts playing, giving
  /// callers the raw 16-bit PCM, sample rate, and loudness envelope for 15s
  /// video clip export.
  void Function(Uint8List pcm, int sampleRate, List<double> envelope)? onClipPlayed;

  StreamSubscription<AudioInterruptionEvent>? _interruptionSub;
  StreamSubscription<void>? _noisySub;
  bool _disposed = false;

  Voice() {
    unawaited(_attachAudioSessionListeners());
  }

  Future<void> _attachAudioSessionListeners() async {
    try {
      final session = await AudioSession.instance;
      if (_disposed) return;
      _interruptionSub = session.interruptionEventStream.listen((event) {
        // Ignore transient `duck` events from notification chimes (WhatsApp/SMS pings);
        // only stop & pause on real interruptions like incoming phone/voice calls.
        if (event.begin && event.type != AudioInterruptionType.duck) {
          onInterrupted?.call();
          unawaited(stop());
        }
      });
      _noisySub = session.becomingNoisyEventStream.listen((_) {
        onInterrupted?.call();
        unawaited(stop());
      });
    } catch (_) {
      // Unit-test / non-platform environment without audio_session plugin.
    }
  }

  /// Name of the voice engine currently speaking (e.g. `YarnGPT`, `Khaya AI`,
  /// `Gemini`, `Device HD`) for subtle UI feedback.
  final activeEngine = ValueNotifier<String>('');

  /// Whether the object is currently speaking out loud.
  final speaking = ValueNotifier(false);

  /// Set when TTS synthesis or playback fails, so the UI can surface it.
  final problem = ValueNotifier<String?>(null);

  /// Shares a play-and-record session with speech recognition and routes to
  /// the loudspeaker, not the earpiece.
  static Future<void> configureAudioSession() async {
    final session = await AudioSession.instance;
    await session.configure(AudioSessionConfiguration(
      avAudioSessionCategory: AVAudioSessionCategory.playAndRecord,
      avAudioSessionCategoryOptions: AVAudioSessionCategoryOptions.defaultToSpeaker |
          AVAudioSessionCategoryOptions.allowBluetooth |
          AVAudioSessionCategoryOptions.allowBluetoothA2dp,
      avAudioSessionMode: AVAudioSessionMode.spokenAudio,
      androidAudioAttributes: const AndroidAudioAttributes(
        contentType: AndroidAudioContentType.speech,
        usage: AndroidAudioUsage.media,
      ),
    ));
  }

  /// Whether Voice is currently synthesizing, queued, or actively speaking.
  @override
  bool get isBusy => _draining || _queue.isNotEmpty || speaking.value;

  /// Who is speaking; set once per conversation.
  set persona(Persona persona) => _persona = persona;

  /// Current loudness 0..1 of what is playing, for animation.
  double get level {
    if (!speaking.value) return 0;
    if (_nativeSpeaking) {
      final t = DateTime.now().difference(_nativeStart).inMilliseconds / 1000.0;
      return (0.45 + 0.35 * math.sin(t * 11.0).abs()).clamp(0.0, 1.0);
    }
    if (_envelope.isEmpty) return 0;
    final i = _player.position.inMilliseconds ~/ envelopeStepMs;
    return i < _envelope.length ? _envelope[i] : 0;
  }

  @override
  void enqueue(String line) {
    final persona = _persona;
    final text = speechText(line);
    final plain = displayText(line).trim();
    if (persona == null || text.isEmpty) return;
    final gen = _generation;
    final yarnVoice = yarnVoiceOverride;
    final khayaSpeaker = khayaSpeakerOverride;
    _queue.add(_synthesizeBest(text, plain, persona, gen, yarnVoice: yarnVoice, khayaSpeaker: khayaSpeaker));
    if (!_draining) _drain(gen);
  }

  /// Synthesizes speech using the best available voice engine:
  /// - Ghanaian local languages (Twi, Ga, Ewe, Dagbani, Fante): Khaya AI first -> Gemini -> Android HD TTS.
  /// - Ghanaian/Nigerian Pidgin: YarnGPT first -> Gemini -> Khaya AI -> Android HD TTS.
  /// - English: Gemini TTS first -> Android HD TTS.
  Future<_QueuedSpeech?> _synthesizeBest(
    String text,
    String plain,
    Persona persona,
    int generation, {
    String? yarnVoice,
    String? khayaSpeaker,
  }) async {
    bool cancelled() => generation != _generation;
    if (cancelled()) return null;
    final style = persona.speakStyle;
    if (style.isGhanaianLocal && KhayaTts.isConfigured && plain.isNotEmpty) {
      try {
        final speech = await KhayaTts.synthesize(plain, persona, speakerOverride: khayaSpeaker);
        return cancelled() ? null : _QueuedSpeech.clip(speech, engine: 'Khaya AI');
      } catch (e) {
        if (cancelled()) return null;
        debugPrint('Khaya ${style.label} TTS unavailable, falling back: $e');
      }
    }
    if (style.isPidgin && YarnTts.isConfigured && plain.isNotEmpty) {
      try {
        final speech = await YarnTts.synthesize(
          plain,
          persona,
          voiceOverride: yarnVoice,
          isCancelled: cancelled,
        );
        return cancelled() ? null : _QueuedSpeech.clip(speech, engine: 'YarnGPT');
      } catch (e) {
        if (cancelled()) return null;
        debugPrint('YarnGPT Pidgin TTS unavailable, falling back: $e');
      }
    }
    // Fast West African Pidgin backup via Khaya AI (~2-3s) before slower Gemini TTS.
    if (style.isPidgin && KhayaTts.isConfigured && plain.isNotEmpty) {
      try {
        final speech = await KhayaTts.synthesize(plain, persona, speakerOverride: khayaSpeaker);
        return cancelled() ? null : _QueuedSpeech.clip(speech, engine: 'Khaya AI');
      } catch (e) {
        if (cancelled()) return null;
        debugPrint('Khaya Pidgin TTS unavailable, falling back to Gemini: $e');
      }
    }
    if (cancelled()) return null;
    try {
      final speech = await synthesize(text, persona);
      return cancelled() ? null : _QueuedSpeech.clip(speech, engine: 'Gemini');
    } catch (e) {
      if (cancelled()) return null;
      debugPrint('Gemini TTS failed, trying device HD: $e');
    }
    if (cancelled() || plain.isEmpty) return null;
    final params = _nativeVoiceParams(persona);
    final spoken = pidginForDeviceTts(plain, style);
    return _QueuedSpeech.fallback(
      spoken,
      pitch: params.pitch,
      rate: params.rate,
      voiceKey: persona.voiceName,
      style: style.name,
    );
  }

  Future<void> _drain(int generation) async {
    _draining = true;
    try {
      while (_queue.isNotEmpty && generation == _generation) {
        final item = await _queue.removeAt(0);
        if (item == null || generation != _generation) continue;
        activeEngine.value = item.engine;
        // Re-activate the audio session in case SpeechInput released it.
        await (await AudioSession.instance).setActive(true);
        if (item.wav != null) {
          // A short-lived file: the most reliable source on both platforms.
          final file = File('${Directory.systemTemp.path}/object_talk_${generation}_${_clipCounter++}.wav');
          await file.writeAsBytes(item.wav!, flush: true);
          try {
            _nativeSpeaking = false;
            _envelope = item.envelope;
            if (item.pcm != null && item.sampleRate > 0) {
              onClipPlayed?.call(item.pcm!, item.sampleRate, item.envelope);
            }
            await _player.stop();
            await _player.setFilePath(file.path);
            speaking.value = true;
            // Explicitly await clip completion (or stop -> idle); calling
            // _player.play() alone can return immediately on consecutive clips,
            // causing the next speaker / Android TTS to talk over this clip.
            final done = _player.processingStateStream.firstWhere(
              (s) => s == ProcessingState.completed || s == ProcessingState.idle,
            );
            unawaited(_player.play());
            await done;
            await _player.stop();
          } finally {
            unawaited(file.delete().then((_) {}, onError: (_) {}));
          }
        } else if (item.fallbackText != null) {
          try {
            _envelope = const [];
            _nativeSpeaking = true;
            _nativeStart = DateTime.now();
            speaking.value = true;
            await _nativeTtsChannel.invokeMethod<bool>('speak', {
              'text': item.fallbackText,
              'pitch': item.pitch,
              'rate': item.rate,
              'voiceKey': item.voiceKey,
              'style': item.style,
            });
          } on MissingPluginException {
            debugPrint('Native TTS fallback unavailable on this platform');
          } finally {
            _nativeSpeaking = false;
          }
        }
      }
    } catch (e) {
      debugPrint('Playback failed: $e');
    } finally {
      if (generation == _generation) {
        _draining = false;
        _nativeSpeaking = false;
        speaking.value = false;
      }
    }
  }

  @override
  Future<void> stop() async {
    final wasNative = _nativeSpeaking;
    _generation++;
    _queue.clear();
    _draining = false;
    _nativeSpeaking = false;
    speaking.value = false;
    activeEngine.value = '';
    await _player.stop();
    if (wasNative) {
      try {
        await _nativeTtsChannel.invokeMethod<void>('stop');
      } on MissingPluginException {
        // Non-Android / test environment.
      }
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    await _interruptionSub?.cancel();
    await _noisySub?.cancel();
    await stop();
    await _player.dispose();
    speaking.dispose();
    activeEngine.dispose();
    problem.dispose();
  }
}

/// Patient speech recognition that tolerates natural pauses mid-sentence.
///
/// Android's `SpeechRecognizer` often ignores `pauseFor` and finalizes after a
/// brief ~1.5 s breath. To prevent cutting users off mid-thought, we accumulate
/// finalized chunks and wait for a 2.2 s quiet window (or an explicit [stop])
/// before delivering the full utterance to [onFinal].
class SpeechInput {
  static const _pauseFor = Duration(seconds: 4);
  static const _listenFor = Duration(seconds: 60);
  static const _commitGrace = Duration(milliseconds: 2200);

  final _stt = SpeechToText();
  bool _ready = false;
  bool _active = false;
  bool _quiet = false;
  int _sessionId = 0;
  double _peakLevel = double.negativeInfinity;
  String _accumulated = '';
  String _currentChunk = '';
  void Function(String text)? _onFinal;
  Timer? _commitTimer;

  final listening = ValueNotifier(false);
  final transcript = ValueNotifier('');

  /// Set when a listen ends without usable speech, for the UI to explain.
  final problem = ValueNotifier<String?>(null);

  String _combined() {
    final a = _accumulated.trim();
    final c = _currentChunk.trim();
    if (a.isEmpty) return c;
    if (c.isEmpty) return a;
    return '$a $c';
  }

  /// Starts listening; [onFinal] gets the recognised text once speech ends.
  /// Returns false if permission was denied or recognition is unavailable.
  Future<bool> start(void Function(String text) onFinal, {bool quiet = false}) async {
    _ready = _ready ||
        await _stt.initialize(
          onStatus: (s) {
            if (!_active) return;
            // Keep UI showing listening during brief Android restart gaps.
            if (s == SpeechToText.listeningStatus) {
              listening.value = true;
            }
          },
          onError: (e) {
            debugPrint('Speech error: ${e.errorMsg} (peak level $_peakLevel)');
            if (!_active) return;
            final isTimeout = e.errorMsg == 'error_no_match' || e.errorMsg == 'error_speech_timeout';
            // If we already captured words before Android timed out, commit them!
            if (_combined().isNotEmpty) {
              _commitNow();
              return;
            }
            _active = false;
            _commitTimer?.cancel();
            listening.value = false;
            transcript.value = '';
            // Don't nag with a snackbar if hands-free auto-listen timed out silently.
            if (!_quiet || !isTimeout) {
              problem.value = isTimeout
                  ? 'I didn’t catch that. Tap the mic and speak a little closer.'
                  : 'Voice input stopped. Try again, or type your question.';
            }
          },
        );
    if (!_ready) return false;

    _commitTimer?.cancel();
    if (_stt.isListening) {
      await _stt.stop();
      await Future<void>.delayed(const Duration(milliseconds: 120));
    }

    // Hand the audio session over cleanly: the voice player may still hold it
    // in playback mode, which leaves the recognizer with a silent mic.
    try {
      await (await AudioSession.instance).setActive(false);
    } catch (e) {
      debugPrint('Could not release audio session before listening: $e');
    }

    _sessionId++;
    _active = true;
    _quiet = quiet;
    _onFinal = onFinal;
    _accumulated = '';
    _currentChunk = '';
    transcript.value = '';
    problem.value = null;
    _peakLevel = double.negativeInfinity;
    listening.value = true;
    await _beginChunk(_sessionId);
    return true;
  }

  Future<void> _beginChunk(int sid) async {
    if (!_active || sid != _sessionId) return;
    _currentChunk = '';
    await _stt.listen(
      onResult: (r) {
        if (!_active || sid != _sessionId) return;
        _commitTimer?.cancel();
        _currentChunk = r.recognizedWords;
        transcript.value = _combined();
        if (r.finalResult) {
          _accumulated = _combined();
          _currentChunk = '';
          transcript.value = _accumulated;
          if (_accumulated.isEmpty) return;
          // Give the speaker a natural 2.2 s grace window to continue their
          // thought before committing; seamlessly restart Android STT so any
          // follow-up words attach to the same turn.
          _commitTimer = Timer(_commitGrace, () {
            if (_active && sid == _sessionId) _commitNow();
          });
          unawaited(Future<void>.delayed(const Duration(milliseconds: 150), () {
            if (_active && sid == _sessionId && !_stt.isListening) {
              return _beginChunk(sid);
            }
          }));
        }
      },
      onSoundLevelChange: (level) => _peakLevel = math.max(_peakLevel, level),
      listenOptions: SpeechListenOptions(
        // Free-form questions, not yes/no (the plugin default is confirmation).
        listenMode: ListenMode.dictation,
        partialResults: true,
        cancelOnError: false,
        pauseFor: _pauseFor,
        listenFor: _listenFor,
      ),
    );
  }

  void _commitNow() {
    _commitTimer?.cancel();
    _active = false;
    listening.value = false;
    final text = _combined();
    final cb = _onFinal;
    _accumulated = '';
    _currentChunk = '';
    _onFinal = null;
    transcript.value = '';
    unawaited(_stt.stop());
    if (text.isNotEmpty) cb?.call(text);
  }

  /// Stops listening immediately; if speech was captured, delivers it cleanly.
  Future<void> stop({bool sendIfCaptured = false}) async {
    _commitTimer?.cancel();
    final text = sendIfCaptured ? _combined() : '';
    final cb = _onFinal;
    _active = false;
    _sessionId++;
    _accumulated = '';
    _currentChunk = '';
    _onFinal = null;
    transcript.value = '';
    listening.value = false;
    await _stt.stop();
    if (sendIfCaptured && text.isNotEmpty) cb?.call(text);
  }

  Future<void> dispose() async {
    await stop();
    listening.dispose();
    transcript.dispose();
    problem.dispose();
  }
}
