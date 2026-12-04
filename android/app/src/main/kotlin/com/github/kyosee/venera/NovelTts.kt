package io.github.kyosee.venera

import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import java.io.File
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger
import android.os.Bundle
import android.provider.Settings
import android.os.Handler
import android.os.Looper
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.Locale

/**
 * 小說朗讀：用系統的文字轉語音（TTS）一句一句唸。
 * Dart 送一句（speak），唸完回報 done，Dart 再送下一句並負責翻頁。
 */
class NovelTts(private val context: Context, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "venera/tts")
    private val main = Handler(Looper.getMainLooper())
    private var tts: TextToSpeech? = null
    private var ready = false


    /** 引擎還沒準備好時先記著，好了再唸。 */
    private var pending: (() -> Unit)? = null

    init {
        channel.setMethodCallHandler { call, res ->
            when (call.method) {
                "speak" -> {
                    val text = call.argument<String>("text") ?: ""
                    val id = call.argument<String>("id") ?: ""
                    val rate = (call.argument<Double>("rate") ?: 1.0).toFloat()
                    val lang = call.argument<String>("lang")
                    val primeDir = call.argument<String>("primeDir")
                    volume = (call.argument<Double>("volume") ?: 1.0).toFloat()
                    val pitch = (call.argument<Double>("pitch") ?: 1.0).toFloat()
                    if (primeDir != null) {
                        pending = null
                        tts?.stop()
                        val speaker = call.argument<Int>("speaker") ?: 0
                        speakPrime(text, id, rate, primeDir, speaker, call.argument<String>("next"))
                    } else {
                        stopPrime()
                        run { speak(text, id, rate, lang, pitch) }
                    }
                    res.success(null)
                }
                "stop" -> {
                    pending = null
                    tts?.stop()
                    stopPrime()
                    res.success(null)
                }
                // 暫停／繼續：台灣語音可以停在句子中間；系統語音做不到，回傳 false 讓 Dart 重唸這句
                "pause" -> {
                    if (primeActive) {
                        primePaused = true
                        try {
                            track?.pause()
                        } catch (_: IllegalStateException) {
                        }
                        res.success(true)
                    } else {
                        pending = null
                        tts?.stop()
                        res.success(false)
                    }
                }
                "resume" -> {
                    if (primeActive && primePaused) {
                        primePaused = false
                        try {
                            track?.play()
                        } catch (_: IllegalStateException) {
                        }
                        res.success(true)
                    } else {
                        res.success(false)
                    }
                }
                // 朗讀中保持前台（息屏也繼續唸）；暫停、停止就收掉
                "keepAlive" -> {
                    if (call.argument<Boolean>("on") == true) {
                        NovelTtsService.start(context, call.argument<String>("title"))
                    } else {
                        NovelTtsService.stop(context)
                    }
                    res.success(null)
                }
                "volume" -> {
                    volume = (call.argument<Double>("volume") ?: 1.0).toFloat()
                    track?.setVolume(volume)
                    res.success(null)
                }
                "openSettings" -> {
                    try {
                        context.startActivity(
                            Intent("com.android.settings.TTS_SETTINGS")
                                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        )
                        res.success(true)
                    } catch (_: Exception) {
                        res.success(false)
                    }
                }
                "primeReady" -> {
                    res.success(PrimeTts.ready(
                        File(call.argument<String>("dir") ?: ""),
                        call.argument<Int>("speaker") ?: 0,
                    ))
                }
                "primeRelease" -> {
                    // 刪除語音檔之前先把模型關掉
                    stopPrime()
                    worker.execute {
                        prime?.close(); prime = null; primeDir = null; cacheKey = null; cachePcm = null
                        main.post { res.success(null) }
                    }
                }
                else -> res.notImplemented()
            }
        }
    }

    private fun run(action: () -> Unit) {
        if (ready) {
            action()
            return
        }
        pending = action
        if (tts == null) {
            tts = TextToSpeech(context.applicationContext, { status ->
                main.post {
                    if (status == TextToSpeech.SUCCESS) {
                        ready = true
                        tts?.setOnUtteranceProgressListener(listener)
                        pending?.invoke()
                    } else {
                        // 失敗了下次再試（例如剛去 Play 商店裝了引擎）
                        tts?.shutdown()
                        tts = null
                        channel.invokeMethod(
                            "error",
                            "系統沒有文字轉語音引擎：請安裝語音引擎，例如 Play 商店的" +
                                "「Speech Recognition & Synthesis」（Google）或訊飛語音"
                        )
                    }
                    pending = null
                }
            }, pickEngine())
        }
    }

    /**
     * 要用哪個語音引擎。系統有設定預設引擎就用那個；沒設定時 Android 只會自動挑
     * 「系統內建」的引擎，自己裝的（例如從 Play 商店裝的 Google 語音引擎）會被跳過，
     * 結果明明有裝卻初始化失敗。所以沒設定時自己找一個裝好的引擎指定給它。
     */
    private fun pickEngine(): String? {
        val set = Settings.Secure.getString(context.contentResolver, "tts_default_synth")
        val engines = context.packageManager
            .queryIntentServices(Intent(TextToSpeech.Engine.INTENT_ACTION_TTS_SERVICE), 0)
            .map { it.serviceInfo.packageName }
        if (set != null && set in engines) return set
        return engines.firstOrNull { it == "com.google.android.tts" } ?: engines.firstOrNull()
    }

    private var lastLang: String? = null

    /** 朗讀音量（0..1，相對於系統媒體音量）。 */
    private var volume = 1f

    private fun speak(text: String, id: String, rate: Float, lang: String?, pitch: Float) {
        val t = tts ?: return
        if (lang != null && lang != lastLang) {
            lastLang = lang
            val r = t.setLanguage(Locale.forLanguageTag(lang))
            if (r == TextToSpeech.LANG_MISSING_DATA || r == TextToSpeech.LANG_NOT_SUPPORTED) {
                channel.invokeMethod("error", "文字轉語音引擎不支援這個語言（$lang）")
            }
        }
        t.setSpeechRate(rate)
        t.setPitch(pitch)
        val params = Bundle().apply { putFloat(TextToSpeech.Engine.KEY_PARAM_VOLUME, volume) }
        t.speak(text, TextToSpeech.QUEUE_FLUSH, params, id)
    }

    private val listener = object : UtteranceProgressListener() {
        override fun onStart(utteranceId: String?) {}

        override fun onDone(utteranceId: String?) {
            main.post { channel.invokeMethod("done", utteranceId) }
        }

        @Deprecated("Deprecated in Java")
        override fun onError(utteranceId: String?) {
            main.post { channel.invokeMethod("done", utteranceId) }
        }

        // 被 stop() 或新的一句打斷：不算唸完，不要往下
        override fun onStop(utteranceId: String?, interrupted: Boolean) {}
    }

    // ---------------- PrimeTTS（下載的台灣語音） ----------------

    /** 合成在這條背景執行緒做（模型只在這裡用）；播放各自一條執行緒。 */
    private val worker = Executors.newSingleThreadExecutor()
    private var prime: PrimeTts? = null
    private var primeDir: String? = null

    /** 預先合成好的下一句（翻到下一句時不用等）。只在 worker 上讀寫。 */
    private var cacheKey: String? = null
    private var cachePcm: FloatArray? = null

    /** 每次 speak / stop 加一；舊的合成、播放看到不一樣就自己收手。 */
    private val gen = AtomicInteger()
    private var track: AudioTrack? = null

    /** 台灣語音有一句在合成或播放中（暫停只對它有效）。 */
    private var primeActive = false

    /** 暫停中：還沒開始播的句子也先不要播，等繼續。 */
    @Volatile
    private var primePaused = false

    private fun stopPrime() {
        gen.incrementAndGet()
        primeActive = false
        primePaused = false
        track?.let {
            try {
                it.pause(); it.flush()
            } catch (_: IllegalStateException) {
            }
        }
        track = null
    }

    private fun speakPrime(text: String, id: String, rate: Float, dir: String, speaker: Int, next: String?) {
        stopPrime()
        val g = gen.get()
        primeActive = true
        worker.execute {
            try {
                if (prime == null || primeDir != dir) {
                    prime?.close()
                    prime = null
                    cacheKey = null; cachePcm = null
                    prime = PrimeTts(File(dir))
                    primeDir = dir
                }
                val p = prime!!
                val key = "$speaker|$rate|$text"
                val pcm = if (cacheKey == key) cachePcm!! else p.synth(text, rate, speaker)
                if (g != gen.get()) return@execute
                main.post { if (g == gen.get()) play(pcm, id, g, PrimeTts.sampleRate(speaker)) }
                if (next != null) {
                    val nk = "$speaker|$rate|$next"
                    if (cacheKey != nk && g == gen.get()) {
                        val np = p.synth(next, rate, speaker)
                        cacheKey = nk; cachePcm = np
                    }
                }
            } catch (e: Throwable) {
                main.post {
                    if (g == gen.get()) {
                        primeActive = false
                        channel.invokeMethod("error", "下載語音朗讀失敗：${e.message ?: e}")
                    }
                }
            }
        }
    }

    private fun play(pcm: FloatArray, id: String, g: Int, sampleRate: Int) {
        if (pcm.isEmpty()) {
            primeActive = false
            channel.invokeMethod("done", id)
            return
        }
        val minBuf = AudioTrack.getMinBufferSize(
            sampleRate, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_FLOAT,
        )
        val t = AudioTrack.Builder()
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build()
            )
            .setAudioFormat(
                AudioFormat.Builder()
                    .setEncoding(AudioFormat.ENCODING_PCM_FLOAT)
                    .setSampleRate(sampleRate)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                    .build()
            )
            .setTransferMode(AudioTrack.MODE_STREAM)
            .setBufferSizeInBytes(maxOf(minBuf, 4096) * 4)
            .build()
        track = t
        t.setVolume(volume)
        if (!primePaused) t.play()
        Thread {
            var finished = false
            try {
                var off = 0
                while (off < pcm.size && g == gen.get()) {
                    val w = t.write(pcm, off, minOf(4096, pcm.size - off), AudioTrack.WRITE_BLOCKING)
                    if (w <= 0) break
                    off += w
                }
                // 寫完還要等它真的播完
                var deadline = System.currentTimeMillis() + pcm.size * 1000L / sampleRate + 1500
                while (g == gen.get() && t.playbackHeadPosition < pcm.size &&
                    System.currentTimeMillis() < deadline
                ) {
                    Thread.sleep(20)
                    if (primePaused) deadline += 20
                }
                finished = g == gen.get()
            } catch (_: Exception) {
            } finally {
                try {
                    t.stop()
                } catch (_: IllegalStateException) {
                }
                t.release()
            }
            if (finished) main.post {
                if (g == gen.get()) {
                    if (track === t) track = null
                    primeActive = false
                    channel.invokeMethod("done", id)
                }
            }
        }.start()
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        tts?.stop()
        tts?.shutdown()
        tts = null
        ready = false
        stopPrime()
        worker.execute {
            prime?.close(); prime = null
        }
        worker.shutdown()
    }
}
