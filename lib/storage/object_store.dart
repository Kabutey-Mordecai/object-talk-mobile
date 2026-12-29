import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:path_provider/path_provider.dart';

import '../ai/persona.dart';
import '../conversation/conversation.dart';
import '../vision/cutout.dart';

/// A persisted message turn in a saved object's conversation history.
class SavedTurn {
  const SavedTurn({required this.fromUser, required this.text});
  final bool fromUser;
  final String text;

  Map<String, dynamic> toJson() => {'fromUser': fromUser, 'text': text};

  factory SavedTurn.fromJson(Map<String, dynamic> j) => SavedTurn(
        fromUser: j['fromUser'] == true,
        text: (j['text'] as String?) ?? '',
      );
}

/// A scanned object saved locally on-device so you can revisit it anytime
/// ("Remember objects") or let two saved objects meet and talk.
class SavedObject {
  const SavedObject({
    required this.id,
    required this.persona,
    required this.cutout,
    required this.frame,
    required this.chatPhoto,
    required this.turns,
    required this.updatedAt,
  });

  final String id;
  final Persona persona;
  final Cutout cutout;
  final Uint8List frame;
  final Uint8List chatPhoto;
  final List<SavedTurn> turns;
  final DateTime updatedAt;

  SavedObject copyWith({
    Persona? persona,
    List<SavedTurn>? turns,
    DateTime? updatedAt,
  }) =>
      SavedObject(
        id: id,
        persona: persona ?? this.persona,
        cutout: cutout,
        frame: frame,
        chatPhoto: chatPhoto,
        turns: turns ?? this.turns,
        updatedAt: updatedAt ?? this.updatedAt,
      );
}

/// Persists scanned objects (persona JSON, cutout/frame/chat PNGs, and chat
/// history) inside the app's documents directory.
class ObjectStore {
  ObjectStore({Directory? root}) : _rootOverride = root;

  final Directory? _rootOverride;

  Future<Directory> _root() async {
    if (_rootOverride != null) {
      if (!await _rootOverride.exists()) await _rootOverride.create(recursive: true);
      return _rootOverride;
    }
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory('${docs.path}/saved_objects');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// Create a new unique id for a freshly scanned object.
  static String newId() => DateTime.now().microsecondsSinceEpoch.toString();

  Future<void> save(SavedObject obj) async {
    final dir = Directory('${(await _root()).path}/${obj.id}');
    if (!await dir.exists()) await dir.create(recursive: true);
    final meta = {
      'id': obj.id,
      'updatedAt': obj.updatedAt.toIso8601String(),
      'persona': obj.persona.toJson(),
      'cutoutMasked': obj.cutout.masked,
      'cutoutRect': [obj.cutout.rect.left, obj.cutout.rect.top, obj.cutout.rect.right, obj.cutout.rect.bottom],
      'turns': obj.turns.map((t) => t.toJson()).toList(),
    };
    await Future.wait([
      File('${dir.path}/meta.json').writeAsString(jsonEncode(meta), flush: true),
      File('${dir.path}/cutout.png').writeAsBytes(obj.cutout.png, flush: true),
      File('${dir.path}/frame.png').writeAsBytes(obj.frame, flush: true),
      File('${dir.path}/chat_photo.png').writeAsBytes(obj.chatPhoto, flush: true),
    ]);
  }

  /// Update just the persona and transcript for an already-saved object.
  Future<void> updateMeta(String id, Persona persona, List<Message> messages) async {
    final dir = Directory('${(await _root()).path}/$id');
    final metaFile = File('${dir.path}/meta.json');
    if (!await metaFile.exists()) return;
    final raw = jsonDecode(await metaFile.readAsString()) as Map<String, dynamic>;
    raw['updatedAt'] = DateTime.now().toIso8601String();
    raw['persona'] = persona.toJson();
    raw['turns'] = messages
        .where((m) => !m.streaming && m.text.trim().isNotEmpty)
        .map((m) => SavedTurn(fromUser: m.fromUser, text: m.text).toJson())
        .toList();
    await metaFile.writeAsString(jsonEncode(raw), flush: true);
  }

  Future<List<SavedObject>> loadAll() async {
    final root = await _root();
    final out = <SavedObject>[];
    await for (final entity in root.list()) {
      if (entity is! Directory) continue;
      final loaded = await _readDir(entity);
      if (loaded != null) out.add(loaded);
    }
    out.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return out;
  }

  Future<SavedObject?> _readDir(Directory dir) async {
    try {
      final metaFile = File('${dir.path}/meta.json');
      final cutoutFile = File('${dir.path}/cutout.png');
      final frameFile = File('${dir.path}/frame.png');
      final chatPhotoFile = File('${dir.path}/chat_photo.png');
      if (!await metaFile.exists() || !await cutoutFile.exists() || !await frameFile.exists()) return null;

      final meta = jsonDecode(await metaFile.readAsString()) as Map<String, dynamic>;
      final [cutoutPng, framePng, chatPhotoPng] = await Future.wait([
        cutoutFile.readAsBytes(),
        frameFile.readAsBytes(),
        await chatPhotoFile.exists() ? chatPhotoFile.readAsBytes() : cutoutFile.readAsBytes(),
      ]);

      final r = meta['cutoutRect'] as List<dynamic>?;
      final rect = (r != null && r.length == 4)
          ? Rect.fromLTRB(
              (r[0] as num).toDouble(),
              (r[1] as num).toDouble(),
              (r[2] as num).toDouble(),
              (r[3] as num).toDouble(),
            )
          : const Rect.fromLTRB(0.2, 0.25, 0.8, 0.65);

      final rawTurns = meta['turns'] as List<dynamic>? ?? const [];
      return SavedObject(
        id: (meta['id'] as String?) ?? dir.uri.pathSegments.where((s) => s.isNotEmpty).last,
        persona: Persona.fromJson(meta['persona'] as Map<String, dynamic>),
        cutout: Cutout(png: cutoutPng, rect: rect, masked: meta['cutoutMasked'] == true),
        frame: framePng,
        chatPhoto: chatPhotoPng,
        turns: rawTurns.whereType<Map<String, dynamic>>().map(SavedTurn.fromJson).toList(),
        updatedAt: DateTime.tryParse((meta['updatedAt'] as String?) ?? '') ?? DateTime.fromMillisecondsSinceEpoch(0),
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> delete(String id) async {
    final dir = Directory('${(await _root()).path}/$id');
    if (await dir.exists()) await dir.delete(recursive: true);
  }
}
