import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';

import 'voice.dart';

/// Studio-style tactile & comedy sound effects for Group Chat reactions,
/// plot twists, and crowning the House MVP.
enum SfxType {
  /// Warm 808 cinematic sub-bass drop for Plot Twists.
  boom,

  /// Silky major-9th bell/kalimba shimmer for crowning the House MVP.
  fanfare,

  /// Crisp comedy rimshot + brushed hi-hat sting for 🔥 roast burns.
  fire,

  /// Playful two-note wooden marimba down-step for 💀 reactions.
  drop,

  /// Dramatic double timpani "dun-dun" hit for 😱 reactions.
  gasp,

  /// Soft modern Discord/iMessage-style bubble pop for 😂 and 👏 reactions.
  pop,
}

double _tanh(double x) {
  final e2x = math.exp(2 * x.clamp(-10.0, 10.0));
  return (e2x - 1) / (e2x + 1);
}

/// Synthesizes a clean, warm 44.1 kHz 16-bit mono PCM WAV for [type] using
/// soft envelopes, low-pass filtering, and harmonic shaping (zero harsh buzz,
/// zero copyright risk).
Uint8List generateSfxWav(SfxType type) {
  const sr = 44100;
  final rng = math.Random(type.index * 997 + 42);

  final durationSec = switch (type) {
    SfxType.boom => 0.72,
    SfxType.fanfare => 0.90,
    SfxType.fire => 0.42,
    SfxType.drop => 0.55,
    SfxType.gasp => 0.68,
    SfxType.pop => 0.14,
  };

  final count = (sr * durationSec).round();
  final buf = Float64List(count);

  switch (type) {
    case SfxType.boom:
      // Warm 808 sub-bass drop (115 Hz -> 42 Hz) with soft mallet punch.
      var phase = 0.0;
      var lp = 0.0;
      for (var i = 0; i < count; i++) {
        final t = i / sr;
        final freq = 42.0 + 73.0 * math.exp(-t * 14.0);
        phase += 2 * math.pi * freq / sr;
        final env = math.min(1.0, t / 0.006) * math.exp(-t * 4.2);
        final white = rng.nextDouble() * 2 - 1;
        lp = lp * 0.88 + white * 0.12;
        final kickClick = lp * math.exp(-t * 45.0) * 0.35;
        final sub = math.sin(phase) * 0.85 + math.sin(phase * 2) * 0.18;
        buf[i] = _tanh((sub + kickClick) * 1.15) * env * 0.85;
      }

    case SfxType.fanfare:
      // Warm kalimba/bell major-9th arpeggio (C5, E5, G5, B5, D6).
      const notes = [
        (0.00, 523.25),
        (0.08, 659.25),
        (0.16, 783.99),
        (0.24, 987.77),
        (0.32, 1174.66),
      ];
      for (final (start, freq) in notes) {
        final startIdx = (start * sr).round();
        for (var i = startIdx; i < count; i++) {
          final lt = (i - startIdx) / sr;
          final env = math.min(1.0, lt / 0.008) * math.exp(-lt * 5.2);
          final body = math.sin(2 * math.pi * freq * lt) * 0.65 +
              math.sin(2 * math.pi * freq * 2.0 * lt) * 0.14 * math.exp(-lt * 12.0) +
              math.sin(2 * math.pi * freq * 3.0 * lt) * 0.05 * math.exp(-lt * 18.0);
          buf[i] += body * env * 0.34;
        }
      }

    case SfxType.fire:
      // Crisp comedy rimshot ("ba-dum-tss") — tom hit + snare crack + soft hi-hat.
      var lp = 0.0;
      var hp = 0.0;
      var prev = 0.0;
      for (var i = 0; i < count; i++) {
        final t = i / sr;
        final white = rng.nextDouble() * 2 - 1;
        lp = lp * 0.82 + white * 0.18;
        hp = 0.88 * (hp + white - prev);
        prev = white;

        double s = 0;
        // 1. Soft tom ("ba") at 0.00s
        if (t < 0.14) {
          final f = 145.0 + 45.0 * math.exp(-t * 25.0);
          s += math.sin(2 * math.pi * f * t) * math.min(1.0, t / 0.004) * math.exp(-t * 22.0) * 0.55;
        }
        // 2. Crisp wood rimshot ("dum") at 0.11s
        if (t >= 0.11) {
          final lt = t - 0.11;
          final env = math.min(1.0, lt / 0.003) * math.exp(-lt * 26.0);
          s += (math.sin(2 * math.pi * 220.0 * lt) * 0.55 +
                  math.sin(2 * math.pi * 510.0 * lt) * 0.25 +
                  lp * 0.35) *
              env *
              0.72;
        }
        // 3. Soft brushed cymbal ("tss") at 0.21s
        if (t >= 0.21) {
          final lt = t - 0.21;
          final env = math.min(1.0, lt / 0.006) * math.exp(-lt * 13.0);
          s += hp * env * 0.26;
        }
        buf[i] = _tanh(s * 1.1) * 0.82;
      }

    case SfxType.drop:
      // Playful two-note warm wooden marimba down-step (G4 -> Eb4).
      const hits = [(0.00, 392.00), (0.19, 311.13)];
      for (final (start, freq) in hits) {
        final startIdx = (start * sr).round();
        for (var i = startIdx; i < count; i++) {
          final lt = (i - startIdx) / sr;
          final env = math.min(1.0, lt / 0.005) * math.exp(-lt * 7.5);
          // Classic marimba resonance: fundamental + 4th harmonic wood knock.
          final s = math.sin(2 * math.pi * freq * lt) * 0.78 +
              math.sin(2 * math.pi * freq * 4.0 * lt) * 0.12 * math.exp(-lt * 28.0);
          buf[i] += s * env * 0.72;
        }
      }

    case SfxType.gasp:
      // Dramatic orchestral double timpani ("dun-dun!") at 110 Hz -> 82.4 Hz.
      const hits = [(0.00, 110.0), (0.21, 82.41)];
      var lp = 0.0;
      for (final (start, baseFreq) in hits) {
        final startIdx = (start * sr).round();
        var phase = 0.0;
        for (var i = startIdx; i < count; i++) {
          final lt = (i - startIdx) / sr;
          final freq = baseFreq * (1.0 + 0.16 * math.exp(-lt * 18.0));
          phase += 2 * math.pi * freq / sr;
          final env = math.min(1.0, lt / 0.008) * math.exp(-lt * 5.2);
          final white = rng.nextDouble() * 2 - 1;
          lp = lp * 0.90 + white * 0.10;
          final mallet = lp * math.exp(-lt * 40.0) * 0.30;
          final drum = math.sin(phase) * 0.75 + math.sin(phase * 1.5) * 0.22 * math.exp(-lt * 9.0) + mallet;
          buf[i] += _tanh(drum) * env * 0.75;
        }
      }

    case SfxType.pop:
      // Crisp, silky modern bubble pop (260 Hz -> 560 Hz, 140ms).
      var phase = 0.0;
      for (var i = 0; i < count; i++) {
        final t = i / sr;
        final freq = 260.0 + 300.0 * (1.0 - math.exp(-t * 28.0));
        phase += 2 * math.pi * freq / sr;
        final env = math.min(1.0, t / 0.006) * math.exp(-t * 24.0);
        buf[i] = math.sin(phase) * env * 0.78;
      }
  }

  // Soft 12ms fade-out at the very end to guarantee zero click/pop artifacts.
  final fadeSamples = math.min(count, (sr * 0.012).round());
  for (var i = 0; i < fadeSamples; i++) {
    buf[count - 1 - i] *= i / fadeSamples;
  }

  final pcm = Uint8List(count * 2);
  final view = ByteData.sublistView(pcm);
  for (var i = 0; i < count; i++) {
    final clamped = buf[i].clamp(-0.98, 0.98);
    view.setInt16(i * 2, (clamped * 32767).round(), Endian.little);
  }
  return encodeWav(pcm, sr);
}

/// Non-interrupting studio SFX player that mixes softly over active speech
/// without stealing Android audio focus.
class SfxPlayer {
  final _player = AudioPlayer(
    handleInterruptions: false,
    androidApplyAudioAttributes: false,
  );
  final _files = <SfxType, String>{};
  bool muted = false;
  bool _disposed = false;

  Future<void> play(SfxType type) async {
    if (muted || _disposed) return;
    try {
      var path = _files[type];
      if (path == null || !File(path).existsSync()) {
        final file = File('${Directory.systemTemp.path}/object_talk_sfx_v3_${type.name}.wav');
        if (!file.existsSync()) {
          await file.writeAsBytes(generateSfxWav(type), flush: true);
        }
        path = file.path;
        _files[type] = path;
      }
      if (_disposed) return;
      await _player.stop();
      await _player.setVolume(0.65);
      await _player.setFilePath(path);
      unawaited(_player.play());
    } catch (e) {
      debugPrint('SFX playback skipped: $e');
    }
  }

  Future<void> stop() async {
    if (_disposed) return;
    try {
      await _player.stop();
    } catch (_) {}
  }

  Future<void> dispose() async {
    _disposed = true;
    await _player.dispose();
  }
}
