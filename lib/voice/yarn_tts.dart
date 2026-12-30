import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../ai/gemini.dart';
import '../ai/persona.dart';

/// Expressive West African & Pidgin Text-to-Speech via YarnGPT (`api.yarngpt.ai`).
///
/// Configured via `--dart-define=YARNGPT_API_KEY=...` or
/// `--dart-define-from-file=.env.local` so the key is never committed to git.
class YarnTts {
  static const _apiKey = String.fromEnvironment('YARNGPT_API_KEY');
  static const _proxyUrl = String.fromEnvironment('TTS_PROXY_URL');
  static const _proxyToken = String.fromEnvironment('TTS_PROXY_TOKEN');
  static final _ttsEndpoint = Uri.parse('https://api.yarngpt.ai/api/v1/tts');
  static const _requestTimeout = Duration(seconds: 8);
  static const _pollInterval = Duration(milliseconds: 250);
  static const _maxPollTime = Duration(seconds: 10);

  static int _reqSeq = 0;
  static bool _creditsExhausted = false;
  static DateTime? _rateLimitedUntil;

  static bool get _useProxy => _proxyUrl.isNotEmpty;

  /// True when either the Cloudflare Worker proxy or a local YarnGPT key is set.
  static bool get isConfigured => _useProxy || _apiKey.isNotEmpty;

  static const _femaleGeminiVoices = {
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

  static const _deepMaleVoices = ['adam', 'emma', 'osagie'];
  static const _upbeatMaleVoices = ['tayo', 'jude', 'umar'];
  static const _matureFemaleVoices = ['regina', 'adaora', 'chinenye'];
  static const _youngFemaleVoices = ['mary', 'wura', 'idera', 'zainab'];
  static const _allVoices = [
    ..._upbeatMaleVoices,
    ..._youngFemaleVoices,
    ..._deepMaleVoices,
    ..._matureFemaleVoices,
  ];

  /// Deterministically maps a [Persona] to one of YarnGPT's expressive West
  /// African Pidgin voices, matching gender, age, and energy while keeping
  /// different characters distinct in Two Objects Meet.
  @visibleForTesting
  static String voiceForPersona(Persona persona) {
    final desc = '${persona.voiceDirection} ${persona.ageEstimate}'.toLowerCase();
    final isFemale = _femaleGeminiVoices.contains(persona.voiceName);
    final isOld = ['elderly', 'old', 'seventies', 'eighties', 'sixties', 'deep', 'gravelly', 'raspy', 'antique', 'mature']
        .any(desc.contains);
    final pool = isFemale
        ? (isOld ? _matureFemaleVoices : _youngFemaleVoices)
        : (isOld ? _deepMaleVoices : _upbeatMaleVoices);
    final hash = ('${persona.voiceName}:${persona.characterName}').hashCode & 0x7fffffff;
    return pool[hash % pool.length];
  }

  /// Assigns a strictly unique YarnGPT voice to every participant in a group
  /// chat, matching each object's preferred age/gender pool first and falling
  /// back to the next unused voice if a pool is already taken.
  static List<String> assignUniqueVoices(List<Persona> personas) {
    final used = <String>{};
    final out = <String>[];
    for (final p in personas) {
      final preferred = voiceForPersona(p);
      if (used.add(preferred)) {
        out.add(preferred);
        continue;
      }
      final desc = '${p.voiceDirection} ${p.ageEstimate}'.toLowerCase();
      final isFemale = _femaleGeminiVoices.contains(p.voiceName);
      final isOld = ['elderly', 'old', 'seventies', 'eighties', 'sixties', 'deep', 'gravelly', 'raspy', 'antique', 'mature']
          .any(desc.contains);
      final sameGenderPool = isFemale
          ? (isOld ? [..._matureFemaleVoices, ..._youngFemaleVoices] : [..._youngFemaleVoices, ..._matureFemaleVoices])
          : (isOld ? [..._deepMaleVoices, ..._upbeatMaleVoices] : [..._upbeatMaleVoices, ..._deepMaleVoices]);
      final pick = sameGenderPool.where((v) => !used.contains(v)).firstOrNull ??
          _allVoices.where((v) => !used.contains(v)).firstOrNull ??
          preferred;
      used.add(pick);
      out.add(pick);
    }
    return out;
  }

  /// Synthesizes [text] in expressive West African Pidgin via YarnGPT's job API.
  /// Pass [isCancelled] so polling aborts immediately if speech was stopped.
  static Future<Speech> synthesize(
    String text,
    Persona persona, {
    String? voiceOverride,
    bool Function()? isCancelled,
  }) async {
    if (!isConfigured) throw StateError('YARNGPT_API_KEY not configured');
    if (_creditsExhausted) throw StateError('YarnGPT monthly credits exhausted');
    if (_rateLimitedUntil != null && DateTime.now().isBefore(_rateLimitedUntil!)) {
      throw StateError('YarnGPT rate-limited briefly');
    }
    if (isCancelled?.call() == true) throw StateError('YarnGPT synthesis cancelled');

    final voice = (voiceOverride != null && voiceOverride.isNotEmpty) ? voiceOverride : voiceForPersona(persona);
    final clock = Stopwatch()..start();
    final client = HttpClient()..connectionTimeout = _requestTimeout;
    try {
      // 1. Submit TTS job
      final idemKey = 'ot-${DateTime.now().microsecondsSinceEpoch}-${_reqSeq++}';
      final baseProxy = _proxyUrl.replaceAll(RegExp(r'/$'), '');
      final submitUri = _useProxy ? Uri.parse('$baseProxy/yarngpt/tts') : _ttsEndpoint;
      final postReq = await client.postUrl(submitUri).timeout(_requestTimeout);
      postReq.headers
        ..set(HttpHeaders.contentTypeHeader, 'application/json')
        ..set('Idempotency-Key', idemKey);
      if (_useProxy) {
        if (_proxyToken.isNotEmpty) postReq.headers.set('X-App-Token', _proxyToken);
      } else {
        postReq.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_apiKey');
      }
      postReq.add(utf8.encode(jsonEncode({
        'text': text,
        'voice': voice,
        'output_format': 'wav',
      })));
      final postResp = await postReq.close().timeout(_requestTimeout);
      final postBody = await utf8.decoder.bind(postResp).join().timeout(_requestTimeout);

      if (postResp.statusCode == 402) {
        _creditsExhausted = true;
        throw StateError('YarnGPT 402: monthly credits exhausted');
      }
      if (postResp.statusCode == 429) {
        _rateLimitedUntil = DateTime.now().add(const Duration(seconds: 15));
        throw StateError('YarnGPT 429: rate limit reached');
      }
      if (postResp.statusCode < 200 || postResp.statusCode >= 300) {
        throw StateError('YarnGPT submit HTTP ${postResp.statusCode}: $postBody');
      }

      final created = jsonDecode(postBody) as Map<String, dynamic>;
      final jobId = created['job_id'] as String?;
      if (jobId == null || jobId.isEmpty) {
        throw StateError('YarnGPT returned no job_id');
      }

      // 2. Poll until completed
      final statusUri = _useProxy
          ? Uri.parse('$baseProxy/yarngpt/status/$jobId')
          : Uri.parse('https://api.yarngpt.ai/api/v1/status/$jobId');
      final deadline = DateTime.now().add(_maxPollTime);
      String? audioUrl;
      while (DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(_pollInterval);
        if (isCancelled?.call() == true) throw StateError('YarnGPT synthesis cancelled');
        final pollReq = await client.getUrl(statusUri).timeout(_requestTimeout);
        if (_useProxy) {
          if (_proxyToken.isNotEmpty) pollReq.headers.set('X-App-Token', _proxyToken);
        } else {
          pollReq.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_apiKey');
        }
        final pollResp = await pollReq.close().timeout(_requestTimeout);
        final pollBody = await utf8.decoder.bind(pollResp).join().timeout(_requestTimeout);
        if (pollResp.statusCode != 200) {
          throw StateError('YarnGPT poll HTTP ${pollResp.statusCode}');
        }
        final state = jsonDecode(pollBody) as Map<String, dynamic>;
        final status = state['status'] as String? ?? '';
        if (status == 'completed') {
          audioUrl = state['audio_url'] as String?;
          break;
        }
        if (status == 'failed' || status == 'error') {
          throw StateError('YarnGPT job failed: ${state['error_message'] ?? state['error_code']}');
        }
      }
      if (audioUrl == null || audioUrl.isEmpty) {
        throw TimeoutException('YarnGPT job timed out after ${_maxPollTime.inSeconds}s');
      }
      if (isCancelled?.call() == true) throw StateError('YarnGPT synthesis cancelled');

      // 3. Download synthesized 16-bit WAV
      final dlReq = await client.getUrl(Uri.parse(audioUrl)).timeout(_requestTimeout);
      final dlResp = await dlReq.close().timeout(_requestTimeout);
      final wavBytes = await consolidateHttpClientResponseBytes(dlResp).timeout(_requestTimeout);
      if (dlResp.statusCode != 200 || wavBytes.length < 44) {
        throw StateError('YarnGPT audio download HTTP ${dlResp.statusCode}');
      }

      debugPrint('timing yarngpt tts ($voice): ${clock.elapsedMilliseconds} ms for ${text.length} chars');
      return speechFromAudio(wavBytes, 'audio/wav');
    } finally {
      client.close(force: true);
    }
  }
}
