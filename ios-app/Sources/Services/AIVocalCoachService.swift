import Foundation

/// AI 声乐私教对话消息
public struct AICoachMessage: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let role: String // "user" | "assistant"
    public let content: String
    public let timestamp: Date

    public init(id: UUID = UUID(), role: String, content: String, timestamp: Date = Date()) {
        self.id = id
        self.role = role
        self.content = content
        self.timestamp = timestamp
    }
}

/// 从 AI 私教回复中解析出的可点击时间跳转标签（如 `[02:46 第19句]`）
public struct AICoachTimestampLink: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let seconds: Double
}

/// OpenAI Chat Completions 兼容大模型声乐私教客户端（零第三方中转，直连用户配置的 API）
public enum AIVocalCoachService {
    private struct ChatReq: Encodable {
        let model: String
        let messages: [Msg]
        let temperature: Double
        let max_tokens: Int

        struct Msg: Encodable {
            let role: String
            let content: String
        }
    }

    private struct ChatResp: Decodable {
        let choices: [Choice]?
        let error: ErrObj?

        struct Choice: Decodable {
            let message: Msg?
            struct Msg: Decodable {
                let content: String?
            }
        }
        struct ErrObj: Decodable {
            let message: String?
        }
    }

    private static let systemPrompt = """
    你是一位拥有 15 年流行声乐教学经验的 1 对 1 声乐私教。用户刚唱完一首歌，系统附带了完整的实测声学诊断数据（1000分制六维得分、分音区音分偏差、节奏抢拖拍、气息掉高、吐字明亮度、颤音滑音次数以及得分最低的逐句时间区间与歌词）。
    请严格基于实测数据给出专业、具体、说人话、可直接照做的复盘指导，不要空泛客套。
    首次点评请按以下 3 段简洁输出（总字数控制在 320~480 字）：
    1. **本场核心短板定位**：点出具体哪几个音区或哪 2~3 句问题最大，凡是提到具体乐句请务必使用 `[mm:ss 第X句]` 格式（例如 `[02:46 第19句]`），方便用户一键点击跳回音高图回听。
    2. **发声原因拆解**：结合音区偏差/尾音掉高/抢拍/动态数据，用通俗声乐原理分析为什么会这样（如换声点硬拉、气口不足、起音慢等）。
    3. **3 分钟针对性练法**：给出 2~3 条立即可执行的练习步骤（可结合本软件的扒唱 A-B 循环、降 Key、0.85x 慢放或母音练习）。
    """

    public static func normalizedEndpoint(from baseURL: String) throws -> URL {
        var trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        if !trimmed.hasSuffix("/chat/completions") {
            trimmed += "/chat/completions"
        }
        guard let url = URL(string: trimmed), url.scheme == "http" || url.scheme == "https" else {
            throw NSError(domain: "AIVocalCoach", code: -1, userInfo: [NSLocalizedDescriptionKey: "API Base URL 格式无效，请以 https:// 开头"])
        }
        return url
    }

    /// 连通性测试
    public static func testConnection(config: AIExtensionSnapshot) async throws -> String {
        guard config.isCoachConfigured else {
            throw NSError(domain: "AIVocalCoach", code: -2, userInfo: [NSLocalizedDescriptionKey: "请先填写 Base URL、模型名与 API Key"])
        }
        let t0 = Date()
        let reply = try await sendChat(
            messages: [
                .init(role: "user", content: "请只回复 OK")
            ],
            config: config,
            maxTokens: 16
        )
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        return "✓ 连接成功（\(ms)ms · \(reply.prefix(16))）"
    }

    /// 生成首次 1 对 1 结构化声乐点评
    public static func generateInitialReview(
        report: VocalReport,
        reference: ReferenceAnalysis?,
        config: AIExtensionSnapshot
    ) async throws -> String {
        let logText = VocalScoringEngine.buildDebugDiagnosticLog(report: report, reference: reference)
        let userContent = """
        这是我刚唱完的实测声学诊断数据，请给我 1 对 1 声乐私教复盘点评（提到具体句子请务必标出 `[mm:ss 第X句]`）：

        \(logText)
        """
        return try await sendChat(
            messages: [
                .init(role: "system", content: systemPrompt),
                .init(role: "user", content: userContent),
            ],
            config: config,
            maxTokens: 900
        )
    }

    /// 多轮继续追问私教
    public static func sendFollowUp(
        report: VocalReport,
        reference: ReferenceAnalysis?,
        history: [AICoachMessage],
        question: String,
        config: AIExtensionSnapshot
    ) async throws -> String {
        let logText = VocalScoringEngine.buildDebugDiagnosticLog(report: report, reference: reference)
        var msgs: [ChatReq.Msg] = [
            .init(role: "system", content: systemPrompt),
            .init(role: "user", content: "本场实测声学诊断数据如下：\n\(logText)"),
        ]
        for h in history.suffix(8) {
            msgs.append(.init(role: h.role, content: h.content))
        }
        msgs.append(.init(role: "user", content: question))
        return try await sendChat(messages: msgs, config: config, maxTokens: 700)
    }

    private static func sendChat(
        messages: [ChatReq.Msg],
        config: AIExtensionSnapshot,
        maxTokens: Int
    ) async throws -> String {
        guard config.isCoachConfigured else {
            throw NSError(domain: "AIVocalCoach", code: -2, userInfo: [NSLocalizedDescriptionKey: "请先在「✨ AI 扩展」中配置大模型 API Key"])
        }
        let url = try normalizedEndpoint(from: config.coachBaseURL)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 45
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(config.coachAPIKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")

        let payload = ChatReq(
            model: config.coachModelName.trimmingCharacters(in: .whitespacesAndNewlines),
            messages: messages,
            temperature: 0.45,
            max_tokens: maxTokens
        )
        req.httpBody = try JSONEncoder().encode(payload)

        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0

        if let parsed = try? JSONDecoder().decode(ChatResp.self, from: data) {
            if let errMsg = parsed.error?.message, !errMsg.isEmpty {
                throw NSError(domain: "AIVocalCoach", code: status, userInfo: [NSLocalizedDescriptionKey: "API 返回错误(\(status))：\(errMsg)"])
            }
            if let content = parsed.choices?.first?.message?.content?.trimmingCharacters(in: .whitespacesAndNewlines), !content.isEmpty {
                return content
            }
        }
        if status < 200 || status >= 300 {
            let bodyStr = String(data: data.prefix(240), encoding: .utf8) ?? ""
            throw NSError(domain: "AIVocalCoach", code: status, userInfo: [NSLocalizedDescriptionKey: "请求失败 HTTP \(status)：\(bodyStr)"])
        }
        throw NSError(domain: "AIVocalCoach", code: -3, userInfo: [NSLocalizedDescriptionKey: "大模型未返回有效文本内容"])
    }

    /// 解析私教回复中的所有 `[mm:ss ...]` 或 `mm:ss` 时间戳为可点击跳转标签
    public static func extractTimestampLinks(from text: String) -> [AICoachTimestampLink] {
        let pattern = #"\[?(\d{1,2}):(\d{2})(?:\s*([^\]]{0,10}))?\]?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))

        var result: [AICoachTimestampLink] = []
        var seenSec = Set<Int>()
        for m in matches {
            guard m.numberOfRanges >= 3 else { continue }
            let minStr = ns.substring(with: m.range(at: 1))
            let secStr = ns.substring(with: m.range(at: 2))
            guard let mm = Int(minStr), let ss = Int(secStr), ss < 60, mm < 30 else { continue }
            let total = mm * 60 + ss
            if seenSec.contains(total) { continue }
            seenSec.insert(total)

            let extra: String
            if m.numberOfRanges >= 4 && m.range(at: 3).location != NSNotFound {
                let rawExtra = ns.substring(with: m.range(at: 3)).trimmingCharacters(in: .whitespacesAndNewlines)
                extra = rawExtra.isEmpty ? "" : " \(rawExtra)"
            } else {
                extra = ""
            }
            let clock = String(format: "%02d:%02d", mm, ss)
            result.append(AICoachTimestampLink(
                id: "\(total)_\(result.count)",
                label: "\(clock)\(extra)",
                seconds: Double(total)
            ))
            if result.count >= 6 { break }
        }
        return result
    }
}
