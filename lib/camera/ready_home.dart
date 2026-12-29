import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../ai/persona.dart';
import '../storage/meeting_store.dart';
import '../storage/object_store.dart';
import '../ui/orb.dart';
import '../ui/splash.dart';
import '../ui/theme.dart';
import 'meet_screen.dart';

/// Fast, lightweight home screen shown on launch so the app opens immediately
/// without blocking on ARCore/camera initialization until the user taps Scan.
/// Also displays previously scanned objects ("Remember objects"), past group
/// meetings & exported videos, and a button to start a new Group Chat.
class ReadyHome extends StatelessWidget {
  const ReadyHome({
    super.key,
    required this.saved,
    this.meetings = const [],
    required this.speakStyle,
    required this.onStyleChanged,
    required this.onStart,
    required this.onOpenSaved,
    required this.onDeleteSaved,
    required this.onMeet,
    this.onOpenMeeting,
    this.onDownloadMeetingVideo,
    this.onDeleteMeeting,
  });

  final List<SavedObject> saved;
  final List<SavedMeeting> meetings;
  final SpeakStyle speakStyle;
  final void Function(SpeakStyle) onStyleChanged;
  final VoidCallback onStart;
  final void Function(SavedObject) onOpenSaved;
  final void Function(SavedObject) onDeleteSaved;
  final VoidCallback? onMeet;
  final void Function(SavedMeeting)? onOpenMeeting;
  final void Function(SavedMeeting)? onDownloadMeetingVideo;
  final void Function(SavedMeeting)? onDeleteMeeting;

  @override
  Widget build(BuildContext context) {
    final user = FirebaseAuth.instance.currentUser;
    final firstName = user?.displayName?.trim().split(' ').firstOrNull;
    return ColoredBox(
      color: Palette.ink,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 54, 24, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (saved.isEmpty)
                Expanded(
                  child: Center(
                    child: CustomPaint(
                      size: const Size.square(170),
                      painter: OrbPainter(color: splashOrbColor, look: const Offset(0.2, -0.15)),
                    ),
                  ),
                )
              else ...[
                Text(
                  firstName != null && firstName.isNotEmpty ? 'Welcome back, $firstName' : 'Your Objects',
                  style: const TextStyle(fontFamily: voiceFont, fontSize: 34, height: 1.12, color: Palette.bone),
                ),
                const SizedBox(height: 6),
                const Text(
                  'Tap any object to pick up where you left off, or hold to remove.',
                  style: TextStyle(fontSize: 14, color: Palette.muted),
                ),
                const SizedBox(height: 16),
                Expanded(
                  child: GridView.builder(
                    itemCount: saved.length,
                    gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: 2,
                      mainAxisSpacing: 12,
                      crossAxisSpacing: 12,
                      childAspectRatio: 0.92,
                    ),
                    itemBuilder: (context, i) {
                      final item = saved[i];
                      final accent = Palette.accent(item.persona.category);
                      return Material(
                        color: Palette.inkRaised,
                        borderRadius: BorderRadius.circular(18),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(18),
                          onTap: () => onOpenSaved(item),
                          onLongPress: () => _confirmDelete(context, item),
                          child: Padding(
                            padding: const EdgeInsets.all(12),
                            child: Column(
                              children: [
                                Expanded(
                                  child: item.cutout.masked
                                      ? Image.memory(item.cutout.png, fit: BoxFit.contain, gaplessPlayback: true)
                                      : ClipRRect(
                                          borderRadius: BorderRadius.circular(12),
                                          child: Image.memory(item.cutout.png, fit: BoxFit.cover, gaplessPlayback: true),
                                        ),
                                ),
                                const SizedBox(height: 8),
                                Text(
                                  item.persona.characterName,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontFamily: voiceFont, fontSize: 19, color: Palette.bone),
                                ),
                                Text(
                                  '${item.persona.identifiedAs} · ${item.persona.speakStyle.label}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 12, color: accent),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
                const SizedBox(height: 12),
                if (meetings.isNotEmpty) ...[
                  const Text(
                    'Past Meetings & Videos',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Palette.muted),
                  ),
                  const SizedBox(height: 6),
                  SizedBox(
                    height: 66,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      itemCount: meetings.length,
                      separatorBuilder: (_, _) => const SizedBox(width: 8),
                      itemBuilder: (context, i) {
                        final m = meetings[i];
                        return Material(
                          color: Palette.inkRaised,
                          borderRadius: BorderRadius.circular(14),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(14),
                            onTap: onOpenMeeting == null ? null : () => onOpenMeeting!(m),
                            onLongPress: onDeleteMeeting == null ? null : () => onDeleteMeeting!(m),
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(14),
                                border: Border.all(color: Palette.inkLine),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      ConstrainedBox(
                                        constraints: const BoxConstraints(maxWidth: 160),
                                        child: Text(
                                          m.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontFamily: voiceFont,
                                            fontSize: 16,
                                            color: Palette.bone,
                                          ),
                                        ),
                                      ),
                                      Text(
                                        '${m.vibeLabel} · ${m.turns.length} lines',
                                        style: const TextStyle(fontSize: 11, color: Palette.muted),
                                      ),
                                    ],
                                  ),
                                  if (m.hasVideo && onDownloadMeetingVideo != null) ...[
                                    const SizedBox(width: 8),
                                    IconButton(
                                      padding: EdgeInsets.zero,
                                      constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                                      tooltip: 'Save to Gallery & Share Video',
                                      icon: Icon(Icons.download_rounded, color: splashOrbColor, size: 20),
                                      onPressed: () => onDownloadMeetingVideo!(m),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
              ],
              if (saved.isEmpty) ...[
                Text(
                  firstName != null && firstName.isNotEmpty ? 'Ready, $firstName?' : 'Ready to wake\nsomething up?',
                  style: const TextStyle(fontFamily: voiceFont, fontSize: 38, height: 1.12, color: Palette.bone),
                ),
                const SizedBox(height: 12),
                const Text(
                  'Open the camera, point at any everyday object, and tap the shutter to hear it speak.',
                  style: TextStyle(fontSize: 16, height: 1.45, color: Palette.muted),
                ),
                const SizedBox(height: 20),
              ],
              // 1-tap Language / Speaking Style selector
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (final style in SpeakStyle.values) ...[
                      ChoiceChip(
                        selected: speakStyle == style,
                        showCheckmark: false,
                        label: Text(
                          style.label,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: speakStyle == style ? FontWeight.w600 : FontWeight.normal,
                            color: speakStyle == style ? Palette.ink : Palette.bone,
                          ),
                        ),
                        selectedColor: splashOrbColor,
                        backgroundColor: Palette.inkRaised,
                        side: BorderSide(color: speakStyle == style ? splashOrbColor : Palette.inkLine),
                        onSelected: (_) {
                          HapticFeedback.selectionClick();
                          onStyleChanged(style);
                        },
                      ),
                      const SizedBox(width: 8),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 12),
              if (onMeet != null) ...[
                SizedBox(
                  width: double.infinity,
                  height: 52,
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Palette.bone,
                      side: const BorderSide(color: Palette.inkLine),
                      backgroundColor: Palette.inkRaised,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                    ),
                    onPressed: onMeet,
                    icon: const Icon(Icons.groups_rounded, size: 22),
                    label: const Text(
                      'Start a group chat',
                      style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
              ],
              SizedBox(
                width: double.infinity,
                height: 56,
                child: TextButton.icon(
                  style: TextButton.styleFrom(
                    backgroundColor: Palette.bone,
                    foregroundColor: Palette.ink,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                  ),
                  onPressed: onStart,
                  icon: const Icon(Icons.camera_alt_rounded, size: 22),
                  label: const Text(
                    'Scan an object',
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _confirmDelete(BuildContext context, SavedObject item) {
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: Palette.inkRaised,
        title: Text('Forget ${item.persona.characterName}?', style: const TextStyle(color: Palette.bone)),
        content: Text(
          'This removes ${item.persona.characterName} and your past chat from this device.',
          style: const TextStyle(color: Palette.muted),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('Cancel')),
          TextButton(
            onPressed: () {
              Navigator.pop(dialogContext);
              onDeleteSaved(item);
            },
            child: const Text('Remove', style: TextStyle(color: Palette.warn)),
          ),
        ],
      ),
    );
  }
}

/// Bottom sheet for choosing 2 to 4 saved objects for a group chat.
class MeetPickerSheet extends StatefulWidget {
  const MeetPickerSheet({super.key, required this.objects});
  final List<SavedObject> objects;

  @override
  State<MeetPickerSheet> createState() => _MeetPickerSheetState();
}

class _MeetPickerSheetState extends State<MeetPickerSheet> {
  static const _maxParticipants = 4;
  final _selected = <SavedObject>[];
  SquadVibe _vibe = SquadVibe.rivals;

  void _toggle(SavedObject obj) {
    HapticFeedback.selectionClick();
    setState(() {
      if (_selected.contains(obj)) {
        _selected.remove(obj);
      } else if (_selected.length < _maxParticipants) {
        _selected.add(obj);
      } else {
        _selected[_maxParticipants - 1] = obj;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final ready = _selected.length >= 2;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Pick 2 to 4 objects',
              style: TextStyle(fontFamily: voiceFont, fontSize: 26, color: Palette.bone),
            ),
            const SizedBox(height: 4),
            const Text(
              'They’ll hover together and debate, roast, and banter in their own distinct voices.',
              style: TextStyle(fontSize: 14, color: Palette.muted),
            ),
            const SizedBox(height: 14),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 280),
              child: ListView.separated(
                shrinkWrap: true,
                itemCount: widget.objects.length,
                separatorBuilder: (_, _) => const SizedBox(height: 8),
                itemBuilder: (context, i) {
                  final obj = widget.objects[i];
                  final order = _selected.indexOf(obj);
                  final picked = order >= 0;
                  final accent = Palette.accent(obj.persona.category);
                  return Material(
                    color: picked ? Color.alphaBlend(accent.withValues(alpha: 0.22), Palette.inkRaised) : Palette.inkRaised,
                    borderRadius: BorderRadius.circular(14),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(14),
                      onTap: () => _toggle(obj),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        child: Row(
                          children: [
                            SizedBox.square(
                              dimension: 38,
                              child: obj.cutout.masked
                                  ? Image.memory(obj.cutout.png, fit: BoxFit.contain)
                                  : ClipOval(child: Image.memory(obj.cutout.png, fit: BoxFit.cover)),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    obj.persona.characterName,
                                    style: const TextStyle(fontFamily: voiceFont, fontSize: 19, color: Palette.bone),
                                  ),
                                  Text(
                                    '${obj.persona.identifiedAs} · ${obj.persona.speakStyle.label}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 12, color: accent),
                                  ),
                                ],
                              ),
                            ),
                            if (picked)
                              Container(
                                width: 26,
                                height: 26,
                                alignment: Alignment.center,
                                decoration: BoxDecoration(color: accent, shape: BoxShape.circle),
                                child: Text(
                                  '${order + 1}',
                                  style: const TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w700,
                                    color: Palette.ink,
                                  ),
                                ),
                              )
                            else
                              const Icon(Icons.radio_button_unchecked_rounded, color: Palette.muted),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
            const SizedBox(height: 12),
            const Text(
              'Squad Vibe',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Palette.muted),
            ),
            const SizedBox(height: 8),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final vibe in SquadVibe.values) ...[
                    ChoiceChip(
                      selected: _vibe == vibe,
                      showCheckmark: false,
                      label: Text(
                        vibe.label,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: _vibe == vibe ? FontWeight.w600 : FontWeight.normal,
                          color: _vibe == vibe ? Palette.ink : Palette.bone,
                        ),
                      ),
                      selectedColor: splashOrbColor,
                      backgroundColor: Palette.inkRaised,
                      side: BorderSide(color: _vibe == vibe ? splashOrbColor : Palette.inkLine),
                      onSelected: (_) {
                        HapticFeedback.selectionClick();
                        setState(() => _vibe = vibe);
                      },
                    ),
                    const SizedBox(width: 8),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 14),
            SizedBox(
              width: double.infinity,
              height: 52,
              child: TextButton(
                style: TextButton.styleFrom(
                  backgroundColor: ready ? Palette.bone : Palette.inkLine,
                  foregroundColor: ready ? Palette.ink : Palette.muted,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                ),
                onPressed: ready
                    ? () => Navigator.pop(context, (participants: List<SavedObject>.of(_selected), vibe: _vibe))
                    : null,
                child: Text(
                  ready
                      ? 'Start Group Chat (${_selected.length})'
                      : 'Select ${2 - _selected.length} more',
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
