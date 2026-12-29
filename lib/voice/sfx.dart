import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';

import 'voice.dart';

/// Comic sound effects for Group Chat reactions, plot twists, and MVP crowning.
enum SfxType {
  /// Deep Vine-style sub-bass drop for Plot Twists.
  boom,

  /// Bright triumphant chord arpeggio for crowning the House MVP.
  fanfare,

  /// Punchy sizzle/burn stinger for 🔥 reactions.
  fire,

  /// Descending comic wah-wah drop for 💀 reactions.
  drop,

  /// Dramatic suspense hit for 😱 reactions.
  gasp,

  /// Crisp comic pop/chime for 😂 and 👏 reactions.
  pop,
}

/// Procedurally synthesizes a crisp 16-bit mono PCM WAV for [type] so SFX
/// require zero bundled audio assets and zero copyright clearance.
Uint8List generateSfxWav(SfxType type) {
  const sr = 22050;
  final rng = math.Random(type.index * 997 + 13);

  double durationSec;
  switch (type) {
    case SfxType.boom:
      durationSec = 0.65;
    case SfxType.fanfare:
      durationSec = 0.70;
    case SfxType.fire:
      durationSec = 0.42;
    case SfxType.drop:
      durationSec = 0.60;
    case SfxType.gasp:
      durationSec = 0.55;
    case SfxType.pop:
      durationSec = 0.24;
  }

  final count = (sr * durationSec).round();
  final pcm = Uint8List(count * 2);
  final view = ByteData.sublistView(pcm);
  var phase1 = 0.0;
  var phase2 = 0.0;
  var lpNoise = 0.0;

  for (var i = 0; i < count; i++) {
    final t = i / sr;
    final p = t / durationSec;
    final attack = math.min(1.0, t / 0.008);
    double sample = 0;

    switch (type) {
      case SfxType.boom:
        // Sub-bass pitch dive 125 Hz -> 36 Hz + subtle warm punch transient.
        final freq = 36.0 + 89.0 * math.exp(-t * 9.5);
        phase1 += 2 * math.pi * freq / sr;
        final env = attack * math.exp(-t * 4.4);
        final white = (rng.nextDouble() * 2 - 1);
        lpNoise = lpNoise * 0.85 + white * 0.15;
        final thump = lpNoise * math.exp(-t * 32.0) * 0.5;
        sample = (math.sin(phase1) * 0.82 + math.sin(phase1 * 2) * 0.18 + thump) * env;

      case SfxType.fanfare:
        // Quick royal major arpeggio (C5 -> E5 -> G5 -> C6) with warm harmonics.
        final noteIdx = (t / 0.11).floor().clamp(0, 3);
        const freqs = [523.25, 659.25, 783.99, 1046.50];
        final freq = freqs[noteIdx];
        phase1 += 2 * math.pi * freq / sr;
        phase2 += 2 * math.pi * (freq * 1.5) / sr;
        final env = attack * math.exp(-(t - noteIdx * 0.11).clamp(0.0, 1.0) * 5.2) * (1.0 - p * 0.25);
        sample = (math.sin(phase1) * 0.65 + math.sin(phase1 * 2) * 0.22 + math.sin(phase2) * 0.13) * env * 0.72;

      case SfxType.fire:
        // Filtered noise sizzle + rising sting.
        final white = (rng.nextDouble() * 2 - 1);
        lpNoise = lpNoise * 0.55 + white * 0.45;
        final freq = 320.0 + 540.0 * p;
        phase1 += 2 * math.pi * freq / sr;
        final env = attack * math.exp(-t * 6.5);
        sample = (lpNoise * 0.55 + math.sin(phase1) * 0.35) * env * 0.75;

      case SfxType.drop:
        // Classic two-step comic descending wah-wah drop.
        final freq = t < 0.25
            ? 392.0 - 45.0 * (t / 0.25)
            : 311.0 - 135.0 * ((t - 0.25) / 0.35);
        phase1 += 2 * math.pi * freq / sr;
        final env = attack * math.exp(-t * 3.8);
        sample = (math.sin(phase1) * 0.68 + math.sin(phase1 * 3) * 0.20) * env * 0.72;

      case SfxType.gasp:
        // Dramatic minor suspense chord hit (D4 + F4 + Ab4).
        final env = attack * math.exp(-t * 4.8);
        sample = (math.sin(2 * math.pi * 293.66 * t) * 0.40 +
                math.sin(2 * math.pi * 349.23 * t) * 0.35 +
                math.sin(2 * math.pi * 415.30 * t) * 0.35) *
            env *
            0.70;

      case SfxType.pop:
        // Crisp upward comic bubble pop (280 Hz -> 860 Hz).
        final freq = 280.0 + 580.0 * (1.0 - math.exp(-t * 24.0));
        phase1 += 2 * math.pi * freq / sr;
        final env = attack * math.exp(-t * 16.0);
        sample = (math.sin(phase1) * 0.8 + math.sin(phase1 * 2) * 0.2) * env * 0.75;
    }

    final clamped = sample.clamp(-1.0, 1.0);
    view.setInt16(i * 2, (clamped * 32767).round(), Endian.little);
  }

  return encodeWav(pcm, sr);
}

/// Non-interrupting comic SFX player that mixes cleanly over active speech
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
        final file = File('${Directory.systemTemp.path}/object_talk_sfx_${type.name}.wav');
        if (!file.existsSync()) {
          await file.writeAsBytes(generateSfxWav(type), flush: true);
        }
        path = file.path;
        _files[type] = path;
      }
      if (_disposed) return;
      await _player.stop();
      await _player.setVolume(0.55);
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
