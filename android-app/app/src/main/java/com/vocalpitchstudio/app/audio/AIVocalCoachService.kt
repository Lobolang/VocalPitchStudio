package com.vocalpitchstudio.app.audio

import com.google.gson.Gson
import com.google.gson.JsonArray
import com.google.gson.JsonObject
import com.google.gson.JsonParser
import com.vocalpitchstudio.app.model.ReferenceAnalysis
import com.vocalpitchstudio.app.model.VocalReport
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.BufferedReader
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.net.HttpURLConnection
import java.net.URL
import java.util.UUID
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.roundToInt

data class AICoachMessage(
    val id: String = UUID.randomUUID().toString(),
    val role: String, // "user" | "assistant"
    val content: String
)

data class AICoachTimestampLink(
    val id: String,
    val label: String,
    val seconds: Double
)

/**
 * OpenAI Chat Completions 兼容大模型声乐私教客户端（零第三方中转，直连用户配置的 API）
 */
object AIVocalCoachService {
    private val gson = Gson()
    private val clockRegex = Regex("""\[?(\d{1,2}):(\d{2})(?:\s*(第\s*\d+\s*句))?\]?""")
    private val secBracketRegex = Regex("""\[(\d{1,4}(?:\.\d+)?)\s*(?:s|秒)?(?:\s*[-–]\s*\d{1,4}(?:\.\d+)?s?)?(?:\s*(第\s*\d+\s*句))?\]""")

    private val systemPrompt = """
        你是一位拥有 15 年流行声乐教学经验的 1 对 1 声乐私教。用户刚唱完一首歌，系统附带了实测声学诊断数据（1000分制六维得分、分音区音分偏差、节奏抢拖拍、气息掉高、吐字明亮度、颤音滑音次数以及得分最低的逐句时刻与歌词）。
        请严格基于实测数据给出专业、具体、说人话、可直接照做的复盘指导，不要空泛客套。

        排版与表达硬性要求：
        1. 直接使用以下 3 个二级标题组织内容（不要再写一级 `#` 标题，也不要写 `---` 分割线）：
           ## 1. 本场核心短板定位
           ## 2. 发声原因拆解
           ## 3. 3 分钟针对性练法
        2. 说人话：严禁直接照搬英文/日志缩写（如 `other>150c`、`rawMed`、`sc35`、`userDyn`、`P85 R91`、`B0`），请全部转成自然中文声乐表达（如“音高偏低 41 音分”、“强弱跨度 9.8 dB”、“气息偏弱”）。
        3. 凡提到具体乐句，必须严格写成 `[mm:ss 第X句]` 格式（例如 `[03:04 第33句]`），禁止写原始秒数（如 `184.2`），也禁止用反引号包裹时间标签，方便用户一键点击跳回音高图回听。
        4. 每段用 2~3 条简洁列表（`- **关键词**：具体说明` 或 `1. **步骤名**：操作方法`），总字数控制在 300~450 字。
        5. 严禁张冠李戴：六维名称、百分制与分项满分必须 100% 严格对照顶部「本场六维实得分核对表」（例如切勿把“感情 Expression”错写成“气息 Breath”，也不要把百分制分数误说成 150/300 分制实得分）；某项得分 ≥85 分时不可将其定性为“最大失分项”。
    """.trimIndent()

    fun normalizedEndpoint(baseUrl: String): String {
        var trimmed = baseUrl.trim().trimEnd('/')
        if (!trimmed.endsWith("/chat/completions")) {
            trimmed = "$trimmed/chat/completions"
        }
        require(trimmed.startsWith("http://") || trimmed.startsWith("https://")) {
            "API Base URL 格式无效，请以 https:// 开头"
        }
        return trimmed
    }

    suspend fun testConnection(config: AIExtensionSnapshot): String = withContext(Dispatchers.IO) {
        require(config.isCoachConfigured) { "请先填写 Base URL、模型名与 API Key" }
        val t0 = System.currentTimeMillis()
        val reply = sendChat(listOf("user" to "请只回复 OK"), config, maxTokens = 16)
        val ms = System.currentTimeMillis() - t0
        "✓ 连接成功（${ms}ms · ${reply.take(16)}）"
    }

    fun formatClock(seconds: Double): String {
        val s = max(0, seconds.roundToInt())
        return String.format("%02d:%02d", s / 60, s % 60)
    }

    fun buildCoachInputLog(report: VocalReport, reference: ReferenceAnalysis?): String {
        val d = report.dimensions
        class DimRow(val name: String, val pct: Int, val pts: Int, val maxPts: Int)
        val dimList = listOf(
            DimRow("音准（Pitch）", d.pitch.roundToInt(), (d.pitch * 3.0).roundToInt(), 300),
            DimRow("节奏（Rhythm）", d.rhythm.roundToInt(), (d.rhythm * 2.0).roundToInt(), 200),
            DimRow("感情（Expression）", d.expression.roundToInt(), (d.expression * 1.5).roundToInt(), 150),
            DimRow("气息（Breath）", d.breathStability.roundToInt(), (d.breathStability * 1.5).roundToInt(), 150),
            DimRow("吐字（Articulation）", d.effectiveArticulation.roundToInt(), d.effectiveArticulation.roundToInt(), 100),
            DimRow("技巧（Techniques）", d.techniques.roundToInt(), d.techniques.roundToInt(), 100)
        )
        val sortedDims = dimList.sortedBy { it.pct }
        val weakest = sortedDims.firstOrNull()
        val strongest = sortedDims.lastOrNull()
        val header = buildString {
            appendLine("=== 本场六维实得分核对表（引用任何维度名称与分值必须 100% 以此表为准，严禁混淆感情/气息或百分制/分项满分）===")
            appendLine("歌曲：${report.title} | 综合总分：${report.totalScore1000}/1000（${report.grade} 级）| 覆盖完整度：${d.completeness.roundToInt()}%")
            for (item in dimList) {
                appendLine("- ${item.name}：实得 ${item.pts}/${item.maxPts} 分（百分制 ${item.pct}/100 分）")
            }
            if (weakest != null && strongest != null) {
                appendLine("【本场最低分维度】：${weakest.name}（百分制 ${weakest.pct}/100，实得 ${weakest.pts}/${weakest.maxPts}）｜【本场最高分维度】：${strongest.name}（百分制 ${strongest.pct}/100，实得 ${strongest.pts}/${strongest.maxPts}）")
            }
            appendLine()
        }

        var base = header + VocalScoringEngine.buildDebugDiagnosticLog(report, reference)
        val worst = report.phrases.sortedBy { it.score }.take(8)
        if (worst.isNotEmpty()) {
            val table = buildString {
                append("\n\n--- 待改进乐句 mm:ss 时刻表（引用时请直接使用方括号内格式）---")
                for (p in worst) {
                    val clock = formatClock(p.startTime)
                    val lyr = if (p.lyric.isBlank()) "(无歌词)" else p.lyric
                    val rhythmDir = when {
                        p.onsetOffsetMs > 80 -> "拖拍"
                        p.onsetOffsetMs < -80 -> "抢拍"
                        else -> "节拍稳"
                    }
                    append(
                        String.format(
                            "\n[%s 第%d句] 得分 %.0f | 音准 %.0f(偏差 %+.0f¢) | 节奏 %.0f(%s %+.0fms) | 气息 %.0f | 覆盖 %.0f%% | 歌词：%s",
                            clock, p.phraseIndex + 1, p.score, p.pitchScore, p.signedCentBias, p.rhythmScore, rhythmDir, p.onsetOffsetMs, p.stabilityScore, p.coverage * 100.0, lyr
                        )
                    )
                }
            }
            base += table
        }
        return base
    }

    suspend fun generateInitialReview(
        report: VocalReport,
        reference: ReferenceAnalysis?,
        config: AIExtensionSnapshot
    ): String = withContext(Dispatchers.IO) {
        val logText = buildCoachInputLog(report, reference)
        val userContent = "这是我刚唱完的实测声学诊断数据，请给我 1 对 1 声乐私教复盘点评（提到具体句子请务必标出 `[mm:ss 第X句]`，不要使用原始秒数和英文日志缩写）：\n\n$logText"
        sendChat(
            messages = listOf("system" to systemPrompt, "user" to userContent),
            config = config,
            maxTokens = 950
        )
    }

    suspend fun sendFollowUp(
        report: VocalReport,
        reference: ReferenceAnalysis?,
        history: List<AICoachMessage>,
        question: String,
        config: AIExtensionSnapshot
    ): String = withContext(Dispatchers.IO) {
        val logText = buildCoachInputLog(report, reference)
        val msgs = mutableListOf(
            "system" to systemPrompt,
            "user" to "本场实测声学诊断数据如下：\n$logText"
        )
        history.takeLast(8).forEach { msgs.add(it.role to it.content) }
        msgs.add("user" to question)
        sendChat(messages = msgs, config = config, maxTokens = 750)
    }

    private fun sendChat(
        messages: List<Pair<String, String>>,
        config: AIExtensionSnapshot,
        maxTokens: Int
    ): String {
        require(config.isCoachConfigured) { "请先在「✨ AI 扩展」中配置大模型 API Key" }
        val endpoint = normalizedEndpoint(config.coachBaseUrl)
        val conn = (URL(endpoint).openConnection() as HttpURLConnection).apply {
            requestMethod = "POST"
            connectTimeout = 20_000
            readTimeout = 45_000
            doOutput = true
            setRequestProperty("Content-Type", "application/json; charset=UTF-8")
            setRequestProperty("Authorization", "Bearer ${config.coachApiKey.trim()}")
        }

        val payload = JsonObject().apply {
            addProperty("model", config.coachModelName.trim())
            addProperty("temperature", 0.45)
            addProperty("max_tokens", maxTokens)
            val arr = JsonArray()
            messages.forEach { (role, content) ->
                arr.add(JsonObject().apply {
                    addProperty("role", role)
                    addProperty("content", content)
                })
            }
            add("messages", arr)
        }

        OutputStreamWriter(conn.outputStream, Charsets.UTF_8).use { writer ->
            writer.write(gson.toJson(payload))
            writer.flush()
        }

        val status = conn.responseCode
        val stream = if (status in 200..299) conn.inputStream else (conn.errorStream ?: conn.inputStream)
        val body = BufferedReader(InputStreamReader(stream, Charsets.UTF_8)).use { it.readText() }
        conn.disconnect()

        val root = runCatching { JsonParser.parseString(body).asJsonObject }.getOrNull()
        val errMsg = root?.getAsJsonObject("error")?.get("message")?.asString
        if (!errMsg.isNullOrBlank()) {
            error("API 返回错误($status)：$errMsg")
        }
        val content = root?.getAsJsonArray("choices")
            ?.firstOrNull()?.asJsonObject
            ?.getAsJsonObject("message")
            ?.get("content")?.asString?.trim()
        if (!content.isNullOrBlank()) return content

        if (status !in 200..299) {
            error("请求失败 HTTP $status：${body.take(220)}")
        }
        error("大模型未返回有效文本内容")
    }

    fun extractTimestampLinks(text: String): List<AICoachTimestampLink> {
        data class RawHit(val location: Int, val seconds: Double, val label: String)

        val hits = ArrayList<RawHit>()
        for (m in clockRegex.findAll(text)) {
            val mm = m.groupValues[1].toIntOrNull() ?: continue
            val ss = m.groupValues[2].toIntOrNull() ?: continue
            if (ss >= 60 || mm >= 40) continue
            val total = (mm * 60 + ss).toDouble()
            val extraRaw = m.groupValues.getOrNull(3).orEmpty().replace(" ", "")
            val clock = String.format("%02d:%02d", mm, ss)
            val label = if (extraRaw.isNotEmpty()) "$clock $extraRaw" else clock
            hits.add(RawHit(m.range.first, total, label))
        }

        for (m in secBracketRegex.findAll(text)) {
            val secToken = m.groupValues[1]
            val fullMatch = m.value
            val hasMarker = secToken.contains(".") || fullMatch.contains("s") || fullMatch.contains("秒") || fullMatch.contains("第")
            if (!hasMarker) continue
            val secVal = secToken.toDoubleOrNull() ?: continue
            if (secVal < 0.0 || secVal > 1800.0) continue
            val extraRaw = m.groupValues.getOrNull(2).orEmpty().replace(" ", "")
            val clock = formatClock(secVal)
            val label = if (extraRaw.isNotEmpty()) "$clock $extraRaw" else clock
            hits.add(RawHit(m.range.first, secVal, label))
        }

        hits.sortBy { it.location }

        val result = ArrayList<AICoachTimestampLink>()
        for (hit in hits) {
            val dupIdx = result.indexOfFirst { abs(it.seconds - hit.seconds) < 2.0 }
            if (dupIdx >= 0) {
                if (!result[dupIdx].label.contains("第") && hit.label.contains("第")) {
                    result[dupIdx] = AICoachTimestampLink(result[dupIdx].id, hit.label, hit.seconds)
                }
                continue
            }
            result.add(AICoachTimestampLink("${hit.seconds.roundToInt()}_${result.size}", hit.label, hit.seconds))
            if (result.size >= 8) break
        }
        return result
    }
}
