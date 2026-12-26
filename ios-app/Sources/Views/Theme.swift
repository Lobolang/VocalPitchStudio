import SwiftUI

/// 魅 KTV 暗黑霓虹玻璃态视觉主题
enum KTVTheme {
    static let bgTop = Color(red: 0.09, green: 0.08, blue: 0.22)
    static let bgBottom = Color(red: 0.03, green: 0.05, blue: 0.09)
    static let cardBg = Color.white.opacity(0.06)
    static let cardBorder = Color.white.opacity(0.14)

    static let neonPink = Color(red: 0.96, green: 0.30, blue: 0.62)
    static let neonCyan = Color(red: 0.22, green: 0.74, blue: 0.97)
    static let neonGreen = Color(red: 0.20, green: 0.88, blue: 0.56)
    static let neonAmber = Color(red: 0.98, green: 0.74, blue: 0.18)
    static let neonRed = Color(red: 0.97, green: 0.36, blue: 0.36)

    static var backgroundGradient: LinearGradient {
        LinearGradient(colors: [bgTop, bgBottom], startPoint: .topTrailing, endPoint: .bottomLeading)
    }

    static var accentGradient: LinearGradient {
        LinearGradient(colors: [neonPink, neonCyan], startPoint: .leading, endPoint: .trailing)
    }

    static func color(forGrade grade: String) -> Color {
        switch grade {
        case "SSS", "SS": return neonPink
        case "S": return neonCyan
        case "A": return neonGreen
        case "B": return neonAmber
        default: return neonRed
        }
    }

    static func color(forCentError absCents: Double) -> Color {
        if absCents <= 25 { return neonGreen }
        if absCents <= 60 { return neonAmber }
        return neonRed
    }
}

struct GlassCard<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .padding(16)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(KTVTheme.cardBg)
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(KTVTheme.cardBorder, lineWidth: 1)
                    )
            )
    }
}
