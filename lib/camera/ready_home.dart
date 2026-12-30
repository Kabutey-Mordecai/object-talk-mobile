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

/// Standard Material 3 home shell with 3-tab NavigationBar:
///   0: Objects (2-column gallery + Group Chat FAB + compact language picker)
///   1: Scan (launches live AR viewfinder immediately)
///   2: Meetings (full-screen Past Meetings & Exported MP4 Videos manager)
class ReadyHome extends StatefulWidget {
  const ReadyHome({
    super.key,
    required this.saved,
    this.meetings = const [],
    required this.speakStyle,
    required this.onStyleChanged,
    required this.onStart,
    required this.onOpenSaved,
    required this.onDeleteSaved,
    this.onUpdateSaved,
    this.onOpenVoiceStudio,
    required this.onMeet,
    this.onOpenMeeting,
    this.onDownloadMeetingVideo,
    this.onDeleteMeeting,
    this.onSignOut,
  });

  final List<SavedObject> saved;
  final List<SavedMeeting> meetings;
  final SpeakStyle speakStyle;
  final void Function(SpeakStyle) onStyleChanged;
  final VoidCallback onStart;
  final void Function(SavedObject) onOpenSaved;
  final void Function(SavedObject) onDeleteSaved;
  final void Function(SavedObject, Persona)? onUpdateSaved;
  final void Function(SavedObject)? onOpenVoiceStudio;
  final VoidCallback? onMeet;
  final void Function(SavedMeeting)? onOpenMeeting;
  final void Function(SavedMeeting)? onDownloadMeetingVideo;
  final void Function(SavedMeeting)? onDeleteMeeting;
  final Future<void> Function()? onSignOut;

  @override
  State<ReadyHome> createState() => _ReadyHomeState();
}

class _ReadyHomeState extends State<ReadyHome> {
  /// 0 = Objects, 2 = Meetings (index 1 triggers the live camera directly).
  int _tab = 0;

  void _onDestinationSelected(int index) {
    HapticFeedback.selectionClick();
    if (index == 1) {
      widget.onStart();
      return;
    }
    setState(() => _tab = index);
  }

  void _openLanguagePicker() {
    HapticFeedback.selectionClick();
    showModalBottomSheet<void>(
      context: context,
      builder: (sheetCtx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Default Language',
                style: TextStyle(fontFamily: voiceFont, fontSize: 26, color: Palette.bone),
              ),
              const SizedBox(height: 4),
              const Text(
                'Newly scanned objects will speak in this language by default.',
                style: TextStyle(fontSize: 13, color: Palette.muted),
              ),
              const SizedBox(height: 14),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 360),
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: SpeakStyle.values.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 6),
                  itemBuilder: (_, i) {
                    final style = SpeakStyle.values[i];
                    final selected = widget.speakStyle == style;
                    return ListTile(
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                        side: BorderSide(
                          color: selected ? splashOrbColor.withValues(alpha: 0.7) : Palette.inkLine,
                        ),
                      ),
                      tileColor: selected ? Palette.surfaceHigh : Palette.inkRaised,
                      title: Text(
                        style.label,
                        style: TextStyle(
                          color: Palette.bone,
                          fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                        ),
                      ),
                      trailing: selected
                          ? Icon(Icons.check_circle_rounded, color: splashOrbColor, size: 22)
                          : null,
                      onTap: () {
                        HapticFeedback.selectionClick();
                        widget.onStyleChanged(style);
                        Navigator.pop(sheetCtx);
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _openAccountSheet() {
    final user = FirebaseAuth.instance.currentUser;
    showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 0, 24, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                user?.displayName ?? 'Signed in',
                style: const TextStyle(fontFamily: voiceFont, fontSize: 28, color: Palette.bone),
              ),
              if (user?.email != null) ...[
                const SizedBox(height: 4),
                Text(user!.email!, style: const TextStyle(fontSize: 15, color: Palette.muted)),
              ],
              if (widget.onSignOut != null) ...[
                const SizedBox(height: 24),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: () {
                      Navigator.pop(sheetContext);
                      widget.onSignOut!();
                    },
                    icon: const Icon(Icons.logout_rounded, size: 20),
                    label: const Text('Sign out'),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final user = FirebaseAuth.instance.currentUser;
    final photo = user?.photoURL;
    final firstName = user?.displayName?.trim().split(' ').firstOrNull;
    final showGroupFab = _tab == 0 && widget.onMeet != null;

    return Scaffold(
      backgroundColor: Palette.ink,
      appBar: AppBar(
        titleSpacing: 20,
        title: Text(
          _tab == 0 ? 'Object Talk' : 'Meetings & Videos',
          style: const TextStyle(fontFamily: voiceFont, fontSize: 26, color: Palette.bone),
        ),
        actions: [
          if (_tab == 0)
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: ActionChip(
                avatar: Icon(Icons.translate_rounded, size: 16, color: splashOrbColor),
                label: Text(
                  widget.speakStyle.label,
                  style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Palette.bone),
                ),
                backgroundColor: Palette.inkRaised,
                side: const BorderSide(color: Palette.inkLine),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
                onPressed: _openLanguagePicker,
              ),
            ),
          if (widget.onSignOut != null)
            Padding(
              padding: const EdgeInsets.only(right: 12),
              child: IconButton(
                tooltip: 'Account',
                onPressed: _openAccountSheet,
                icon: CircleAvatar(
                  radius: 16,
                  backgroundColor: Palette.surfaceHigh,
                  backgroundImage: photo == null ? null : NetworkImage(photo),
                  child: photo == null ? const Icon(Icons.person_rounded, size: 18, color: Palette.bone) : null,
                ),
              ),
            ),
        ],
      ),
      body: _tab == 0 ? _buildObjectsTab(firstName) : _buildMeetingsTab(),
      floatingActionButton: showGroupFab
          ? FloatingActionButton.extended(
              backgroundColor: Palette.bone,
              foregroundColor: Palette.ink,
              elevation: 2,
              onPressed: widget.onMeet,
              icon: const Icon(Icons.groups_rounded),
              label: const Text('Group Chat', style: TextStyle(fontWeight: FontWeight.w600)),
            )
          : null,
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: _onDestinationSelected,
        destinations: [
          const NavigationDestination(
            icon: Icon(Icons.grid_view_outlined),
            selectedIcon: Icon(Icons.grid_view_rounded),
            label: 'Objects',
          ),
          const NavigationDestination(
            icon: Icon(Icons.center_focus_strong_outlined),
            selectedIcon: Icon(Icons.center_focus_strong_rounded),
            label: 'Scan',
          ),
          NavigationDestination(
            icon: Badge(
              isLabelVisible: widget.meetings.isNotEmpty,
              label: Text('${widget.meetings.length}'),
              backgroundColor: splashOrbColor,
              textColor: Palette.ink,
              child: const Icon(Icons.forum_outlined),
            ),
            selectedIcon: Badge(
              isLabelVisible: widget.meetings.isNotEmpty,
              label: Text('${widget.meetings.length}'),
              backgroundColor: splashOrbColor,
              textColor: Palette.ink,
              child: const Icon(Icons.forum_rounded),
            ),
            label: 'Meetings',
          ),
        ],
      ),
    );
  }

  Widget _buildObjectsTab(String? firstName) {
    if (widget.saved.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              CustomPaint(
                size: const Size.square(156),
                painter: OrbPainter(color: splashOrbColor, look: const Offset(0.2, -0.15)),
              ),
              const SizedBox(height: 28),
              Text(
                firstName != null && firstName.isNotEmpty ? 'Ready, $firstName?' : 'Wake something up',
                textAlign: TextAlign.center,
                style: const TextStyle(fontFamily: voiceFont, fontSize: 34, height: 1.12, color: Palette.bone),
              ),
              const SizedBox(height: 10),
              const Text(
                'Point the camera at any everyday object to give it a voice, personality, and attitude.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 15, height: 1.45, color: Palette.muted),
              ),
              const SizedBox(height: 28),
              FilledButton.icon(
                onPressed: widget.onStart,
                icon: const Icon(Icons.camera_alt_rounded, size: 20),
                label: const Text('Scan your first object'),
              ),
            ],
          ),
        ),
      );
    }

    return CustomScrollView(
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
          sliver: SliverToBoxAdapter(
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        firstName != null && firstName.isNotEmpty ? 'Welcome back, $firstName' : 'Your Objects',
                        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: Palette.bone),
                      ),
                      const SizedBox(height: 2),
                      const Text(
                        'Tap to chat · Hold to edit or remove',
                        style: TextStyle(fontSize: 13, color: Palette.muted),
                      ),
                    ],
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                    color: Palette.inkRaised,
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: Palette.inkLine),
                  ),
                  child: Text(
                    '${widget.saved.length} saved',
                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: Palette.muted),
                  ),
                ),
              ],
            ),
          ),
        ),
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 100),
          sliver: SliverGrid(
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 2,
              mainAxisSpacing: 12,
              crossAxisSpacing: 12,
              childAspectRatio: 0.86,
            ),
            delegate: SliverChildBuilderDelegate(
              (context, i) {
                final item = widget.saved[i];
                final accent = Palette.accent(item.persona.category);
                return Card(
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () => widget.onOpenSaved(item),
                    onLongPress: () => _openObjectActions(context, item),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              gradient: RadialGradient(
                                colors: [
                                  accent.withValues(alpha: 0.16),
                                  Palette.surfaceContainer,
                                ],
                                radius: 0.85,
                              ),
                            ),
                            child: item.cutout.masked
                                ? Image.memory(item.cutout.png, fit: BoxFit.contain, gaplessPlayback: true)
                                : ClipRRect(
                                    borderRadius: BorderRadius.circular(12),
                                    child: Image.memory(item.cutout.png, fit: BoxFit.cover, gaplessPlayback: true),
                                  ),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                item.persona.characterName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontFamily: voiceFont, fontSize: 19, color: Palette.bone),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                item.persona.identifiedAs,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 12, color: Palette.muted),
                              ),
                              const SizedBox(height: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                decoration: BoxDecoration(
                                  color: accent.withValues(alpha: 0.14),
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Text(
                                  item.persona.speakStyle.label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: accent),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
              childCount: widget.saved.length,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildMeetingsTab() {
    if (widget.meetings.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 72,
                height: 72,
                decoration: BoxDecoration(
                  color: Palette.inkRaised,
                  shape: BoxShape.circle,
                  border: Border.all(color: Palette.inkLine),
                ),
                child: const Icon(Icons.forum_rounded, size: 32, color: Palette.muted),
              ),
              const SizedBox(height: 20),
              const Text(
                'No meetings yet',
                style: TextStyle(fontFamily: voiceFont, fontSize: 28, color: Palette.bone),
              ),
              const SizedBox(height: 8),
              const Text(
                'Start a group chat with 2 to 4 scanned objects. Your banter sessions and exported MP4 videos will be saved right here.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 14, height: 1.45, color: Palette.muted),
              ),
              const SizedBox(height: 24),
              if (widget.onMeet != null)
                FilledButton.icon(
                  onPressed: widget.onMeet,
                  icon: const Icon(Icons.groups_rounded, size: 20),
                  label: const Text('Start Group Chat'),
                )
              else
                FilledButton.icon(
                  onPressed: widget.onStart,
                  icon: const Icon(Icons.camera_alt_rounded, size: 20),
                  label: const Text('Scan 2+ objects first'),
                ),
            ],
          ),
        ),
      );
    }

    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
      itemCount: widget.meetings.length,
      separatorBuilder: (_, _) => const SizedBox(height: 12),
      itemBuilder: (context, i) {
        final m = widget.meetings[i];
        return Card(
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: widget.onOpenMeeting == null ? null : () => widget.onOpenMeeting!(m),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              m.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontFamily: voiceFont, fontSize: 21, color: Palette.bone),
                            ),
                            const SizedBox(height: 4),
                            Wrap(
                              spacing: 8,
                              runSpacing: 4,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                  decoration: BoxDecoration(
                                    color: Palette.surfaceHigh,
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: Text(
                                    m.vibeLabel,
                                    style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: Palette.bone),
                                  ),
                                ),
                                Text(
                                  '${m.turns.length} line${m.turns.length == 1 ? '' : 's'}'
                                  '${m.clipCount > 0 ? ' · ${m.clipCount} audio' : ''}'
                                  ' · ${_formatAge(m.updatedAt)}',
                                  style: const TextStyle(fontSize: 12, color: Palette.muted),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      if (widget.onDeleteMeeting != null)
                        IconButton(
                          tooltip: 'Delete meeting',
                          icon: const Icon(Icons.delete_outline_rounded, size: 20, color: Palette.muted),
                          onPressed: () => _confirmDeleteMeeting(context, m),
                        ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      if (widget.onOpenMeeting != null)
                        Expanded(
                          child: OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                              textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                            ),
                            onPressed: () => widget.onOpenMeeting!(m),
                            icon: const Icon(Icons.play_arrow_rounded, size: 18),
                            label: const Text('Open'),
                          ),
                        ),
                      if ((m.hasVideo || m.clipCount > 0) && widget.onDownloadMeetingVideo != null) ...[
                        const SizedBox(width: 10),
                        Expanded(
                          child: FilledButton.icon(
                            style: FilledButton.styleFrom(
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                              textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                            ),
                            onPressed: () => widget.onDownloadMeetingVideo!(m),
                            icon: Icon(
                              m.videoUpToDate ? Icons.download_rounded : Icons.movie_creation_rounded,
                              size: 18,
                            ),
                            label: Text(m.videoUpToDate ? 'Save MP4' : 'Export MP4'),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  static String _formatAge(DateTime dt) {
    final diff = DateTime.now().difference(dt);
    if (diff.inMinutes < 1) return 'just now';
    if (diff.inMinutes < 60) return '${diff.inMinutes}m ago';
    if (diff.inHours < 24) return '${diff.inHours}h ago';
    if (diff.inDays < 7) return '${diff.inDays}d ago';
    return '${dt.day}/${dt.month}/${dt.year}';
  }

  void _openObjectActions(BuildContext context, SavedObject item) {
    HapticFeedback.mediumImpact();
    if (widget.onUpdateSaved == null) {
      _confirmDeleteObject(context, item);
      return;
    }
    showModalBottomSheet<void>(
      context: context,
      builder: (sheetCtx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                item.persona.characterName,
                style: const TextStyle(fontFamily: voiceFont, fontSize: 26, color: Palette.bone),
              ),
              Text(
                '${item.persona.identifiedAs} · ${item.persona.speakStyle.label}',
                style: const TextStyle(fontSize: 13, color: Palette.muted),
              ),
              const SizedBox(height: 14),
              if (widget.onOpenVoiceStudio != null) ...[
                ListTile(
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                    side: const BorderSide(color: Palette.inkLine),
                  ),
                  tileColor: Palette.inkRaised,
                  leading: const Icon(Icons.record_voice_over_rounded, color: Palette.bone),
                  title: const Text('Voice Casting Studio', style: TextStyle(color: Palette.bone, fontWeight: FontWeight.w600)),
                  subtitle: const Text(
                    'Audition archetypes, preview voices & lock permanently',
                    style: TextStyle(fontSize: 12, color: Palette.muted),
                  ),
                  onTap: () {
                    Navigator.pop(sheetCtx);
                    widget.onOpenVoiceStudio!(item);
                  },
                ),
                const SizedBox(height: 8),
              ],
              ListTile(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                  side: const BorderSide(color: Palette.inkLine),
                ),
                tileColor: Palette.inkRaised,
                leading: const Icon(Icons.edit_rounded, color: Palette.bone),
                title: const Text('Rename character', style: TextStyle(color: Palette.bone)),
                onTap: () {
                  Navigator.pop(sheetCtx);
                  _renameObject(context, item);
                },
              ),
              const SizedBox(height: 8),
              ListTile(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                  side: const BorderSide(color: Palette.inkLine),
                ),
                tileColor: Palette.inkRaised,
                leading: const Icon(Icons.translate_rounded, color: Palette.bone),
                title: Text(
                  'Language (${item.persona.speakStyle.label})',
                  style: const TextStyle(color: Palette.bone),
                ),
                onTap: () {
                  Navigator.pop(sheetCtx);
                  _changeObjectLanguage(context, item);
                },
              ),
              const SizedBox(height: 8),
              ListTile(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                  side: const BorderSide(color: Palette.inkLine),
                ),
                tileColor: Palette.inkRaised,
                leading: const Icon(Icons.delete_outline_rounded, color: Palette.warn),
                title: const Text('Remove object', style: TextStyle(color: Palette.warn)),
                onTap: () {
                  Navigator.pop(sheetCtx);
                  _confirmDeleteObject(context, item);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _renameObject(BuildContext context, SavedObject item) {
    final controller = TextEditingController(text: item.persona.characterName);
    showDialog<void>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        title: const Text('Rename character', style: TextStyle(fontFamily: voiceFont, fontSize: 22)),
        content: TextField(
          controller: controller,
          autofocus: true,
          textCapitalization: TextCapitalization.words,
          style: const TextStyle(color: Palette.bone),
          decoration: InputDecoration(
            filled: true,
            fillColor: Palette.inkRaised,
            hintText: 'Character name',
            hintStyle: const TextStyle(color: Palette.muted),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(14)),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogCtx), child: const Text('Cancel')),
          FilledButton(
            onPressed: () {
              final next = controller.text.trim();
              Navigator.pop(dialogCtx);
              if (next.isNotEmpty && next != item.persona.characterName) {
                widget.onUpdateSaved?.call(item, item.persona.copyWith(characterName: next));
              }
            },
            child: const Text('Save'),
          ),
        ],
      ),
    ).then((_) => controller.dispose());
  }

  void _changeObjectLanguage(BuildContext context, SavedObject item) {
    showModalBottomSheet<void>(
      context: context,
      builder: (sheetCtx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${item.persona.characterName}’s Language',
                style: const TextStyle(fontFamily: voiceFont, fontSize: 24, color: Palette.bone),
              ),
              const SizedBox(height: 12),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 340),
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: SpeakStyle.values.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 6),
                  itemBuilder: (_, i) {
                    final style = SpeakStyle.values[i];
                    final selected = item.persona.speakStyle == style;
                    return ListTile(
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                        side: BorderSide(color: selected ? splashOrbColor : Palette.inkLine),
                      ),
                      tileColor: selected ? Palette.surfaceHigh : Palette.inkRaised,
                      title: Text(style.label, style: const TextStyle(color: Palette.bone)),
                      trailing: selected ? Icon(Icons.check_circle_rounded, color: splashOrbColor) : null,
                      onTap: () {
                        Navigator.pop(sheetCtx);
                        if (!selected) {
                          widget.onUpdateSaved?.call(item, item.persona.copyWith(speakStyle: style));
                        }
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _confirmDeleteObject(BuildContext context, SavedObject item) {
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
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
              widget.onDeleteSaved(item);
            },
            child: const Text('Remove', style: TextStyle(color: Palette.warn)),
          ),
        ],
      ),
    );
  }

  void _confirmDeleteMeeting(BuildContext context, SavedMeeting meeting) {
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete meeting?', style: TextStyle(color: Palette.bone)),
        content: Text(
          'Remove "${meeting.title}" from your saved meetings list?',
          style: const TextStyle(color: Palette.muted),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('Cancel')),
          TextButton(
            onPressed: () {
              Navigator.pop(dialogContext);
              widget.onDeleteMeeting?.call(meeting);
            },
            child: const Text('Delete', style: TextStyle(color: Palette.warn)),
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
              'Start Group Chat',
              style: TextStyle(fontFamily: voiceFont, fontSize: 26, color: Palette.bone),
            ),
            const SizedBox(height: 4),
            const Text(
              'Pick 2 to 4 objects to jump on stage and banter in their own voices.',
              style: TextStyle(fontSize: 13, color: Palette.muted),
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
                    color: picked
                        ? Color.alphaBlend(accent.withValues(alpha: 0.2), Palette.surfaceHigh)
                        : Palette.inkRaised,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                      side: BorderSide(color: picked ? accent.withValues(alpha: 0.6) : Palette.inkLine),
                    ),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(16),
                      onTap: () => _toggle(obj),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        child: Row(
                          children: [
                            SizedBox.square(
                              dimension: 40,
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
            const SizedBox(height: 14),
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
            const SizedBox(height: 16),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: ready
                    ? () => Navigator.pop(context, (participants: List<SavedObject>.of(_selected), vibe: _vibe))
                    : null,
                child: Text(
                  ready ? 'Start Group Chat (${_selected.length})' : 'Select ${2 - _selected.length} more',
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
