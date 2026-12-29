package com.objecttalk.app

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Rect
import android.os.Handler
import android.os.Looper
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import com.google.mlkit.vision.common.InputImage
import com.google.mlkit.vision.segmentation.subject.SubjectSegmentation
import com.google.mlkit.vision.segmentation.subject.SubjectSegmenterOptions
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.util.Locale
import java.util.UUID

class MainActivity : FlutterActivity() {
    private val mainHandler = Handler(Looper.getMainLooper())
    private var tts: TextToSpeech? = null
    private var ttsReady = false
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
                        speakNative(text, pitch, rate, result)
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
                tts?.language = Locale.US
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

    private fun speakNative(text: String, pitch: Float, rate: Float, result: MethodChannel.Result) {
        if (text.isBlank()) return result.success(true)
        stopNativeTts()
        ensureTts { ready ->
            if (!ready || tts == null) {
                result.success(false)
                return@ensureTts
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
        super.onDestroy()
    }

    /**
     * Lifts the scanned object out of the frame with ML Kit subject
     * segmentation. Replies with a full-size PNG where everything but the
     * subject is transparent, or null when no subject is found.
     * [box] is [top, left, bottom, right], normalised with y from the top.
     */
    private fun lift(bytes: ByteArray, box: List<Double>?, result: MethodChannel.Result) {
        val frame = BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
            ?: return result.error("DECODE", "could not decode image", null)
        segmenter.process(InputImage.fromBitmap(frame, 0))
            .addOnSuccessListener { segmentation ->
                val subjects = segmentation.subjects.filter { it.bitmap != null }
                if (subjects.isEmpty()) return@addOnSuccessListener result.success(null)
                // Keep subjects overlapping the middle of Gemini's box, so the
                // named object is lifted and not the couch it sits on.
                val picked = box?.takeIf { it.size == 4 }?.let { b ->
                    val (top, left, bottom, right) = b
                    val inner = Rect(
                        ((left + (right - left) * 0.2) * frame.width).toInt(),
                        ((top + (bottom - top) * 0.2) * frame.height).toInt(),
                        ((left + (right - left) * 0.8) * frame.width).toInt(),
                        ((top + (bottom - top) * 0.8) * frame.height).toInt(),
                    )
                    subjects.filter {
                        Rect.intersects(inner, Rect(it.startX, it.startY, it.startX + it.width, it.startY + it.height))
                    }
                }?.takeIf { it.isNotEmpty() } ?: subjects

                val out = Bitmap.createBitmap(frame.width, frame.height, Bitmap.Config.ARGB_8888)
                val canvas = Canvas(out)
                picked.forEach { canvas.drawBitmap(it.bitmap!!, it.startX.toFloat(), it.startY.toFloat(), null) }
                val png = ByteArrayOutputStream()
                out.compress(Bitmap.CompressFormat.PNG, 100, png)
                result.success(png.toByteArray())
            }
            // Segmentation is polish: the Dart side falls back to a plain crop.
            .addOnFailureListener { result.success(null) }
    }
}
