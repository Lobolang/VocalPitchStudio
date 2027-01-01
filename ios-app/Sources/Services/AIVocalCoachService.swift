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

    /// 构建给私教的完整输入（顶部附明确中文六维实得分核对表 + 底部 mm:ss 时刻表，彻底杜绝大模型把 E 感情误读成气息或照抄原始秒数）
    public static func buildCoachInputLog(report: VocalReport, reference: ReferenceAnalysis?) -> String {
        let d = report.dimensions
        let dimList: [(name: String, pct: Int, pts: Int, maxPts: Int)] = [
            ("音准（Pitch）", Int(d.pitch.rounded()), Int((d.pitch * 3.0).rounded()), 300),
            ("节奏（Rhythm）", Int(d.rhythm.rounded()), Int((d.rhythm * 2.0).rounded()), 200),
            ("感情（Expression）", Int(d.expression.rounded()), Int((d.expression * 1.5).rounded()), 150),
            ("气息（Breath）", Int(d.breathStability.rounded()), Int((d.breathStability * 1.5).rounded()), 150),
            ("吐字（Articulation）", Int(d.articulation.rounded()), Int(d.articulation.rounded()), 100),
            ("技巧（Techniques）", Int(d.techniques.rounded()), Int(d.techniques.rounded()), 100),
        ]
        let sortedDims = dimList.sorted { $0.pct < $1.pct }
        let weakest = sortedDims.first
        let strongest = sortedDims.last

        var headerLines: [String] = [
            "=== 本场六维实得分核对表（引用任何维度名称与分值必须 100% 以此表为准，严禁混淆感情/气息或百分制/分项满分）===",
            "歌曲：\(report.title) | 综合总分：\(report.totalScore1000)/1000（\(report.grade) 级）| 覆盖完整度：\(Int(d.completeness.rounded()))%",
        ]
        for item in dimList {
            headerLines.append("- \(item.name)：实得 \(item.pts)/\(item.maxPts) 分（百分制 \(item.pct)/100 分）")
        }
        if let w = weakest, let s = strongest {
            headerLines.append("【本场最低分维度】：\(w.name)（百分制 \(w.pct)/100，实得 \(w.pts)/\(w.maxPts)）｜【本场最高分维度】：\(s.name)（百分制 \(s.pct)/100，实得 \(s.pts)/\(s.maxPts)）")
        }
        headerLines.append("")

        var base = headerLines.joined(separator: "\n") + VocalScoringEngine.buildDebugDiagnosticLog(report: report, reference: reference)
        let worst = report.phrases.sorted { $0.score < $1.score }.prefix(8)
        if !worst.isEmpty {
            var tableLines: [String] = ["", "--- 待改进乐句 mm:ss 时刻表（引用时请直接使用方括号内格式）---"]
            for p in worst {
                let clock = formatClock(p.startTime)
                let lyr = p.lyric.isEmpty ? "(无歌词)" : p.lyric
                let rhythmDir = p.onsetOffsetMs > 80 ? "拖拍" : (p.onsetOffsetMs < -80 ? "抢拍" : "节拍稳")
                tableLines.append(String(
                    format: "[%@ 第%d句] 得分 %.0f | 音准 %.0f(偏差 %+.0f¢) | 节奏 %.0f(%@ %+.0fms) | 气息 %.0f | 覆盖 %.0f%% | 歌词：%@",
                    clock, p.phraseIndex + 1, p.score, p.pitchScore, p.signedCentBias, p.rhythmScore, rhythmDir, p.onsetOffsetMs, p.stabilityScore, p.coverage * 100.0, lyr
                ))
            }
            base += "\n" + tableLines.joined(separator: "\n")
        }
        return base
    }

    /// 生成首次 1 对 1 结构化声乐点评
    public static func generateInitialReview(
        report: VocalReport,
        reference: ReferenceAnalysis?,
        config: AIExtensionSnapshot
    ) async throws -> String {
        let logText = buildCoachInputLog(report: report, reference: reference)
        let userContent = """
        这是我刚唱完的实测声学诊断数据，请给我 1 对 1 声乐私教复盘点评（提到具体句子请务必标出 `[mm:ss 第X句]`，不要使用原始秒数和英文日志缩写）：

        \(logText)
        """
        return try await sendChat(
            messages: [
                .init(role: "system", content: systemPrompt),
                .init(role: "user", content: userContent),
            ],
            config: config,
            maxTokens: 950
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
        let logText = buildCoachInputLog(report: report, reference: reference)
        var msgs: [ChatReq.Msg] = [
            .init(role: "system", content: systemPrompt),
            .init(role: "user", content: "本场实测声学诊断数据如下：\n\(logText)"),
        ]
        for h in history.suffix(8) {
            msgs.append(.init(role: h.role, content: h.content))
        }
        msgs.append(.init(role: "user", content: question))
        return try await sendChat(messages: msgs, config: config, maxTokens: 750)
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

    public static func formatClock(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    /// 解析私教回复中的所有时间跳转标签：
    /// 同时兼容 `[03:04 第33句]`、`03:04` 以及大模型偶尔输出的原始秒数 `[184.2 第33句]` / `[184.2s 第33句]`
    public static func extractTimestampLinks(from text: String) -> [AICoachTimestampLink] {
        struct RawHit {
            let location: Int
            let seconds: Double
            let label: String
        }

        let ns = text as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        var hits: [RawHit] = []

        // 1. 标准 [mm:ss 第X句] 或 mm:ss
        let clockPattern = #"\[?(\d{1,2}):(\d{2})(?:\s*(第\s*\d+\s*句))?\]?"#
        if let regex = try? NSRegularExpression(pattern: clockPattern) {
            for m in regex.matches(in: text, range: fullRange) {
                guard m.numberOfRanges >= 3 else { continue }
                guard let mm = Int(ns.substring(with: m.range(at: 1))),
                      let ss = Int(ns.substring(with: m.range(at: 2))),
                      ss < 60, mm < 40 else { continue }
                let total = Double(mm * 60 + ss)
                let extra: String
                if m.numberOfRanges >= 4, m.range(at: 3).location != NSNotFound {
                    extra = " " + ns.substring(with: m.range(at: 3)).replacingOccurrences(of: " ", with: "")
                } else {
                    extra = ""
                }
                let clock = String(format: "%02d:%02d", mm, ss)
                hits.append(RawHit(location: m.range.location, seconds: total, label: "\(clock)\(extra)"))
            }
        }

        // 2. 兼容原始秒数 [184.2 第33句] / [184.2s 第33句] / [184.2-191.5s]
        let secPattern = #"\[(\d{1,4}(?:\.\d+)?)\s*(?:s|秒)?(?:\s*[-–]\s*\d{1,4}(?:\.\d+)?s?)?(?:\s*(第\s*\d+\s*句))?\]"#
        if let regex = try? NSRegularExpression(pattern: secPattern) {
            for m in regex.matches(in: text, range: fullRange) {
                guard m.numberOfRanges >= 2 else { continue }
                let secToken = ns.substring(with: m.range(at: 1))
                let fullMatch = ns.substring(with: m.range)
                // 避免误匹配纯数字如 [1]
                let hasMarker = secToken.contains(".") || fullMatch.contains("s") || fullMatch.contains("秒") || fullMatch.contains("第")
                guard hasMarker, let secVal = Double(secToken), secVal >= 0 && secVal <= 1800 else { continue }
                let extra: String
                if m.numberOfRanges >= 3, m.range(at: 2).location != NSNotFound {
                    extra = " " + ns.substring(with: m.range(at: 2)).replacingOccurrences(of: " ", with: "")
                } else {
                    extra = ""
                }
                hits.append(RawHit(location: m.range.location, seconds: secVal, label: "\(formatClock(secVal))\(extra)"))
            }
        }

        hits.sort { $0.location < $1.location }

        var result: [AICoachTimestampLink] = []
        for hit in hits {
            // 同 2 秒内去重，若后者带“第X句”而前者不带则优先升级标签
            if let dupIdx = result.firstIndex(where: { abs($0.seconds - hit.seconds) < 2.0 }) {
                if !result[dupIdx].label.contains("第") && hit.label.contains("第") {
                    result[dupIdx] = AICoachTimestampLink(id: result[dupIdx].id, label: hit.label, seconds: hit.seconds)
                }
                continue
            }
            result.append(AICoachTimestampLink(
                id: "\(Int(hit.seconds.rounded()))_\(result.count)",
                label: hit.label,
                seconds: hit.seconds
            ))
            if result.count >= 8 { break }
        }
        return result
    }
}
