import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import '../ai/persona.dart';
import '../ui/theme.dart';
import '../vision/cutout.dart';

const _videoChannel = MethodChannel('object_talk/video');

/// Live export progress updated from Android's `VideoClipExporter`.
final videoExportProgress = ValueNotifier<({double progress, String stage})>(
  (progress: 0, stage: 'Preparing video…'),
);

bool _videoHandlerBound = false;

void _ensureVideoHandler() {
  if (_videoHandlerBound) return;
  _videoHandlerBound = true;
  _videoChannel.setMethodCallHandler((call) async {
    if (call.method == 'exportProgress' && call.arguments is Map) {
      final map = call.arguments as Map;
      final p = ((map['progress'] as num?)?.toDouble() ?? 0).clamp(0.0, 1.0);
      final stage = (map['stage'] as String?) ?? 'Exporting video…';
      videoExportProgress.value = (progress: p, stage: stage);
    }
  });
}

/// Signals Android's native `VideoClipExporter` to cancel the current export.
Future<void> cancelVideoExport() async {
  try {
    await _videoChannel.invokeMethod<void>('cancelExport');
  } catch (_) {}
}

/// Displays a live Material 3 export progress dialog with percentage, stage,
/// and a Cancel button so the user always sees real progress.
void showVideoExportDialog(BuildContext context) {
  videoExportProgress.value = (progress: 0.0, stage: 'Stitching audio clips…');
  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => AlertDialog(
      title: const Text('Exporting MP4 Video', style: TextStyle(fontFamily: voiceFont, fontSize: 22)),
      content: ValueListenableBuilder<({double progress, String stage})>(
        valueListenable: videoExportProgress,
        builder: (_, state, _) {
          final pct = (state.progress * 100).round().clamp(0, 100);
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: LinearProgressIndicator(
                  value: state.progress > 0 ? state.progress : null,
                  minHeight: 8,
                  backgroundColor: Palette.surfaceHigh,
                  color: Palette.bone,
                ),
              ),
              const SizedBox(height: 12),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Text(
                      state.stage,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 13, color: Palette.muted),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '$pct%',
                    style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: Palette.bone),
                  ),
                ],
              ),
            ],
          );
        },
      ),
      actions: [
        TextButton(
          onPressed: () {
            videoExportProgress.value = (progress: videoExportProgress.value.progress, stage: 'Cancelling…');
            cancelVideoExport();
          },
          child: const Text('Cancel', style: TextStyle(color: Palette.warn)),
        ),
      ],
    ),
  );
}

/// A captured spoken turn (raw 16-bit mono PCM + loudness envelope) ready to
/// be stitched into a shareable 9:16 MP4 highlight clip.
class RecordedTurnClip {
  const RecordedTurnClip({
    required this.speakerIndex,
    required this.text,
    required this.pcm,
    required this.sampleRate,
    required this.envelope,
  });

  final int speakerIndex;
  final String text;
  final Uint8List pcm;
  final int sampleRate;
  final List<double> envelope;

  int get durationMs => sampleRate <= 0 ? 0 : ((pcm.lengthInBytes ~/ 2) * 1000) ~/ sampleRate;
}

/// Linearly resamples 16-bit signed mono PCM from [fromRate] to [toRate].
Uint8List resamplePcm16(Uint8List pcm, int fromRate, int toRate) {
  if (fromRate == toRate || fromRate <= 0 || toRate <= 0 || pcm.lengthInBytes < 2) {
    return pcm;
  }
  final inCount = pcm.lengthInBytes ~/ 2;
  final outCount = ((inCount * toRate) / fromRate).round().clamp(1, 1 << 24);
  final inView = ByteData.sublistView(pcm);
  final out = Uint8List(outCount * 2);
  final outView = ByteData.sublistView(out);
  final ratio = (inCount - 1) / (outCount > 1 ? outCount - 1 : 1);

  for (var i = 0; i < outCount; i++) {
    final pos = i * ratio;
    final idx = pos.floor().clamp(0, inCount - 1);
    final next = (idx + 1).clamp(0, inCount - 1);
    final frac = pos - idx;
    final s0 = inView.getInt16(idx * 2, Endian.little);
    final s1 = inView.getInt16(next * 2, Endian.little);
    final sample = (s0 + (s1 - s0) * frac).round().clamp(-32768, 32767);
    outView.setInt16(i * 2, sample, Endian.little);
  }
  return out;
}

/// Stitches all recorded [clips] (up to [maxTotalMs], default 2 minutes) into
/// a uniform 44.1 kHz mono 16-bit PCM stream with [gapMs] of silence between
/// speakers and returns the timed segment metadata for the native video encoder.
({Uint8List pcm, List<Map<String, Object>> segments}) stitchClips(
  List<RecordedTurnClip> clips, {
  int targetSampleRate = 44100,
  int gapMs = 260,
  int maxTotalMs = 120000,
}) {
  // Keep as many of the latest turns as fit cleanly within maxTotalMs (always at least 1).
  final chosen = <RecordedTurnClip>[];
  var accMs = 0;
  for (final clip in clips.reversed) {
    final d = clip.durationMs;
    if (d <= 0) continue;
    final nextTotal = accMs + d + (chosen.isEmpty ? 0 : gapMs);
    if (chosen.isNotEmpty && nextTotal > maxTotalMs) break;
    chosen.insert(0, clip);
    accMs = nextTotal;
  }

  final gapSamples = (targetSampleRate * gapMs) ~/ 1000;
  final gapBytes = Uint8List(gapSamples * 2);
  final builder = BytesBuilder(copy: false);
  final segments = <Map<String, Object>>[];
  var cursorMs = 0;

  for (var i = 0; i < chosen.length; i++) {
    final clip = chosen[i];
    final resampled = resamplePcm16(clip.pcm, clip.sampleRate, targetSampleRate);
    final durationMs = ((resampled.lengthInBytes ~/ 2) * 1000) ~/ targetSampleRate;
    builder.add(resampled);
    segments.add({
      'speakerIndex': clip.speakerIndex,
      'text': clip.text,
      'startMs': cursorMs,
      'durationMs': durationMs,
      'envelope': clip.envelope,
    });
    cursorMs += durationMs;
    if (i < chosen.length - 1) {
      builder.add(gapBytes);
      cursorMs += gapMs;
    }
  }

  return (pcm: builder.toBytes(), segments: segments);
}

/// Exports the latest recorded Group Chat turns into a vertical 9:16 MP4
/// (720×1280, H.264 + AAC) via Android's native `MediaCodec` + `MediaMuxer`
/// and saves a permanent copy into the phone's Gallery (`Movies/Object Talk`).
/// Returns the saved local MP4 file path and whether the Gallery copy succeeded.
Future<({String path, bool gallerySaved})> exportGroupVideo({
  required List<Persona> personas,
  required List<Cutout> cutouts,
  required List<RecordedTurnClip> clips,
  required String vibeLabel,
  int? mvpIndex,
}) async {
  _ensureVideoHandler();
  videoExportProgress.value = (progress: 0.02, stage: 'Preparing ${clips.length} audio clips…');
  const sampleRate = 44100;
  final stitched = stitchClips(clips, targetSampleRate: sampleRate);
  if (stitched.segments.isEmpty || stitched.pcm.isEmpty) {
    throw StateError('No recorded voice clips yet. Let the objects speak a line first!');
  }

  final participants = [
    for (var i = 0; i < personas.length; i++)
      {
        'name': personas[i].characterName,
        'accent': Palette.accent(personas[i].category).toARGB32(),
        'png': i < cutouts.length ? cutouts[i].png : Uint8List(0),
        'masked': i < cutouts.length ? cutouts[i].masked : true,
      },
  ];

  final res = await _videoChannel.invokeMethod<Object?>('exportClip', {
    'participants': participants,
    'segments': stitched.segments,
    'pcm': stitched.pcm,
    'sampleRate': sampleRate,
    'vibeLabel': vibeLabel,
    'mvpIndex': ?mvpIndex,
  });
  String? mp4Path;
  var gallerySaved = false;
  if (res is Map) {
    mp4Path = res['path'] as String?;
    gallerySaved = res['gallerySaved'] == true;
  } else if (res is String) {
    mp4Path = res;
    gallerySaved = true;
  }
  if (mp4Path == null || mp4Path.isEmpty) {
    throw StateError('Video exporter returned no file path');
  }
  return (path: mp4Path, gallerySaved: gallerySaved);
}

/// Re-saves an already-exported MP4 file into Android's Gallery (`Movies/Object Talk`).
Future<bool> saveVideoToGallery(String mp4Path) async {
  final ok = await _videoChannel.invokeMethod<bool>('saveToGallery', {'path': mp4Path});
  return ok == true;
}

/// Shares an already-exported MP4 file via the OS share sheet.
Future<void> shareExistingVideo(String mp4Path, String title) async {
  await SharePlus.instance.share(
    ShareParams(
      files: [XFile(mp4Path, mimeType: 'video/mp4')],
      text: '$title — Object Talk 🎬',
    ),
  );
}

/// Interactive "Best Of" Highlight Picker bottom sheet.
/// Lets the user export **Full Banter**, **Last 30s**, or checkbox-pick
/// specific lines to cut a tight, viral TikTok/WhatsApp Status clip.
Future<({List<RecordedTurnClip> clips, bool isFull})?> showHighlightPickerSheet(
  BuildContext context, {
  required List<RecordedTurnClip> clips,
  required List<Persona> personas,
}) {
  if (clips.length <= 2) {
    return Future.value((clips: clips, isFull: true));
  }
  return showModalBottomSheet<({List<RecordedTurnClip> clips, bool isFull})>(
    context: context,
    isScrollControlled: true,
    builder: (sheetCtx) => _HighlightPickerSheet(clips: clips, personas: personas),
  );
}

class _HighlightPickerSheet extends StatefulWidget {
  const _HighlightPickerSheet({required this.clips, required this.personas});
  final List<RecordedTurnClip> clips;
  final List<Persona> personas;

  @override
  State<_HighlightPickerSheet> createState() => _HighlightPickerSheetState();
}

class _HighlightPickerSheetState extends State<_HighlightPickerSheet> {
  late final Set<int> _selected = {for (var i = 0; i < widget.clips.length; i++) i};
  String _preset = 'full'; // full, last30, custom

  void _selectAll() {
    HapticFeedback.selectionClick();
    setState(() {
      _preset = 'full';
      _selected
        ..clear()
        ..addAll(List.generate(widget.clips.length, (i) => i));
    });
  }

  void _selectLast30s() {
    HapticFeedback.selectionClick();
    final picked = <int>{};
    var accMs = 0;
    for (var i = widget.clips.length - 1; i >= 0; i--) {
      final d = widget.clips[i].durationMs;
      if (picked.isNotEmpty && accMs + d > 30000) break;
      picked.add(i);
      accMs += d + 260;
    }
    setState(() {
      _preset = 'last30';
      _selected
        ..clear()
        ..addAll(picked);
    });
  }

  void _toggle(int i) {
    HapticFeedback.selectionClick();
    setState(() {
      if (_selected.contains(i)) {
        _selected.remove(i);
      } else {
        _selected.add(i);
      }
      _preset = _selected.length == widget.clips.length ? 'full' : 'custom';
    });
  }

  int get _totalSeconds {
    var ms = 0;
    for (final i in _selected) {
      ms += widget.clips[i].durationMs + 260;
    }
    return (ms / 1000).ceil();
  }

  @override
  Widget build(BuildContext context) {
    final sortedIndices = _selected.toList()..sort();
    final ready = sortedIndices.isNotEmpty;
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.72,
      minChildSize: 0.45,
      maxChildSize: 0.92,
      builder: (_, scrollController) => SafeArea(
        top: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Pick Highlight Clips',
                    style: TextStyle(fontFamily: voiceFont, fontSize: 24, color: Palette.bone),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${sortedIndices.length} of ${widget.clips.length} clips selected · ~${_totalSeconds}s',
                    style: const TextStyle(fontSize: 13, color: Palette.muted),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      ChoiceChip(
                        selected: _preset == 'full',
                        showCheckmark: false,
                        label: const Text('Full Banter'),
                        selectedColor: Palette.bone,
                        labelStyle: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: _preset == 'full' ? Palette.ink : Palette.bone,
                        ),
                        backgroundColor: Palette.inkRaised,
                        side: const BorderSide(color: Palette.inkLine),
                        onSelected: (_) => _selectAll(),
                      ),
                      const SizedBox(width: 8),
                      ChoiceChip(
                        selected: _preset == 'last30',
                        showCheckmark: false,
                        label: const Text('Last 30s ⚡'),
                        selectedColor: Palette.bone,
                        labelStyle: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: _preset == 'last30' ? Palette.ink : Palette.bone,
                        ),
                        backgroundColor: Palette.inkRaised,
                        side: const BorderSide(color: Palette.inkLine),
                        onSelected: (_) => _selectLast30s(),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const Divider(height: 1, color: Palette.inkLine),
            Expanded(
              child: ListView.separated(
                controller: scrollController,
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                itemCount: widget.clips.length,
                separatorBuilder: (_, _) => const SizedBox(height: 6),
                itemBuilder: (_, i) {
                  final clip = widget.clips[i];
                  final checked = _selected.contains(i);
                  final isHost = clip.speakerIndex < 0;
                  final persona = !isHost && clip.speakerIndex < widget.personas.length
                      ? widget.personas[clip.speakerIndex]
                      : null;
                  final accent = isHost
                      ? Palette.warn
                      : (persona != null ? Palette.accent(persona.category) : Palette.muted);
                  final secs = (clip.durationMs / 1000).ceil();
                  return CheckboxListTile(
                    value: checked,
                    onChanged: (_) => _toggle(i),
                    activeColor: accent,
                    checkColor: Palette.ink,
                    tileColor: checked ? Palette.surfaceHigh : Palette.inkRaised,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                      side: BorderSide(color: checked ? accent.withValues(alpha: 0.5) : Palette.inkLine),
                    ),
                    title: Text(
                      isHost ? 'STAGE MOMENT · ${secs}s' : '${persona?.characterName ?? 'Object'} · ${secs}s',
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: accent),
                    ),
                    subtitle: Text(
                      clip.text,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 14, color: Palette.bone),
                    ),
                  );
                },
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: ready
                      ? () => Navigator.pop(
                            context,
                            (
                              clips: [for (final i in sortedIndices) widget.clips[i]],
                              isFull: sortedIndices.length == widget.clips.length,
                            ),
                          )
                      : null,
                  icon: const Icon(Icons.movie_creation_rounded, size: 20),
                  label: Text(ready ? 'Export MP4 (~${_totalSeconds}s)' : 'Pick at least 1 clip'),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
