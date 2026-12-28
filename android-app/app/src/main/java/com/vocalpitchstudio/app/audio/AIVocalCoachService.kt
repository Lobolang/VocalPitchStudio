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
    private val tsRegex = Regex("""\[?(\d{1,2}):(\d{2})(?:\s*([^\]]{0,10}))?\]?""")

    private val systemPrompt = """
        你是一位拥有 15 年流行声乐教学经验的 1 对 1 声乐私教。用户刚唱完一首歌，系统附带了完整的实测声学诊断数据（1000分制六维得分、分音区音分偏差、节奏抢拖拍、气息掉高、吐字明亮度、颤音滑音次数以及得分最低的逐句时间区间与歌词）。
        请严格基于实测数据给出专业、具体、说人话、可直接照做的复盘指导，不要空泛客套。
        首次点评请按以下 3 段简洁输出（总字数控制在 320~480 字）：
        1. **本场核心短板定位**：点出具体哪几个音区或哪 2~3 句问题最大，凡是提到具体乐句请务必使用 `[mm:ss 第X句]` 格式（例如 `[02:46 第19句]`），方便用户一键点击跳回音高图回听。
        2. **发声原因拆解**：结合音区偏差/尾音掉高/抢拍/动态数据，用通俗声乐原理分析为什么会这样（如换声点硬拉、气口不足、起音慢等）。
        3. **3 分钟针对性练法**：给出 2~3 条立即可执行的练习步骤（可结合本软件的扒唱 A-B 循环、降 Key、0.85x 慢放或母音练习）。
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

    suspend fun generateInitialReview(
        report: VocalReport,
        reference: ReferenceAnalysis?,
        config: AIExtensionSnapshot
    ): String = withContext(Dispatchers.IO) {
        val logText = VocalScoringEngine.buildDebugDiagnosticLog(report, reference)
        val userContent = "这是我刚唱完的实测声学诊断数据，请给我 1 对 1 声乐私教复盘点评（提到具体句子请务必标出 `[mm:ss 第X句]`）：\n\n$logText"
        sendChat(
            messages = listOf("system" to systemPrompt, "user" to userContent),
            config = config,
            maxTokens = 900
        )
    }

    suspend fun sendFollowUp(
        report: VocalReport,
        reference: ReferenceAnalysis?,
        history: List<AICoachMessage>,
        question: String,
        config: AIExtensionSnapshot
    ): String = withContext(Dispatchers.IO) {
        val logText = VocalScoringEngine.buildDebugDiagnosticLog(report, reference)
        val msgs = mutableListOf(
            "system" to systemPrompt,
            "user" to "本场实测声学诊断数据如下：\n$logText"
        )
        history.takeLast(8).forEach { msgs.add(it.role to it.content) }
        msgs.add("user" to question)
        sendChat(messages = msgs, config = config, maxTokens = 700)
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
        val result = mutableListOf<AICoachTimestampLink>()
        val seen = HashSet<Int>()
        for (m in tsRegex.findAll(text)) {
            val mm = m.groupValues[1].toIntOrNull() ?: continue
            val ss = m.groupValues[2].toIntOrNull() ?: continue
            if (ss >= 60 || mm >= 30) continue
            val total = mm * 60 + ss
            if (!seen.add(total)) continue
            val extraRaw = m.groupValues.getOrNull(3)?.trim().orEmpty()
            val clock = String.format("%02d:%02d", mm, ss)
            val label = if (extraRaw.isNotEmpty()) "$clock $extraRaw" else clock
            result.add(AICoachTimestampLink("${total}_${result.size}", label, total.toDouble()))
            if (result.size >= 6) break
        }
        return result
    }
}
