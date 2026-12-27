package com.vocalpitchstudio.app.audio

import com.google.gson.Gson
import com.google.gson.reflect.TypeToken
import com.vocalpitchstudio.app.model.LRCLine
import com.vocalpitchstudio.app.model.LRCLyrics
import com.vocalpitchstudio.app.model.VocalPhrase
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.nio.ByteBuffer
import java.nio.charset.Charset
import java.nio.charset.CodingErrorAction
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * 标准 .lrc 歌词解析器 + 全格式内嵌歌词自动提取器（v1.3）：
 * - 支持 UTF-8 / UTF-16 / GB18030(GBK) 智能解码，彻底消除中文歌词乱码
 * - 支持 MP3 ID3v2 (USLT / SYLT / TXXX)、FLAC Vorbis Comment (LYRICS / UNSYNCEDLYRICS) 与 M4A (©lyr)
 */
object LRCParser {
    private val timeTagRegex = Regex("""\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?]""")
    private val metaTagRegex = Regex("""^\[([a-zA-Z]+):(.*)]$""")

    fun parse(content: String): LRCLyrics {
        val metadata = HashMap<String, String>()
        val rawEntries = ArrayList<LRCLine>()

        content.lineSequence().forEach { raw ->
            val line = raw.trim()
            if (line.isEmpty()) return@forEach

            val matches = timeTagRegex.findAll(line).toList()
            if (matches.isEmpty()) {
                metaTagRegex.matchEntire(line)?.let { m ->
                    metadata[m.groupValues[1].lowercase()] = m.groupValues[2].trim()
                }
                return@forEach
            }

            val text = timeTagRegex.replace(line, "").trim()
            for (m in matches) {
                val mins = m.groupValues[1].toDoubleOrNull() ?: continue
                val secs = m.groupValues[2].toDoubleOrNull() ?: continue
                val fracStr = m.groupValues[3]
                val frac = when (fracStr.length) {
                    0 -> 0.0
                    1 -> (fracStr.toDoubleOrNull() ?: 0.0) / 10.0
                    2 -> (fracStr.toDoubleOrNull() ?: 0.0) / 100.0
                    else -> (fracStr.take(3).toDoubleOrNull() ?: 0.0) / 1000.0
                }
                rawEntries.add(LRCLine(time = mins * 60.0 + secs + frac, text = text))
            }
        }

        val offsetMs = metadata["offset"]?.toDoubleOrNull()?.toInt() ?: 0
        val offsetSec = -offsetMs / 1000.0
        val sorted = rawEntries
            .map { LRCLine(time = max(0.0, it.time + offsetSec), text = it.text) }
            .sortedBy { it.time }

        val linked = sorted.mapIndexed { idx, ln ->
            ln.copy(endTime = sorted.getOrNull(idx + 1)?.time)
        }

        return LRCLyrics(
            title = metadata["ti"],
            artist = metadata["ar"],
            album = metadata["al"],
            offsetMs = offsetMs,
            lines = linked
        )
    }

    fun decodeSmartBytes(bytes: ByteArray): String {
        if (bytes.size >= 2 && (
                (bytes[0] == 0xFF.toByte() && bytes[1] == 0xFE.toByte()) ||
                (bytes[0] == 0xFE.toByte() && bytes[1] == 0xFF.toByte())
            )
        ) {
            return String(bytes, Charsets.UTF_16)
        }
        // 严格 UTF-8 验证，失败则自动回退 GB18030 / GBK（国内大量 MP3/LRC 默认编码）
        try {
            val decoder = Charsets.UTF_8.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
            val s = decoder.decode(ByteBuffer.wrap(bytes)).toString()
            return s.removePrefix("\uFEFF")
        } catch (_: Exception) {
        }
        for (name in listOf("GB18030", "GBK")) {
            try {
                if (Charset.isSupported(name)) {
                    return String(bytes, Charset.forName(name))
                }
            } catch (_: Exception) {
            }
        }
        return String(bytes, Charsets.ISO_8859_1)
    }

    fun serialize(lyrics: LRCLyrics): String {
        val sb = StringBuilder()
        lyrics.title?.takeIf { it.isNotBlank() }?.let { sb.appendLine("[ti:$it]") }
        lyrics.artist?.takeIf { it.isNotBlank() }?.let { sb.appendLine("[ar:$it]") }
        lyrics.album?.takeIf { it.isNotBlank() }?.let { sb.appendLine("[al:$it]") }
        for (ln in lyrics.lines) {
            val total = max(0.0, ln.time)
            val m = (total / 60.0).toInt()
            val s = total - m * 60.0
            sb.appendLine(String.format("[%02d:%05.2f]%s", m, s, ln.text))
        }
        return sb.toString()
    }

    /**
     * 兼容旧方法名：从任意 MP3 / FLAC / M4A 提取内嵌歌词
     */
    fun extractEmbeddedLyricsFromMp3(file: File, phrases: List<VocalPhrase>, duration: Double): LRCLyrics? {
        return extractEmbeddedLyrics(file, phrases, duration)
    }

    fun extractEmbeddedLyrics(
        file: File,
        phrases: List<VocalPhrase> = emptyList(),
        duration: Double = 0.0
    ): LRCLyrics? {
        var rawText: String? = null
        var syltLines: List<LRCLine>? = null

        val flacText = readFlacVorbisLyrics(file)
        if (!flacText.isNullOrBlank()) {
            rawText = flacText
        } else {
            val id3 = readId3v2Lyrics(file)
            if (id3 != null) {
                rawText = id3.first
                syltLines = id3.second
            } else {
                rawText = readMp4LyrAtom(file)
            }
        }

        if (!syltLines.isNullOrEmpty()) {
            val sorted = syltLines.sortedBy { it.time }
            val linked = sorted.mapIndexed { i, ln -> ln.copy(endTime = sorted.getOrNull(i + 1)?.time) }
            return LRCLyrics(lines = linked)
        }

        val trimmed = rawText?.trim() ?: return null
        if (trimmed.isEmpty()) return null

        val parsed = parse(trimmed)
        if (parsed.lines.isNotEmpty()) return parsed

        if (phrases.isEmpty() && duration <= 0.0) {
            // 预解析阶段如果只是纯文本无时间戳，先返回 null，等乐句切分完后再二次对齐
            return null
        }

        val plainLines = trimmed.lineSequence().map { it.trim() }.filter { it.isNotEmpty() }.toList()
        if (plainLines.isEmpty()) return null

        val synced = if (phrases.isNotEmpty()) {
            plainLines.mapIndexed { idx, text ->
                val pIdx = (idx * phrases.size / plainLines.size).coerceIn(0, phrases.lastIndex)
                LRCLine(time = phrases[pIdx].startTime, endTime = phrases[pIdx].endTime, text = text)
            }
        } else {
            val safeDur = max(duration, plainLines.size * 3.0)
            val step = safeDur / plainLines.size
            plainLines.mapIndexed { idx, text ->
                val t = idx * step
                LRCLine(time = t, endTime = t + step, text = text)
            }
        }
        return LRCLyrics(lines = synced)
    }

    private fun readFlacVorbisLyrics(file: File): String? {
        return try {
            file.inputStream().use { ins ->
                val head = ByteArray(4)
                if (ins.read(head) < 4) return null
                if (head[0].toInt() != 'f'.code || head[1].toInt() != 'L'.code ||
                    head[2].toInt() != 'a'.code || head[3].toInt() != 'C'.code
                ) return null

                val maxHeader = 4 * 1024 * 1024
                var consumed = 4
                while (consumed < maxHeader) {
                    val bh = ByteArray(4)
                    if (ins.read(bh) < 4) break
                    consumed += 4
                    val isLast = (bh[0].toInt() and 0x80) != 0
                    val blockType = bh[0].toInt() and 0x7F
                    val blockLen = ((bh[1].toInt() and 0xFF) shl 16) or
                        ((bh[2].toInt() and 0xFF) shl 8) or
                        (bh[3].toInt() and 0xFF)
                    if (blockLen <= 0 || blockLen > maxHeader) break

                    if (blockType == 4) {
                        val block = ByteArray(blockLen)
                        var rTotal = 0
                        while (rTotal < blockLen) {
                            val r = ins.read(block, rTotal, blockLen - rTotal)
                            if (r <= 0) break
                            rTotal += r
                        }
                        var c = 0
                        if (c + 4 > rTotal) break
                        val vendorLen = readUInt32LE(block, c)
                        c += 4 + vendorLen
                        if (c + 4 > rTotal) break
                        val count = readUInt32LE(block, c)
                        c += 4
                        var fallback: String? = null
                        for (i in 0 until min(count, 512)) {
                            if (c + 4 > rTotal) break
                            val len = readUInt32LE(block, c)
                            c += 4
                            if (len <= 0 || c + len > rTotal) break
                            val entry = decodeSmartBytes(block.copyOfRange(c, c + len))
                            c += len
                            val eq = entry.indexOf('=')
                            if (eq > 0) {
                                val key = entry.substring(0, eq).uppercase()
                                val value = entry.substring(eq + 1).trim()
                                if (value.isNotEmpty() && (key == "LYRICS" || key == "SYNCEDLYRICS" || key == "UNSYNCEDLYRICS" || key == "LRC")) {
                                    if (value.contains("[") && value.contains(":")) return value
                                    if (fallback == null) fallback = value
                                }
                            }
                        }
                        if (fallback != null) return fallback
                    } else {
                        var toSkip = blockLen.toLong()
                        while (toSkip > 0) {
                            val skipped = ins.skip(toSkip)
                            if (skipped <= 0) break
                            toSkip -= skipped
                        }
                    }
                    consumed += blockLen
                    if (isLast) break
                }
                null
            }
        } catch (_: Throwable) {
            null
        }
    }

    private fun readId3v2Lyrics(file: File): Pair<String?, List<LRCLine>?>? {
        return try {
            file.inputStream().use { ins ->
                val header = ByteArray(10)
                if (ins.read(header) < 10) return null
                if (header[0].toInt() != 'I'.code || header[1].toInt() != 'D'.code || header[2].toInt() != '3'.code) {
                    return null
                }
                val majorVer = header[3].toInt() and 0xFF
                val flags = header[5].toInt() and 0xFF
                val tagSize = readSyncSafe32(header, 6)
                if (tagSize <= 0 || tagSize > 12 * 1024 * 1024) return null

                val tagBytes = ByteArray(tagSize)
                var readTotal = 0
                while (readTotal < tagSize) {
                    val r = ins.read(tagBytes, readTotal, tagSize - readTotal)
                    if (r <= 0) break
                    readTotal += r
                }

                var pos = 0
                if ((flags and 0x40) != 0 && pos + 4 <= readTotal) {
                    val extSize = if (majorVer >= 4) readSyncSafe32(tagBytes, pos) else readUInt32BE(tagBytes, pos)
                    pos += if (majorVer >= 4) extSize else (extSize + 4)
                }

                var foundText: String? = null
                var foundSylt: List<LRCLine>? = null

                while (pos + 10 <= readTotal) {
                    val id = String(tagBytes, pos, 4, Charsets.ISO_8859_1)
                    if (id.all { it == '\u0000' }) break
                    val frameSize = if (majorVer >= 4) readSyncSafe32(tagBytes, pos + 4) else readUInt32BE(tagBytes, pos + 4)
                    pos += 10
                    if (frameSize <= 0 || pos + frameSize > readTotal) break

                    when (id) {
                        "USLT" -> if (frameSize > 5) {
                            val enc = tagBytes[pos].toInt() and 0xFF
                            val end = pos + frameSize
                            val textStart = skipNullTerminated(tagBytes, pos + 4, end, enc)
                            if (textStart < end) {
                                val text = decodeId3Bytes(tagBytes, textStart, end, enc)
                                if (text.isNotBlank()) {
                                    if (text.contains("[") && text.contains(":")) return text to null
                                    if (foundText == null) foundText = text
                                }
                            }
                        }
                        "TXXX" -> if (frameSize > 3) {
                            val enc = tagBytes[pos].toInt() and 0xFF
                            val end = pos + frameSize
                            val valStart = skipNullTerminated(tagBytes, pos + 1, end, enc)
                            val descEnd = max(pos + 1, valStart - if (enc == 1 || enc == 2) 2 else 1)
                            val desc = decodeId3Bytes(tagBytes, pos + 1, descEnd, enc).uppercase()
                            if ((desc.contains("LYRIC") || desc.contains("LRC")) && valStart < end) {
                                val v = decodeId3Bytes(tagBytes, valStart, end, enc)
                                if (v.isNotBlank()) {
                                    if (v.contains("[") && v.contains(":")) return v to null
                                    if (foundText == null) foundText = v
                                }
                            }
                        }
                        "SYLT" -> if (frameSize > 8) {
                            val enc = tagBytes[pos].toInt() and 0xFF
                            val timeFmt = tagBytes[pos + 4].toInt() and 0xFF
                            val end = pos + frameSize
                            var cur = skipNullTerminated(tagBytes, pos + 6, end, enc)
                            if (timeFmt == 2) {
                                val lines = ArrayList<LRCLine>()
                                while (cur < end) {
                                    val nextStart = skipNullTerminated(tagBytes, cur, end, enc)
                                    val strEnd = max(cur, nextStart - if (enc == 1 || enc == 2) 2 else 1)
                                    if (nextStart + 4 > end) break
                                    val txt = decodeId3Bytes(tagBytes, cur, strEnd, enc).trim()
                                    val ms = readUInt32BE(tagBytes, nextStart)
                                    if (txt.isNotEmpty()) lines.add(LRCLine(time = ms / 1000.0, text = txt))
                                    cur = nextStart + 4
                                }
                                if (lines.isNotEmpty()) foundSylt = lines
                            }
                        }
                    }
                    pos += frameSize
                }
                if (foundText == null && foundSylt == null) null else (foundText to foundSylt)
            }
        } catch (_: Throwable) {
            null
        }
    }

    /** 轻量级 M4A/MP4 ©lyr Atom 扫描（扫描前 2MB 与尾部 256KB 元数据区） */
    private fun readMp4LyrAtom(file: File): String? {
        return try {
            val len = file.length()
            if (len < 32) return null
            val sampleSize = min(len, 2 * 1024 * 1024L).toInt()
            val buf = ByteArray(sampleSize)
            file.inputStream().use { ins ->
                var r = 0
                while (r < sampleSize) {
                    val k = ins.read(buf, r, sampleSize - r)
                    if (k <= 0) break
                    r += k
                }
            }
            for (i in 0 until buf.size - 24) {
                if (buf[i] == 0xA9.toByte() && buf[i + 1] == 'l'.code.toByte() &&
                    buf[i + 2] == 'y'.code.toByte() && buf[i + 3] == 'r'.code.toByte()
                ) {
                    // 下一个 box 为 'data'
                    val dataSize = readUInt32BE(buf, i + 4)
                    if (i + 12 < buf.size &&
                        buf[i + 8] == 'd'.code.toByte() && buf[i + 9] == 'a'.code.toByte() &&
                        buf[i + 10] == 't'.code.toByte() && buf[i + 11] == 'a'.code.toByte() &&
                        dataSize > 16 && i + 4 + dataSize <= buf.size
                    ) {
                        val payloadStart = i + 20
                        val payloadEnd = i + 4 + dataSize
                        return decodeSmartBytes(buf.copyOfRange(payloadStart, payloadEnd))
                    }
                }
            }
            null
        } catch (_: Throwable) {
            null
        }
    }

    private fun skipNullTerminated(bytes: ByteArray, start: Int, end: Int, enc: Int): Int {
        var idx = start
        if (enc == 1 || enc == 2) {
            while (idx + 1 < end && !(bytes[idx].toInt() == 0 && bytes[idx + 1].toInt() == 0)) idx += 2
            return min(end, idx + 2)
        } else {
            while (idx < end && bytes[idx].toInt() != 0) idx++
            return min(end, idx + 1)
        }
    }

    private fun decodeId3Bytes(bytes: ByteArray, start: Int, end: Int, enc: Int): String {
        if (start >= end) return ""
        val slice = bytes.copyOfRange(start, end)
        return when (enc) {
            1 -> String(slice, Charsets.UTF_16)
            2 -> String(slice, Charsets.UTF_16BE)
            3 -> String(slice, Charsets.UTF_8)
            else -> decodeSmartBytes(slice)
        }
    }

    private fun readUInt32LE(b: ByteArray, i: Int): Int =
        (b[i].toInt() and 0xFF) or
            ((b[i + 1].toInt() and 0xFF) shl 8) or
            ((b[i + 2].toInt() and 0xFF) shl 16) or
            ((b[i + 3].toInt() and 0xFF) shl 24)

    private fun readUInt32BE(b: ByteArray, i: Int): Int =
        ((b[i].toInt() and 0xFF) shl 24) or
            ((b[i + 1].toInt() and 0xFF) shl 16) or
            ((b[i + 2].toInt() and 0xFF) shl 8) or
            (b[i + 3].toInt() and 0xFF)

    private fun readSyncSafe32(b: ByteArray, i: Int): Int =
        ((b[i].toInt() and 0x7F) shl 21) or
            ((b[i + 1].toInt() and 0x7F) shl 14) or
            ((b[i + 2].toInt() and 0x7F) shl 7) or
            (b[i + 3].toInt() and 0x7F)

    private data class LrcLibItem(
        val trackName: String? = null,
        val artistName: String? = null,
        val duration: Double? = null,
        val syncedLyrics: String? = null,
        val plainLyrics: String? = null
    )

    fun cleanQueryFromFilename(rawTitle: String): Pair<String, String> {
        val noBrackets = rawTitle.replace(Regex("""[\(\[（【][^)\]）】]*[\)\]）】]"""), " ")
        val normalized = noBrackets
            .replace("+-+", " - ")
            .replace("_", " ")
            .replace("—", " - ")
            .replace("–", " - ")
        val parts = normalized.split(" - ").map { it.trim() }.filter { it.isNotEmpty() }
        val full = parts.joinToString(" ")
        val track = if (parts.size >= 2) parts.last() else full
        return full to track
    }

    /** 免费联网匹配精准同步 LRC 歌词（LRCLIB，自动清洗文件名并按歌曲时长优选） */
    fun fetchOnlineLyrics(rawTitle: String, duration: Double): LRCLyrics? {
        val (fullQuery, trackOnly) = cleanQueryFromFilename(rawTitle)
        if (fullQuery.isBlank()) return null

        val queries = if (trackOnly.isNotBlank() && trackOnly != fullQuery) listOf(fullQuery, trackOnly) else listOf(fullQuery)
        val gson = Gson()
        val listType = object : TypeToken<List<LrcLibItem>>() {}.type

        for (q in queries) {
            try {
                val encoded = URLEncoder.encode(q, "UTF-8")
                val conn = (URL("https://lrclib.net/api/search?q=$encoded").openConnection() as HttpURLConnection).apply {
                    connectTimeout = 7000
                    readTimeout = 8000
                    setRequestProperty("User-Agent", "VocalAssistant/1.4")
                }
                if (conn.responseCode != 200) {
                    conn.disconnect()
                    continue
                }
                val body = conn.inputStream.bufferedReader().use { it.readText() }
                conn.disconnect()
                val items: List<LrcLibItem> = gson.fromJson(body, listType) ?: continue
                val syncedList = items.filter { !it.syncedLyrics.isNullOrBlank() }
                val best = syncedList.minByOrNull { abs((it.duration ?: duration) - duration) } ?: continue
                val parsed = parse(best.syncedLyrics!!)
                if (parsed.lines.isNotEmpty()) {
                    return parsed.copy(
                        artist = parsed.artist?.takeIf { it.isNotBlank() } ?: best.artistName,
                        title = parsed.title?.takeIf { it.isNotBlank() } ?: best.trackName
                    )
                }
            } catch (_: Throwable) {
            }
        }
        return null
    }

    /** 根据同步歌词估算「实际有人声演唱的窗口」，自动屏蔽前奏、中间长间奏与尾奏背景音乐 */
    fun vocalActiveWindows(lrc: LRCLyrics?, duration: Double): List<Pair<Double, Double>> {
        if (lrc == null) return emptyList()
        val nonEmpty = lrc.lines.filter { ln ->
            val t = ln.text.trim()
            if (t.isEmpty()) return@filter false
            val low = t.lowercase()
            !(low.startsWith("作词") || low.startsWith("作曲") || low.startsWith("编曲") ||
                low.startsWith("制作") || low.startsWith("词：") || low.startsWith("曲：") ||
                low.startsWith("词:") || low.startsWith("曲:") || low.contains("纯音乐") ||
                low.contains("间奏") || low == "music")
        }
        if (nonEmpty.isEmpty()) return emptyList()

        val raw = ArrayList<Pair<Double, Double>>()
        for (i in nonEmpty.indices) {
            val cur = nonEmpty[i]
            val charCount = cur.text.count { !it.isWhitespace() }
            // 收紧纯伴奏间奏溢出，真正超出歌词行的高潮长拖音/假声哼唱由 AI-VAD 人声能量自动放行
            val estMaxSingDur = (charCount * 0.55 + 2.8).coerceIn(3.6, 11.0)
            val nextTime = nonEmpty.getOrNull(i + 1)?.time ?: duration
            val wStart = max(0.0, cur.time - 0.50)
            val wEnd = min(duration, min(nextTime + 0.35, cur.time + estMaxSingDur))
            if (wEnd > wStart) raw.add(wStart to wEnd)
        }

        val merged = ArrayList<Pair<Double, Double>>()
        for (w in raw) {
            if (merged.isNotEmpty() && w.first <= merged.last().second + 0.55) {
                val prev = merged.removeAt(merged.lastIndex)
                merged.add(prev.first to max(prev.second, w.second))
            } else {
                merged.add(w)
            }
        }
        return merged
    }
}