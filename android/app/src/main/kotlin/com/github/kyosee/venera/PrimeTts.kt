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
    private val model: OrtSession = env.createSession(
        File(dir, "model.onnx").absolutePath,
        OrtSession.SessionOptions().apply { setIntraOpNumThreads(4) },
    )

    /** 合成一句；[rate] 是語速（1 正常，2 兩倍快）。沒東西可唸回傳空陣列。 */
    fun synth(text: String, rate: Float): FloatArray {
        val ids = frontend.toIds(text, env)
        if (ids.phones.isEmpty()) return FloatArray(0)
        val n = ids.phones.size.toLong()
        val shape = longArrayOf(1, n)
        val inputs = mapOf(
            "x" to OnnxTensor.createTensor(env, LongBuffer.wrap(ids.phones), shape),
            "tone" to OnnxTensor.createTensor(env, LongBuffer.wrap(ids.tones), shape),
            "lang" to OnnxTensor.createTensor(env, LongBuffer.wrap(ids.langs), shape),
            "x_lengths" to OnnxTensor.createTensor(env, LongBuffer.wrap(longArrayOf(n)), longArrayOf(1)),
            "noise_scale" to OnnxTensor.createTensor(env, FloatBuffer.wrap(floatArrayOf(0.667f)), longArrayOf(1)),
            "length_scale" to OnnxTensor.createTensor(env, FloatBuffer.wrap(floatArrayOf(1f / rate)), longArrayOf(1)),
        )
        try {
            model.run(inputs).use { out ->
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
        model.close()
        frontend.close()
    }

    companion object {
        const val SAMPLE_RATE = 16000

        /** 需要的檔案（Dart 端負責下載，檔名要一致）。 */
        val FILES = listOf(
            "model.onnx", "g2pw.onnx", "bert_vocab.txt", "g2pw_meta.json",
            "char_bopomofo_dict.json", "cmudict.json",
        )

        fun ready(dir: File) = FILES.all { File(dir, it).isFile }
    }
}
