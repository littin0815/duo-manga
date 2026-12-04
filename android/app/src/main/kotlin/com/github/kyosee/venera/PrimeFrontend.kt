package io.github.kyosee.venera

import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import android.util.JsonReader
import java.io.File
import java.nio.FloatBuffer
import java.nio.LongBuffer

/**
 * PrimeTTS（台灣華語＋英文）的前處理：文字 → 注音／英文音素 → 模型要的 id。
 *
 * 照 PrimeTTS 官方的 frontend_bopomofo.py、text_norm.py 和它網頁試聽版（JS）的做法移植，
 * 輸入必須跟模型訓練時一模一樣才唸得對：
 *  1. 數字、日期、價錢、百分比、時間……先改寫成唸法（[normalize]）
 *  2. 中文字用 g2pW（BERT 小模型，挑破音字的台灣讀音）轉注音
 *  3. 英文字查 CMU 發音字典
 *  4. 注音拆成一個個符號＋聲調，英文音素＋重音，加上語言 id
 */
class PrimeFrontend(dir: File, env: OrtEnvironment) {
    private val vocab = HashMap<String, Int>()
    private val labels: List<String>
    private val polyIndex = HashMap<String, Int>()
    private val char2phonemes = HashMap<String, IntArray>()
    private val monophonic = HashMap<String, String>()
    private val charDict = HashMap<String, String>()
    private val cmu = HashMap<String, Array<String>>()
    private val g2pw: OrtSession

    init {
        File(dir, "bert_vocab.txt").readLines().forEachIndexed { i, l ->
            vocab[l.trimEnd('\r')] = i
        }
        val ls = ArrayList<String>()
        JsonReader(File(dir, "g2pw_meta.json").bufferedReader()).use { r ->
            r.beginObject()
            while (r.hasNext()) {
                when (r.nextName()) {
                    "labels" -> {
                        r.beginArray(); while (r.hasNext()) ls.add(r.nextString()); r.endArray()
                    }
                    "chars" -> {
                        var i = 0
                        r.beginArray(); while (r.hasNext()) polyIndex[r.nextString()] = i++; r.endArray()
                    }
                    "char2phonemes" -> {
                        r.beginObject()
                        while (r.hasNext()) {
                            val c = r.nextName()
                            val list = ArrayList<Int>()
                            r.beginArray(); while (r.hasNext()) list.add(r.nextInt()); r.endArray()
                            char2phonemes[c] = list.toIntArray()
                        }
                        r.endObject()
                    }
                    "monophonic" -> {
                        r.beginObject()
                        while (r.hasNext()) monophonic[r.nextName()] = r.nextString()
                        r.endObject()
                    }
                    else -> r.skipValue()
                }
            }
            r.endObject()
        }
        labels = ls
        JsonReader(File(dir, "char_bopomofo_dict.json").bufferedReader()).use { r ->
            r.beginObject()
            while (r.hasNext()) {
                val c = r.nextName()
                r.beginArray()
                var first: String? = null
                while (r.hasNext()) {
                    val s = r.nextString()
                    if (first == null) first = s
                }
                r.endArray()
                if (first != null) charDict[c] = first
            }
            r.endObject()
        }
        JsonReader(File(dir, "cmudict.json").bufferedReader()).use { r ->
            r.beginObject()
            while (r.hasNext()) {
                val w = r.nextName()
                val list = ArrayList<String>()
                r.beginArray(); while (r.hasNext()) list.add(r.nextString()); r.endArray()
                cmu[w] = list.toTypedArray()
            }
            r.endObject()
        }
        g2pw = env.createSession(File(dir, "g2pw.onnx").absolutePath, OrtSession.SessionOptions().apply {
            setIntraOpNumThreads(2)
        })
    }

    fun close() = g2pw.close()

    /** 正規化後的每個字，和 g2pW 給的注音（例如 ㄓㄨㄥ1；不是中文字是 null）。給 Kokoro 用。 */
    fun bopomofo(text: String, env: OrtEnvironment): Pair<List<String>, Array<String?>> {
        val cps = codePoints(normalize(text))
        return cps to predict(cps, env)
    }

    /** 破音字（要看上下文才知道唸法，交給 g2pW）。 */
    fun isPolyphonic(c: String) = polyIndex.containsKey(c)

    class Ids(val phones: LongArray, val tones: LongArray, val langs: LongArray)

    /** 文字 → 模型輸入（已經在每個音素之間插入 0，也就是訓練時的 add_blank）。 */
    fun toIds(text: String, env: OrtEnvironment): Ids {
        val norm = normalize(text)
        val cps = codePoints(norm)
        val bopo = predict(cps, env)
        val phones = ArrayList<String>()
        val tones = ArrayList<Int>()
        val langs = ArrayList<Int>()
        var i = 0
        while (i < cps.size) {
            val b = bopo[i]
            val ch = cps[i]
            if (b != null) {
                var syl = b
                var tone = 0
                if (syl.isNotEmpty() && syl.last().isDigit()) {
                    tone = syl.last() - '0'; syl = syl.dropLast(1)
                }
                val units = syl.map { it.toString() }.filter { SYM2ID.containsKey(it) }.toMutableList()
                // 只有聲母的音節（是、十、日、司…）補上韻母符號ㄭ，不然會唸成短短的擦音
                if (units.size == 1 && units[0] in "ㄓㄔㄕㄖㄗㄘㄙ") units.add("ㄭ")
                for (u in units) {
                    phones.add(u); tones.add(minOf(tone, 5)); langs.add(ZH)
                }
                i++
            } else if (isLetter(ch)) {
                var j = i
                while (j < cps.size && (isLetter(cps[j]) || cps[j] == "'")) j++
                val word = cps.subList(i, j).joinToString("")
                for (raw in english(word)) {
                    var p = raw.trim()
                    if (p.isEmpty()) continue
                    var stress = 0
                    if (p.last().isDigit()) {
                        stress = p.last() - '0'; p = p.dropLast(1)
                    }
                    if (SYM2ID.containsKey(p)) {
                        phones.add(p); tones.add(stress); langs.add(EN)
                    }
                }
                phones.add("SP"); tones.add(0); langs.add(EN)
                i = j
            } else {
                if (ch in PUNCT) {
                    phones.add(ch); tones.add(0); langs.add(ZH)
                } else if (ch.isBlank() && phones.isNotEmpty() && phones.last() != "SP") {
                    phones.add("SP"); tones.add(0); langs.add(ZH)
                }
                i++
            }
        }
        fun blank(v: List<Int>): LongArray {
            val out = LongArray(2 * v.size + 1)
            for (k in v.indices) out[2 * k + 1] = v[k].toLong()
            return out
        }
        // 只剩停頓（例如整句都是引號、符號）就當作沒東西可唸
        if (phones.all { it == "SP" || it in PUNCT }) return Ids(LongArray(0), LongArray(0), LongArray(0))
        return Ids(
            blank(phones.map { SYM2ID[it] ?: SYM2ID.getValue("UNK") }),
            blank(tones),
            blank(langs),
        )
    }

    // ---------------- g2pW：中文字 → 注音（含聲調數字，例如 ㄓㄨㄢ3） ----------------

    private fun predict(cps: List<String>, env: OrtEnvironment): Array<String?> {
        val result = arrayOfNulls<String>(cps.size)
        val queries = ArrayList<Int>()
        for (k in cps.indices) {
            val c = cps[k]
            if (polyIndex.containsKey(c)) queries.add(k)
            else result[k] = monophonic[c] ?: charDict[c]
        }
        if (queries.isEmpty()) return result
        val lower = cps.map { it.lowercase() }
        class Q(val ids: IntArray, val mask: IntArray, val charId: Int, val pos: Int, val k: Int)
        val qs = queries.map { k ->
            val s = maxOf(0, k - WINDOW / 2)
            val e = minOf(cps.size, k + WINDOW / 2)
            val z = lower.subList(s, e)
            val c = k - s
            val (tokens, text2token) = tokenize(z)
            val ids = (listOf("[CLS]") + tokens + listOf("[SEP]"))
                .map { vocab[it] ?: vocab.getValue("[UNK]") }.toIntArray()
            val h = z[c]
            Q(ids, char2phonemes[h] ?: IntArray(0), polyIndex[h] ?: 0, (text2token[c] ?: 0) + 1, k)
        }
        val n = qs.size
        val len = qs.maxOf { it.ids.size }
        val nl = labels.size
        val inputIds = LongArray(n * len)
        val attention = LongArray(n * len)
        val mask = FloatArray(n * nl)
        val charIds = LongArray(n)
        val posIds = LongArray(n)
        qs.forEachIndexed { qi, q ->
            for (t in q.ids.indices) {
                inputIds[qi * len + t] = q.ids[t].toLong(); attention[qi * len + t] = 1
            }
            for (m in q.mask) mask[qi * nl + m] = 1f
            charIds[qi] = q.charId.toLong(); posIds[qi] = q.pos.toLong()
        }
        val shape = longArrayOf(n.toLong(), len.toLong())
        val tensors = mapOf(
            "input_ids" to OnnxTensor.createTensor(env, LongBuffer.wrap(inputIds), shape),
            "token_type_ids" to OnnxTensor.createTensor(env, LongBuffer.wrap(LongArray(n * len)), shape),
            "attention_mask" to OnnxTensor.createTensor(env, LongBuffer.wrap(attention), shape),
            "phoneme_mask" to OnnxTensor.createTensor(env, FloatBuffer.wrap(mask), longArrayOf(n.toLong(), nl.toLong())),
            "char_ids" to OnnxTensor.createTensor(env, LongBuffer.wrap(charIds), longArrayOf(n.toLong())),
            "position_ids" to OnnxTensor.createTensor(env, LongBuffer.wrap(posIds), longArrayOf(n.toLong())),
        )
        try {
            g2pw.run(tensors).use { out ->
                val buf = (out[0] as OnnxTensor).floatBuffer
                for (qi in 0 until n) {
                    var best = 0
                    var bestV = Float.NEGATIVE_INFINITY
                    for (l in 0 until nl) {
                        val v = buf.get(qi * nl + l)
                        if (v > bestV) {
                            bestV = v; best = l
                        }
                    }
                    result[qs[qi].k] = labels[best]
                }
            }
        } finally {
            tensors.values.forEach { it.close() }
        }
        return result
    }

    /** BERT 斷詞：英數連在一起當一個字再切 wordpiece，其他每個字自己一個；回傳每個字對到第幾個 token。 */
    private fun tokenize(chars: List<String>): Pair<List<String>, Array<Int?>> {
        val words = ArrayList<String>()
        val text2word = ArrayList<Int?>()
        val word2text = ArrayList<IntArray>()
        var i = 0
        while (i < chars.size) {
            val c = chars[i]
            if (c == " ") {
                text2word.add(null); i++
            } else if (isAlnum(c)) {
                var j = i
                while (j < chars.size && isAlnum(chars[j])) j++
                val d = text2word.size
                word2text.add(intArrayOf(d, d + (j - i)))
                repeat(j - i) { text2word.add(words.size) }
                words.add(chars.subList(i, j).joinToString(""))
                i = j
            } else {
                val l = text2word.size
                word2text.add(intArrayOf(l, l + 1))
                text2word.add(words.size)
                words.add(c)
                i++
            }
        }
        val tokens = ArrayList<String>()
        val spans = ArrayList<IntArray>()
        for (u in words.indices) {
            val (l, d) = word2text[u].let { it[0] to it[1] }
            val pieces = wordpiece(words[u])
            if (pieces.isEmpty() || (pieces.size == 1 && pieces[0] == "[UNK]")) {
                spans.add(intArrayOf(l, d)); tokens.add("[UNK]")
            } else {
                var g = l
                for (y in pieces) {
                    val n = y.removePrefix("##").length
                    spans.add(intArrayOf(g, g + n)); g += n; tokens.add(y)
                }
            }
        }
        val map = text2word.toTypedArray()
        spans.forEachIndexed { t, sp ->
            for (h in sp[0] until sp[1]) if (h < map.size) map[h] = t
        }
        return tokens to map
    }

    private fun wordpiece(word: String): List<String> {
        if (word.length > 200) return listOf("[UNK]")
        val out = ArrayList<String>()
        var r = 0
        while (r < word.length) {
            var i = word.length
            var found: String? = null
            while (r < i) {
                var s = word.substring(r, i)
                if (r > 0) s = "##$s"
                if (vocab.containsKey(s)) {
                    found = s; break
                }
                i--
            }
            if (found == null) return listOf("[UNK]")
            out.add(found)
            r = i
        }
        return out
    }

    // ---------------- 英文：CMU 字典；縮寫一個字母一個字母唸 ----------------

    private fun english(word: String): List<String> {
        if (word.length == 1 && LETTERS.containsKey(word)) return LETTERS.getValue(word).split(" ")
        if (word == word.uppercase() && word.length in 2..6 && word.all { LETTERS.containsKey(it.toString()) }) {
            return word.flatMap { LETTERS.getValue(it.toString()).split(" ") }
        }
        val up = word.uppercase()
        cmu[up]?.let { return it.toList() }
        cmu[up.replace("'", "")]?.let { return it.toList() }
        // 字典沒有的字：逐字母唸（官方網頁版另外有個小模型猜發音，這裡先不做）
        return up.filter { LETTERS.containsKey(it.toString()) }
            .flatMap { LETTERS.getValue(it.toString()).split(" ") }
    }

    companion object {
        private const val WINDOW = 32
        private const val ZH = 0
        private const val EN = 1

        private val ZHUYIN = (0x3105..0x3129).map { String(Character.toChars(it)) }
        private val ARPABET = listOf(
            "AA", "AE", "AH", "AO", "AW", "AY", "B", "CH", "D", "DH", "EH", "ER", "EY", "F", "G", "HH",
            "IH", "IY", "JH", "K", "L", "M", "N", "NG", "OW", "OY", "P", "R", "S", "SH", "T", "TH",
            "UH", "UW", "V", "W", "Y", "Z", "ZH",
        )
        private val PUNCT = listOf(",", ".", "?", "!", "…", "-", "'")
        private val SYMBOLS = listOf("_blank", "_pad", "UNK", "SP") + ZHUYIN + ARPABET + PUNCT + listOf("ㄭ")
        private val SYM2ID = SYMBOLS.withIndex().associate { it.value to it.index }

        private val LETTERS = mapOf(
            "A" to "EY", "B" to "B IY", "C" to "S IY", "D" to "D IY", "E" to "IY", "F" to "EH F",
            "G" to "JH IY", "H" to "EY CH", "I" to "AY", "J" to "JH EY", "K" to "K EY", "L" to "EH L",
            "M" to "EH M", "N" to "EH N", "O" to "OW", "P" to "P IY", "Q" to "K Y UW", "R" to "AA R",
            "S" to "EH S", "T" to "T IY", "U" to "Y UW", "V" to "V IY", "W" to "D AH B AH L Y UW",
            "X" to "EH K S", "Y" to "W AY", "Z" to "Z IY",
        )

        private fun isLetter(c: String) = c.length == 1 && c[0].let { it in 'A'..'Z' || it in 'a'..'z' }
        private fun isAlnum(c: String) = c.length == 1 && c[0].let { it in 'A'..'Z' || it in 'a'..'z' || it in '0'..'9' }

        fun codePoints(s: String): List<String> {
            val out = ArrayList<String>(s.length)
            var i = 0
            while (i < s.length) {
                val cp = s.codePointAt(i)
                out.add(String(Character.toChars(cp)))
                i += Character.charCount(cp)
            }
            return out
        }

        // ---------------- 文字正規化（text_norm.py） ----------------

        private val ZH_D = "零一二三四五六七八九"
        private val EN_D = listOf("zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine")
        private const val ADDR = "號樓段巷弄室坪"

        private fun isZh(c: Char) = c in '一'..'鿿'
        private fun isAsciiLetter(c: Char) = c in 'A'..'Z' || c in 'a'..'z'

        /** 數字前後最近的字是英文就用英文唸，是中文就用中文唸。 */
        private fun enCtx(text: String, s: Int, e: Int): Boolean {
            val l = (s - 1 downTo 0).map { text[it] }.firstOrNull { isZh(it) || isAsciiLetter(it) }
            val r = (e until text.length).map { text[it] }.firstOrNull { isZh(it) || isAsciiLetter(it) }
            for (c in listOf(l, r)) {
                if (c == null) continue
                if (isAsciiLetter(c)) return true
                if (isZh(c)) return false
            }
            return false
        }

        private fun dd(d: String, en: Boolean) =
            if (en) d.map { EN_D[it - '0'] }.joinToString(" ") else d.map { ZH_D[it - '0'] }.joinToString("")

        private fun section(n: Int): String {
            val ds = intArrayOf(n / 1000, n / 100 % 10, n / 10 % 10, n % 10)
            val units = arrayOf("千", "百", "十", "")
            val sb = StringBuilder()
            var zero = false
            var started = false
            for (i in 0..3) {
                val d = ds[i]
                if (d == 0) {
                    if (started) zero = true
                } else {
                    if (zero) sb.append('零')
                    zero = false
                    sb.append(ZH_D[d]).append(units[i])
                    started = true
                }
            }
            return sb.toString()
        }

        /** 整數 → 國字（一百二十三、十萬、一千零一）。 */
        fun cardZh(d: String): String {
            val n = d.trimStart('0').ifEmpty { "0" }
            if (n.length > 16) return dd(d, false)
            var v = n.toLong()
            if (v == 0L) return "零"
            val groups = ArrayList<Int>()
            while (v > 0) {
                groups.add((v % 10000).toInt()); v /= 10000
            }
            val units = arrayOf("", "萬", "億", "兆")
            val sb = StringBuilder()
            var needZero = false
            for (idx in groups.indices.reversed()) {
                val g = groups[idx]
                if (g == 0) {
                    if (sb.isNotEmpty()) needZero = true
                    continue
                }
                if (sb.isNotEmpty() && (needZero || g < 1000)) sb.append('零')
                sb.append(section(g)).append(units[idx])
                needZero = false
            }
            var s = sb.toString()
            if (s.startsWith("一十")) s = s.substring(1)
            return s
        }

        private val ONES = listOf(
            "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
            "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen",
        )
        private val TENS = listOf("", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety")

        private fun cardEnL(n: Long): String = when {
            n < 20 -> ONES[n.toInt()]
            n < 100 -> TENS[(n / 10).toInt()] + if (n % 10 != 0L) " " + ONES[(n % 10).toInt()] else ""
            n < 1000 -> ONES[(n / 100).toInt()] + " hundred" + if (n % 100 != 0L) " " + cardEnL(n % 100) else ""
            n < 1_000_000 -> cardEnL(n / 1000) + " thousand" + if (n % 1000 != 0L) " " + cardEnL(n % 1000) else ""
            n < 1_000_000_000 -> cardEnL(n / 1_000_000) + " million" + if (n % 1_000_000 != 0L) " " + cardEnL(n % 1_000_000) else ""
            else -> cardEnL(n / 1_000_000_000) + " billion" + if (n % 1_000_000_000 != 0L) " " + cardEnL(n % 1_000_000_000) else ""
        }

        fun cardEn(d: String): String {
            val n = d.trimStart('0').ifEmpty { "0" }
            return if (n.length > 12) dd(d, true) else cardEnL(n.toLong())
        }

        private fun ordEn(d: String): String {
            val words = cardEn(d).split(" ").toMutableList()
            val last = words.last()
            words[words.size - 1] = when (last) {
                "one" -> "first"; "two" -> "second"; "three" -> "third"; "five" -> "fifth"
                "eight" -> "eighth"; "nine" -> "ninth"; "twelve" -> "twelfth"
                else -> if (last.endsWith("y")) last.dropLast(1) + "ieth" else last + "th"
            }
            return words.joinToString(" ")
        }

        private fun yearEn(ys: String): String {
            val y = ys.toInt()
            if (y in 2000..2009) return "two thousand" + if (y == 2000) "" else " " + cardEn((y % 100).toString())
            if (y in 1000..2099) {
                val lo = y % 100
                val tail = if (lo in 1..9) "oh " + cardEn(lo.toString()) else if (lo != 0) cardEn(lo.toString()) else "hundred"
                return cardEn((y / 100).toString()) + " " + tail
            }
            return cardEn(ys)
        }

        private fun sub(text: String, re: Regex, f: (MatchResult, String) -> String): String =
            re.replace(text) { m -> f(m, text) }

        private const val NB = "(?<![A-Za-z0-9_])"
        private const val NA = "(?![A-Za-z0-9_])"

        /** 數字、日期、價錢、電話、百分比……改寫成唸法；全形英數先轉半形。 */
        fun normalize(input: String): String {
            if (input.isEmpty()) return input
            val sb = StringBuilder(input.length)
            for (c in input) {
                sb.append(if (c in '！'..'～') (c - 0xFEE0) else if (c == '　') ' ' else c)
            }
            var text = sb.toString()
                .replace('、', ',').replace('；', ',').replace(';', ',')
                .replace('—', ',').replace('～', ',')

            // 1) Email
            text = sub(text, Regex("[A-Za-z0-9._%+\\-]+@[A-Za-z0-9.\\-]+\\.[A-Za-z]{2,}")) { m, _ ->
                var s = m.value.replace("@", " at ").replace(".", " dot ")
                s = Regex("\\d").replace(s) { " " + EN_D[it.value[0] - '0'] + " " }
                " " + s.trim().replace(Regex("\\s+"), " ") + " "
            }
            // 1.5) 時間 9:30
            text = sub(text, Regex("$NB(\\d{1,2}):(\\d{2})(?::\\d{2})?\\s*([AaPp]\\.?[Mm]\\.?)?$NA")) { m, t ->
                val h = m.groupValues[1].toInt()
                val mm = m.groupValues[2]
                val ap = m.groupValues[3]
                val mi = mm.toInt()
                if (enCtx(t, m.range.first, m.range.last + 1)) {
                    val hh = cardEn(h.toString())
                    var s = if (mi == 0) "$hh o'clock" else if (mi < 10) "$hh oh ${cardEn(mm)}" else "$hh ${cardEn(mm)}"
                    if (ap.isNotEmpty()) s += if (ap.lowercase().contains('a')) " a m" else " p m"
                    " $s "
                } else {
                    val pre = if (ap.isEmpty()) "" else if (ap.lowercase().contains('a')) "上午" else "下午"
                    " $pre${cardZh(h.toString())}點" + (if (mi == 0) "整" else if (mi == 30) "半" else cardZh(mm) + "分") + " "
                }
            }
            // 2) 日期 2024年3月15日
            text = sub(text, Regex("(\\d{4})\\s*年\\s*(?:(\\d{1,2})\\s*月)?\\s*(?:(\\d{1,2})\\s*[日號])?")) { m, _ ->
                var s = dd(m.groupValues[1], false) + "年"
                if (m.groupValues[2].isNotEmpty()) s += cardZh(m.groupValues[2]) + "月"
                if (m.groupValues[3].isNotEmpty()) s += cardZh(m.groupValues[3]) + "日"
                s
            }
            text = sub(
                text,
                Regex("${NB}(January|February|March|April|May|June|July|August|September|October|November|December)\\s+(\\d{1,2})(?:st|nd|rd|th)?(?:,?\\s*(\\d{4}))?$NA"),
            ) { m, _ ->
                var s = "${m.groupValues[1]} ${ordEn(m.groupValues[2])}"
                if (m.groupValues[3].isNotEmpty()) s += " " + yearEn(m.groupValues[3])
                s
            }
            // 3) 溫度
            text = sub(text, Regex("(?:攝氏)?\\s*([-－]?)(\\d+)\\s*(?:°\\s*[Cc]|度[Cc]?|℃)")) { m, t ->
                val neg = m.groupValues[1].isNotEmpty()
                val n = m.groupValues[2]
                if (enCtx(t, m.range.first, m.range.last + 1)) " ${if (neg) "minus " else ""}${cardEn(n)} degrees Celsius "
                else " 攝氏${if (neg) "零下" else ""}${cardZh(n)}度 "
            }
            // 4) 百分比
            text = sub(text, Regex("(\\d+)\\s*[%％]")) { m, t ->
                val n = m.groupValues[1]
                if (enCtx(t, m.range.first, m.range.last + 1)) " ${cardEn(n)} percent " else " 百分之${cardZh(n)} "
            }
            // 5) 價錢
            text = sub(text, Regex("(?:NT\\$|US\\$|USD|\\$)\\s*([\\d,]+)(?:\\.(\\d{2}))?")) { m, t ->
                val cur = m.value
                val whole = m.groupValues[1].replace(",", "")
                val cents = m.groupValues[2]
                val en = enCtx(t, m.range.first, m.range.last + 1) || "USD" in cur || "US$" in cur
                if (whole.isEmpty()) return@sub cur
                if (en) {
                    var s = cardEn(whole) + " dollar" + (if (whole == "1") "" else "s")
                    if (cents.isNotEmpty()) s += " and " + cardEn(cents) + " cent" + (if (cents == "01") "" else "s")
                    " $s "
                } else {
                    var s = cardZh(whole) + "元"
                    if (cents.isNotEmpty()) s += cardZh(cents) + "分"
                    " $s "
                }
            }
            text = sub(text, Regex("([\\d,]*\\d)\\s*(元|塊錢|塊|台幣|新台幣)")) { m, _ ->
                " " + cardZh(m.groupValues[1].replace(",", "")) + m.groupValues[2] + " "
            }
            // 6) 電話、分機：一個數字一個數字唸
            text = sub(text, Regex("\\(?\\d{2,4}\\)?(?:[-\\s]\\d{2,4}){1,4}")) { m, t ->
                val en = enCtx(t, m.range.first, m.range.last + 1)
                " " + m.value.trim('(', ')').split(Regex("[-\\s]+"))
                    .map { it.replace(Regex("\\D"), "") }.filter { it.isNotEmpty() }
                    .joinToString(" ") { dd(it, en) } + " "
            }
            text = sub(text, Regex("(分機|內線|ext\\.?|extension)\\s*(\\d{2,6})", RegexOption.IGNORE_CASE)) { m, t ->
                m.groupValues[1] + " " + dd(m.groupValues[2], enCtx(t, m.range.first, m.range.last + 1))
            }
            // 7) 序號（英數混合）：逐字唸
            text = sub(
                text,
                Regex("(?<![A-Za-z0-9])(?=[A-Za-z0-9-]*[A-Za-z])(?=[A-Za-z0-9-]*\\d)[A-Za-z0-9]{2,}(?:-[A-Za-z0-9]+)*(?![A-Za-z0-9])"),
            ) { m, _ ->
                " " + m.value.filter { it.isLetterOrDigit() }
                    .map { if (it.isDigit()) EN_D[it - '0'] else it.uppercaseChar().toString() }
                    .joinToString(" ") + " "
            }
            // 7.5) 小數
            text = sub(text, Regex("(?<![\\d.])(\\d+)\\.(\\d+)(?![\\d.])")) { m, t ->
                val w = m.groupValues[1]
                val f = m.groupValues[2]
                if (enCtx(t, m.range.first, m.range.last + 1)) " ${cardEn(w)} point ${f.map { EN_D[it - '0'] }.joinToString(" ")} "
                else " ${cardZh(w)}點${f.map { ZH_D[it - '0'] }.joinToString("")} "
            }
            // 8) 其他數字
            text = sub(text, Regex("\\d+")) { m, t ->
                val d = m.value
                val en = enCtx(t, m.range.first, m.range.last + 1)
                val after = t.getOrNull(m.range.last + 1)
                when {
                    d.length >= 5 -> dd(d, en)
                    en -> if (d.length >= 4) dd(d, true) else cardEn(d)
                    d.length >= 4 && (after == null || after !in ADDR) -> dd(d, false)
                    else -> cardZh(d)
                }
            }
            text = text.replace('，', ',').replace('。', '.').replace('？', '?').replace('！', '!')
            text = text.replace(Regex("[ \\t]+"), " ")
            text = text.replace(Regex("\\s+([,.?!])"), "$1")
            return text.trim()
        }
    }
}
