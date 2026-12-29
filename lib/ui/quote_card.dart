import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';

import '../ai/persona.dart';
import '../vision/cutout.dart';
import 'theme.dart';

/// Renders a shareable dark-ink PNG quote card featuring the object's cutout,
/// name, category accent, and favorite spoken line, then opens the OS share sheet.
Future<void> shareQuoteCard({
  required Persona persona,
  required String quote,
  Cutout? cutout,
}) async {
  final png = await renderQuoteCardPng(persona: persona, quote: quote, cutout: cutout);
  final file = File('${Directory.systemTemp.path}/object_talk_quote_${DateTime.now().millisecondsSinceEpoch}.png');
  await file.writeAsBytes(png, flush: true);
  await SharePlus.instance.share(
    ShareParams(
      files: [XFile(file.path, mimeType: 'image/png')],
      text: '"$quote" — ${persona.characterName} (${persona.identifiedAs}) via Object Talk',
    ),
  );
}

/// Pure PNG renderer for a 1080×1350 (4:5 social aspect) quote card.
Future<Uint8List> renderQuoteCardPng({
  required Persona persona,
  required String quote,
  Cutout? cutout,
}) async {
  const width = 1080.0;
  const height = 1350.0;
  final accent = Palette.accent(persona.category);

  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder, const Rect.fromLTWH(0, 0, width, height));

  // Background gradient
  canvas.drawRect(
    const Rect.fromLTWH(0, 0, width, height),
    Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color(0xFF26201C), Palette.ink],
      ).createShader(const Rect.fromLTWH(0, 0, width, height)),
  );

  // Subtle accent glow behind the object
  canvas.drawCircle(
    const Offset(width / 2, 410),
    260,
    Paint()
      ..color = accent.withValues(alpha: 0.14)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 90),
  );

  // Object cutout (if provided)
  if (cutout != null) {
    final codec = await ui.instantiateImageCodec(cutout.png);
    final img = (await codec.getNextFrame()).image;
    codec.dispose();
    try {
      const box = Rect.fromLTWH(180, 120, 720, 560);
      final aspect = img.width / img.height;
      double drawW = box.width;
      double drawH = drawW / aspect;
      if (drawH > box.height) {
        drawH = box.height;
        drawW = drawH * aspect;
      }
      final dst = Rect.fromCenter(center: box.center, width: drawW, height: drawH);
      if (!cutout.masked) {
        canvas.save();
        canvas.clipRRect(RRect.fromRectAndRadius(dst, const Radius.circular(36)));
        canvas.drawImageRect(img, Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()), dst, Paint());
        canvas.restore();
      } else {
        canvas.drawImageRect(img, Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()), dst, Paint());
      }
    } finally {
      img.dispose();
    }
  }

  // Quote text
  final quotePainter = TextPainter(
    text: TextSpan(
      text: '“$quote”',
      style: const TextStyle(
        fontFamily: voiceFont,
        fontSize: 52,
        height: 1.28,
        color: Palette.bone,
      ),
    ),
    textAlign: TextAlign.center,
    textDirection: TextDirection.ltr,
    maxLines: 5,
    ellipsis: '…',
  )..layout(maxWidth: width - 140);
  quotePainter.paint(canvas, Offset((width - quotePainter.width) / 2, 740));

  // Attribution footer
  final namePainter = TextPainter(
    text: TextSpan(
      children: [
        TextSpan(
          text: '${persona.characterName}\n',
          style: TextStyle(fontFamily: voiceFont, fontSize: 40, color: accent, height: 1.25),
        ),
        TextSpan(
          text: '${persona.identifiedAs}  ·  Object Talk',
          style: const TextStyle(fontSize: 24, color: Palette.muted, height: 1.5),
        ),
      ],
    ),
    textAlign: TextAlign.center,
    textDirection: TextDirection.ltr,
  )..layout(maxWidth: width - 120);
  namePainter.paint(canvas, Offset((width - namePainter.width) / 2, height - 185));

  final picture = recorder.endRecording();
  final outImage = await picture.toImage(width.toInt(), height.toInt());
  final bytes = await outImage.toByteData(format: ui.ImageByteFormat.png);
  outImage.dispose();
  if (bytes == null) throw StateError('Could not encode quote card PNG');
  return bytes.buffer.asUint8List();
}

/// Renders and shares a 1080×1350 Group Banter Highlight Card showing the
/// squad's cutouts at the top and their latest 1–3 hilarious lines below.
Future<void> shareGroupHighlight({
  required List<Persona> personas,
  required List<Cutout> cutouts,
  required List<({int speakerIndex, String text})> turns,
  String? vibeLabel,
  int? mvpIndex,
}) async {
  final png = await renderGroupHighlightPng(
    personas: personas,
    cutouts: cutouts,
    turns: turns,
    vibeLabel: vibeLabel,
    mvpIndex: mvpIndex,
  );
  final file = File('${Directory.systemTemp.path}/object_talk_group_${DateTime.now().millisecondsSinceEpoch}.png');
  await file.writeAsBytes(png, flush: true);
  final names = personas.map((p) => p.characterName).join(', ');
  await SharePlus.instance.share(
    ShareParams(
      files: [XFile(file.path, mimeType: 'image/png')],
      text: '$names going off in Object Talk!',
    ),
  );
}

/// Pure PNG renderer for a 1080×1350 Group Banter Highlight Card.
Future<Uint8List> renderGroupHighlightPng({
  required List<Persona> personas,
  required List<Cutout> cutouts,
  required List<({int speakerIndex, String text})> turns,
  String? vibeLabel,
  int? mvpIndex,
}) async {
  const width = 1080.0;
  const height = 1350.0;
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder, const Rect.fromLTWH(0, 0, width, height));

  // Background
  canvas.drawRect(const Rect.fromLTWH(0, 0, width, height), Paint()..color = Palette.ink);
  final primaryAccent = personas.isNotEmpty ? Palette.accent(personas.first.category) : Palette.bone;
  final glowPaint = Paint()
    ..shader = ui.Gradient.radial(
      const Offset(width / 2, 240),
      500,
      [primaryAccent.withValues(alpha: 0.24), Palette.ink.withValues(alpha: 0)],
    );
  canvas.drawRect(const Rect.fromLTWH(0, 0, width, height), glowPaint);

  // Subtle card frame
  canvas.drawRRect(
    RRect.fromRectAndRadius(const Rect.fromLTWH(34, 34, width - 68, height - 68), const Radius.circular(42)),
    Paint()
      ..color = Palette.inkLine
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3,
  );

  // Title / Squad Vibe pill
  final headerText = vibeLabel != null && vibeLabel.isNotEmpty ? 'OBJECT GROUP CHAT  ·  $vibeLabel' : 'OBJECT GROUP CHAT';
  final headerPainter = TextPainter(
    text: TextSpan(
      text: headerText,
      style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w600, color: Palette.muted, letterSpacing: 1.1),
    ),
    textAlign: TextAlign.center,
    textDirection: TextDirection.ltr,
  )..layout(maxWidth: width - 120);
  headerPainter.paint(canvas, Offset((width - headerPainter.width) / 2, 68));

  // Squad cutouts row along the top
  final count = personas.length.clamp(1, 4);
  final slotW = (width - 140) / count;
  for (var i = 0; i < count; i++) {
    final cx = 70 + slotW * (i + 0.5);
    final accent = Palette.accent(personas[i].category);
    if (i < cutouts.length && cutouts[i].png.isNotEmpty) {
      final codec = await ui.instantiateImageCodec(cutouts[i].png);
      final img = (await codec.getNextFrame()).image;
      codec.dispose();
      try {
        final maxSide = count >= 4 ? 170.0 : 200.0;
        final aspect = img.width / img.height;
        double drawW = maxSide;
        double drawH = drawW / aspect;
        if (drawH > maxSide) {
          drawH = maxSide;
          drawW = drawH * aspect;
        }
        final dst = Rect.fromCenter(center: Offset(cx, 225), width: drawW, height: drawH);
        if (!cutouts[i].masked) {
          canvas.save();
          canvas.clipRRect(RRect.fromRectAndRadius(dst, const Radius.circular(24)));
          canvas.drawImageRect(img, Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()), dst, Paint());
          canvas.restore();
        } else {
          canvas.drawImageRect(img, Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()), dst, Paint());
        }
      } finally {
        img.dispose();
      }
    }
    final crown = mvpIndex == i ? '👑 ' : '';
    final nameP = TextPainter(
      text: TextSpan(
        text: '$crown${personas[i].characterName}',
        style: TextStyle(fontFamily: voiceFont, fontSize: 30, color: accent),
      ),
      textAlign: TextAlign.center,
      textDirection: TextDirection.ltr,
      maxLines: 1,
      ellipsis: '…',
    )..layout(maxWidth: slotW - 16);
    nameP.paint(canvas, Offset(cx - nameP.width / 2, 338));
  }

  // Latest 1–3 banter bubbles
  final objectTurns = turns.where((t) => t.speakerIndex >= 0 && t.speakerIndex < personas.length && t.text.trim().isNotEmpty).toList();
  final slice = objectTurns.length > 3 ? objectTurns.sublist(objectTurns.length - 3) : objectTurns;

  var y = 415.0;
  const maxY = height - 135.0;
  for (final t in slice) {
    if (y >= maxY - 120) break;
    final p = personas[t.speakerIndex];
    final accent = Palette.accent(p.category);
    final alignRight = t.speakerIndex.isOdd;
    final maxBubbleW = width * 0.78;

    final speakerP = TextPainter(
      text: TextSpan(
        text: '${mvpIndex == t.speakerIndex ? '👑 ' : ''}${p.characterName}',
        style: TextStyle(fontSize: 24, fontWeight: FontWeight.w700, color: accent),
      ),
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: maxBubbleW - 56);

    final bodyP = TextPainter(
      text: TextSpan(
        text: t.text.trim(),
        style: const TextStyle(fontFamily: voiceFont, fontSize: 36, height: 1.28, color: Palette.bone),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 4,
      ellipsis: '…',
    )..layout(maxWidth: maxBubbleW - 56);

    final bubbleW = (math.max(speakerP.width, bodyP.width) + 56).clamp(280.0, maxBubbleW);
    final bubbleH = speakerP.height + bodyP.height + 52;
    if (y + bubbleH > maxY) break;

    final left = alignRight ? width - 72 - bubbleW : 72.0;
    final rrect = RRect.fromRectAndRadius(Rect.fromLTWH(left, y, bubbleW, bubbleH), const Radius.circular(28));
    canvas.drawRRect(rrect, Paint()..color = Palette.inkRaised);
    canvas.drawRRect(
      rrect,
      Paint()
        ..color = accent.withValues(alpha: 0.45)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.5,
    );

    speakerP.paint(canvas, Offset(left + 28, y + 18));
    bodyP.paint(canvas, Offset(left + 28, y + 26 + speakerP.height));
    y += bubbleH + 24;
  }

  // Watermark footer
  final footerP = TextPainter(
    text: const TextSpan(
      text: 'Object Talk  ·  Made alive with Gemini',
      style: TextStyle(fontSize: 24, color: Palette.muted),
    ),
    textAlign: TextAlign.center,
    textDirection: TextDirection.ltr,
  )..layout(maxWidth: width - 120);
  footerP.paint(canvas, Offset((width - footerP.width) / 2, height - 96));

  final picture = recorder.endRecording();
  final outImage = await picture.toImage(width.toInt(), height.toInt());
  final bytes = await outImage.toByteData(format: ui.ImageByteFormat.png);
  outImage.dispose();
  if (bytes == null) throw StateError('Could not encode group highlight PNG');
  return bytes.buffer.asUint8List();
}
