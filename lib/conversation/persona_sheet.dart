import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../ai/persona.dart';
import '../ui/theme.dart';
import 'conversation.dart';

/// Bottom sheet to inspect the scanned object's cast details and customize its
/// Gemini voice (all 30 voices), age estimate, character behavior, and voice
/// direction/accent live.
class PersonaSheet extends StatefulWidget {
  const PersonaSheet({super.key, required this.conversation, required this.accent});
  final Conversation conversation;
  final Color accent;

  @override
  State<PersonaSheet> createState() => _PersonaSheetState();
}

class _PersonaSheetState extends State<PersonaSheet> {
  late String _voiceName = widget.conversation.persona.voiceName;
  late SpeakStyle _speakStyle = widget.conversation.persona.speakStyle;
  late final _age = TextEditingController(text: widget.conversation.persona.ageEstimate);
  late final _personality = TextEditingController(text: widget.conversation.persona.personality);
  late final _direction = TextEditingController(text: widget.conversation.persona.voiceDirection);

  static const _quickTones = [
    'warm Ghanaian accent, expressive Accra cadence, playful',
    'older gravelly Ghanaian uncle accent, unhurried, dry humour',
    'lively Nigerian accent, dramatic, witty',
    'youthful, upbeat, playful',
    'elderly, dry, unhurried, wise',
    'gravelly, grumpy, sarcastic',
  ];

  @override
  void dispose() {
    _age.dispose();
    _personality.dispose();
    _direction.dispose();
    super.dispose();
  }

  Persona _buildUpdated() {
    final p = widget.conversation.persona;
    final age = _age.text.trim();
    final personality = _personality.text.trim();
    final direction = _direction.text.trim();
    return p.copyWith(
      voiceName: _voiceName,
      speakStyle: _speakStyle,
      ageEstimate: age.isEmpty ? p.ageEstimate : age,
      personality: personality.isEmpty ? p.personality : personality,
      voiceDirection: direction.isEmpty ? p.voiceDirection : direction,
    );
  }

  void _save({bool preview = false}) {
    final updated = _buildUpdated();
    widget.conversation.updatePersona(updated);
    HapticFeedback.selectionClick();
    if (preview) {
      widget.conversation.speaker.stop();
      widget.conversation.speaker.enqueue(
        "Hey, it's ${updated.characterName}. How does this voice sound?",
      );
      return;
    }
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.conversation.persona;
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    return Padding(
      padding: EdgeInsets.only(bottom: bottomInset),
      child: DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.78,
        minChildSize: 0.45,
        maxChildSize: 0.92,
        builder: (context, scrollController) => SafeArea(
          top: false,
          child: ListView(
            controller: scrollController,
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
            children: [
              Text(
                '${p.characterName}’s Voice & Age',
                style: const TextStyle(fontFamily: voiceFont, fontSize: 28, color: Palette.bone),
              ),
              const SizedBox(height: 4),
              Text(
                '${p.identifiedAs} · Origin: ${p.origin}',
                style: TextStyle(fontSize: 14, color: widget.accent),
              ),
              const SizedBox(height: 18),
              const Text('Language & Style', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Palette.muted)),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final style in SpeakStyle.values)
                    ChoiceChip(
                      selected: _speakStyle == style,
                      showCheckmark: false,
                      label: Text(
                        style.label,
                        style: TextStyle(
                          fontSize: 13,
                          color: _speakStyle == style ? Palette.ink : Palette.bone,
                          fontWeight: _speakStyle == style ? FontWeight.w600 : FontWeight.normal,
                        ),
                      ),
                      selectedColor: widget.accent,
                      backgroundColor: Palette.inkRaised,
                      side: BorderSide(color: _speakStyle == style ? widget.accent : Palette.inkLine),
                      onSelected: (_) => setState(() => _speakStyle = style),
                    ),
                ],
              ),
              const SizedBox(height: 16),
              const Text('Age / Era', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Palette.muted)),
              const SizedBox(height: 6),
              TextField(
                controller: _age,
                style: const TextStyle(fontSize: 15, color: Palette.bone),
                cursorColor: Palette.bone,
                decoration: InputDecoration(
                  hintText: 'e.g. made in 2022, antique 1950s, brand new',
                  hintStyle: const TextStyle(color: Palette.muted),
                  filled: true,
                  fillColor: Palette.inkRaised,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: BorderSide.none),
                ),
              ),
              const SizedBox(height: 16),
              const Text(
                'Character Behavior & Personality',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Palette.muted),
              ),
              const SizedBox(height: 6),
              TextField(
                controller: _personality,
                minLines: 2,
                maxLines: 4,
                style: const TextStyle(fontSize: 14, height: 1.35, color: Palette.bone),
                cursorColor: Palette.bone,
                decoration: InputDecoration(
                  hintText: 'How they act, feel, and treat conversations…',
                  hintStyle: const TextStyle(color: Palette.muted),
                  filled: true,
                  fillColor: Palette.inkRaised,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: BorderSide.none),
                ),
              ),
              const SizedBox(height: 16),
              const Text(
                'Voice Direction (age, accent, pace, tone)',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Palette.muted),
              ),
              const SizedBox(height: 6),
              TextField(
                controller: _direction,
                minLines: 1,
                maxLines: 2,
                style: const TextStyle(fontSize: 15, color: Palette.bone),
                cursorColor: Palette.bone,
                decoration: InputDecoration(
                  hintText: 'e.g. late fifties, dry Glaswegian, unhurried',
                  hintStyle: const TextStyle(color: Palette.muted),
                  filled: true,
                  fillColor: Palette.inkRaised,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: BorderSide.none),
                ),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final preset in _quickTones)
                    ActionChip(
                      label: Text(preset, style: const TextStyle(fontSize: 12, color: Palette.bone)),
                      backgroundColor: Palette.inkRaised,
                      side: const BorderSide(color: Palette.inkLine),
                      onPressed: () => setState(() => _direction.text = preset),
                    ),
                ],
              ),
              const SizedBox(height: 18),
              Text(
                'Gemini Voice ($_voiceName · ${geminiVoices[_voiceName] ?? ''})',
                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Palette.muted),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final entry in geminiVoices.entries)
                    ChoiceChip(
                      selected: _voiceName == entry.key,
                      showCheckmark: false,
                      label: Text(
                        '${entry.key} · ${entry.value}',
                        style: TextStyle(
                          fontSize: 13,
                          color: _voiceName == entry.key ? Palette.ink : Palette.bone,
                          fontWeight: _voiceName == entry.key ? FontWeight.w600 : FontWeight.normal,
                        ),
                      ),
                      selectedColor: widget.accent,
                      backgroundColor: Palette.inkRaised,
                      side: BorderSide(color: _voiceName == entry.key ? widget.accent : Palette.inkLine),
                      onSelected: (_) => setState(() => _voiceName = entry.key),
                    ),
                ],
              ),
              const SizedBox(height: 22),
              Row(
                children: [
                  Expanded(
                    child: SizedBox(
                      height: 50,
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: Palette.bone,
                          side: const BorderSide(color: Palette.inkLine),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                        ),
                        onPressed: () => _save(preview: true),
                        icon: const Icon(Icons.volume_up_rounded, size: 18),
                        label: const Text('Preview', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: SizedBox(
                      height: 50,
                      child: TextButton(
                        style: TextButton.styleFrom(
                          backgroundColor: Palette.bone,
                          foregroundColor: Palette.ink,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                        ),
                        onPressed: _save,
                        child: const Text('Save', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
