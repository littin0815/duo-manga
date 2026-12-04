package io.github.kyosee.venera

import ai.onnxruntime.OnnxJavaType
import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import ai.onnxruntime.TensorInfo
import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer
import java.nio.IntBuffer
import java.nio.LongBuffer

/**
 * Kokoro v1.1-zh（中國口音，100 個男女聲，Apache-2.0）。模型用 sherpa-onnx 轉好的完整版：
 * https://huggingface.co/csukuangfj/kokoro-multi-lang-v1_1
 *
 * 它的音標也是注音，只是韻母合併成一個符號（ㄧㄢ→言、ㄨㄛ→我…），後面接聲調數字。
 * 所以沿用 PrimeTTS 的前處理（數字唸法、g2pW 挑破音字），再換成 Kokoro 的符號：
 *  - 詞典（lexicon-zh.txt）裡有的詞直接用（大陸讀音，連變調都做好了）
 *  - 破音字照 g2pW；其他字照詞典的單字讀音
 *  - 再補上「一」「不」變調和三聲連讀
 * 英文查 lexicon-us-en.txt（IPA），沒有的字逐字母唸。
 */
class KokoroTts(private val dir: File, private val frontend: PrimeFrontend, private val env: OrtEnvironment) {
    private val tokens = HashMap<String, Long>()
    private val zh = HashMap<String, List<String>>()
    private var maxWord = 1
    private val en: Map<String, List<String>> by lazy { readLexicon(File(dir, "lexicon-us-en.txt")) }
    private val session: OrtSession
    private val voices = RandomAccessFile(File(dir, VOICES), "r")
    private val numVoices = (voices.length() / (MAX_LEN * STYLE_DIM * 4L)).toInt()

    private var tokensName = "tokens"
    private var styleName = "style"
    private var speedName = "speed"
    private var speedInt = false

    init {
        File(dir, "kokoro_tokens.txt").forEachLine { line ->
            val l = line.trimEnd('\r')
            val k = l.lastIndexOf(' ')
            if (k > 0) l.substring(k + 1).toLongOrNull()?.let { tokens[l.substring(0, k)] = it }
        }
        zh.putAll(readLexicon(File(dir, "lexicon-zh.txt")))
        maxWord = minOf(8, zh.keys.maxOfOrNull { it.length } ?: 1)
        session = env.createSession(
            File(dir, MODEL).absolutePath,
            OrtSession.SessionOptions().apply { setIntraOpNumThreads(4) },
        )
        // 輸入名稱照型別認：整數序列是音標、二維浮點是聲音風格、剩下的是語速
        for ((name, node) in session.inputInfo) {
            val t = node.info as? TensorInfo ?: continue
            when {
                t.type == OnnxJavaType.INT64 && t.shape.size == 2 -> tokensName = name
                t.type == OnnxJavaType.FLOAT && t.shape.size == 2 -> styleName = name
                t.type == OnnxJavaType.FLOAT -> speedName = name
                t.type == OnnxJavaType.INT32 -> {
                    speedName = name; speedInt = true
                }
            }
        }
    }

    fun close() {
        session.close()
        voices.close()
    }

    /** 合成一句；[sid] 是 Kokoro 的說話人編號。 */
    fun synth(text: String, rate: Float, sid: Int): FloatArray {
        val ids = toIds(text)
        if (ids.isEmpty()) return FloatArray(0)
        // 模型一次最多五百多個音標：太長就在標點或空白處切開分段合成
        val parts = ArrayList<FloatArray>()
        var from = 0
        while (from < ids.size) {
            var to = minOf(ids.size, from + LIMIT)
            if (to < ids.size) {
                val cut = (to - 1 downTo from + LIMIT / 2).firstOrNull { ids[it] in breakIds }
                if (cut != null) to = cut + 1
            }
            parts.add(run(ids.subList(from, to), rate, sid))
            from = to
        }
        if (parts.size == 1) return parts[0]
        val out = FloatArray(parts.sumOf { it.size })
        var p = 0
        for (a in parts) {
            a.copyInto(out, p); p += a.size
        }
        return out
    }

    private val breakIds by lazy { listOf(",", ".", "!", "?", ";", ":", " ").mapNotNull { tokens[it] }.toSet() }

    private fun run(ids: List<Long>, rate: Float, sid: Int): FloatArray {
        val padded = LongArray(ids.size + 2)
        for (k in ids.indices) padded[k + 1] = ids[k]
        val style = styleFor(sid.coerceIn(0, numVoices - 1), ids.size)
        val inputs = mapOf(
            tokensName to OnnxTensor.createTensor(env, LongBuffer.wrap(padded), longArrayOf(1, padded.size.toLong())),
            styleName to OnnxTensor.createTensor(env, FloatBuffer.wrap(style), longArrayOf(1, STYLE_DIM.toLong())),
            speedName to if (speedInt) {
                OnnxTensor.createTensor(env, IntBuffer.wrap(intArrayOf(maxOf(1, rate.toInt()))), longArrayOf(1))
            } else {
                OnnxTensor.createTensor(env, FloatBuffer.wrap(floatArrayOf(rate)), longArrayOf(1))
            },
        )
        try {
            session.run(inputs).use { out ->
                val buf = (out[0] as OnnxTensor).floatBuffer
                val a = FloatArray(buf.remaining())
                buf.get(a)
                return a
            }
        } finally {
            inputs.values.forEach { it.close() }
        }
    }

    /** voices.bin 是 [說話人][句長 0..509][256] 的 float32；照這句的長度取一列。 */
    private fun styleFor(sid: Int, len: Int): FloatArray {
        val row = len.coerceIn(0, MAX_LEN - 1)
        val bytes = ByteArray(STYLE_DIM * 4)
        synchronized(voices) {
            voices.seek(((sid.toLong() * MAX_LEN + row) * STYLE_DIM) * 4)
            voices.readFully(bytes)
        }
        val out = FloatArray(STYLE_DIM)
        ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN).asFloatBuffer().get(out)
        return out
    }

    // ---------------- 文字 → Kokoro 音標 ----------------

    /** 一個中文音節：在輸出裡聲調符號的位置，和它是不是詞典整詞給的（整詞的變調不要再動）。 */
    private class Syl(val ch: String, val toneAt: Int, val fixed: Boolean)

    private fun toIds(text: String): List<Long> {
        val (cps, bopo) = frontend.bopomofo(text, env)
        val out = ArrayList<String>()
        // 每段連續中文的音節（中間遇到標點、英文就斷開，變調不跨過去）
        val runs = ArrayList<ArrayList<Syl>>()
        var current = ArrayList<Syl>()
        fun endRun() {
            if (current.isNotEmpty()) runs.add(current)
            current = ArrayList()
        }
        fun addSyllable(ch: String, syms: List<String>, fixed: Boolean) {
            out.addAll(syms)
            current.add(Syl(ch, out.size - 1, fixed))
        }

        var i = 0
        while (i < cps.size) {
            val c = cps[i]
            if (isZh(c)) {
                // 詞典裡最長的詞
                var run = 0
                while (run < maxWord && i + run < cps.size && isZh(cps[i + run])) run++
                var matched = false
                for (len in run downTo 2) {
                    val word = cps.subList(i, i + len).joinToString("")
                    val syms = zh[word] ?: continue
                    // 一個字一個音節：照聲調數字切開記下來
                    var start = 0
                    var k = 0
                    for ((j, s) in syms.withIndex()) {
                        if (s.length == 1 && s[0] in '1'..'5') {
                            addSyllable(cps[i + minOf(k, len - 1)], syms.subList(start, j + 1), true)
                            start = j + 1; k++
                        }
                    }
                    if (start < syms.size) out.addAll(syms.subList(start, syms.size))
                    i += len
                    matched = true
                    break
                }
                if (matched) continue
                val syms = (if (!frontend.isPolyphonic(c)) zh[c] else null)
                    ?: bopo[i]?.let { convert(it) }
                    ?: zh[c]
                if (syms != null && syms.isNotEmpty()) addSyllable(c, syms, false)
                i++
            } else if (isLetter(c)) {
                endRun()
                var j = i
                while (j < cps.size && (isLetter(cps[j]) || cps[j] == "'")) j++
                val word = cps.subList(i, j).joinToString("")
                val syms = en[word.lowercase()] ?: word.lowercase().flatMap { en[it.toString()] ?: emptyList() }
                if (out.isNotEmpty() && out.last() != " ") out.add(" ")
                out.addAll(syms)
                out.add(" ")
                i = j
            } else {
                endRun()
                val p = PUNCT[c]
                if (p != null) {
                    if (out.lastOrNull() == " ") out.removeAt(out.size - 1)
                    out.add(p)
                } else if (c.isBlank() && out.isNotEmpty() && out.last() != " ") {
                    out.add(" ")
                }
                i++
            }
        }
        endRun()
        for (r in runs) sandhi(r, out)
        while (out.lastOrNull() == " ") out.removeAt(out.size - 1)
        // 只剩停頓、符號就當沒東西可唸
        if (out.all { it == " " || it in PUNCT.values }) return emptyList()
        return out.mapNotNull { tokens[it] }
    }

    /** 「一」「不」變調、三聲連讀（詞典整詞給的音節不動）。 */
    private fun sandhi(run: List<Syl>, out: MutableList<String>) {
        fun tone(k: Int) = out[run[k].toneAt]
        for (k in run.indices) {
            val s = run[k]
            if (s.fixed || k + 1 >= run.size) continue
            val next = tone(k + 1)
            when (s.ch) {
                "一" -> {
                    // 數字裡的一（十一、第一、一百一）不變
                    val prev = if (k > 0) run[k - 1].ch else ""
                    if (prev.isNotEmpty() && prev in NUMERIC) continue
                    if (run[k + 1].ch in NUMERIC) continue
                    out[s.toneAt] = if (next == "4" || next == "5") "2" else "4"
                }
                "不" -> if (next == "4") out[s.toneAt] = "2"
            }
        }
        for (k in 0 until run.size - 1) {
            if (run[k].fixed && run[k + 1].fixed) continue
            if (tone(k) == "3" && tone(k + 1) == "3") out[run[k].toneAt] = "2"
        }
    }

    /** g2pW 的注音（ㄓㄨㄥ1）→ Kokoro 的符號（ㄓ 中 1）。 */
    private fun convert(b: String): List<String>? {
        var s = b
        var tone = "5"
        if (s.isNotEmpty() && s.last().isDigit()) {
            tone = s.last().toString(); s = s.dropLast(1)
        }
        if (s.isEmpty()) return null
        val initial = s[0].takeIf { it in INITIALS }?.toString()
        val fin = if (initial != null) s.substring(1) else s
        val out = ArrayList<String>()
        if (initial != null) out.add(initial)
        when {
            fin.isEmpty() -> when (initial) {
                "ㄓ", "ㄔ", "ㄕ", "ㄖ" -> out.add("十")
                "ㄗ", "ㄘ", "ㄙ" -> out.add("ㄭ")
            }
            fin == "ㄨㄥ" && initial == null -> out.add("瓮")
            FINALS.containsKey(fin) -> out.add(FINALS.getValue(fin))
            else -> fin.forEach { out.add(it.toString()) }
        }
        out.add(tone)
        return out
    }

    companion object {
        const val SAMPLE_RATE = 24000
        /** 完整版（fp32）模型；int8 壓縮版有明顯的沙沙聲、金屬感，不用。 */
        const val MODEL = "kokoro.onnx"
        const val VOICES = "kokoro_voices.bin"
        private const val MAX_LEN = 510
        private const val STYLE_DIM = 256
        private const val LIMIT = 500

        /** 需要的檔案（另外還要 PrimeTTS 共用的 g2pW 那幾個）。 */
        val FILES = listOf(MODEL, VOICES, "kokoro_tokens.txt", "lexicon-zh.txt", "lexicon-us-en.txt")

        private const val INITIALS = "ㄅㄆㄇㄈㄉㄊㄋㄌㄍㄎㄏㄐㄑㄒㄓㄔㄕㄖㄗㄘㄙ"
        private const val NUMERIC = "零一二三四五六七八九十百千萬万億亿第兩两"

        private val FINALS = mapOf(
            "ㄧㄚ" to "压", "ㄧㄢ" to "言", "ㄧㄤ" to "阳", "ㄧㄠ" to "要", "ㄧㄣ" to "阴",
            "ㄧㄥ" to "应", "ㄩㄥ" to "用", "ㄧㄡ" to "又", "ㄨㄥ" to "中", "ㄨㄚ" to "穵",
            "ㄨㄞ" to "外", "ㄨㄢ" to "万", "ㄨㄤ" to "王", "ㄨㄟ" to "为", "ㄨㄣ" to "文",
            "ㄨㄛ" to "我", "ㄩㄝ" to "月", "ㄩㄢ" to "元", "ㄩㄣ" to "云", "ㄧㄝ" to "ㄝ",
            "ㄧㄛ" to "ㄛ",
        )

        private val PUNCT = mapOf(
            "，" to ",", "," to ",", "、" to ",", "。" to ".", "." to ".", "！" to "!", "!" to "!",
            "？" to "?", "?" to "?", "；" to ";", ";" to ";", "：" to ":", ":" to ":",
            "…" to "…", "—" to "—", "-" to ",",
        )

        private fun isZh(c: String) = c.length == 1 && c[0] in '一'..'鿿'
        private fun isLetter(c: String) = c.length == 1 && c[0].let { it in 'A'..'Z' || it in 'a'..'z' }

        private fun readLexicon(f: File): Map<String, List<String>> {
            val map = HashMap<String, List<String>>()
            f.forEachLine { line ->
                val parts = line.trimEnd('\r').split(' ')
                if (parts.size >= 2 && parts[0].isNotEmpty() && !map.containsKey(parts[0])) {
                    map[parts[0]] = parts.subList(1, parts.size).filter { it.isNotEmpty() }
                }
            }
            return map
        }

        fun ready(dir: File) = FILES.all { File(dir, it).isFile }
    }
}
