import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:object_talk/ai/gemini.dart';
import 'package:object_talk/ai/persona.dart';
import 'package:object_talk/conversation/conversation.dart';
import 'package:object_talk/storage/meeting_store.dart';
import 'package:object_talk/storage/object_store.dart';
import 'package:object_talk/ui/quote_card.dart';
import 'package:object_talk/video/video_exporter.dart';
import 'package:object_talk/vision/cutout.dart';
import 'package:object_talk/voice/khaya_tts.dart';
import 'package:object_talk/voice/sfx.dart';
import 'package:object_talk/voice/voice.dart';
import 'package:object_talk/voice/yarn_tts.dart';

const _caseJson = '''
{
  "name": "Google Pixel Buds Pro charging case",
  "category": "technology",
  "description": "A pebble-shaped charging case for wireless earbuds.",
  "age_estimate": "made in 2022",
  "origin": "Vietnam",
  "interesting_facts": ["It charges over Qi.", "", "Its hinge is rated for thousands of opens."],
  "observations": ["a scuff on my lid", "lying on a beige couch arm"],
  "character_name": "Dot",
  "personality": "Fussy, loyal, convinced the owner will lose her in the couch.",
  "speech_habits": "Quick, clipped sentences and sighs.",
  "voice_name": "leda",
  "voice_direction": "early twenties, crisp London, quick, a little exasperated",
  "greeting": "[sighs] The couch again? I'm Dot, by the way. Keep me out of the cushions.",
  "box_2d": [400, 300, 600, 700],
  "confidence": "high"
}''';

class _FakeSpeaker implements Speaker {
  final lines = <String>[];
  var stops = 0;
  @override
  bool get isBusy => false;
  @override
  void enqueue(String line) => lines.add(line);
  @override
  Future<void> stop() async => stops++;
}

void main() {
  group('parsePersona', () {
    test('casts a character from the identification JSON', () {
      final p = parsePersona(_caseJson);
      expect(p.identifiedAs, 'Google Pixel Buds Pro charging case');
      expect(p.characterName, 'Dot');
      expect(p.category, ObjectCategory.other); // technology collapses to other
      expect(p.voiceName, 'Leda'); // matched case-insensitively
      expect(p.voiceDirection, contains('London'));
      expect(p.facts, hasLength(2)); // blank fact dropped
      expect(p.observations, contains('a scuff on my lid'));
      expect(p.box, const Rect.fromLTRB(0.3, 0.4, 0.7, 0.6));
    });

    test('tolerates markdown fences and prose around the JSON', () {
      expect(parsePersona('Sure!\n```json\n$_caseJson\n```').characterName, 'Dot');
    });

    test('falls back sensibly when optional fields are missing or invalid', () {
      final p = parsePersona('{"name": "Granite pebble", "category": "mineral", "voice_name": "Robot", "box_2d": [1, 2]}');
      expect(p.characterName, 'Granite pebble');
      expect(p.category, ObjectCategory.mineral);
      expect(p.voiceName, 'Sulafat');
      expect(p.box, isNull);
      expect(p.greeting, contains('granite pebble'));
    });

    test('ignores a degenerate box', () {
      expect(parsePersona('{"name": "x", "box_2d": [500, 500, 505, 900]}').box, isNull);
    });

    test('reports no object detected', () {
      expect(
        () => parsePersona('{"error": "no_object_detected", "reason": "blank wall"}'),
        throwsA(isA<NotIdentifiedException>().having((e) => e.reason, 'reason', 'blank wall')),
      );
    });

    test('rejects malformed output', () {
      expect(() => parsePersona('not json at all'), throwsA(isA<PersonaFormatException>()));
      expect(() => parsePersona('[1, 2]'), throwsA(isA<PersonaFormatException>()));
      expect(() => parsePersona('{"category": "food"}'), throwsA(isA<PersonaFormatException>()));
    });
  });

  test('identification prompt offers every Gemini voice and asks for a box', () {
    for (final voice in geminiVoices.keys) {
      expect(identificationPrompt, contains(voice));
    }
    expect(identificationPrompt, contains('box_2d'));
  });

  test('system prompt is human and stays on its own topic', () {
    final prompt = parsePersona(_caseJson).systemPrompt;
    expect(prompt, contains('You are Dot'));
    expect(prompt, contains('Fussy, loyal'));
    expect(prompt, contains('a scuff on my lid'));
    expect(prompt, contains('YOUR ONE TOPIC IS YOURSELF'));
    expect(prompt, contains('do NOT answer it'));
    expect(prompt, contains('a shoe says it is a shoe, not a car'));
    expect(prompt, contains('Never break character'));
  });

  test('displayText hides markdown and vocal cues', () {
    expect(displayText('**I** am _very_ `old`.'), 'I am very old.');
    expect(displayText('[sighs] The couch again? [laughs] Fine.'), 'The couch again? Fine.');
    expect(displayText('See [my maker](https://x.y) now'), 'See my maker now');
    expect(displayText('<chuckle> Fine. <short pause> Go on.'), 'Fine. Go on.');
  });

  test('speechText keeps only cues TTS performs, as its tags', () {
    expect(speechText('[laughs] **Mate**, no.'), '<laugh> Mate, no.');
    expect(speechText('[scoffs] A car? <sigh> Please.'), '<pff> A car? <sigh> Please.');
    expect(speechText('[dramatic music] Hi [winks] there'), 'Hi there');
    expect(speechText('Just words.'), 'Just words.');
  });

  group('SentenceSplitter', () {
    test('emits sentences as the stream completes them', () {
      final s = SentenceSplitter();
      expect(s.take('I was stitched in Vietnam'), isEmpty);
      expect(s.take('I was stitched in Vietnam. Then I flew'), ['I was stitched in Vietnam.']);
      expect(s.take('I was stitched in Vietnam. Then I flew far!'), isEmpty); // no boundary yet
      expect(s.take('I was stitched in Vietnam. Then I flew far! Ok', isFinal: true), ['Then I flew far!', 'Ok']);
    });

    test('does not cut on short abbreviations or decimals', () {
      expect(SentenceSplitter().take('Mr. Lee wore me 3.5 years. Yes'), ['Mr. Lee wore me 3.5 years.']);
    });
  });

  group('Conversation', () {
    late _FakeSpeaker speaker;
    late Persona persona;
    setUp(() {
      speaker = _FakeSpeaker();
      persona = parsePersona(_caseJson);
    });

    test('shows the greeting without cues and speaks it in one piece', () {
      final c = Conversation(persona, speaker, reply: (_) => const Stream.empty());
      expect(c.messages.single.text, "The couch again? I'm Dot, by the way. Keep me out of the cushions.");
      c.speakGreeting();
      expect(speaker.lines, [persona.greeting]);
    });

    test('speaks the first sentence early and the rest in one call', () async {
      final controller = StreamController<String>();
      final c = Conversation(persona, speaker, reply: (_) => controller.stream);
      c.send('  Tell me about cars  ');
      expect(c.messages[1].text, 'Tell me about cars');
      expect(speaker.stops, 1); // talking over the object cuts it off
      c.send('ignored while streaming');
      expect(c.messages, hasLength(3));

      controller.add('I am a **case**, not a car. ');
      await pumpEventQueue();
      expect(c.messages.last.text, 'I am a case, not a car. ');
      expect(speaker.lines, ['I am a **case**, not a car.']);

      controller.add('Engines? No idea. [laughs] Ask me about my hinge.');
      await controller.close();
      await pumpEventQueue();
      expect(c.isStreaming, isFalse);
      expect(c.messages.last.failed, isFalse);
      expect(c.messages.last.text, 'I am a case, not a car. Engines? No idea. Ask me about my hinge.');
      expect(speaker.lines, ['I am a **case**, not a car.', 'Engines? No idea. [laughs] Ask me about my hinge.']);
    });

    test('keeps partial text and flags a dropped stream without speaking the rest', () async {
      final controller = StreamController<String>();
      final c = Conversation(persona, speaker, reply: (_) => controller.stream);
      c.send('Hello');
      controller.add('I was made');
      controller.addError(Exception('network'));
      await pumpEventQueue();
      expect(c.messages.last.text, 'I was made');
      expect(c.messages.last.failed, isTrue);
      expect(c.isStreaming, isFalse);
      expect(speaker.lines, isEmpty);
    });

    test('ignores blank input', () {
      final c = Conversation(persona, speaker, reply: (_) => const Stream.empty());
      c.send('   ');
      expect(c.messages, hasLength(1));
    });

    test('updatePersona updates voice, age, direction and notifies listeners', () {
      Persona? notified;
      var listenerCalls = 0;
      final c = Conversation(
        persona,
        speaker,
        reply: (_) => const Stream.empty(),
        onPersonaChanged: (p) => notified = p,
      )..addListener(() => listenerCalls++);

      final updated = persona.copyWith(
        voiceName: 'Algenib',
        ageEstimate: 'made in 1978',
        voiceDirection: 'elderly, gravelly, unhurried',
      );
      c.updatePersona(updated);

      expect(c.persona.voiceName, 'Algenib');
      expect(c.persona.ageEstimate, 'made in 1978');
      expect(c.persona.voiceDirection, 'elderly, gravelly, unhurried');
      expect(c.persona.systemPrompt, contains('made in 1978'));
      expect(notified, same(updated));
      expect(listenerCalls, 1);
    });
  });

  test('loudness envelope tracks speech and normalises to the peak', () {
    const rate = 24000;
    final samples = Int16List(rate); // 1 s: 0.5 s silence, then a tone
    for (var i = rate ~/ 2; i < rate; i++) {
      samples[i] = (math.sin(i * 0.1) * 12000).round();
    }
    final env = loudnessEnvelope(samples.buffer.asUint8List(), rate);
    expect(env.length, (1000 / envelopeStepMs).ceil());
    expect(env.first, 0);
    expect(env.last, closeTo(1, 0.05));
    expect(env.reduce(math.max), 1);
  });

  test('opaqueBounds finds the visible pixels inside a region', () {
    const w = 10, h = 8;
    final rgba = Uint8List(w * h * 4);
    void opaque(int x, int y) => rgba[(y * w + x) * 4 + 3] = 255;
    opaque(3, 2);
    opaque(6, 5);
    opaque(9, 7); // outside the search region below
    expect(opaqueBounds(rgba, w, h, const Rect.fromLTRB(0, 0, 8, 6)), const Rect.fromLTRB(3, 2, 7, 6));
    expect(opaqueBounds(Uint8List(w * h * 4), w, h, const Rect.fromLTRB(0, 0, 10, 8)), isNull);
  });

  test('centreLuminance reads the middle of the frame, not its edges', () {
    const w = 8, h = 8;
    final rgba = Uint8List(w * h * 4);
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        final inside = x >= 2 && x < 6 && y >= 2 && y < 6;
        rgba.setAll((y * w + x) * 4, inside ? [255, 255, 255, 255] : [0, 0, 0, 255]);
      }
    }
    expect(centreLuminance(rgba, w, h), closeTo(1, 1e-9));
    expect(centreLuminance(Uint8List(w * h * 4), w, h), 0);
  });

  testWidgets('isBrightCentre tells a white studio shot from a dark room', (tester) async {
    Future<Uint8List> png(Color c) async {
      final recorder = PictureRecorder();
      Canvas(recorder).drawRect(const Rect.fromLTWH(0, 0, 64, 96), Paint()..color = c);
      final image = await recorder.endRecording().toImage(64, 96);
      return (await image.toByteData(format: ImageByteFormat.png))!.buffer.asUint8List();
    }

    await tester.runAsync(() async {
      expect(await isBrightCentre(await png(const Color(0xFFEDEEF0))), isTrue);
      expect(await isBrightCentre(await png(const Color(0xFF2A2622))), isFalse);
    });
  });

  group('speechFromAudio', () {
    test('passes raw PCM through and reads the rate from the mime type', () {
      final pcm = Uint8List.fromList([1, 2, 3, 4]);
      final speech = speechFromAudio(pcm, 'audio/L16;codec=pcm;rate=16000');
      expect(speech.pcm, pcm);
      expect(speech.sampleRate, 16000);
    });

    test('strips a WAV container and keeps its sample rate', () {
      final pcm = List<int>.generate(100, (i) => i);
      final b = BytesBuilder();
      void ascii(String t) => b.add(t.codeUnits);
      void u32(int v) => b.add((ByteData(4)..setUint32(0, v, Endian.little)).buffer.asUint8List());
      void u16(int v) => b.add((ByteData(2)..setUint16(0, v, Endian.little)).buffer.asUint8List());
      ascii('RIFF');
      u32(36 + 6 + pcm.length);
      ascii('WAVE');
      ascii('fmt ');
      u32(16);
      u16(1);
      u16(1);
      u32(22050);
      u32(44100);
      u16(2);
      u16(16);
      ascii('LIST'); // an extra chunk before "data" must be skipped
      u32(6);
      b.add([0, 0, 0, 0, 0, 0]);
      ascii('data');
      u32(pcm.length);
      b.add(pcm);
      final speech = speechFromAudio(b.toBytes(), 'audio/wav');
      expect(speech.sampleRate, 22050);
      expect(speech.pcm, pcm);
    });

    test('round-trips with encodeWav', () {
      final pcm = Uint8List.fromList(List<int>.generate(64, (i) => i));
      final wav = encodeWav(pcm, 24000);
      final speech = speechFromAudio(wav, 'audio/wav');
      expect(speech.sampleRate, 24000);
      expect(speech.pcm, pcm);
    });
  });

  group('TTS model routing', () {
    test('prefers 3.1 TTS for voice direction and keeps 3.8 fallbacks', () {
      expect(ttsModels.first, 'gemini-3.1-flash-tts-preview');
      expect(ttsModels, containsAll(['gemini-3.8-flash-tts', 'gemini-3.8-flash-lite-tts']));
    });

    test('includes voice direction for 3.1 models and sends verbatim text for 3.8', () {
      final persona = parsePersona(_caseJson);
      final directed = ttsPromptForModel('gemini-3.1-flash-tts-preview', 'Hello there.', persona);
      expect(directed, contains(persona.characterName));
      expect(directed, contains(persona.voiceDirection));
      expect(directed, endsWith('Hello there.'));

      expect(ttsPromptForModel('gemini-3.8-flash-tts', 'Hello there.', persona), 'Hello there.');
      expect(ttsPromptForModel('gemini-3.8-flash-lite-tts', 'Hello there.', persona), 'Hello there.');
    });
  });

  group('ObjectStore', () {
    test('saves, reloads, updates messages, and deletes a scanned object', () async {
      final tmp = await Directory.systemTemp.createTemp('object_talk_store_test');
      addTearDown(() => tmp.delete(recursive: true));
      final store = ObjectStore(root: tmp);
      final persona = parsePersona(_caseJson);
      final obj = SavedObject(
        id: 'obj_1',
        persona: persona,
        cutout: Cutout(png: Uint8List.fromList([1, 2, 3]), rect: const Rect.fromLTRB(0.1, 0.2, 0.8, 0.9), masked: true),
        frame: Uint8List.fromList([4, 5, 6]),
        chatPhoto: Uint8List.fromList([7, 8, 9]),
        turns: const [SavedTurn(fromUser: false, text: 'Hello!')],
        updatedAt: DateTime(2026, 12, 29),
      );

      await store.save(obj);
      final loaded = await store.loadAll();
      expect(loaded, hasLength(1));
      expect(loaded.single.persona.characterName, 'Dot');
      expect(loaded.single.persona.box, persona.box);
      expect(loaded.single.cutout.masked, isTrue);
      expect(loaded.single.turns.single.text, 'Hello!');

      await store.updateMeta('obj_1', persona.copyWith(voiceName: 'Algenib'), [
        Message(fromUser: false, text: 'Hello!'),
        Message(fromUser: true, text: 'How are you?'),
        Message(fromUser: false, text: 'Hanging in there.'),
      ]);
      final reloaded = (await store.loadAll()).single;
      expect(reloaded.persona.voiceName, 'Algenib');
      expect(reloaded.turns, hasLength(3));
      expect(reloaded.turns.last.text, 'Hanging in there.');

      await store.delete('obj_1');
      expect(await store.loadAll(), isEmpty);
    });
  });

  testWidgets('renderQuoteCardPng produces a valid PNG image', (tester) async {
    await tester.runAsync(() async {
      final persona = parsePersona(_caseJson);
      final bytes = await renderQuoteCardPng(persona: persona, quote: 'Keep me out of the cushions.');
      // PNG magic header: 0x89 P N G
      expect(bytes.length, greaterThan(1000));
      expect(bytes.sublist(0, 4), [0x89, 0x50, 0x4E, 0x47]);
    });
  });

  test('SpeakStyle Ghanaian Pidgin injects authentic guidance and round-trips JSON', () {
    final prompt = identificationPromptFor(SpeakStyle.ghanaPidgin);
    expect(prompt, contains('GHANAIAN PIDGIN'));
    expect(prompt, contains('Chale'));

    final p = parsePersona(_caseJson, speakStyle: SpeakStyle.ghanaPidgin);
    expect(p.speakStyle, SpeakStyle.ghanaPidgin);
    expect(p.systemPrompt, contains('GHANAIAN PIDGIN'));

    final roundTrip = Persona.fromJson(p.toJson());
    expect(roundTrip.speakStyle, SpeakStyle.ghanaPidgin);
  });

  test('pidginForDeviceTts normalizes Pidgin words only for non-English styles', () {
    expect(
      pidginForDeviceTts('Ei Chale, you dey stress me!', SpeakStyle.ghanaPidgin),
      'ay charlie, you day stress me!',
    );
    expect(
      pidginForDeviceTts('Ei Chale, you dey stress me!', SpeakStyle.english),
      'Ei Chale, you dey stress me!',
    );
  });

  test('speechFromAudio decodes 32-bit IEEE float WAV (Khaya AI) to 16-bit PCM', () {
    final samples = <double>[0.0, 0.5, -0.5, 1.0];
    final wav = ByteData(44 + samples.length * 4);
    for (var i = 0; i < 4; i++) {
      wav.setUint8(i, 'RIFF'.codeUnitAt(i));
      wav.setUint8(8 + i, 'WAVE'.codeUnitAt(i));
      wav.setUint8(12 + i, 'fmt '.codeUnitAt(i));
      wav.setUint8(36 + i, 'data'.codeUnitAt(i));
    }
    wav
      ..setUint32(4, 36 + samples.length * 4, Endian.little)
      ..setUint32(16, 16, Endian.little)
      ..setUint16(20, 3, Endian.little) // IEEE float
      ..setUint16(22, 1, Endian.little) // mono
      ..setUint32(24, 16000, Endian.little)
      ..setUint32(28, 16000 * 4, Endian.little)
      ..setUint16(32, 4, Endian.little)
      ..setUint16(34, 32, Endian.little) // 32-bit
      ..setUint32(40, samples.length * 4, Endian.little);
    for (var i = 0; i < samples.length; i++) {
      wav.setFloat32(44 + i * 4, samples[i], Endian.little);
    }
    final speech = speechFromAudio(wav.buffer.asUint8List(), 'audio/wav');
    expect(speech.sampleRate, 16000);
    expect(speech.pcm.length, samples.length * 2);
    final pcmView = ByteData.sublistView(speech.pcm);
    expect(pcmView.getInt16(0, Endian.little), 0);
    expect(pcmView.getInt16(2, Endian.little), closeTo(16384, 2));
    expect(pcmView.getInt16(4, Endian.little), closeTo(-16384, 2));
    expect(pcmView.getInt16(6, Endian.little), 32767);
  });

  test('KhayaTts.speakerForPersona maps voice and age to native African speakers', () {
    final base = parsePersona(_caseJson);
    expect(KhayaTts.speakerForPersona(base.copyWith(voiceName: 'Kore')), 'female');
    expect(KhayaTts.speakerForPersona(base.copyWith(voiceName: 'Puck', voiceDirection: 'youthful upbeat')), 'male_high');
    expect(KhayaTts.speakerForPersona(base.copyWith(voiceName: 'Algenib', voiceDirection: 'elderly gravelly')), 'male_low');
  });

  test('YarnTts.voiceForPersona selects age- and gender-matched West African voices', () {
    final base = parsePersona(_caseJson);
    expect(
      ['adam', 'emma', 'osagie'],
      contains(YarnTts.voiceForPersona(base.copyWith(voiceName: 'Algenib', voiceDirection: 'elderly gravelly'))),
    );
    expect(
      ['tayo', 'jude', 'umar'],
      contains(YarnTts.voiceForPersona(base.copyWith(voiceName: 'Puck', voiceDirection: 'youthful upbeat'))),
    );
    expect(
      ['mary', 'wura', 'idera', 'zainab'],
      contains(YarnTts.voiceForPersona(base.copyWith(voiceName: 'Kore', voiceDirection: 'bright youthful'))),
    );
    expect(
      ['regina', 'adaora', 'chinenye'],
      contains(YarnTts.voiceForPersona(base.copyWith(voiceName: 'Kore', voiceDirection: 'elderly warm'))),
    );
  });

  test('Ghanaian local SpeakStyles map to verified Khaya AI codes and round-trip JSON', () {
    const expected = {
      SpeakStyle.twi: 'twi',
      SpeakStyle.ga: 'gaa',
      SpeakStyle.ewe: 'ewe',
      SpeakStyle.dagbani: 'dag',
      SpeakStyle.fante: 'fat',
    };
    for (final entry in expected.entries) {
      final style = entry.key;
      expect(style.isGhanaianLocal, isTrue);
      expect(style.isPidgin, isFalse);
      expect(style.khayaLanguageCode, entry.value);
      expect(style.promptGuidance, isNotEmpty);
      final p = parsePersona(_caseJson, speakStyle: style);
      expect(Persona.fromJson(p.toJson()).speakStyle, style);
    }
  });

  test('Group voice assignment gives every participant a unique YarnGPT voice', () {
    final base = parsePersona(_caseJson);
    final squad = <Persona>[
      base.copyWith(voiceName: 'Puck', voiceDirection: 'youthful upbeat'),
      base.copyWith(voiceName: 'Puck', voiceDirection: 'youthful upbeat'),
      base.copyWith(voiceName: 'Puck', voiceDirection: 'youthful upbeat'),
      base.copyWith(voiceName: 'Kore', voiceDirection: 'bright youthful'),
    ];
    final assigned = YarnTts.assignUniqueVoices(squad);
    expect(assigned, hasLength(4));
    expect(assigned.toSet(), hasLength(4));

    final khaya = KhayaTts.assignDistinctSpeakers(squad.sublist(0, 3));
    expect(khaya.toSet(), hasLength(3));
  });

  test('generateSfxWav builds valid non-silent WAVs for every comic SFX', () {
    for (final type in SfxType.values) {
      final wav = generateSfxWav(type);
      expect(wav.length, greaterThan(4000));
      expect(String.fromCharCodes(wav.sublist(0, 4)), 'RIFF');
      expect(String.fromCharCodes(wav.sublist(8, 12)), 'WAVE');
    }
  });

  testWidgets('renderGroupHighlightPng produces a valid PNG banter card', (tester) async {
    await tester.runAsync(() async {
      final base = parsePersona(_caseJson);
      final png = await renderGroupHighlightPng(
        personas: [base, base.copyWith(voiceName: 'Kore')],
        cutouts: const [],
        turns: const [
          (speakerIndex: 0, text: 'Chale, stop capping!'),
          (speakerIndex: 1, text: 'Ei, who be you to talk?'),
        ],
        vibeLabel: '⚔️ Rivals',
        mvpIndex: 0,
      );
      expect(png.length, greaterThan(1000));
      expect(png.sublist(0, 4), [0x89, 0x50, 0x4E, 0x47]);
    });
  });

  test('resamplePcm16 and stitchClips produce aligned 44.1kHz PCM and timed segments', () {
    // 1 second of 16 kHz mono PCM (16,000 samples = 32,000 bytes).
    final pcm16k = Uint8List(16000 * 2);
    final resampled = resamplePcm16(pcm16k, 16000, 44100);
    expect(resampled.lengthInBytes, closeTo(44100 * 2, 4));

    final clips = [
      RecordedTurnClip(speakerIndex: 0, text: 'Line 1', pcm: pcm16k, sampleRate: 16000, envelope: const [0.5, 1.0]),
      RecordedTurnClip(speakerIndex: 1, text: 'Line 2', pcm: pcm16k, sampleRate: 16000, envelope: const [0.8, 0.4]),
    ];
    final stitched = stitchClips(clips, targetSampleRate: 44100, gapMs: 250);
    expect(stitched.segments, hasLength(2));
    expect(stitched.segments[0]['startMs'], 0);
    expect(stitched.segments[1]['startMs'], closeTo(1250, 5));
    expect(stitched.pcm.lengthInBytes, greaterThan(44100 * 4));
  });

  test('MeetingStore saves, reloads, and deletes past meetings with videoPath', () async {
    final tmp = await Directory.systemTemp.createTemp('meeting_store_test');
    addTearDown(() => tmp.delete(recursive: true));
    final store = MeetingStore(root: tmp);
    final meeting = SavedMeeting(
      id: 'meet_1',
      title: 'Kofi & Ama',
      vibeName: 'rivals',
      vibeLabel: '⚔️ Rivals',
      participantIds: const ['obj_1', 'obj_2'],
      participantNames: const ['Kofi', 'Ama'],
      turns: const [SavedMeetingTurn(speakerIndex: 0, text: 'Tweaa!')],
      updatedAt: DateTime(2026, 12, 29),
      videoPath: '/tmp/test.mp4',
    );
    await store.save(meeting);
    await store.saveClips('meet_1', [
      RecordedTurnClip(
        speakerIndex: 0,
        text: 'Tweaa!',
        pcm: Uint8List.fromList([1, 2, 3, 4, 5, 6]),
        sampleRate: 16000,
        envelope: const [0.3, 0.9],
      ),
    ]);
    final loaded = await store.loadAll();
    expect(loaded, hasLength(1));
    expect(loaded.single.title, 'Kofi & Ama');
    expect(loaded.single.videoPath, '/tmp/test.mp4');
    final clips = await store.loadClips('meet_1');
    expect(clips, hasLength(1));
    expect(clips.single.text, 'Tweaa!');
    expect(clips.single.pcm, [1, 2, 3, 4, 5, 6]);
    await store.delete('meet_1');
    expect(await store.loadAll(), isEmpty);
    expect(await store.loadClips('meet_1'), isEmpty);
  });
}
