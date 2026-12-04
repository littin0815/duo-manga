package io.github.kyosee.venera

import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import java.io.File
import java.nio.FloatBuffer
import java.nio.LongBuffer

/**
 * PrimeTTS（欣然，台灣華語＋英文）：在手機上用 ONNX Runtime 把一句文字合成 16 kHz 的聲音。
 * 模型和字典是使用者在 App 裡下載的（放在 [dir]），不包在安裝檔裡。
 * 模型：https://huggingface.co/Luigi/PrimeTTS（Apache-2.0）
 */
class PrimeTts(private val dir: File) {
    private val env = OrtEnvironment.getEnvironment()
    private val frontend = PrimeFrontend(dir, env)
    /** 欣然（單人聲模型 v2，音質最乾淨）。 */
    private var single: OrtSession? = null

    /** 三人聲模型 v2.1：0 欣然、1 安辰、2 柏文；男聲另外下載。 */
    private var multi: OrtSession? = null

    /** 中國口音（Kokoro）；[speaker] ≥ [KOKORO] 時用，說話人編號是 speaker − KOKORO。 */
    private var kokoro: KokoroTts? = null

    private fun open(name: String) = env.createSession(
        File(dir, name).absolutePath,
        OrtSession.SessionOptions().apply { setIntraOpNumThreads(4) },
    )

    /**
     * 合成一句；[rate] 是語速（1 正常，2 兩倍快）；[speaker] 0 欣然、1 安辰、2 柏文。
     * 沒東西可唸回傳空陣列。
     */
    fun synth(text: String, rate: Float, speaker: Int = 0): FloatArray {
        if (speaker >= KOKORO) {
            val k = kokoro ?: KokoroTts(dir, frontend, env).also { kokoro = it }
            return k.synth(text, rate, speaker - KOKORO)
        }
        val ids = frontend.toIds(text, env)
        if (ids.phones.isEmpty()) return FloatArray(0)
        val session = if (speaker == 0) {
            single ?: open(SINGLE).also { single = it }
        } else {
            multi ?: open(MULTI).also { multi = it }
        }
        val n = ids.phones.size.toLong()
        val shape = longArrayOf(1, n)
        val inputs = mutableMapOf(
            "x" to OnnxTensor.createTensor(env, LongBuffer.wrap(ids.phones), shape),
            "tone" to OnnxTensor.createTensor(env, LongBuffer.wrap(ids.tones), shape),
            "lang" to OnnxTensor.createTensor(env, LongBuffer.wrap(ids.langs), shape),
            "x_lengths" to OnnxTensor.createTensor(env, LongBuffer.wrap(longArrayOf(n)), longArrayOf(1)),
            "noise_scale" to OnnxTensor.createTensor(env, FloatBuffer.wrap(floatArrayOf(0.667f)), longArrayOf(1)),
            "length_scale" to OnnxTensor.createTensor(env, FloatBuffer.wrap(floatArrayOf(1f / rate)), longArrayOf(1)),
        )
        if (speaker != 0) {
            inputs["sid"] = OnnxTensor.createTensor(env, LongBuffer.wrap(longArrayOf(speaker.toLong())), longArrayOf(1))
        }
        try {
            session.run(inputs).use { out ->
                val buf = (out[0] as OnnxTensor).floatBuffer
                val pcm = FloatArray(buf.remaining())
                buf.get(pcm)
                return pcm
            }
        } finally {
            inputs.values.forEach { it.close() }
        }
    }

    fun close() {
        single?.close()
        multi?.close()
        kokoro?.close()
        frontend.close()
    }

    companion object {
        const val SAMPLE_RATE = 16000
        const val KOKORO = 1000

        fun sampleRate(speaker: Int) = if (speaker >= KOKORO) KokoroTts.SAMPLE_RATE else SAMPLE_RATE
        const val SINGLE = "model.onnx"
        const val MULTI = "model_v21.onnx"

        /** 共用的檔案（Dart 端負責下載，檔名要一致）。 */
        private val COMMON = listOf(
            "g2pw.onnx", "bert_vocab.txt", "g2pw_meta.json",
            "char_bopomofo_dict.json", "cmudict.json",
        )

        fun ready(dir: File, speaker: Int = 0) =
            COMMON.all { File(dir, it).isFile } && when {
                speaker >= KOKORO -> KokoroTts.ready(dir)
                speaker == 0 -> File(dir, SINGLE).isFile
                else -> File(dir, MULTI).isFile
            }
    }
}
