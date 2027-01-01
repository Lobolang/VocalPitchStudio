package com.vocalpitchstudio.app.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.vocalpitchstudio.app.audio.AIVocalCoachService

sealed class AICoachMarkdownBlock {
    data class Heading(val level: Int, val text: String) : AICoachMarkdownBlock()
    data class Bullet(val indent: Int, val text: String) : AICoachMarkdownBlock()
    data class Numbered(val index: String, val text: String) : AICoachMarkdownBlock()
    data class Quote(val text: String) : AICoachMarkdownBlock()
    data object Divider : AICoachMarkdownBlock()
    data class Paragraph(val text: String) : AICoachMarkdownBlock()
}

sealed class AICoachInlineSpan {
    data class Plain(val text: String) : AICoachInlineSpan()
    data class Bold(val text: String) : AICoachInlineSpan()
    data class Italic(val text: String) : AICoachInlineSpan()
    data class Code(val text: String) : AICoachInlineSpan()
    data class Timestamp(val text: String) : AICoachInlineSpan()
}

object AICoachMarkdownParser {
    private val secInlineRegex = Regex("""\[(\d{1,4}(?:\.\d+)?)\s*(?:s|秒)?(?:\s*(第\s*\d+\s*句))?\]""")
    private val clockInlineRegex = Regex("""^\[(\d{1,2}:\d{2}(?:\s*第\s*\d+\s*句)?)\]$""")

    fun parseBlocks(markdown: String): List<AICoachMarkdownBlock> {
        val lines = markdown.replace("\r\n", "\n").replace("\r", "\n").split("\n")
        val blocks = ArrayList<AICoachMarkdownBlock>()
        val paraBuf = ArrayList<String>()

        fun flushPara() {
            if (paraBuf.isNotEmpty()) {
                blocks.add(AICoachMarkdownBlock.Paragraph(paraBuf.joinToString("\n")))
                paraBuf.clear()
            }
        }

        for (rawLine in lines) {
            val trimmed = rawLine.trim()
            if (trimmed.isEmpty()) {
                flushPara()
                continue
            }

            val noSpace = trimmed.replace(" ", "")
            if (noSpace.length >= 3 && (noSpace.all { it == '-' } || noSpace.all { it == '*' } || noSpace.all { it == '_' })) {
                flushPara()
                blocks.add(AICoachMarkdownBlock.Divider)
                continue
            }

            if (trimmed.startsWith("#")) {
                var level = 0
                while (level < trimmed.length && trimmed[level] == '#') level++
                if (level in 1..4) {
                    val rest = trimmed.substring(level).trim()
                    if (rest.isNotEmpty()) {
                        flushPara()
                        blocks.add(AICoachMarkdownBlock.Heading(level.coerceAtMost(3), rest))
                        continue
                    }
                }
            }

            if (trimmed.startsWith(">")) {
                val rest = trimmed.drop(1).trim()
                if (rest.isNotEmpty()) {
                    flushPara()
                    blocks.add(AICoachMarkdownBlock.Quote(rest))
                    continue
                }
            }

            val leadingSpaces = rawLine.takeWhile { it == ' ' || it == '\t' }.length
            val bulletRest = stripBullet(trimmed)
            if (bulletRest != null) {
                flushPara()
                blocks.add(AICoachMarkdownBlock.Bullet(if (leadingSpaces >= 2) 1 else 0, bulletRest))
                continue
            }

            val numbered = stripNumbered(trimmed)
            if (numbered != null) {
                flushPara()
                blocks.add(AICoachMarkdownBlock.Numbered(numbered.first, numbered.second))
                continue
            }

            paraBuf.add(trimmed)
        }
        flushPara()
        return blocks
    }

    fun normalizeInlineTimestamps(input: String): String {
        return secInlineRegex.replace(input) { m ->
            val full = m.value
            val secToken = m.groupValues[1]
            val hasMarker = secToken.contains(".") || full.contains("s") || full.contains("秒") || full.contains("第")
            val v = secToken.toDoubleOrNull()
            if (!hasMarker || v == null || v < 0.0 || v > 1800.0) {
                full
            } else {
                val extra = m.groupValues.getOrNull(2).orEmpty().replace(" ", "")
                val suffix = if (extra.isNotEmpty()) " $extra" else ""
                "[${AIVocalCoachService.formatClock(v)}$suffix]"
            }
        }
    }

    fun parseInlineSpans(input: String): List<AICoachInlineSpan> {
        val text = normalizeInlineTimestamps(input)
        val n = text.length
        val spans = ArrayList<AICoachInlineSpan>()
        val buf = StringBuilder()
        var i = 0

        fun flushPlain() {
            if (buf.isNotEmpty()) {
                spans.add(AICoachInlineSpan.Plain(buf.toString()))
                buf.setLength(0)
            }
        }

        while (i < n) {
            if (text[i] == '`') {
                val end = text.indexOf('`', i + 1)
                if (end > i + 1) {
                    val inner = text.substring(i + 1, end).trim()
                    if (inner.isNotEmpty()) {
                        flushPlain()
                        if (isTimestampTag(inner)) {
                            spans.add(AICoachInlineSpan.Timestamp(cleanTimestampTag(inner)))
                        } else {
                            spans.add(AICoachInlineSpan.Code(inner))
                        }
                        i = end + 1
                        continue
                    }
                }
            }

            if (i + 1 < n && text[i] == '*' && text[i + 1] == '*') {
                val end = text.indexOf("**", i + 2)
                if (end > i + 2) {
                    val inner = text.substring(i + 2, end)
                    if (inner.isNotEmpty()) {
                        flushPlain()
                        spans.add(AICoachInlineSpan.Bold(inner))
                        i = end + 2
                        continue
                    }
                }
            }

            if (text[i] == '[') {
                val end = text.indexOf(']', i + 1)
                if (end in (i + 1)..(i + 20)) {
                    val inner = text.substring(i + 1, end)
                    if (isTimestampTag("[$inner]")) {
                        flushPlain()
                        spans.add(AICoachInlineSpan.Timestamp(cleanTimestampTag(inner)))
                        i = end + 1
                        continue
                    }
                }
            }

            if (text[i] == '*' && i + 1 < n && text[i + 1] != ' ' && text[i + 1] != '*') {
                val end = text.indexOf('*', i + 1)
                if (end > i + 1) {
                    val inner = text.substring(i + 1, end)
                    if (!inner.contains('\n')) {
                        flushPlain()
                        spans.add(AICoachInlineSpan.Italic(inner))
                        i = end + 1
                        continue
                    }
                }
            }

            buf.append(text[i])
            i++
        }
        flushPlain()
        return spans
    }

    private fun isTimestampTag(s: String): Boolean {
        val wrapped = if (s.startsWith("[")) s else "[$s]"
        return clockInlineRegex.matches(wrapped)
    }

    private fun cleanTimestampTag(s: String): String =
        s.trim().removePrefix("[").removeSuffix("]")

    private fun stripBullet(trimmed: String): String? {
        for (p in listOf("- ", "* ", "+ ", "• ")) {
            if (trimmed.startsWith(p)) {
                val rest = trimmed.substring(p.length).trim()
                return rest.ifEmpty { null }
            }
        }
        return null
    }

    private fun stripNumbered(trimmed: String): Pair<String, String>? {
        var idx = 0
        while (idx < trimmed.length && trimmed[idx].isDigit() && idx < 2) idx++
        if (idx == 0 || idx >= trimmed.length) return null
        val sep = trimmed[idx]
        if (sep != '.' && sep != ')' && sep != '、') return null
        val rest = trimmed.substring(idx + 1).trim()
        if (rest.isEmpty()) return null
        return trimmed.substring(0, idx) to rest
    }
}

private val COACH_PURPLE = Color(0xFFB873FA)

/**
 * 深色主题原生 Markdown 渲染组件（解析 #/##/###、加粗、列表、分割线、引用与时间标签高亮）
 */
@Composable
fun AICoachMarkdownText(markdown: String, modifier: Modifier = Modifier) {
    val blocks = remember(markdown) { AICoachMarkdownParser.parseBlocks(markdown) }
    Column(
        modifier = modifier.fillMaxWidth(),
        verticalArrangement = Arrangement.spacedBy(7.dp)
    ) {
        blocks.forEachIndexed { idx, block ->
            val isFirst = idx == 0
            when (block) {
                is AICoachMarkdownBlock.Heading -> {
                    when (block.level) {
                        1 -> {
                            Column(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(top = if (isFirst) 0.dp else 6.dp, bottom = 2.dp),
                                verticalArrangement = Arrangement.spacedBy(5.dp)
                            ) {
                                Text(
                                    text = buildInlineAnnotated(block.text, Color.White, FontWeight.Bold),
                                    fontSize = 15.sp,
                                    lineHeight = 21.sp
                                )
                                Box(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .height(1.5.dp)
                                        .background(
                                            Brush.horizontalGradient(
                                                listOf(COACH_PURPLE.copy(alpha = 0.75f), KTVColors.NeonCyan.copy(alpha = 0.4f), Color.Transparent)
                                            )
                                        )
                                )
                            }
                        }
                        2 -> {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(top = if (isFirst) 2.dp else 9.dp, bottom = 1.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(7.dp)
                            ) {
                                Box(
                                    modifier = Modifier
                                        .width(3.5.dp)
                                        .height(15.dp)
                                        .clip(CircleShape)
                                        .background(
                                            Brush.verticalGradient(listOf(KTVColors.NeonPink, COACH_PURPLE, KTVColors.NeonCyan))
                                        )
                                )
                                Text(
                                    text = buildInlineAnnotated(block.text, Color(0xFFE0F5FF), FontWeight.Bold),
                                    fontSize = 14.sp,
                                    lineHeight = 20.sp
                                )
                            }
                        }
                        else -> {
                            Text(
                                text = buildInlineAnnotated(block.text, KTVColors.NeonAmber, FontWeight.SemiBold),
                                fontSize = 13.sp,
                                lineHeight = 19.sp,
                                modifier = Modifier.padding(top = if (isFirst) 0.dp else 5.dp)
                            )
                        }
                    }
                }

                is AICoachMarkdownBlock.Bullet -> {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(start = if (block.indent == 0) 2.dp else 14.dp),
                        horizontalArrangement = Arrangement.spacedBy(7.dp),
                        verticalAlignment = Alignment.Top
                    ) {
                        Box(
                            modifier = Modifier
                                .padding(top = 7.dp)
                                .size(if (block.indent == 0) 5.dp else 4.dp)
                                .clip(CircleShape)
                                .background(if (block.indent == 0) KTVColors.NeonPink else KTVColors.NeonCyan.copy(alpha = 0.8f))
                        )
                        Text(
                            text = buildInlineAnnotated(block.text, Color.White.copy(alpha = 0.90f), FontWeight.Normal),
                            fontSize = 13.sp,
                            lineHeight = 20.sp,
                            modifier = Modifier.weight(1f)
                        )
                    }
                }

                is AICoachMarkdownBlock.Numbered -> {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        verticalAlignment = Alignment.Top
                    ) {
                        Box(
                            modifier = Modifier
                                .padding(top = 1.dp)
                                .size(19.dp)
                                .clip(CircleShape)
                                .background(KTVColors.NeonCyan.copy(alpha = 0.18f)),
                            contentAlignment = Alignment.Center
                        ) {
                            Text(block.index, fontSize = 10.5.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonCyan)
                        }
                        Text(
                            text = buildInlineAnnotated(block.text, Color.White.copy(alpha = 0.90f), FontWeight.Normal),
                            fontSize = 13.sp,
                            lineHeight = 20.sp,
                            modifier = Modifier.weight(1f)
                        )
                    }
                }

                is AICoachMarkdownBlock.Quote -> {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(8.dp))
                            .background(COACH_PURPLE.copy(alpha = 0.10f))
                            .padding(horizontal = 8.dp, vertical = 6.dp),
                        horizontalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        Box(
                            modifier = Modifier
                                .width(2.5.dp)
                                .height(16.dp)
                                .background(COACH_PURPLE.copy(alpha = 0.75f))
                        )
                        Text(
                            text = buildInlineAnnotated(block.text, Color.White.copy(alpha = 0.82f), FontWeight.Normal),
                            fontSize = 12.5.sp,
                            lineHeight = 19.sp,
                            modifier = Modifier.weight(1f)
                        )
                    }
                }

                AICoachMarkdownBlock.Divider -> {
                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(vertical = 4.dp)
                            .height(1.dp)
                            .background(Color.White.copy(alpha = 0.10f))
                    )
                }

                is AICoachMarkdownBlock.Paragraph -> {
                    Text(
                        text = buildInlineAnnotated(block.text, Color.White.copy(alpha = 0.90f), FontWeight.Normal),
                        fontSize = 13.sp,
                        lineHeight = 20.sp
                    )
                }
            }
        }
    }
}

private fun buildInlineAnnotated(raw: String, baseColor: Color, baseWeight: FontWeight): AnnotatedString {
    val spans = AICoachMarkdownParser.parseInlineSpans(raw)
    return buildAnnotatedString {
        for (span in spans) {
            when (span) {
                is AICoachInlineSpan.Plain -> withStyle(SpanStyle(color = baseColor, fontWeight = baseWeight)) {
                    append(span.text)
                }
                is AICoachInlineSpan.Bold -> withStyle(SpanStyle(color = Color.White, fontWeight = FontWeight.Bold)) {
                    append(span.text)
                }
                is AICoachInlineSpan.Italic -> withStyle(SpanStyle(color = baseColor, fontWeight = baseWeight, fontStyle = FontStyle.Italic)) {
                    append(span.text)
                }
                is AICoachInlineSpan.Code -> withStyle(SpanStyle(color = KTVColors.NeonAmber, fontWeight = FontWeight.SemiBold)) {
                    append(span.text)
                }
                is AICoachInlineSpan.Timestamp -> withStyle(
                    SpanStyle(color = KTVColors.NeonCyan, fontWeight = FontWeight.Bold, fontFamily = FontFamily.Monospace)
                ) {
                    append("[${span.text}]")
                }
            }
        }
    }
}
