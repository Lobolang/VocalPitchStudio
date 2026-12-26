package com.vocalpitchstudio.app.audio

import com.vocalpitchstudio.app.model.LRCLine
import com.vocalpitchstudio.app.model.LRCLyrics
import com.vocalpitchstudio.app.model.VocalPhrase
import java.io.File
import java.nio.charset.Charset
import kotlin.math.max

/**
 * 标准 .lrc 歌词解析器 + MP3 ID3v2 (USLT) 内嵌歌词解析器。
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
     * 解析 MP3 ID3v2 (v2.3 / v2.4) 内嵌 USLT 歌词帧：
     * - 若内嵌内容包含 [mm:ss] 时间标签，直接转为精准同步 LRC；
     * - 若为纯文本歌词，自动按检测出的乐句时间戳均匀分布。
     */
    fun extractEmbeddedLyricsFromMp3(file: File, phrases: List<VocalPhrase>, duration: Double): LRCLyrics? {
        val rawText = readId3v2Uslt(file) ?: return null
        val trimmed = rawText.trim()
        if (trimmed.isEmpty()) return null

        val parsed = parse(trimmed)
        if (parsed.lines.isNotEmpty()) return parsed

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

    private fun readId3v2Uslt(file: File): String? {
        return try {
            file.inputStream().use { ins ->
                val header = ByteArray(10)
                if (ins.read(header) < 10) return null
                if (header[0].toInt() != 'I'.code || header[1].toInt() != 'D'.code || header[2].toInt() != '3'.code) {
                    return null
                }
                val majorVer = header[3].toInt() and 0xFF
                val tagSize = ((header[6].toInt() and 0x7F) shl 21) or
                    ((header[7].toInt() and 0x7F) shl 14) or
                    ((header[8].toInt() and 0x7F) shl 7) or
                    (header[9].toInt() and 0x7F)
                if (tagSize <= 0 || tagSize > 8 * 1024 * 1024) return null

                val tagBytes = ByteArray(tagSize)
                var readTotal = 0
                while (readTotal < tagSize) {
                    val r = ins.read(tagBytes, readTotal, tagSize - readTotal)
                    if (r <= 0) break
                    readTotal += r
                }

                var pos = 0
                while (pos + 10 <= readTotal) {
                    val id = String(tagBytes, pos, 4, Charsets.ISO_8859_1)
                    if (id.all { it == '\u0000' }) break
                    val frameSize = if (majorVer >= 4) {
                        ((tagBytes[pos + 4].toInt() and 0x7F) shl 21) or
                            ((tagBytes[pos + 5].toInt() and 0x7F) shl 14) or
                            ((tagBytes[pos + 6].toInt() and 0x7F) shl 7) or
                            (tagBytes[pos + 7].toInt() and 0x7F)
                    } else {
                        ((tagBytes[pos + 4].toInt() and 0xFF) shl 24) or
                            ((tagBytes[pos + 5].toInt() and 0xFF) shl 16) or
                            ((tagBytes[pos + 6].toInt() and 0xFF) shl 8) or
                            (tagBytes[pos + 7].toInt() and 0xFF)
                    }
                    pos += 10
                    if (frameSize <= 0 || pos + frameSize > readTotal) break

                    if (id == "USLT" && frameSize > 5) {
                        val enc = tagBytes[pos].toInt() and 0xFF
                        // 跳过 1 字节编码 + 3 字节语言码
                        val contentStart = pos + 4
                        val contentEnd = pos + frameSize
                        val charset: Charset = when (enc) {
                            1 -> Charsets.UTF_16
                            2 -> Charsets.UTF_16BE
                            3 -> Charsets.UTF_8
                            else -> Charsets.ISO_8859_1
                        }
                        // 跳过 Content Descriptor 直到终止符 (\0 或 \0\0)
                        var textStart = contentStart
                        if (enc == 1 || enc == 2) {
                            while (textStart + 1 < contentEnd && !(tagBytes[textStart].toInt() == 0 && tagBytes[textStart + 1].toInt() == 0)) {
                                textStart += 2
                            }
                            textStart = minOf(contentEnd, textStart + 2)
                        } else {
                            while (textStart < contentEnd && tagBytes[textStart].toInt() != 0) {
                                textStart++
                            }
                            textStart = minOf(contentEnd, textStart + 1)
                        }
                        if (textStart < contentEnd) {
                            return String(tagBytes, textStart, contentEnd - textStart, charset)
                        }
                    }
                    pos += frameSize
                }
                null
            }
        } catch (_: Exception) {
            null
        }
    }
}
