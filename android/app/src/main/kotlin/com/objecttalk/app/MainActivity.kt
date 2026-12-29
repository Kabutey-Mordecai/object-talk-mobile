package com.objecttalk.app

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Rect
import android.media.AudioAttributes
import android.media.AudioManager
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.view.WindowManager
import com.google.mlkit.vision.common.InputImage
import com.google.mlkit.vision.segmentation.subject.SubjectSegmentation
import com.google.mlkit.vision.segmentation.subject.SubjectSegmenterOptions
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.util.Locale
import java.util.UUID
import java.util.concurrent.Executors
import kotlin.math.max
import kotlin.math.min

class MainActivity : FlutterActivity() {
    private val mainHandler = Handler(Looper.getMainLooper())
    private val ioExecutor = Executors.newSingleThreadExecutor()
    private var tts: TextToSpeech? = null
    private var ttsReady = false
    private var ttsInitializing = false
    private val ttsWaiters = mutableListOf<(Boolean) -> Unit>()
    private var pendingTtsResult: MethodChannel.Result? = null
    private var pendingUtteranceId: String? = null

    private val segmenter by lazy {
        SubjectSegmentation.getClient(
            SubjectSegmenterOptions.Builder()
                .enableMultipleSubjects(
                    SubjectSegmenterOptions.SubjectResultOptions.Builder().enableSubjectBitmap().build(),
                )
                .build(),
        )
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Keep the screen awake during hands-free voice conversations.
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        // Hardware volume keys should always adjust Media volume (where voices play).
        volumeControlStream = AudioManager.STREAM_MUSIC
        // Pre-warm Android TextToSpeech so fallback speech starts instantly.
        ensureTts {}
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "object_talk/subject")
            .setMethodCallHandler { call, result ->
                if (call.method != "lift") return@setMethodCallHandler result.notImplemented()
                val bytes = call.argument<ByteArray>("image")
                    ?: return@setMethodCallHandler result.error("ARGS", "image is required", null)
                lift(bytes, call.argument<List<Double>>("box"), result)
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "object_talk/tts")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "speak" -> {
                        val text = call.argument<String>("text").orEmpty()
                        val pitch = (call.argument<Double>("pitch") ?: 1.0).toFloat()
                        val rate = (call.argument<Double>("rate") ?: 1.0).toFloat()
                        val voiceKey = call.argument<String>("voiceKey").orEmpty()
                        val style = call.argument<String>("style").orEmpty()
                        speakNative(text, pitch, rate, voiceKey, style, result)
                    }
                    "stop" -> {
                        stopNativeTts()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "object_talk/video")
            .setMethodCallHandler { call, result ->
                if (call.method != "exportClip") return@setMethodCallHandler result.notImplemented()
                val rawParticipants = call.argument<List<Map<String, Any?>>>("participants").orEmpty()
                val rawSegments = call.argument<List<Map<String, Any?>>>("segments").orEmpty()
                val pcmBytes = call.argument<ByteArray>("pcm")
                val sampleRate = call.argument<Int>("sampleRate") ?: 44100
                val vibeLabel = call.argument<String>("vibeLabel").orEmpty()
                val mvpIndex = call.argument<Int>("mvpIndex")
                if (rawParticipants.isEmpty() || rawSegments.isEmpty() || pcmBytes == null || pcmBytes.isEmpty()) {
                    return@setMethodCallHandler result.error("ARGS", "participants, segments, and pcm are required", null)
                }
                val participants = rawParticipants.map { p ->
                    VideoClipExporter.ParticipantInput(
                        name = (p["name"] as? String).orEmpty(),
                        accentColor = (p["accent"] as? Number)?.toInt() ?: 0xFFF5EFE6.toInt(),
                        pngBytes = (p["png"] as? ByteArray) ?: ByteArray(0),
                        masked = (p["masked"] as? Boolean) ?: true,
                    )
                }
                val segments = rawSegments.map { s ->
                    val env = (s["envelope"] as? List<*>)?.mapNotNull { (it as? Number)?.toDouble() }.orEmpty()
                    VideoClipExporter.SegmentInput(
                        speakerIndex = (s["speakerIndex"] as? Number)?.toInt() ?: 0,
                        text = (s["text"] as? String).orEmpty(),
                        startMs = (s["startMs"] as? Number)?.toInt() ?: 0,
                        durationMs = (s["durationMs"] as? Number)?.toInt() ?: 1000,
                        envelope = env,
                    )
                }
                ioExecutor.execute {
                    try {
                        val path = VideoClipExporter.export(
                            context = applicationContext,
                            participants = participants,
                            segments = segments,
                            pcmBytes = pcmBytes,
                            sampleRate = sampleRate,
                            vibeLabel = vibeLabel,
                            mvpIndex = mvpIndex,
                        )
                        mainHandler.post { result.success(path) }
                    } catch (t: Throwable) {
                        mainHandler.post { result.error("EXPORT", t.message ?: "Video export failed", null) }
                    }
                }
            }
    }

    private fun ensureTts(onReady: (Boolean) -> Unit) {
        if (tts != null && ttsReady) {
            onReady(true)
            return
        }
        ttsWaiters.add(onReady)
        if (ttsInitializing) return
        ttsInitializing = true
        tts = TextToSpeech(applicationContext) { status ->
            ttsReady = status == TextToSpeech.SUCCESS
            if (ttsReady) {
                tts?.setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                        .build(),
                )
                val preferred = listOf(Locale.US, Locale.UK, Locale.ENGLISH, Locale.getDefault())
                for (loc in preferred) {
                    val res = tts?.isLanguageAvailable(loc) ?: TextToSpeech.LANG_NOT_SUPPORTED
                    if (res >= TextToSpeech.LANG_AVAILABLE) {
                        tts?.language = loc
                        break
                    }
                }
                tts?.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
                    override fun onStart(utteranceId: String?) {}
                    override fun onDone(utteranceId: String?) {
                        mainHandler.post {
                            if (utteranceId == pendingUtteranceId) {
                                val r = pendingTtsResult
                                pendingTtsResult = null
                                pendingUtteranceId = null
                                r?.success(true)
                            }
                        }
                    }

                    @Deprecated("Deprecated in Java")
                    override fun onError(utteranceId: String?) {
                        mainHandler.post {
                            if (utteranceId == pendingUtteranceId) {
                                val r = pendingTtsResult
                                pendingTtsResult = null
                                pendingUtteranceId = null
                                r?.success(false)
                            }
                        }
                    }
                })
            }
            mainHandler.post {
                ttsInitializing = false
                val callbacks = ttsWaiters.toList()
                ttsWaiters.clear()
                for (cb in callbacks) cb(ttsReady)
            }
        }
    }

    private fun speakNative(
        text: String,
        pitch: Float,
        rate: Float,
        voiceKey: String,
        style: String,
        result: MethodChannel.Result,
    ) {
        if (text.isBlank()) return result.success(true)
        stopNativeTts()
        ensureTts { ready ->
            if (!ready || tts == null) {
                result.success(false)
                return@ensureTts
            }
            // Prefer Google's highest-quality HD neural voices (including free
            // network-enhanced HD voices), preferring West African / British
            // English locales for Pidgin styles, and pinning per character.
            val allEn = tts?.voices
                ?.filter {
                    it.locale.language == "en" &&
                        !it.features.contains(TextToSpeech.Engine.KEY_FEATURE_NOT_INSTALLED)
                }
                .orEmpty()
            if (allEn.isNotEmpty()) {
                val isPidgin = style == "ghanaPidgin" || style == "nigeriaPidgin"
                val hd = allEn.filter { it.quality >= android.speech.tts.Voice.QUALITY_HIGH }
                val pool = if (hd.isNotEmpty()) hd else allEn
                val preferredLocales = if (isPidgin) listOf("NG", "GH", "KE", "GB", "US") else listOf("US", "GB", "AU")
                val regional = preferredLocales
                    .map { cc -> pool.filter { it.locale.country.equals(cc, ignoreCase = true) } }
                    .firstOrNull { it.isNotEmpty() }
                    ?: pool
                // Prefer HD network-enhanced neural voices when available.
                val neural = regional.filter { it.isNetworkConnectionRequired }
                val candidates = (if (neural.isNotEmpty()) neural else regional).sortedBy { it.name }
                val idx = if (voiceKey.isNotEmpty()) {
                    (voiceKey.hashCode() and 0x7fffffff) % candidates.size
                } else {
                    0
                }
                tts?.voice = candidates[idx]
            }
            val id = UUID.randomUUID().toString()
            pendingUtteranceId = id
            pendingTtsResult = result
            tts?.setPitch(pitch.coerceIn(0.6f, 1.5f))
            tts?.setSpeechRate(rate.coerceIn(0.65f, 1.35f))
            val queued = tts?.speak(text, TextToSpeech.QUEUE_FLUSH, null, id)
            if (queued != TextToSpeech.SUCCESS) {
                pendingTtsResult = null
                pendingUtteranceId = null
                result.success(false)
            }
        }
    }

    private fun stopNativeTts() {
        tts?.stop()
        val r = pendingTtsResult
        pendingTtsResult = null
        pendingUtteranceId = null
        r?.success(false)
    }

    override fun onDestroy() {
        stopNativeTts()
        tts?.shutdown()
        tts = null
        ttsReady = false
        ttsInitializing = false
        ttsWaiters.clear()
        ioExecutor.shutdownNow()
        super.onDestroy()
    }

    /**
     * Lifts the scanned object out of the frame with ML Kit subject
     * segmentation. Calls `segmenter.process` on the main thread (ML Kit runs
     * inference on its own pool), then performs IoU subject selection, tight
     * cropping, and PNG compression on `ioExecutor` without manual bitmap
     * recycling (which can SIGSEGV ML Kit's native GL thread).
     * [box] is [top, left, bottom, right], normalised with y from the top.
     */
    private fun lift(bytes: ByteArray, box: List<Double>?, result: MethodChannel.Result) {
        val opts = BitmapFactory.Options().apply { inPreferredConfig = Bitmap.Config.ARGB_8888 }
        val frame = BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts)
            ?: return result.error("DECODE", "could not decode image", null)
        val fw = frame.width
        val fh = frame.height

        segmenter.process(InputImage.fromBitmap(frame, 0))
            .addOnSuccessListener { segmentation ->
                val subjects = segmentation.subjects.filter { it.bitmap != null }
                if (subjects.isEmpty()) {
                    result.success(null)
                    return@addOnSuccessListener
                }
                ioExecutor.execute {
                    try {
                        val targetBox = box?.takeIf { it.size == 4 }?.let { b ->
                            val (top, left, bottom, right) = b
                            Rect(
                                (left * fw).toInt().coerceIn(0, fw),
                                (top * fh).toInt().coerceIn(0, fh),
                                (right * fw).toInt().coerceIn(0, fw),
                                (bottom * fh).toInt().coerceIn(0, fh),
                            )
                        }

                        val picked = if (targetBox != null && targetBox.width() > 0 && targetBox.height() > 0) {
                            val boxArea = (targetBox.width().toDouble() * targetBox.height()).coerceAtLeast(1.0)
                            val inner = Rect(
                                targetBox.left + (targetBox.width() * 0.25).toInt(),
                                targetBox.top + (targetBox.height() * 0.25).toInt(),
                                targetBox.left + (targetBox.width() * 0.75).toInt(),
                                targetBox.top + (targetBox.height() * 0.75).toInt(),
                            )
                            val scored = subjects.mapNotNull { s ->
                                val sr = Rect(s.startX, s.startY, s.startX + s.width, s.startY + s.height)
                                val inter = Rect(sr)
                                if (!inter.intersect(targetBox)) return@mapNotNull null
                                val interArea = inter.width().toDouble() * inter.height()
                                val subjArea = (s.width.toDouble() * s.height).coerceAtLeast(1.0)
                                val iou = interArea / (boxArea + subjArea - interArea)
                                val hitsInner = Rect.intersects(inner, sr)
                                Triple(s, iou, hitsInner to (subjArea / boxArea))
                            }
                            val focused = scored.filter { it.third.first && it.third.second <= 2.6 }
                            when {
                                focused.isNotEmpty() -> {
                                    val bestIou = focused.maxOf { it.second }
                                    focused.filter { it.second >= bestIou * 0.35 }.map { it.first }
                                }
                                scored.isNotEmpty() -> listOf(scored.maxBy { it.second }.first)
                                else -> listOf(subjects.maxBy { it.width * it.height })
                            }
                        } else {
                            listOf(subjects.maxBy { it.width * it.height })
                        }

                        var minX = fw
                        var minY = fh
                        var maxX = 0
                        var maxY = 0
                        for (s in picked) {
                            minX = min(minX, s.startX)
                            minY = min(minY, s.startY)
                            maxX = max(maxX, s.startX + s.width)
                            maxY = max(maxY, s.startY + s.height)
                        }
                        minX = minX.coerceIn(0, fw - 1)
                        minY = minY.coerceIn(0, fh - 1)
                        maxX = maxX.coerceIn(minX + 1, fw)
                        maxY = maxY.coerceIn(minY + 1, fh)

                        val out = Bitmap.createBitmap(maxX - minX, maxY - minY, Bitmap.Config.ARGB_8888)
                        val canvas = Canvas(out)
                        for (s in picked) {
                            canvas.drawBitmap(
                                s.bitmap!!,
                                (s.startX - minX).toFloat(),
                                (s.startY - minY).toFloat(),
                                null,
                            )
                        }

                        val png = ByteArrayOutputStream()
                        out.compress(Bitmap.CompressFormat.PNG, 90, png)
                        val payload = mapOf(
                            "png" to png.toByteArray(),
                            "rect" to listOf(
                                minX.toDouble() / fw,
                                minY.toDouble() / fh,
                                maxX.toDouble() / fw,
                                maxY.toDouble() / fh,
                            ),
                        )
                        mainHandler.post { result.success(payload) }
                    } catch (_: Throwable) {
                        mainHandler.post { result.success(null) }
                    }
                }
            }
            // Segmentation is polish: the Dart side falls back to a plain crop.
            .addOnFailureListener { result.success(null) }
    }
}
