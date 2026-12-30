import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import '../video/video_exporter.dart';

/// A single turn stored in a past Group Chat meeting transcript.
class SavedMeetingTurn {
  const SavedMeetingTurn({required this.speakerIndex, required this.text});

  final int speakerIndex;
  final String text;

  Map<String, dynamic> toJson() => {'speakerIndex': speakerIndex, 'text': text};

  factory SavedMeetingTurn.fromJson(Map<String, dynamic> j) => SavedMeetingTurn(
        speakerIndex: (j['speakerIndex'] as num?)?.toInt() ?? -1,
        text: (j['text'] as String?) ?? '',
      );
}

/// Persisted record of a past Group Chat meeting, including its transcript,
/// squad vibe, participant IDs, and any exported MP4 video path so users can
/// revisit old meetings and download or share their videos anytime.
class SavedMeeting {
  const SavedMeeting({
    required this.id,
    required this.title,
    required this.vibeName,
    required this.vibeLabel,
    required this.participantIds,
    required this.participantNames,
    required this.turns,
    required this.updatedAt,
    this.videoPath,
    this.clipCount = 0,
    this.videoClipCount = 0,
    this.mvpIndex,
    this.spiceName,
    this.sharedStyleName,
  });

  final String id;
  final String title;
  final String vibeName;
  final String vibeLabel;
  final List<String> participantIds;
  final List<String> participantNames;
  final List<SavedMeetingTurn> turns;
  final DateTime updatedAt;
  final String? videoPath;
  final int clipCount;
  final int videoClipCount;
  final int? mvpIndex;
  final String? spiceName;
  final String? sharedStyleName;

  bool get hasVideo => videoPath != null && videoPath!.isNotEmpty && File(videoPath!).existsSync();

  /// True only when an exported MP4 exists AND includes every recorded audio clip.
  bool get videoUpToDate => hasVideo && (clipCount == 0 || videoClipCount >= clipCount);

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'vibeName': vibeName,
        'vibeLabel': vibeLabel,
        'participantIds': participantIds,
        'participantNames': participantNames,
        'turns': turns.map((t) => t.toJson()).toList(),
        'updatedAt': updatedAt.toIso8601String(),
        if (videoPath != null) 'videoPath': videoPath,
        if (clipCount > 0) 'clipCount': clipCount,
        if (videoClipCount > 0) 'videoClipCount': videoClipCount,
        if (mvpIndex != null) 'mvpIndex': mvpIndex,
        if (spiceName != null) 'spiceName': spiceName,
        if (sharedStyleName != null) 'sharedStyleName': sharedStyleName,
      };

  factory SavedMeeting.fromJson(Map<String, dynamic> j) => SavedMeeting(
        id: (j['id'] as String?) ?? '',
        title: (j['title'] as String?) ?? 'Group Chat',
        vibeName: (j['vibeName'] as String?) ?? 'rivals',
        vibeLabel: (j['vibeLabel'] as String?) ?? '⚔️ Rivals',
        participantIds: (j['participantIds'] as List<dynamic>? ?? const []).whereType<String>().toList(),
        participantNames: (j['participantNames'] as List<dynamic>? ?? const []).whereType<String>().toList(),
        turns: (j['turns'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(SavedMeetingTurn.fromJson)
            .toList(),
        updatedAt: DateTime.tryParse((j['updatedAt'] as String?) ?? '') ?? DateTime.fromMillisecondsSinceEpoch(0),
        videoPath: j['videoPath'] as String?,
        clipCount: (j['clipCount'] as num?)?.toInt() ?? 0,
        videoClipCount: (j['videoClipCount'] as num?)?.toInt() ?? 0,
        mvpIndex: (j['mvpIndex'] as num?)?.toInt(),
        spiceName: j['spiceName'] as String?,
        sharedStyleName: j['sharedStyleName'] as String?,
      );
}

/// Local persistence for past Group Chat meetings and their exported MP4 videos.
class MeetingStore {
  MeetingStore({Directory? root}) : _rootOverride = root;
  final Directory? _rootOverride;

  static String newId() => 'meet_${DateTime.now().microsecondsSinceEpoch}';

  Future<Directory> _root() async {
    if (_rootOverride != null) {
      if (!await _rootOverride.exists()) await _rootOverride.create(recursive: true);
      return _rootOverride;
    }
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory('${docs.path}/saved_meetings');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  Future<void> save(SavedMeeting meeting) async {
    final file = File('${(await _root()).path}/${meeting.id}.json');
    await file.writeAsString(jsonEncode(meeting.toJson()), flush: true);
  }

  Future<List<SavedMeeting>> loadAll() async {
    final dir = await _root();
    final out = <SavedMeeting>[];
    await for (final entity in dir.list()) {
      if (entity is! File || !entity.path.endsWith('.json')) continue;
      try {
        final raw = jsonDecode(await entity.readAsString()) as Map<String, dynamic>;
        out.add(SavedMeeting.fromJson(raw));
      } catch (_) {
        // Ignore corrupt files.
      }
    }
    out.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return out;
  }

  Future<void> saveClips(String meetingId, List<RecordedTurnClip> clips) async {
    final clipsDir = Directory('${(await _root()).path}/${meetingId}_clips');
    if (!await clipsDir.exists()) await clipsDir.create(recursive: true);
    final manifest = <Map<String, dynamic>>[];
    for (var i = 0; i < clips.length; i++) {
      final c = clips[i];
      final pcmFile = File('${clipsDir.path}/clip_$i.pcm');
      await pcmFile.writeAsBytes(c.pcm, flush: true);
      manifest.add({
        'file': 'clip_$i.pcm',
        'speakerIndex': c.speakerIndex,
        'text': c.text,
        'sampleRate': c.sampleRate,
        'envelope': c.envelope,
      });
    }
    await File('${clipsDir.path}/manifest.json').writeAsString(jsonEncode(manifest), flush: true);
  }

  Future<List<RecordedTurnClip>> loadClips(String meetingId) async {
    final clipsDir = Directory('${(await _root()).path}/${meetingId}_clips');
    final manifestFile = File('${clipsDir.path}/manifest.json');
    if (!await manifestFile.exists()) return const [];
    try {
      final list = jsonDecode(await manifestFile.readAsString()) as List<dynamic>;
      final out = <RecordedTurnClip>[];
      for (final raw in list.whereType<Map<String, dynamic>>()) {
        final name = raw['file'] as String?;
        if (name == null || name.isEmpty) continue;
        final pcmFile = File('${clipsDir.path}/$name');
        if (!await pcmFile.exists()) continue;
        final pcm = Uint8List.fromList(await pcmFile.readAsBytes());
        final env = (raw['envelope'] as List<dynamic>? ?? const [])
            .whereType<num>()
            .map((e) => e.toDouble())
            .toList();
        out.add(RecordedTurnClip(
          speakerIndex: (raw['speakerIndex'] as num?)?.toInt() ?? 0,
          text: (raw['text'] as String?) ?? '',
          pcm: pcm,
          sampleRate: (raw['sampleRate'] as num?)?.toInt() ?? 24000,
          envelope: env,
        ));
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  Future<void> delete(String id) async {
    final dir = await _root();
    final file = File('${dir.path}/$id.json');
    if (await file.exists()) await file.delete();
    final clipsDir = Directory('${dir.path}/${id}_clips');
    if (await clipsDir.exists()) await clipsDir.delete(recursive: true);
  }
}
