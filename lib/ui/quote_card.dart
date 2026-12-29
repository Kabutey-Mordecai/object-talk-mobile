import 'dart:io';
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
