import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../ai/persona.dart';
import '../ui/theme.dart';
import '../vision/cutout.dart';
import '../voice/voice.dart';

class _VoiceArchetype {
  const _VoiceArchetype({
    required this.emoji,
    required this.title,
    required this.subtitle,
    required this.voiceName,
    required this.direction,
    required this.ageEstimate,
  });

  final String emoji;
  final String title;
  final String subtitle;
  final String voiceName;
  final String direction;
  final String ageEstimate;
}

/// Interactive Material 3 Voice Casting Studio where users can audition
/// character archetypes, switch languages, browse all 30 voices, hear a native
/// live preview in the object's language, and lock the cast voice permanently.
class VoiceStudioSheet extends StatefulWidget {
  const VoiceStudioSheet({
    super.key,
    required this.persona,
    required this.onPreview,
    required this.onSave,
    this.cutout,
  });

  final Persona persona;
  final Cutout? cutout;
  final void Function(Persona candidate, String sampleLine) onPreview;
  final void Function(Persona updated) onSave;

  @override
  State<VoiceStudioSheet> createState() => _VoiceStudioSheetState();
}

class _VoiceStudioSheetState extends State<VoiceStudioSheet> {
  static const _archetypes = <_VoiceArchetype>[
    _VoiceArchetype(
      emoji: '👑',
      title: 'Elder Chief',
      subtitle: 'Deep, royal, dry humour',
      voiceName: 'Algenib',
      direction: 'elderly, deep gravelly Ghanaian chief, unhurried, dry humour',
      ageEstimate: 'antique 1960s elder',
    ),
    _VoiceArchetype(
      emoji: '🔥',
      title: 'Hyper Gen-Z',
      subtitle: 'Fast, upbeat, cheeky',
      voiceName: 'Puck',
      direction: 'youthful, upbeat, fast Accra street energy, playful',
      ageEstimate: 'brand new Gen-Z',
    ),
    _VoiceArchetype(
      emoji: '💅',
      title: 'Sassy Diva',
      subtitle: 'Sharp, dramatic, witty',
      voiceName: 'Leda',
      direction: 'early twenties, dramatic, sassy, sharp comebacks',
      ageEstimate: 'modern stylish',
    ),
    _VoiceArchetype(
      emoji: '😤',
      title: 'Grumpy Uncle',
      subtitle: 'Sarcastic, easily annoyed',
      voiceName: 'Charon',
      direction: 'older gravelly uncle, sarcastic, unimpressed, dry wit',
      ageEstimate: 'weathered 1980s veteran',
    ),
    _VoiceArchetype(
      emoji: '🎤',
      title: 'Hype MC',
      subtitle: 'Loud, energetic, comedic',
      voiceName: 'Fenrir',
      direction: 'excitable, loud party MC, theatrical, hilarious',
      ageEstimate: 'lively twenties',
    ),
    _VoiceArchetype(
      emoji: '🧘',
      title: 'Warm Auntie',
      subtitle: 'Smooth, gossipy, bold',
      voiceName: 'Aoede',
      direction: 'warm expressive Ghanaian auntie, gossipy, playful, bold',
      ageEstimate: 'seasoned mature',
    ),
  ];

  static const _femaleVoices = {
    'Aoede',
    'Autonoe',
    'Callirrhoe',
    'Despina',
    'Erinome',
    'Kore',
    'Laomedeia',
    'Leda',
    'Pulcherrima',
    'Sulafat',
    'Vindemiatrix',
    'Achernar',
  };

  late String _voiceName = widget.persona.voiceName;
  late SpeakStyle _speakStyle = widget.persona.speakStyle;
  late String _ageEstimate = widget.persona.ageEstimate;
  late final _direction = TextEditingController(text: widget.persona.voiceDirection);
  String _filter = 'All'; // All, Male, Female

  @override
  void dispose() {
    _direction.dispose();
    super.dispose();
  }

  Persona _buildCandidate() => widget.persona.copyWith(
        voiceName: _voiceName,
        speakStyle: _speakStyle,
        ageEstimate: _ageEstimate,
        voiceDirection: _direction.text.trim().isEmpty ? widget.persona.voiceDirection : _direction.text.trim(),
      );

  static String _sampleLineFor(Persona p) {
    final name = p.characterName;
    return switch (p.speakStyle) {
      SpeakStyle.ghanaPidgin => 'Chale, I be $name! How my new voice dey enter your ear?',
      SpeakStyle.nigeriaPidgin => 'How far, na me be $name! This my new voice sweet die!',
      SpeakStyle.twi => 'Akwaaba! Me din de $name. Wote me nne sɛn?',
      SpeakStyle.ga => 'Ojekoo! Mi gbɛi ji $name. Te onaa mi gbee tɛŋŋ?',
      SpeakStyle.ewe => 'Woezɔ! Nye ŋkɔe nye $name. Aleke nye gbe ɖi?',
      SpeakStyle.dagbani => 'Dasiba! N yuli n-nyɛ $name. N kɔli ŋɔ viɛla!',
      SpeakStyle.fante => 'Akwaaba! Me dzin dze $name. Eho tse dɛn?',
      SpeakStyle.english => "Hey, I'm $name! How does this new voice sound?",
    };
  }

  void _previewCurrent() {
    HapticFeedback.selectionClick();
    final candidate = _buildCandidate();
    widget.onPreview(candidate, _sampleLineFor(candidate));
  }

  void _pickArchetype(_VoiceArchetype a) {
    HapticFeedback.mediumImpact();
    setState(() {
      _voiceName = a.voiceName;
      _ageEstimate = a.ageEstimate;
      _direction.text = a.direction;
    });
    _previewCurrent();
  }

  void _saveAndClose() {
    HapticFeedback.selectionClick();
    widget.onSave(_buildCandidate());
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final accent = Palette.accent(widget.persona.category);
    final entries = geminiVoices.entries.where((e) {
      if (_filter == 'Female') return _femaleVoices.contains(e.key);
      if (_filter == 'Male') return !_femaleVoices.contains(e.key);
      return true;
    }).toList();

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.84,
        minChildSize: 0.5,
        maxChildSize: 0.94,
        builder: (_, scrollController) => SafeArea(
          top: false,
          child: Column(
            children: [
              // Header with cutout + title + instant Preview button
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 16, 12),
                child: Row(
                  children: [
                    if (widget.cutout != null) ...[
                      SizedBox.square(
                        dimension: 46,
                        child: widget.cutout!.masked
                            ? Image.memory(widget.cutout!.png, fit: BoxFit.contain)
                            : ClipOval(child: Image.memory(widget.cutout!.png, fit: BoxFit.cover)),
                      ),
                      const SizedBox(width: 12),
                    ],
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '${widget.persona.characterName} · Voice Studio',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontFamily: voiceFont, fontSize: 24, color: Palette.bone),
                          ),
                          Text(
                            '$_voiceName · ${_speakStyle.label}',
                            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: accent),
                          ),
                        ],
                      ),
                    ),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                        textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                      ),
                      onPressed: _previewCurrent,
                      icon: const Icon(Icons.volume_up_rounded, size: 18),
                      label: const Text('Test'),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1, color: Palette.inkLine),
              Expanded(
                child: ListView(
                  controller: scrollController,
                  padding: const EdgeInsets.fromLTRB(20, 14, 20, 16),
                  children: [
                    const Text(
                      '1-Tap Character Archetypes (tap to preview)',
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Palette.muted),
                    ),
                    const SizedBox(height: 10),
                    GridView.builder(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      itemCount: _archetypes.length,
                      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: 2,
                        mainAxisSpacing: 8,
                        crossAxisSpacing: 8,
                        childAspectRatio: 2.35,
                      ),
                      itemBuilder: (_, i) {
                        final a = _archetypes[i];
                        final active = _voiceName == a.voiceName && _direction.text == a.direction;
                        return Material(
                          color: active ? Palette.surfaceHigh : Palette.inkRaised,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                            side: BorderSide(color: active ? accent : Palette.inkLine, width: active ? 1.6 : 1),
                          ),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(14),
                            onTap: () => _pickArchetype(a),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                              child: Row(
                                children: [
                                  Text(a.emoji, style: const TextStyle(fontSize: 22)),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      mainAxisAlignment: MainAxisAlignment.center,
                                      children: [
                                        Text(
                                          a.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 13,
                                            fontWeight: FontWeight.w600,
                                            color: Palette.bone,
                                          ),
                                        ),
                                        Text(
                                          a.subtitle,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(fontSize: 10, color: Palette.muted),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                    const SizedBox(height: 18),
                    const Text(
                      'Language',
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Palette.muted),
                    ),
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
                                fontSize: 12,
                                color: _speakStyle == style ? Palette.ink : Palette.bone,
                                fontWeight: _speakStyle == style ? FontWeight.w600 : FontWeight.normal,
                              ),
                            ),
                            selectedColor: accent,
                            backgroundColor: Palette.inkRaised,
                            side: BorderSide(color: _speakStyle == style ? accent : Palette.inkLine),
                            onSelected: (_) {
                              HapticFeedback.selectionClick();
                              setState(() => _speakStyle = style);
                            },
                          ),
                      ],
                    ),
                    const SizedBox(height: 18),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            'All Voices (${entries.length})',
                            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Palette.muted),
                          ),
                        ),
                        for (final tab in ['All', 'Male', 'Female']) ...[
                          ChoiceChip(
                            visualDensity: VisualDensity.compact,
                            selected: _filter == tab,
                            showCheckmark: false,
                            label: Text(
                              tab,
                              style: TextStyle(
                                fontSize: 11,
                                color: _filter == tab ? Palette.ink : Palette.muted,
                                fontWeight: _filter == tab ? FontWeight.w600 : FontWeight.normal,
                              ),
                            ),
                            selectedColor: Palette.bone,
                            backgroundColor: Palette.inkRaised,
                            side: const BorderSide(color: Palette.inkLine),
                            onSelected: (_) => setState(() => _filter = tab),
                          ),
                          if (tab != 'Female') const SizedBox(width: 6),
                        ],
                      ],
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final entry in entries)
                          ChoiceChip(
                            selected: _voiceName == entry.key,
                            showCheckmark: false,
                            label: Text(
                              '${entry.key} · ${entry.value}',
                              style: TextStyle(
                                fontSize: 12,
                                color: _voiceName == entry.key ? Palette.ink : Palette.bone,
                                fontWeight: _voiceName == entry.key ? FontWeight.w600 : FontWeight.normal,
                              ),
                            ),
                            selectedColor: accent,
                            backgroundColor: Palette.inkRaised,
                            side: BorderSide(color: _voiceName == entry.key ? accent : Palette.inkLine),
                            onSelected: (_) {
                              HapticFeedback.selectionClick();
                              setState(() => _voiceName = entry.key);
                              _previewCurrent();
                            },
                          ),
                      ],
                    ),
                    const SizedBox(height: 18),
                    const Text(
                      'Custom Delivery Direction',
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Palette.muted),
                    ),
                    const SizedBox(height: 6),
                    TextField(
                      controller: _direction,
                      minLines: 1,
                      maxLines: 2,
                      style: const TextStyle(fontSize: 14, color: Palette.bone),
                      decoration: InputDecoration(
                        filled: true,
                        fillColor: Palette.inkRaised,
                        hintText: 'e.g. deep Ghanaian chief, dry humour, unhurried',
                        hintStyle: const TextStyle(color: Palette.muted),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(14),
                          borderSide: const BorderSide(color: Palette.inkLine),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(14),
                          borderSide: const BorderSide(color: Palette.inkLine),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
                child: SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: _saveAndClose,
                    icon: const Icon(Icons.check_rounded, size: 20),
                    label: const Text('Lock In Voice'),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Convenience helper to open [VoiceStudioSheet] using a [Voice] player for
/// live previews.
Future<void> showVoiceStudioSheet(
  BuildContext context, {
  required Persona persona,
  required Voice voice,
  required void Function(Persona updated) onSave,
  Cutout? cutout,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (_) => VoiceStudioSheet(
      persona: persona,
      cutout: cutout,
      onPreview: (candidate, sampleLine) {
        voice.stop();
        voice
          ..persona = candidate
          ..yarnVoiceOverride = null
          ..khayaSpeakerOverride = null
          ..enqueue(sampleLine);
      },
      onSave: onSave,
    ),
  );
}
