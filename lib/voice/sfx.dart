import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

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
      durationSec = 0.85;
    case SfxType.fanfare:
      durationSec = 0.85;
    case SfxType.fire:
      durationSec = 0.55;
    case SfxType.drop:
      durationSec = 0.75;
    case SfxType.gasp:
      durationSec = 0.65;
    case SfxType.pop:
      durationSec = 0.32;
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
        // Loud Vine-style bass boom (160 Hz -> 48 Hz + punchy harmonic crunch
        // that cuts clearly through phone speakers).
        final freq = 48.0 + 112.0 * math.exp(-t * 8.0);
        phase1 += 2 * math.pi * freq / sr;
        final env = attack * math.exp(-t * 3.4);
        final white = (rng.nextDouble() * 2 - 1);
        lpNoise = lpNoise * 0.75 + white * 0.25;
        final thump = lpNoise * math.exp(-t * 22.0) * 0.75;
        final raw = (math.sin(phase1) * 0.9 + math.sin(phase1 * 2) * 0.45 + math.sin(phase1 * 3) * 0.2 + thump) * env;
        sample = (raw * 1.35).clamp(-0.98, 0.98);

      case SfxType.fanfare:
        // Bright brassy royal fanfare (C5 -> E5 -> G5 -> C6).
        final noteIdx = (t / 0.13).floor().clamp(0, 3);
        const freqs = [523.25, 659.25, 783.99, 1046.50];
        final freq = freqs[noteIdx];
        phase1 += 2 * math.pi * freq / sr;
        phase2 += 2 * math.pi * (freq * 1.5) / sr;
        final env = attack * math.exp(-(t - noteIdx * 0.13).clamp(0.0, 1.0) * 3.8) * (1.0 - p * 0.2);
        sample = (math.sin(phase1) * 0.72 + math.sin(phase1 * 2) * 0.32 + math.sin(phase2) * 0.20) * env * 0.95;

      case SfxType.fire:
        // Crisp comic burn airhorn-sizzle sting.
        final white = (rng.nextDouble() * 2 - 1);
        lpNoise = lpNoise * 0.45 + white * 0.55;
        final freq = 420.0 + 620.0 * p;
        phase1 += 2 * math.pi * freq / sr;
        final env = attack * math.exp(-t * 4.5);
        sample = (lpNoise * 0.65 + math.sin(phase1) * 0.50 + math.sin(phase1 * 2) * 0.25) * env * 0.95;

      case SfxType.drop:
        // Loud classic two-step comic wah-wah trombone drop.
        final freq = t < 0.30
            ? 415.0 - 55.0 * (t / 0.30)
            : 330.0 - 150.0 * ((t - 0.30) / 0.45);
        phase1 += 2 * math.pi * freq / sr;
        final env = attack * math.exp(-t * 2.8);
        sample = (math.sin(phase1) * 0.78 + math.sin(phase1 * 2) * 0.32 + math.sin(phase1 * 3) * 0.18) * env * 0.95;

      case SfxType.gasp:
        // Loud dramatic dun-dun suspense chord hit.
        final env = attack * math.exp(-t * 3.6);
        sample = (math.sin(2 * math.pi * 293.66 * t) * 0.48 +
                math.sin(2 * math.pi * 349.23 * t) * 0.42 +
                math.sin(2 * math.pi * 415.30 * t) * 0.42 +
                math.sin(2 * math.pi * 587.33 * t) * 0.24) *
            env *
            0.95;

      case SfxType.pop:
        // Crisp comic double-pop chime (360 Hz -> 1100 Hz).
        final freq = 360.0 + 740.0 * (1.0 - math.exp(-t * 20.0));
        phase1 += 2 * math.pi * freq / sr;
        final env = attack * math.exp(-t * 10.5);
        sample = (math.sin(phase1) * 0.85 + math.sin(phase1 * 2) * 0.30) * env * 0.95;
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
        final file = File('${Directory.systemTemp.path}/object_talk_sfx_v2_${type.name}.wav');
        if (!file.existsSync()) {
          await file.writeAsBytes(generateSfxWav(type), flush: true);
        }
        path = file.path;
        _files[type] = path;
      }
      if (_disposed) return;
      await _player.stop();
      await _player.setVolume(1.0);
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
