package com.objecttalk.app

import android.content.ContentValues
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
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
    // Crisp HD 9:16 vertical video (720x1280 @ 24fps, 4.5 Mbps H.264 + 192 kbps AAC).
    // High bitrate eliminates dark-gradient banding & blurry text while staying
    // fast and 100% compatible with mid-range MediaTek/Snapdragon hardware encoders.
    private const val WIDTH = 720
    private const val HEIGHT = 1280
    private const val LOGICAL_W = 720f
    private const val LOGICAL_H = 1280f
    private const val FPS = 24
    private const val VIDEO_BITRATE = 4_500_000
    private const val AUDIO_BITRATE = 192_000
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
        onProgress: ((Double, String) -> Unit)? = null,
        isCancelled: (() -> Boolean)? = null,
    ): ExportResult {
        val totalDurationMs = segments.maxOfOrNull { it.startMs + it.durationMs }?.coerceAtLeast(1000) ?: 1000
        val totalFrames = max(1, (totalDurationMs * FPS) / 1000)
        val videosDir = File(context.filesDir, "saved_videos").apply { if (!exists()) mkdirs() }
        val fileName = "ObjectTalk_${System.currentTimeMillis()}.mp4"
        val outFile = File(videosDir, fileName)
        onProgress?.invoke(0.02, "Preparing ${segments.size} clips (${totalDurationMs / 1000}s)…")

        val bitmaps = participants.map { p ->
            if (p.pngBytes.isNotEmpty()) {
                val raw = BitmapFactory.decodeByteArray(p.pngBytes, 0, p.pngBytes.size)
                if (raw != null && (raw.width > 360 || raw.height > 360)) {
                    val scale = 360f / max(raw.width, raw.height).toFloat()
                    val scaled = Bitmap.createScaledBitmap(
                        raw,
                        max(1, (raw.width * scale).toInt()),
                        max(1, (raw.height * scale).toInt()),
                        true,
                    )
                    if (scaled !== raw) raw.recycle()
                    scaled
                } else {
                    raw
                }
            } else {
                null
            }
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
                onFrameProgress = { done, total ->
                    val frac = 0.05 + 0.75 * (done.toDouble() / max(1, total).toDouble())
                    onProgress?.invoke(frac, "Rendering video (${(done * 100) / max(1, total)}%)…")
                },
                isCancelled = isCancelled,
            )
        } finally {
            for (b in bitmaps) {
                if (b != null && !b.isRecycled) b.recycle()
            }
        }
        if (isCancelled?.invoke() == true) throw IllegalStateException("Export cancelled")
        if (videoPackets.isEmpty()) {
            throw IllegalStateException("Video encoder produced 0 frames")
        }

        // 2. Encode all AAC audio packets
        onProgress?.invoke(0.82, "Encoding audio…")
        val (audioFormat, audioPackets) = encodeAudio(pcmBytes, sampleRate)
        if (isCancelled?.invoke() == true) throw IllegalStateException("Export cancelled")
        if (audioPackets.isEmpty()) {
            throw IllegalStateException("Audio encoder produced 0 packets")
        }

        // 3. Interleave video & audio tracks by timestamp into MP4 so WhatsApp,
        // TikTok, Instagram, and Android Gallery play and seek cleanly.
        onProgress?.invoke(0.90, "Building MP4 file…")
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
        onProgress?.invoke(0.96, "Saving to Gallery…")
        val gallerySaved = saveToGallery(context, outFile, fileName)
        onProgress?.invoke(1.0, "Done!")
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
        onFrameProgress: ((Int, Int) -> Unit)? = null,
        isCancelled: (() -> Boolean)? = null,
    ): Pair<MediaFormat, List<EncodedPacket>> {
        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, WIDTH, HEIGHT).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
            setInteger(MediaFormat.KEY_BIT_RATE, VIDEO_BITRATE)
            setInteger(MediaFormat.KEY_FRAME_RATE, FPS)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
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
            val waitUs = if (endOfStream) TIMEOUT_US else 0L
            var eosRetries = 0
            while (true) {
                val outIdx = encoder.dequeueOutputBuffer(info, waitUs)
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

        val captionTextPaint = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.parseColor("#F2EDE6")
            textSize = 36f
            typeface = Typeface.create(Typeface.SERIF, Typeface.NORMAL)
        }
        val captionWidth = (LOGICAL_W - 72f - 56f).toInt().coerceAtLeast(100)
        val cachedLayouts = HashMap<Int, StaticLayout>(segments.size)
        for (idx in segments.indices) {
            val txt = segments[idx].text
            cachedLayouts[idx] = StaticLayout.Builder.obtain(txt, 0, txt.length, captionTextPaint, captionWidth)
                .setAlignment(Layout.Alignment.ALIGN_NORMAL)
                .setLineSpacing(8f, 1.0f)
                .setMaxLines(6)
                .build()
        }

        var useHardwareCanvas = Build.VERSION.SDK_INT >= Build.VERSION_CODES.M
        val totalDurMs = max(1000, (totalFrames * 1000) / FPS)
        try {
            val reportStep = max(1, totalFrames / 40)
            for (frameIdx in 0 until totalFrames) {
                if (isCancelled?.invoke() == true) break
                val timeMs = (frameIdx * 1000) / FPS
                val segIdx = segments.indexOfLast { timeMs >= it.startMs }.coerceAtLeast(0)
                val seg = segments[segIdx]
                val canvas = if (useHardwareCanvas) {
                    try {
                        surface.lockHardwareCanvas()
                    } catch (_: Throwable) {
                        useHardwareCanvas = false
                        surface.lockCanvas(null)
                    }
                } else {
                    surface.lockCanvas(null)
                }
                try {
                    drawFrame(
                        canvas = canvas,
                        participants = participants,
                        bitmaps = bitmaps,
                        activeSegment = seg,
                        captionLayout = cachedLayouts[segIdx]!!,
                        timeMs = timeMs,
                        totalDurationMs = totalDurMs,
                        vibeLabel = vibeLabel,
                        mvpIndex = mvpIndex,
                    )
                } finally {
                    surface.unlockCanvasAndPost(canvas)
                }
                drain(false)
                if (frameIdx % reportStep == 0 || frameIdx == totalFrames - 1) {
                    onFrameProgress?.invoke(frameIdx + 1, totalFrames)
                }
            }
            if (isCancelled?.invoke() != true) {
                drain(true)
            }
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
        captionLayout: StaticLayout,
        timeMs: Int,
        totalDurationMs: Int,
        vibeLabel: String,
        mvpIndex: Int?,
    ) {
        canvas.save()
        canvas.scale(WIDTH / LOGICAL_W, HEIGHT / LOGICAL_H)

        val bg = Color.parseColor("#14110F")
        val surface = Color.parseColor("#1C1815")
        val cardBg = Color.parseColor("#221D19")
        val lineColor = Color.parseColor("#332C27")
        val bone = Color.parseColor("#F2EDE6")
        val muted = Color.parseColor("#A79F95")
        val gold = Color.parseColor("#E2B56B")

        canvas.drawColor(bg)

        val isHostCard = activeSegment.speakerIndex < 0
        val activeIdx = if (isHostCard) -1 else activeSegment.speakerIndex.coerceIn(0, max(0, participants.size - 1))
        val activeAccent = if (isHostCard) gold else (participants.getOrNull(activeIdx)?.accentColor ?: bone)

        // Compute live loudness level 0..1 from 30ms envelope
        val localMs = (timeMs - activeSegment.startMs).coerceAtLeast(0)
        val envIdx = localMs / 30
        val level = if (envIdx in activeSegment.envelope.indices) activeSegment.envelope[envIdx].toFloat() else 0f

        // Soft studio radial glow behind the stage (dithered to avoid dark banding)
        val glowPaint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.DITHER_FLAG).apply {
            shader = RadialGradient(
                LOGICAL_W / 2f,
                LOGICAL_H * 0.34f,
                LOGICAL_W * 0.72f,
                Color.argb(64, Color.red(activeAccent), Color.green(activeAccent), Color.blue(activeAccent)),
                Color.TRANSPARENT,
                Shader.TileMode.CLAMP,
            )
        }
        canvas.drawRect(0f, 0f, LOGICAL_W, LOGICAL_H, glowPaint)

        // Top Header Pill: OBJECT TALK · Vibe
        val title = if (vibeLabel.isNotBlank()) "OBJECT TALK  ·  $vibeLabel" else "OBJECT TALK"
        val headerTextPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = bone
            textSize = 22f
            textAlign = Paint.Align.CENTER
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            letterSpacing = 0.04f
        }
        val pillW = (headerTextPaint.measureText(title) + 56f).coerceIn(220f, LOGICAL_W - 64f)
        val pillRect = RectF((LOGICAL_W - pillW) / 2f, 44f, (LOGICAL_W + pillW) / 2f, 92f)
        canvas.drawRoundRect(pillRect, 24f, 24f, Paint(Paint.ANTI_ALIAS_FLAG).apply { color = cardBg })
        canvas.drawRoundRect(
            pillRect,
            24f,
            24f,
            Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = lineColor
                style = Paint.Style.STROKE
                strokeWidth = 2f
            },
        )
        canvas.drawText(title, LOGICAL_W / 2f, pillRect.centerY() + 8f, headerTextPaint)

        // Video-Call Tile Grid Stage (y: 122..778)
        val count = participants.size.coerceIn(1, 4)
        val stageLeft = 36f
        val stageRight = LOGICAL_W - 36f
        val stageTop = 122f
        val stageBottom = 774f
        val gap = 16f
        val stageW = stageRight - stageLeft
        val stageH = stageBottom - stageTop

        val tileRects = when (count) {
            1 -> listOf(RectF(stageLeft + 40f, stageTop, stageRight - 40f, stageBottom))
            2 -> {
                val tw = (stageW - gap) / 2f
                listOf(
                    RectF(stageLeft, stageTop + 20f, stageLeft + tw, stageBottom - 20f),
                    RectF(stageLeft + tw + gap, stageTop + 20f, stageRight, stageBottom - 20f),
                )
            }
            3 -> {
                val tw = (stageW - gap) / 2f
                val th = (stageH - gap) / 2f
                listOf(
                    RectF(stageLeft, stageTop, stageLeft + tw, stageTop + th),
                    RectF(stageLeft + tw + gap, stageTop, stageRight, stageTop + th),
                    RectF(stageLeft + stageW * 0.14f, stageTop + th + gap, stageRight - stageW * 0.14f, stageBottom),
                )
            }
            else -> {
                val tw = (stageW - gap) / 2f
                val th = (stageH - gap) / 2f
                listOf(
                    RectF(stageLeft, stageTop, stageLeft + tw, stageTop + th),
                    RectF(stageLeft + tw + gap, stageTop, stageRight, stageTop + th),
                    RectF(stageLeft, stageTop + th + gap, stageLeft + tw, stageBottom),
                    RectF(stageLeft + tw + gap, stageTop + th + gap, stageRight, stageBottom),
                )
            }
        }

        val secs = timeMs / 1000.0
        val namePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = bone
            textSize = if (count >= 3) 24f else 28f
            typeface = Typeface.create(Typeface.SERIF, Typeface.BOLD)
        }
        val badgeTextPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            textSize = 17f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
        }

        for (i in 0 until count) {
            val rect = tileRects[i]
            val isActive = i == activeIdx
            val accent = participants[i].accentColor
            val bmp = bitmaps.getOrNull(i)
            val bob = (sin((secs + i * 0.9) * 2.0 * PI / 3.0) * 8.0).toFloat()
            val scale = if (isActive) 1.02f + level * 0.10f else 0.92f

            // Tile rounded card background + category-tinted radial sheen
            canvas.save()
            val clipPath = Path().apply { addRoundRect(rect, 28f, 28f, Path.Direction.CW) }
            canvas.clipPath(clipPath)
            canvas.drawRect(rect, Paint(Paint.ANTI_ALIAS_FLAG).apply { color = surface })
            val tileGlow = Paint(Paint.ANTI_ALIAS_FLAG or Paint.DITHER_FLAG).apply {
                shader = RadialGradient(
                    rect.centerX(),
                    rect.centerY() - 18f,
                    max(rect.width(), rect.height()) * 0.65f,
                    Color.argb(
                        if (isActive) (75 + (level * 55).toInt()).coerceIn(0, 145) else 26,
                        Color.red(accent),
                        Color.green(accent),
                        Color.blue(accent),
                    ),
                    Color.TRANSPARENT,
                    Shader.TileMode.CLAMP,
                )
            }
            canvas.drawRect(rect, tileGlow)

            // Object cutout centered inside tile (above nameplate)
            if (bmp != null) {
                val availW = rect.width() - 36f
                val availH = rect.height() - 96f
                val maxSide = min(availW, availH) * scale
                val aspect = bmp.width.toFloat() / max(1, bmp.height).toFloat()
                var drawW = maxSide
                var drawH = drawW / aspect
                if (drawH > maxSide) {
                    drawH = maxSide
                    drawW = drawH * aspect
                }
                val cx = rect.centerX()
                val cy = rect.top + (rect.height() - 56f) / 2f + bob
                val dst = RectF(cx - drawW / 2f, cy - drawH / 2f, cx + drawW / 2f, cy + drawH / 2f)
                val imgPaint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG or Paint.DITHER_FLAG).apply {
                    alpha = if (isActive) 255 else 175
                }
                canvas.drawBitmap(bmp, Rect(0, 0, bmp.width, bmp.height), dst, imgPaint)
            }

            // Top-left LIVE equalizer pill on active speaker tile
            if (isActive) {
                val liveRect = RectF(rect.left + 16f, rect.top + 16f, rect.left + 114f, rect.top + 48f)
                canvas.drawRoundRect(
                    liveRect,
                    16f,
                    16f,
                    Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.argb(205, 20, 17, 15) },
                )
                val barPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = accent }
                val bars = floatArrayOf(6f + level * 10f, 10f + level * 12f, 7f + level * 9f)
                for (b in bars.indices) {
                    val bh = bars[b].coerceIn(6f, 20f)
                    val bx = liveRect.left + 14f + b * 7f
                    canvas.drawRoundRect(
                        RectF(bx, liveRect.centerY() - bh / 2f, bx + 4f, liveRect.centerY() + bh / 2f),
                        2f,
                        2f,
                        barPaint,
                    )
                }
                badgeTextPaint.color = accent
                canvas.drawText("LIVE", liveRect.left + 44f, liveRect.centerY() + 6f, badgeTextPaint)
            }

            // Top-right MVP Crown pill
            if (mvpIndex == i) {
                val mvpRect = RectF(rect.right - 98f, rect.top + 16f, rect.right - 16f, rect.top + 48f)
                canvas.drawRoundRect(
                    mvpRect,
                    16f,
                    16f,
                    Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.argb(215, 20, 17, 15) },
                )
                badgeTextPaint.color = gold
                canvas.drawText("👑 MVP", mvpRect.left + 12f, mvpRect.centerY() + 6f, badgeTextPaint)
            }

            // Bottom-left frosted character nameplate pill
            val nameW = (namePaint.measureText(participants[i].name) + 32f).coerceAtMost(rect.width() - 28f)
            val plateRect = RectF(rect.left + 14f, rect.bottom - 54f, rect.left + 14f + nameW, rect.bottom - 14f)
            canvas.drawRoundRect(
                plateRect,
                14f,
                14f,
                Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.argb(205, 20, 17, 15) },
            )
            namePaint.color = if (isActive) bone else muted
            canvas.drawText(participants[i].name, plateRect.left + 16f, plateRect.centerY() + 9f, namePaint)
            canvas.restore()

            // Crisp speaking ring border around the tile
            val borderPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = if (isActive) accent else lineColor
                style = Paint.Style.STROKE
                strokeWidth = if (isActive) 4.5f else 2f
            }
            canvas.drawRoundRect(rect, 28f, 28f, borderPaint)
        }

        // Bold viral Host / Plot Twist spotlight overlay when speakerIndex == -1
        if (isHostCard) {
            val dimPaint = Paint().apply { color = Color.argb(140, 20, 17, 15) }
            canvas.drawRect(0f, 110f, LOGICAL_W, 790f, dimPaint)
            val bannerRect = RectF(44f, 345f, LOGICAL_W - 44f, 555f)
            canvas.drawRoundRect(bannerRect, 28f, 28f, Paint(Paint.ANTI_ALIAS_FLAG).apply { color = cardBg })
            canvas.drawRoundRect(
                bannerRect,
                28f,
                28f,
                Paint(Paint.ANTI_ALIAS_FLAG).apply {
                    color = gold
                    style = Paint.Style.STROKE
                    strokeWidth = 4f
                },
            )
            val tagPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = gold
                textSize = 24f
                textAlign = Paint.Align.CENTER
                typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
                letterSpacing = 0.08f
            }
            canvas.drawText("STAGE MOMENT", LOGICAL_W / 2f, bannerRect.top + 48f, tagPaint)
            canvas.save()
            canvas.translate(bannerRect.left + 28f, bannerRect.top + 72f)
            captionLayout.draw(canvas)
            canvas.restore()
        }

        // Sleek Live Captions Card at bottom (y: 804..1182)
        val cardRect = RectF(36f, 804f, LOGICAL_W - 36f, 1182f)
        canvas.drawRoundRect(cardRect, 28f, 28f, Paint(Paint.ANTI_ALIAS_FLAG).apply { color = cardBg })
        canvas.drawRoundRect(
            cardRect,
            28f,
            28f,
            Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = Color.argb(140, Color.red(activeAccent), Color.green(activeAccent), Color.blue(activeAccent))
                style = Paint.Style.STROKE
                strokeWidth = 3f
            },
        )

        val speakerName = if (isHostCard) "Host / Plot Twist" else (participants.getOrNull(activeIdx)?.name ?: "Object")
        val crownPrefix = if (!isHostCard && mvpIndex == activeIdx) "👑 " else ""
        val speakerPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = activeAccent
            textSize = 28f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
        }
        canvas.drawText("$crownPrefix$speakerName", cardRect.left + 28f, cardRect.top + 48f, speakerPaint)

        canvas.save()
        canvas.translate(cardRect.left + 28f, cardRect.top + 68f)
        captionLayout.draw(canvas)
        canvas.restore()

        // Smooth video progress bar at the bottom edge of the caption card
        val progress = (timeMs.toFloat() / totalDurationMs.toFloat()).coerceIn(0f, 1f)
        val barLeft = cardRect.left + 28f
        val barRight = cardRect.right - 28f
        val barY = cardRect.bottom - 20f
        canvas.drawRoundRect(
            RectF(barLeft, barY, barRight, barY + 5f),
            3f,
            3f,
            Paint(Paint.ANTI_ALIAS_FLAG).apply { color = lineColor },
        )
        canvas.drawRoundRect(
            RectF(barLeft, barY, barLeft + (barRight - barLeft) * progress, barY + 5f),
            3f,
            3f,
            Paint(Paint.ANTI_ALIAS_FLAG).apply { color = activeAccent },
        )

        // Bottom subtle branding
        val footerPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = muted
            textSize = 21f
            textAlign = Paint.Align.CENTER
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.NORMAL)
        }
        canvas.drawText("Made alive with Object Talk", LOGICAL_W / 2f, LOGICAL_H - 42f, footerPaint)

        canvas.restore()
    }
}
