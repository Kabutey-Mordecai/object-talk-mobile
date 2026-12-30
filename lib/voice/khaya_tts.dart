import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../ai/gemini.dart';
import '../ai/persona.dart';

/// Native West African / Pidgin Text-to-Speech via Khaya AI (Ghana NLP).
///
/// Configured via `--dart-define=KHAYA_API_KEY=...` or
/// `--dart-define-from-file=.env.local` so the key is never committed to git.
class KhayaTts {
  static const _apiKey = String.fromEnvironment('KHAYA_API_KEY');
  static const _proxyUrl = String.fromEnvironment('TTS_PROXY_URL');
  static const _proxyToken = String.fromEnvironment('TTS_PROXY_TOKEN');
  static final _endpoint = Uri.parse('https://api.khaya.ai/tts/v1/synthesize');
  static const _timeout = Duration(seconds: 12);

  static bool _creditsExhausted = false;
  static DateTime? _rateLimitedUntil;

  static bool get _useProxy => _proxyUrl.isNotEmpty;

  /// True when either the Cloudflare Worker proxy or a local Khaya API key is set.
  static bool get isConfigured => _useProxy || _apiKey.isNotEmpty;

  static const _femaleVoices = {
    'Aoede',
    'Autonoe',
    'Callirrhoe',
    'Despina',
    'Erinome',
    'Kore',
    'Laomedeia',
    'Leda',
    'Pulcherrima',
    'Sulafat',
    'Vindemiatrix',
    'Achernar',
  };

  static const _maleHighVoices = {
    'Puck',
    'Zephyr',
    'Achird',
    'Iapetus',
    'Sadachbia',
    'Fenrir',
  };

  /// Maps a [Persona] to one of Khaya AI's native African speakers
  /// (`male_low`, `male_high`, or `female`).
  @visibleForTesting
  static String speakerForPersona(Persona persona) {
    final dir = '${persona.voiceDirection} ${persona.ageEstimate}'.toLowerCase();
    if (_femaleVoices.contains(persona.voiceName)) return 'female';
    if (['elderly', 'old', 'seventies', 'eighties', 'sixties', 'deep', 'gravelly', 'raspy', 'antique']
        .any(dir.contains)) {
      return 'male_low';
    }
    if (_maleHighVoices.contains(persona.voiceName) ||
        ['youthful', 'young', 'teens', 'twenties', 'bright', 'upbeat'].any(dir.contains)) {
      return 'male_high';
    }
    return 'male_low';
  }

  /// Cleans expressive punctuation, elongations (e.g. "Chaleee!", "—", "..."),
  /// and any parenthetical English translations so Khaya's Ghanaian language
  /// TTS models pronounce words cleanly without mixing English.
  static String _cleanForKhaya(String text) {
    return text
        .replaceAll(RegExp(r'\([^)]*\)'), ' ')
        .replaceAll(RegExp(r'[—–]+'), ', ')
        .replaceAll('…', '.')
        .replaceAll(RegExp(r'\.{2,}'), '.')
        .replaceAll(RegExp(r'([a-zA-Z])\1{2,}'), r'$1')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  static const _allSpeakers = ['female', 'male_low', 'male_high'];

  /// Spreads group chat participants across Khaya's 3 native speakers
  /// (`female`, `male_low`, `male_high`) so voices stay as distinct as possible.
  static List<String> assignDistinctSpeakers(List<Persona> personas) {
    final used = <String>{};
    final out = <String>[];
    for (var i = 0; i < personas.length; i++) {
      final preferred = speakerForPersona(personas[i]);
      if (used.add(preferred)) {
        out.add(preferred);
      } else {
        final pick = _allSpeakers.where((s) => !used.contains(s)).firstOrNull ??
            _allSpeakers[i % _allSpeakers.length];
        used.add(pick);
        out.add(pick);
      }
    }
    return out;
  }

  /// Synthesizes [text] in Ghanaian languages (Twi, Ga, Ewe, Dagbani, Fante) or
  /// Pidgin (`pcm`) via Khaya AI. Returns 16-bit mono PCM [Speech] ready for
  /// playback & loudness envelope.
  static Future<Speech> synthesize(
    String text,
    Persona persona, {
    String? speakerOverride,
  }) async {
    if (!isConfigured) throw StateError('KHAYA_API_KEY not configured');
    if (_creditsExhausted) throw StateError('Khaya AI monthly credits exhausted');
    if (_rateLimitedUntil != null && DateTime.now().isBefore(_rateLimitedUntil!)) {
      throw StateError('Khaya AI rate-limited briefly');
    }

    final lang = persona.speakStyle.khayaLanguageCode ?? 'pcm';
    final cleaned = _cleanForKhaya(text);
    if (cleaned.isEmpty) throw StateError('Empty text for Khaya TTS');

    final speakerId =
        (speakerOverride != null && speakerOverride.isNotEmpty) ? speakerOverride : speakerForPersona(persona);
    final clock = Stopwatch()..start();
    final client = HttpClient()..connectionTimeout = _timeout;
    try {
      final targetUri = _useProxy ? Uri.parse('${_proxyUrl.replaceAll(RegExp(r'/$'), '')}/khaya/tts') : _endpoint;
      final req = await client.postUrl(targetUri).timeout(_timeout);
      req.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
      if (_useProxy) {
        if (_proxyToken.isNotEmpty) req.headers.set('X-App-Token', _proxyToken);
      } else {
        req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_apiKey');
      }
      req.add(utf8.encode(jsonEncode({
        'text': cleaned,
        'language': lang,
        'speaker_id': speakerId,
        'format': 'wav',
      })));
      final resp = await req.close().timeout(_timeout);
      final bytes = await consolidateHttpClientResponseBytes(resp).timeout(_timeout);
      if (resp.statusCode == 402) {
        _creditsExhausted = true;
        throw StateError('Khaya AI 402: monthly credits exhausted');
      }
      if (resp.statusCode == 429) {
        _rateLimitedUntil = DateTime.now().add(const Duration(seconds: 12));
        throw StateError('Khaya AI 429: rate limit reached');
      }
      if (resp.statusCode != 200 || bytes.length < 44) {
        throw StateError('Khaya AI HTTP ${resp.statusCode} (${bytes.length} bytes)');
      }
      debugPrint('timing khaya tts ($lang/$speakerId): ${clock.elapsedMilliseconds} ms for ${text.length} chars');
      return speechFromAudio(bytes, 'audio/wav');
    } finally {
      client.close(force: true);
    }
  }
}
