import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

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

  bool get hasVideo => videoPath != null && videoPath!.isNotEmpty && File(videoPath!).existsSync();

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

  Future<void> delete(String id) async {
    final file = File('${(await _root()).path}/$id.json');
    if (await file.exists()) await file.delete();
  }
}
