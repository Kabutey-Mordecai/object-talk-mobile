package com.objecttalk.app

import android.content.ContentValues
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RadialGradient
import android.graphics.Rect
import android.graphics.RectF
import android.graphics.Shader
import android.graphics.Typeface
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaMuxer
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.text.Layout
import android.text.StaticLayout
import android.text.TextPaint
import android.util.Log
import java.io.File
import java.io.FileInputStream
import java.nio.ByteBuffer
import kotlin.math.PI
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sin

/**
 * Hardware-accelerated on-device 9:16 vertical MP4 exporter (720x1280, H.264 + AAC).
 * Renders bouncing object cutouts synced to each turn's loudness envelope,
 * speaker spotlight glow, MVP crown, subtitles, and Object Talk watermark with
 * zero external native dependencies.
 */
object VideoClipExporter {
    private const val WIDTH = 720
    private const val HEIGHT = 1280
    private const val FPS = 20
    private const val VIDEO_BITRATE = 1_800_000
    private const val AUDIO_BITRATE = 128_000
    private const val TIMEOUT_US = 10_000L

    data class ParticipantInput(
        val name: String,
        val accentColor: Int,
        val pngBytes: ByteArray,
        val masked: Boolean,
    )

    data class SegmentInput(
        val speakerIndex: Int,
        val text: String,
        val startMs: Int,
        val durationMs: Int,
        val envelope: List<Double>,
    )

    data class ExportResult(
        val path: String,
        val gallerySaved: Boolean,
    )

    fun export(
        context: Context,
        participants: List<ParticipantInput>,
        segments: List<SegmentInput>,
        pcmBytes: ByteArray,
        sampleRate: Int,
        vibeLabel: String,
        mvpIndex: Int?,
    ): ExportResult {
        val totalDurationMs = segments.maxOfOrNull { it.startMs + it.durationMs }?.coerceAtLeast(1000) ?: 1000
        val totalFrames = max(1, (totalDurationMs * FPS) / 1000)
        val videosDir = File(context.filesDir, "saved_videos").apply { if (!exists()) mkdirs() }
        val fileName = "ObjectTalk_${System.currentTimeMillis()}.mp4"
        val outFile = File(videosDir, fileName)

        val bitmaps = participants.map { p ->
            if (p.pngBytes.isNotEmpty()) BitmapFactory.decodeByteArray(p.pngBytes, 0, p.pngBytes.size) else null
        }

        // 1. Encode all H.264 video packets into memory buffers so both video
        // and audio tracks can be muxed cleanly with exact timestamps.
        val (videoFormat, videoPackets) = try {
            encodeVideo(
                participants = participants,
                bitmaps = bitmaps,
                segments = segments,
                vibeLabel = vibeLabel,
                mvpIndex = mvpIndex,
                totalFrames = totalFrames,
            )
        } finally {
            for (b in bitmaps) {
                if (b != null && !b.isRecycled) b.recycle()
            }
        }
        if (videoPackets.isEmpty()) {
            throw IllegalStateException("Video encoder produced 0 frames")
        }

        // 2. Encode all AAC audio packets
        val (audioFormat, audioPackets) = encodeAudio(pcmBytes, sampleRate)
        if (audioPackets.isEmpty()) {
            throw IllegalStateException("Audio encoder produced 0 packets")
        }

        // 3. Interleave video & audio tracks by timestamp into MP4 so WhatsApp,
        // TikTok, Instagram, and Android Gallery play and seek cleanly.
        val muxer = MediaMuxer(outFile.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
        try {
            val vTrack = muxer.addTrack(videoFormat)
            val aTrack = muxer.addTrack(audioFormat)
            muxer.start()
            var vi = 0
            var ai = 0
            while (vi < videoPackets.size || ai < audioPackets.size) {
                val takeVideo = when {
                    ai >= audioPackets.size -> true
                    vi >= videoPackets.size -> false
                    else -> videoPackets[vi].info.presentationTimeUs <= audioPackets[ai].info.presentationTimeUs
                }
                if (takeVideo) {
                    val pkt = videoPackets[vi++]
                    muxer.writeSampleData(vTrack, ByteBuffer.wrap(pkt.data), pkt.info)
                } else {
                    val pkt = audioPackets[ai++]
                    muxer.writeSampleData(aTrack, ByteBuffer.wrap(pkt.data), pkt.info)
                }
            }
            muxer.stop()
        } finally {
            muxer.release()
        }
        // Also copy straight into the phone's Gallery (Movies/Object Talk) so the
        // user can always find & upload it from Photos / Gallery / TikTok / WhatsApp.
        val gallerySaved = saveToGallery(context, outFile, fileName)
        Log.i("VideoClipExporter", "Exported ${outFile.length()} bytes (${videoPackets.size}v/${audioPackets.size}a), gallerySaved=$gallerySaved")
        return ExportResult(path = outFile.absolutePath, gallerySaved = gallerySaved)
    }

    /** Copies [sourceFile] into Android's public Movies/Object Talk Gallery album. */
    fun saveToGallery(context: Context, sourceFile: File, displayName: String): Boolean {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val values = ContentValues().apply {
                    put(MediaStore.Video.Media.DISPLAY_NAME, displayName)
                    put(MediaStore.Video.Media.MIME_TYPE, "video/mp4")
                    put(MediaStore.Video.Media.RELATIVE_PATH, "${Environment.DIRECTORY_MOVIES}/Object Talk")
                    put(MediaStore.Video.Media.IS_PENDING, 1)
                }
                val resolver = context.contentResolver
                val uri = resolver.insert(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, values) ?: return false
                resolver.openOutputStream(uri)?.use { out ->
                    FileInputStream(sourceFile).use { input -> input.copyTo(out) }
                }
                values.clear()
                values.put(MediaStore.Video.Media.IS_PENDING, 0)
                resolver.update(uri, values, null, null)
                true
            } else {
                val moviesDir = File(
                    Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_MOVIES),
                    "Object Talk",
                ).apply { if (!exists()) mkdirs() }
                sourceFile.copyTo(File(moviesDir, displayName), overwrite = true)
                true
            }
        } catch (t: Throwable) {
            Log.e("VideoClipExporter", "saveToGallery failed", t)
            false
        }
    }

    private data class EncodedPacket(val data: ByteArray, val info: MediaCodec.BufferInfo)

    private fun encodeVideo(
        participants: List<ParticipantInput>,
        bitmaps: List<Bitmap?>,
        segments: List<SegmentInput>,
        vibeLabel: String,
        mvpIndex: Int?,
        totalFrames: Int,
    ): Pair<MediaFormat, List<EncodedPacket>> {
        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, WIDTH, HEIGHT).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
            setInteger(MediaFormat.KEY_BIT_RATE, VIDEO_BITRATE)
            setInteger(MediaFormat.KEY_FRAME_RATE, FPS)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                setInteger(MediaFormat.KEY_MAX_B_FRAMES, 0)
            }
        }
        val encoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        encoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        val surface = encoder.createInputSurface()
        encoder.start()

        val packets = mutableListOf<EncodedPacket>()
        var outputFormat: MediaFormat? = null
        var emittedFrames = 0
        val info = MediaCodec.BufferInfo()

        fun drain(endOfStream: Boolean) {
            if (endOfStream) encoder.signalEndOfInputStream()
            var eosRetries = 0
            while (true) {
                val outIdx = encoder.dequeueOutputBuffer(info, TIMEOUT_US)
                when {
                    outIdx == MediaCodec.INFO_TRY_AGAIN_LATER -> {
                        if (!endOfStream || ++eosRetries > 200) return
                    }
                    outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> outputFormat = encoder.outputFormat
                    outIdx >= 0 -> {
                        eosRetries = 0
                        val buf = encoder.getOutputBuffer(outIdx)
                        if (buf != null && info.size > 0 && (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0) {
                            buf.position(info.offset)
                            buf.limit(info.offset + info.size)
                            val bytes = ByteArray(info.size)
                            buf.get(bytes)
                            val copyInfo = MediaCodec.BufferInfo().apply {
                                val cleanFlags = info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME
                                set(0, bytes.size, emittedFrames * (1_000_000L / FPS), cleanFlags)
                            }
                            emittedFrames++
                            packets.add(EncodedPacket(bytes, copyInfo))
                        }
                        encoder.releaseOutputBuffer(outIdx, false)
                        if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) return
                    }
                }
            }
        }

        try {
            for (frameIdx in 0 until totalFrames) {
                val timeMs = (frameIdx * 1000) / FPS
                val seg = segments.lastOrNull { timeMs >= it.startMs } ?: segments.first()
                val canvas = surface.lockCanvas(null)
                try {
                    drawFrame(
                        canvas = canvas,
                        participants = participants,
                        bitmaps = bitmaps,
                        activeSegment = seg,
                        timeMs = timeMs,
                        vibeLabel = vibeLabel,
                        mvpIndex = mvpIndex,
                    )
                } finally {
                    surface.unlockCanvasAndPost(canvas)
                }
                drain(false)
            }
            drain(true)
        } finally {
            encoder.stop()
            encoder.release()
            surface.release()
        }
        return (outputFormat ?: format) to packets
    }

    private fun encodeAudio(pcmBytes: ByteArray, sampleRate: Int): Pair<MediaFormat, List<EncodedPacket>> {
        val format = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, sampleRate, 1).apply {
            setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
            setInteger(MediaFormat.KEY_BIT_RATE, AUDIO_BITRATE)
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 16384)
        }
        val encoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
        encoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        encoder.start()

        val packets = mutableListOf<EncodedPacket>()
        var outputFormat: MediaFormat? = null
        val info = MediaCodec.BufferInfo()
        var offset = 0
        var inputDone = false
        var outputDone = false
        var totalSamplesFed = 0L
        var lastAudioPtsUs = 0L
        var eosRetries = 0

        try {
            while (!outputDone) {
                if (!inputDone) {
                    val inIdx = encoder.dequeueInputBuffer(TIMEOUT_US)
                    if (inIdx >= 0) {
                        val inBuf = encoder.getInputBuffer(inIdx)!!
                        inBuf.clear()
                        val remaining = pcmBytes.size - offset
                        if (remaining <= 0) {
                            encoder.queueInputBuffer(
                                inIdx,
                                0,
                                0,
                                (totalSamplesFed * 1_000_000L) / sampleRate,
                                MediaCodec.BUFFER_FLAG_END_OF_STREAM,
                            )
                            inputDone = true
                        } else {
                            val toCopy = min(remaining, inBuf.capacity()) and 0x7ffffffe
                            inBuf.put(pcmBytes, offset, toCopy)
                            val ptsUs = (totalSamplesFed * 1_000_000L) / sampleRate
                            encoder.queueInputBuffer(inIdx, 0, toCopy, ptsUs, 0)
                            offset += toCopy
                            totalSamplesFed += (toCopy / 2)
                        }
                    }
                }

                val outIdx = encoder.dequeueOutputBuffer(info, TIMEOUT_US)
                when {
                    outIdx == MediaCodec.INFO_TRY_AGAIN_LATER -> {
                        if (inputDone && ++eosRetries > 200) outputDone = true
                    }
                    outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> outputFormat = encoder.outputFormat
                    outIdx >= 0 -> {
                        eosRetries = 0
                        val outBuf = encoder.getOutputBuffer(outIdx)
                        if (outBuf != null && info.size > 0 && (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0) {
                            outBuf.position(info.offset)
                            outBuf.limit(info.offset + info.size)
                            val bytes = ByteArray(info.size)
                            outBuf.get(bytes)
                            val ptsUs = if (packets.isEmpty()) {
                                max(0L, info.presentationTimeUs)
                            } else {
                                max(lastAudioPtsUs + 1L, info.presentationTimeUs)
                            }
                            lastAudioPtsUs = ptsUs
                            val copyInfo = MediaCodec.BufferInfo().apply {
                                set(0, bytes.size, ptsUs, 0)
                            }
                            packets.add(EncodedPacket(bytes, copyInfo))
                        }
                        encoder.releaseOutputBuffer(outIdx, false)
                        if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) outputDone = true
                    }
                }
            }
        } finally {
            encoder.stop()
            encoder.release()
        }
        return (outputFormat ?: format) to packets
    }

    private fun drawFrame(
        canvas: Canvas,
        participants: List<ParticipantInput>,
        bitmaps: List<Bitmap?>,
        activeSegment: SegmentInput,
        timeMs: Int,
        vibeLabel: String,
        mvpIndex: Int?,
    ) {
        val bg = Color.parseColor("#111010")
        val cardBg = Color.parseColor("#1D1B1A")
        val bone = Color.parseColor("#F5EFE6")
        val muted = Color.parseColor("#9C948B")

        canvas.drawColor(bg)

        val activeIdx = activeSegment.speakerIndex.coerceIn(0, max(0, participants.size - 1))
        val activeAccent = participants.getOrNull(activeIdx)?.accentColor ?: bone

        // Compute live loudness level 0..1 from 30ms envelope
        val localMs = (timeMs - activeSegment.startMs).coerceAtLeast(0)
        val envIdx = localMs / 30
        val level = if (envIdx in activeSegment.envelope.indices) activeSegment.envelope[envIdx].toFloat() else 0f

        // Soft radial spotlight glow
        val glowPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            shader = RadialGradient(
                WIDTH / 2f,
                HEIGHT * 0.36f,
                WIDTH * 0.62f,
                Color.argb(72, Color.red(activeAccent), Color.green(activeAccent), Color.blue(activeAccent)),
                Color.TRANSPARENT,
                Shader.TileMode.CLAMP,
            )
        }
        canvas.drawRect(0f, 0f, WIDTH.toFloat(), HEIGHT.toFloat(), glowPaint)

        // Top watermark / Vibe pill
        val headerPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = muted
            textSize = 24f
            textAlign = Paint.Align.CENTER
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
        }
        val title = if (vibeLabel.isNotBlank()) "OBJECT TALK  ·  $vibeLabel" else "OBJECT TALK"
        canvas.drawText(title, WIDTH / 2f, 82f, headerPaint)

        // Draw hovering participants (row for 2-3, 2x2 for 4)
        val count = participants.size.coerceIn(1, 4)
        val secs = timeMs / 1000.0
        val namePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            textAlign = Paint.Align.CENTER
            typeface = Typeface.create(Typeface.SERIF, Typeface.BOLD)
        }
        val crownPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            textSize = 36f
            textAlign = Paint.Align.CENTER
        }

        for (i in 0 until count) {
            val isActive = i == activeIdx
            val cx: Float
            val cy: Float
            val maxSide: Float
            if (count == 1) {
                cx = WIDTH / 2f
                cy = 440f
                maxSide = 380f
            } else if (count <= 3) {
                val slotW = (WIDTH - 64f) / count
                cx = 32f + slotW * (i + 0.5f)
                cy = 440f
                maxSide = if (count == 2) 270f else 195f
            } else {
                val col = i % 2
                val row = i / 2
                cx = if (col == 0) WIDTH * 0.28f else WIDTH * 0.72f
                cy = if (row == 0) 310f else 575f
                maxSide = 190f
            }

            val bob = (sin((secs + i * 0.9) * 2.0 * PI / 3.0) * 10.0).toFloat()
            val scale = if (isActive) 1.04f + level * 0.14f else 0.86f
            val bmp = bitmaps.getOrNull(i)
            val accent = participants[i].accentColor

            if (isActive) {
                val ringPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                    shader = RadialGradient(
                        cx,
                        cy + bob,
                        maxSide * 0.72f,
                        Color.argb((75 + (level * 70).toInt()).coerceIn(0, 180), Color.red(accent), Color.green(accent), Color.blue(accent)),
                        Color.TRANSPARENT,
                        Shader.TileMode.CLAMP,
                    )
                }
                canvas.drawCircle(cx, cy + bob, maxSide * 0.72f, ringPaint)
            }

            if (bmp != null) {
                val aspect = bmp.width.toFloat() / max(1, bmp.height).toFloat()
                var drawW = maxSide * scale
                var drawH = drawW / aspect
                if (drawH > maxSide * scale) {
                    drawH = maxSide * scale
                    drawW = drawH * aspect
                }
                val dst = RectF(cx - drawW / 2f, cy + bob - drawH / 2f, cx + drawW / 2f, cy + bob + drawH / 2f)
                val imgPaint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG).apply {
                    alpha = if (isActive) 255 else 155
                }
                canvas.drawBitmap(bmp, Rect(0, 0, bmp.width, bmp.height), dst, imgPaint)
            }

            if (mvpIndex == i) {
                canvas.drawText("👑", cx, cy + bob - maxSide * 0.52f, crownPaint)
            }

            namePaint.color = if (isActive) bone else muted
            namePaint.textSize = if (count >= 3) 26f else 32f
            canvas.drawText(participants[i].name, cx, cy + maxSide * 0.62f + 22f, namePaint)
        }

        // Subtitle card at bottom
        val cardRect = RectF(44f, 820f, WIDTH - 44f, 1170f)
        val cardPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = cardBg }
        val borderPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.argb(120, Color.red(activeAccent), Color.green(activeAccent), Color.blue(activeAccent))
            style = Paint.Style.STROKE
            strokeWidth = 3f
        }
        canvas.drawRoundRect(cardRect, 32f, 32f, cardPaint)
        canvas.drawRoundRect(cardRect, 32f, 32f, borderPaint)

        val speakerName = participants.getOrNull(activeIdx)?.name ?: "Object"
        val crownPrefix = if (mvpIndex == activeIdx) "👑 " else ""
        val speakerPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = activeAccent
            textSize = 30f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
        }
        canvas.drawText("$crownPrefix$speakerName", cardRect.left + 32f, cardRect.top + 52f, speakerPaint)

        val textPaint = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
            color = bone
            textSize = 36f
            typeface = Typeface.create(Typeface.SERIF, Typeface.NORMAL)
        }
        val textWidth = (cardRect.width() - 64f).toInt().coerceAtLeast(100)
        val layout = StaticLayout.Builder.obtain(
            activeSegment.text,
            0,
            activeSegment.text.length,
            textPaint,
            textWidth,
        )
            .setAlignment(Layout.Alignment.ALIGN_NORMAL)
            .setLineSpacing(8f, 1.0f)
            .setMaxLines(6)
            .build()
        canvas.save()
        canvas.translate(cardRect.left + 32f, cardRect.top + 74f)
        layout.draw(canvas)
        canvas.restore()

        // Bottom subtle branding
        val footerPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = muted
            textSize = 22f
            textAlign = Paint.Align.CENTER
        }
        canvas.drawText("Made alive with Object Talk", WIDTH / 2f, HEIGHT - 46f, footerPaint)
    }
}
