package com.objecttalk.app

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Rect
import android.media.AudioAttributes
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
    private var pendingTtsResult: MethodChannel.Result? = null
    private var pendingUtteranceId: String? = null

    private val segmenter by lazy {
        SubjectSegmentation.getClient(
            SubjectSegmenterOptions.Builder()
                .enableForegroundBitmap()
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
                        speakNative(text, pitch, rate, voiceKey, result)
                    }
                    "stop" -> {
                        stopNativeTts()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun ensureTts(onReady: (Boolean) -> Unit) {
        if (tts != null && ttsReady) {
            onReady(true)
            return
        }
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
            mainHandler.post { onReady(ttsReady) }
        }
    }

    private fun speakNative(text: String, pitch: Float, rate: Float, voiceKey: String, result: MethodChannel.Result) {
        if (text.isBlank()) return result.success(true)
        stopNativeTts()
        ensureTts { ready ->
            if (!ready || tts == null) {
                result.success(false)
                return@ensureTts
            }
            // Pin a consistent installed English voice per character voiceKey so
            // each object keeps its own distinct voice across every turn.
            if (voiceKey.isNotEmpty()) {
                val enVoices = tts?.voices
                    ?.filter { it.locale.language == "en" && !it.isNetworkConnectionRequired }
                    ?.sortedBy { it.name }
                    .orEmpty()
                if (enVoices.isNotEmpty()) {
                    val idx = (voiceKey.hashCode() and 0x7fffffff) % enVoices.size
                    tts?.voice = enVoices[idx]
                }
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
        ioExecutor.shutdownNow()
        super.onDestroy()
    }

    /**
     * Lifts the scanned object out of the frame with ML Kit subject
     * segmentation. Decodes, selects the best-matching subject(s) for Gemini's
     * [box], crops tightly on a background thread, and replies with
     * `{"png": ByteArray, "rect": [left, top, right, bottom]}` (normalised 0..1)
     * so Dart skips a second full-screen decode/scan/re-encode pass.
     * [box] is [top, left, bottom, right], normalised with y from the top.
     */
    private fun lift(bytes: ByteArray, box: List<Double>?, result: MethodChannel.Result) {
        ioExecutor.execute {
            val frame = BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
            if (frame == null) {
                mainHandler.post { result.error("DECODE", "could not decode image", null) }
                return@execute
            }
            val fw = frame.width
            val fh = frame.height
            segmenter.process(InputImage.fromBitmap(frame, 0))
                .addOnSuccessListener(ioExecutor) { segmentation ->
                    try {
                        val subjects = segmentation.subjects.filter { it.bitmap != null }
                        val targetBox = box?.takeIf { it.size == 4 }?.let { b ->
                            val (top, left, bottom, right) = b
                            Rect(
                                (left * fw).toInt().coerceIn(0, fw),
                                (top * fh).toInt().coerceIn(0, fh),
                                (right * fw).toInt().coerceIn(0, fw),
                                (bottom * fh).toInt().coerceIn(0, fh),
                            )
                        }

                        var cropped: Bitmap? = null
                        var cropRect: Rect? = null

                        if (subjects.isNotEmpty()) {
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
                                // Prefer subjects inside Gemini's box that aren't giant background blobs.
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
                            cropped = out
                            cropRect = Rect(minX, minY, maxX, maxY)
                        } else if (segmentation.foregroundBitmap != null) {
                            val fg = segmentation.foregroundBitmap!!
                            val r = targetBox?.let {
                                val padX = (it.width() * 0.08).toInt()
                                val padY = (it.height() * 0.08).toInt()
                                Rect(
                                    (it.left - padX).coerceIn(0, fw - 1),
                                    (it.top - padY).coerceIn(0, fh - 1),
                                    (it.right + padX).coerceIn(1, fw),
                                    (it.bottom + padY).coerceIn(1, fh),
                                )
                            } ?: Rect(0, 0, fw, fh)
                            if (r.width() > 2 && r.height() > 2) {
                                cropped = Bitmap.createBitmap(fg, r.left, r.top, r.width(), r.height())
                                cropRect = r
                            }
                        }

                        if (cropped == null || cropRect == null) {
                            mainHandler.post { result.success(null) }
                            return@addOnSuccessListener
                        }

                        val png = ByteArrayOutputStream()
                        cropped.compress(Bitmap.CompressFormat.PNG, 90, png)
                        val payload = mapOf(
                            "png" to png.toByteArray(),
                            "rect" to listOf(
                                cropRect.left.toDouble() / fw,
                                cropRect.top.toDouble() / fh,
                                cropRect.right.toDouble() / fw,
                                cropRect.bottom.toDouble() / fh,
                            ),
                        )
                        cropped.recycle()
                        mainHandler.post { result.success(payload) }
                    } catch (_: Throwable) {
                        mainHandler.post { result.success(null) }
                    } finally {
                        frame.recycle()
                    }
                }
                // Segmentation is polish: the Dart side falls back to a plain crop.
                .addOnFailureListener(ioExecutor) {
                    frame.recycle()
                    mainHandler.post { result.success(null) }
                }
        }
    }
}
