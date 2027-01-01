import SwiftUI

/// 解析后的 AI 私教 Markdown 结构化块
public enum AICoachMarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case bullet(indent: Int, text: String)
    case numbered(index: String, text: String)
    case quote(text: String)
    case divider
    case paragraph(text: String)
}

/// 行内富文本片段
public enum AICoachInlineSpan: Equatable, Sendable {
    case plain(String)
    case bold(String)
    case italic(String)
    case code(String)
    case timestamp(String)
}

/// 轻量级、零崩溃的纯 Swift Markdown 块级 + 行内解析器（专为深色声乐私教卡片设计）
public enum AICoachMarkdownParser {
    private static let secInlineRegex = try? NSRegularExpression(
        pattern: #"\[(\d{1,4}(?:\.\d+)?)\s*(?:s|秒)?(?:\s*(第\s*\d+\s*句))?\]"#
    )
    private static let clockInlineRegex = try? NSRegularExpression(
        pattern: #"\[(\d{1,2}:\d{2}(?:\s*第\s*\d+\s*句)?)\]"#
    )

    public static func parseBlocks(_ markdown: String) -> [AICoachMarkdownBlock] {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var blocks: [AICoachMarkdownBlock] = []
        var paragraphBuffer: [String] = []

        func flushParagraph() {
            guard !paragraphBuffer.isEmpty else { return }
            let joined = paragraphBuffer.joined(separator: "\n")
            blocks.append(.paragraph(text: joined))
            paragraphBuffer.removeAll(keepingCapacity: true)
        }

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flushParagraph()
                continue
            }

            // 1. 分割线 --- / *** / ___
            let noSpace = trimmed.replacingOccurrences(of: " ", with: "")
            if noSpace.count >= 3 && (
                noSpace.allSatisfy({ $0 == "-" }) ||
                noSpace.allSatisfy({ $0 == "*" }) ||
                noSpace.allSatisfy({ $0 == "_" })
            ) {
                flushParagraph()
                blocks.append(.divider)
                continue
            }

            // 2. 标题 # / ## / ### / ####
            if trimmed.hasPrefix("#") {
                var level = 0
                for ch in trimmed {
                    if ch == "#" { level += 1 } else { break }
                }
                if level >= 1 && level <= 4 {
                    let rest = trimmed.dropFirst(level).trimmingCharacters(in: .whitespaces)
                    if !rest.isEmpty {
                        flushParagraph()
                        blocks.append(.heading(level: min(3, level), text: rest))
                        continue
                    }
                }
            }

            // 3. 引用 > ...
            if trimmed.hasPrefix(">") {
                let rest = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty {
                    flushParagraph()
                    blocks.append(.quote(text: rest))
                    continue
                }
            }

            // 4. 无序列表 - / * / •
            let leadingSpaces = rawLine.prefix(while: { $0 == " " || $0 == "\t" }).count
            if let bulletRest = stripBulletPrefix(trimmed) {
                flushParagraph()
                blocks.append(.bullet(indent: leadingSpaces >= 2 ? 1 : 0, text: bulletRest))
                continue
            }

            // 5. 有序列表 1. / 2)
            if let (num, rest) = stripNumberedPrefix(trimmed) {
                flushParagraph()
                blocks.append(.numbered(index: num, text: rest))
                continue
            }

            // 6. 普通段落行
            paragraphBuffer.append(trimmed)
        }
        flushParagraph()
        return blocks
    }

    /// 将单行文本解析为加粗、斜体、行内标签与高亮时间戳片段（自动把 `[184.2 第33句]` 美化为 `[03:04 第33句]`）
    public static func parseInlineSpans(_ input: String) -> [AICoachInlineSpan] {
        let text = normalizeInlineTimestamps(input)
        let chars = Array(text)
        let n = chars.count
        var spans: [AICoachInlineSpan] = []
        var buf = ""
        var i = 0

        func flushPlain() {
            if !buf.isEmpty {
                spans.append(.plain(buf))
                buf = ""
            }
        }

        while i < n {
            // 1. 反引号行内代码 `...`
            if chars[i] == "`" {
                if let end = findChar("`", in: chars, from: i + 1) {
                    let inner = String(chars[(i + 1)..<end]).trimmingCharacters(in: .whitespaces)
                    if !inner.isEmpty {
                        flushPlain()
                        if isTimestampTag(inner) {
                            spans.append(.timestamp(cleanTimestampTag(inner)))
                        } else {
                            spans.append(.code(inner))
                        }
                        i = end + 1
                        continue
                    }
                }
            }

            // 2. 加粗 **...**
            if i + 1 < n && chars[i] == "*" && chars[i + 1] == "*" {
                if let end = findDouble("*", in: chars, from: i + 2) {
                    let inner = String(chars[(i + 2)..<end])
                    if !inner.isEmpty {
                        flushPlain()
                        spans.append(.bold(inner))
                        i = end + 2
                        continue
                    }
                }
            }

            // 3. 高亮时间标签 [03:04 第33句]
            if chars[i] == "[" {
                if let end = findChar("]", in: chars, from: i + 1), end - i <= 20 {
                    let inner = String(chars[(i + 1)..<end])
                    if isTimestampTag("[\(inner)]") {
                        flushPlain()
                        spans.append(.timestamp(cleanTimestampTag(inner)))
                        i = end + 1
                        continue
                    }
                }
            }

            // 4. 斜体 *...*（避免吞掉孤立星号）
            if chars[i] == "*", (i + 1 < n && chars[i + 1] != " " && chars[i + 1] != "*") {
                if let end = findChar("*", in: chars, from: i + 1), end > i + 1 {
                    let inner = String(chars[(i + 1)..<end])
                    if !inner.contains("\n") {
                        flushPlain()
                        spans.append(.italic(inner))
                        i = end + 1
                        continue
                    }
                }
            }

            buf.append(chars[i])
            i += 1
        }
        flushPlain()
        return spans
    }

    /// 把原始秒数标签 `[184.2 第33句]` 自动美化为 `[03:04 第33句]`
    public static func normalizeInlineTimestamps(_ input: String) -> String {
        guard let regex = secInlineRegex else { return input }
        let ns = input as NSString
        let matches = regex.matches(in: input, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return input }

        let mutable = NSMutableString(string: input)
        for m in matches.reversed() {
            let full = ns.substring(with: m.range)
            let secStr = ns.substring(with: m.range(at: 1))
            let hasMarker = secStr.contains(".") || full.contains("s") || full.contains("秒") || full.contains("第")
            guard hasMarker, let val = Double(secStr), val >= 0 && val <= 1800 else { continue }
            let extra: String
            if m.numberOfRanges >= 3, m.range(at: 2).location != NSNotFound {
                extra = " " + ns.substring(with: m.range(at: 2)).replacingOccurrences(of: " ", with: "")
            } else {
                extra = ""
            }
            let replacement = "[\(AIVocalCoachService.formatClock(val))\(extra)]"
            mutable.replaceCharacters(in: m.range, with: replacement)
        }
        return mutable as String
    }

    private static func isTimestampTag(_ s: String) -> Bool {
        guard let regex = clockInlineRegex else { return false }
        let wrapped = s.hasPrefix("[") ? s : "[\(s)]"
        let ns = wrapped as NSString
        let m = regex.firstMatch(in: wrapped, range: NSRange(location: 0, length: ns.length))
        return m != nil && m!.range.length == ns.length
    }

    private static func cleanTimestampTag(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("[") { t.removeFirst() }
        if t.hasSuffix("]") { t.removeLast() }
        return t
    }

    private static func stripBulletPrefix(_ trimmed: String) -> String? {
        for prefix in ["- ", "* ", "+ ", "• "] {
            if trimmed.hasPrefix(prefix) {
                let rest = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                return rest.isEmpty ? nil : rest
            }
        }
        return nil
    }

    private static func stripNumberedPrefix(_ trimmed: String) -> (String, String)? {
        var idx = trimmed.startIndex
        var digits = ""
        while idx < trimmed.endIndex, trimmed[idx].isNumber, digits.count < 2 {
            digits.append(trimmed[idx])
            idx = trimmed.index(after: idx)
        }
        guard !digits.isEmpty, idx < trimmed.endIndex else { return nil }
        let sep = trimmed[idx]
        guard sep == "." || sep == ")" || sep == "、" else { return nil }
        let afterSep = trimmed.index(after: idx)
        let rest = String(trimmed[afterSep...]).trimmingCharacters(in: .whitespaces)
        guard !rest.isEmpty else { return nil }
        return (digits, rest)
    }

    private static func findChar(_ target: Character, in chars: [Character], from start: Int) -> Int? {
        var idx = start
        while idx < chars.count {
            if chars[idx] == target { return idx }
            idx += 1
        }
        return nil
    }

    private static func findDouble(_ target: Character, in chars: [Character], from start: Int) -> Int? {
        var idx = start
        while idx + 1 < chars.count {
            if chars[idx] == target && chars[idx + 1] == target { return idx }
            idx += 1
        }
        return nil
    }
}

/// 精美深色主题 Markdown 渲染视图（init 一次性预解析 + Equatable 防重算，滚动 120fps 零正则开销）
struct AICoachMarkdownView: View, Equatable {
    let markdown: String
    private let parsedBlocks: [AICoachMarkdownBlock]
    private let mixPurple = Color(red: 0.72, green: 0.45, blue: 0.98)

    init(markdown: String) {
        self.markdown = markdown
        self.parsedBlocks = AICoachMarkdownParser.parseBlocks(markdown)
    }

    static func == (lhs: AICoachMarkdownView, rhs: AICoachMarkdownView) -> Bool {
        lhs.markdown == rhs.markdown
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(parsedBlocks.enumerated()), id: \.offset) { idx, block in
                blockView(block, isFirst: idx == 0)
            }
        }
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func blockView(_ block: AICoachMarkdownBlock, isFirst: Bool) -> some View {
        switch block {
        case .heading(let level, let text):
            if level == 1 {
                VStack(alignment: .leading, spacing: 5) {
                    inlineText(text, baseSize: 15, baseWeight: .bold, baseColor: .white)
                    Rectangle()
                        .fill(LinearGradient(colors: [mixPurple.opacity(0.75), KTVTheme.neonCyan.opacity(0.4), .clear], startPoint: .leading, endPoint: .trailing))
                        .frame(height: 1.5)
                }
                .padding(.top, isFirst ? 0 : 6)
                .padding(.bottom, 2)
            } else if level == 2 {
                HStack(spacing: 7) {
                    Capsule()
                        .fill(LinearGradient(colors: [KTVTheme.neonPink, mixPurple, KTVTheme.neonCyan], startPoint: .top, endPoint: .bottom))
                        .frame(width: 3.5, height: 15)
                    inlineText(text, baseSize: 14, baseWeight: .bold, baseColor: Color(red: 0.88, green: 0.96, blue: 1.0))
                }
                .padding(.top, isFirst ? 2 : 9)
                .padding(.bottom, 1)
            } else {
                inlineText(text, baseSize: 13, baseWeight: .semibold, baseColor: KTVTheme.neonAmber)
                    .padding(.top, isFirst ? 0 : 5)
            }

        case .bullet(let indent, let text):
            HStack(alignment: .top, spacing: 7) {
                Circle()
                    .fill(indent == 0 ? KTVTheme.neonPink : KTVTheme.neonCyan.opacity(0.8))
                    .frame(width: indent == 0 ? 5 : 4, height: indent == 0 ? 5 : 4)
                    .padding(.top, 6.5)
                inlineText(text, baseSize: 13, baseWeight: .regular, baseColor: .white.opacity(0.90))
                    .lineSpacing(3.5)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, indent == 0 ? 2 : 14)

        case .numbered(let number, let text):
            HStack(alignment: .top, spacing: 8) {
                Text(number)
                    .font(.system(size: 10.5, weight: .bold, design: .rounded))
                    .foregroundStyle(KTVTheme.neonCyan)
                    .frame(width: 19, height: 19)
                    .background(KTVTheme.neonCyan.opacity(0.18), in: Circle())
                    .padding(.top, 1)
                inlineText(text, baseSize: 13, baseWeight: .regular, baseColor: .white.opacity(0.90))
                    .lineSpacing(3.5)
                    .fixedSize(horizontal: false, vertical: true)
            }

        case .quote(let text):
            HStack(alignment: .top, spacing: 8) {
                Rectangle()
                    .fill(mixPurple.opacity(0.75))
                    .frame(width: 2.5)
                inlineText(text, baseSize: 12.5, baseWeight: .regular, baseColor: .white.opacity(0.82))
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 5)
            .padding(.horizontal, 8)
            .background(mixPurple.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))

        case .divider:
            Rectangle()
                .fill(Color.white.opacity(0.10))
                .frame(height: 1)
                .padding(.vertical, 4)

        case .paragraph(let text):
            inlineText(text, baseSize: 13, baseWeight: .regular, baseColor: .white.opacity(0.90))
                .lineSpacing(3.5)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func inlineText(_ raw: String, baseSize: CGFloat, baseWeight: Font.Weight, baseColor: Color) -> Text {
        let spans = AICoachMarkdownParser.parseInlineSpans(raw)
        var composed = Text("")
        for span in spans {
            switch span {
            case .plain(let s):
                composed = composed + Text(s)
                    .font(.system(size: baseSize, weight: baseWeight))
                    .foregroundColor(baseColor)
            case .bold(let s):
                composed = composed + Text(s)
                    .font(.system(size: baseSize, weight: .bold))
                    .foregroundColor(.white)
            case .italic(let s):
                composed = composed + Text(s)
                    .font(.system(size: baseSize, weight: baseWeight).italic())
                    .foregroundColor(baseColor)
            case .code(let s):
                composed = composed + Text(s)
                    .font(.system(size: baseSize - 0.5, weight: .semibold, design: .rounded))
                    .foregroundColor(KTVTheme.neonAmber)
            case .timestamp(let s):
                composed = composed + Text("[\(s)]")
                    .font(.system(size: baseSize - 0.5, weight: .bold, design: .monospaced))
                    .foregroundColor(KTVTheme.neonCyan)
            }
        }
        return composed
    }
}
