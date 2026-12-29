import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Rect;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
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
  ObjectStore({Directory? root, bool? enableCloudSync})
      : _rootOverride = root,
        _enableCloudSync = enableCloudSync ?? (root == null);

  final Directory? _rootOverride;
  final bool _enableCloudSync;
  final _writeChains = <String, Future<void>>{};

  Future<void> _serialized(String id, Future<void> Function() task) {
    final prev = _writeChains[id] ?? Future<void>.value();
    final next = prev.catchError((_) {}).then((_) => task());
    _writeChains[id] = next;
    return next.whenComplete(() {
      if (identical(_writeChains[id], next)) _writeChains.remove(id);
    });
  }

  CollectionReference<Map<String, dynamic>>? _cloudCol() {
    if (!_enableCloudSync) return null;
    try {
      final uid = FirebaseAuth.instance.currentUser?.uid;
      if (uid == null) return null;
      return FirebaseFirestore.instance.collection('users').doc(uid).collection('objects');
    } catch (_) {
      return null;
    }
  }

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

  Future<void> save(SavedObject obj) => _serialized(obj.id, () async {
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
        unawaited(_pushCloud(obj, meta));
      });

  Future<void> _pushCloud(SavedObject obj, Map<String, dynamic> meta) async {
    final col = _cloudCol();
    if (col == null) return;
    try {
      final doc = Map<String, dynamic>.from(meta);
      final cutoutB64 = base64Encode(obj.cutout.png);
      final chatB64 = base64Encode(obj.chatPhoto);
      // Keep well below Firestore's 1 MiB document limit.
      if (cutoutB64.length <= 680000) doc['cutoutB64'] = cutoutB64;
      if (chatB64.length <= 180000) doc['chatPhotoB64'] = chatB64;
      await col.doc(obj.id).set(doc);
    } catch (e) {
      debugPrint('Cloud sync save skipped: $e');
    }
  }

  /// Update just the persona and transcript for an already-saved object.
  Future<void> updateMeta(String id, Persona persona, List<Message> messages) => _serialized(id, () async {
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
        final col = _cloudCol();
        if (col != null) {
          unawaited(
            col.doc(id).set({
              'id': id,
              'updatedAt': raw['updatedAt'],
              'persona': raw['persona'],
              'turns': raw['turns'],
            }, SetOptions(merge: true)).catchError((Object e) {
              debugPrint('Cloud sync update skipped: $e');
            }),
          );
        }
      });

  /// Pull any objects saved on another device for the signed-in user into local
  /// storage and return the merged list.
  Future<List<SavedObject>> syncFromCloud({bool includePhotos = true}) async {
    final local = await loadAll(includePhotos: includePhotos);
    final col = _cloudCol();
    if (col == null) return local;
    try {
      final snap = await col.orderBy('updatedAt', descending: true).limit(30).get();
      final localById = {for (final o in local) o.id: o};
      for (final doc in snap.docs) {
        final d = doc.data();
        final id = (d['id'] as String?) ?? doc.id;
        final remoteAt = DateTime.tryParse((d['updatedAt'] as String?) ?? '') ?? DateTime.fromMillisecondsSinceEpoch(0);
        final existing = localById[id];
        if (existing != null && !remoteAt.isAfter(existing.updatedAt)) continue;
        final cutoutB64 = d['cutoutB64'] as String?;
        final chatB64 = d['chatPhotoB64'] as String?;
        if (cutoutB64 == null && existing == null) continue;
        final cutoutPng = cutoutB64 != null ? base64Decode(cutoutB64) : existing!.cutout.png;
        final chatPng = chatB64 != null ? base64Decode(chatB64) : (existing?.chatPhoto ?? cutoutPng);
        final framePng = existing?.frame ?? cutoutPng;
        final r = d['cutoutRect'] as List<dynamic>?;
        final rect = (r != null && r.length == 4)
            ? Rect.fromLTRB(
                (r[0] as num).toDouble(),
                (r[1] as num).toDouble(),
                (r[2] as num).toDouble(),
                (r[3] as num).toDouble(),
              )
            : (existing?.cutout.rect ?? const Rect.fromLTRB(0.2, 0.25, 0.8, 0.65));
        final turns = (d['turns'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(SavedTurn.fromJson)
            .toList();
        final merged = SavedObject(
          id: id,
          persona: Persona.fromJson(d['persona'] as Map<String, dynamic>),
          cutout: Cutout(png: cutoutPng, rect: rect, masked: d['cutoutMasked'] == true),
          frame: framePng,
          chatPhoto: chatPng,
          turns: turns,
          updatedAt: remoteAt,
        );
        // Save locally without echoing back to cloud.
        final dir = Directory('${(await _root()).path}/$id');
        if (!await dir.exists()) await dir.create(recursive: true);
        await Future.wait([
          File('${dir.path}/meta.json').writeAsString(
            jsonEncode({
              'id': merged.id,
              'updatedAt': merged.updatedAt.toIso8601String(),
              'persona': merged.persona.toJson(),
              'cutoutMasked': merged.cutout.masked,
              'cutoutRect': [rect.left, rect.top, rect.right, rect.bottom],
              'turns': turns.map((t) => t.toJson()).toList(),
            }),
            flush: true,
          ),
          File('${dir.path}/cutout.png').writeAsBytes(cutoutPng, flush: true),
          File('${dir.path}/frame.png').writeAsBytes(framePng, flush: true),
          File('${dir.path}/chat_photo.png').writeAsBytes(chatPng, flush: true),
        ]);
      }
      return await loadAll(includePhotos: includePhotos);
    } catch (e) {
      debugPrint('Cloud sync pull skipped: $e');
      return local;
    }
  }

  /// Loads all saved objects. Pass [includePhotos: false] for lightweight home
  /// grids so full-resolution `frame.png` files are only read into RAM when an
  /// object is actually opened via [hydrate].
  Future<List<SavedObject>> loadAll({bool includePhotos = true}) async {
    final root = await _root();
    final out = <SavedObject>[];
    await for (final entity in root.list()) {
      if (entity is! Directory) continue;
      final loaded = await _readDir(entity, includePhotos: includePhotos);
      if (loaded != null) out.add(loaded);
    }
    out.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return out;
  }

  /// Ensures [obj] has its full `frame` and `chatPhoto` bytes loaded from disk.
  Future<SavedObject> hydrate(SavedObject obj) async {
    if (obj.frame.isNotEmpty && obj.chatPhoto.isNotEmpty) return obj;
    final dir = Directory('${(await _root()).path}/${obj.id}');
    final full = await _readDir(dir, includePhotos: true);
    return full ?? obj;
  }

  Future<SavedObject?> _readDir(Directory dir, {bool includePhotos = true}) async {
    try {
      final metaFile = File('${dir.path}/meta.json');
      final cutoutFile = File('${dir.path}/cutout.png');
      final frameFile = File('${dir.path}/frame.png');
      final chatPhotoFile = File('${dir.path}/chat_photo.png');
      if (!await metaFile.exists() || !await cutoutFile.exists() || !await frameFile.exists()) return null;

      final meta = jsonDecode(await metaFile.readAsString()) as Map<String, dynamic>;
      final Uint8List cutoutPng;
      final Uint8List framePng;
      final Uint8List chatPhotoPng;
      if (includePhotos) {
        final [c, f, p] = await Future.wait([
          cutoutFile.readAsBytes(),
          frameFile.readAsBytes(),
          await chatPhotoFile.exists() ? chatPhotoFile.readAsBytes() : cutoutFile.readAsBytes(),
        ]);
        cutoutPng = c;
        framePng = f;
        chatPhotoPng = p;
      } else {
        cutoutPng = await cutoutFile.readAsBytes();
        framePng = Uint8List(0);
        chatPhotoPng = Uint8List(0);
      }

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

  Future<void> delete(String id) => _serialized(id, () async {
        final dir = Directory('${(await _root()).path}/$id');
        if (await dir.exists()) await dir.delete(recursive: true);
        final col = _cloudCol();
        if (col != null) {
          unawaited(col.doc(id).delete().catchError((Object e) {
            debugPrint('Cloud sync delete skipped: $e');
          }));
        }
      });
}
