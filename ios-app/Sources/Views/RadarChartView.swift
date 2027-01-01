import SwiftUI

/// 纯 SwiftUI 矢量 6 维唱功雷达图（支持动画展开与维度得分标注）
struct RadarChartView: View {
    let dimensions: DimensionScores
    @State private var revealProgress: CGFloat = 0.0

    var body: some View {
        let items = dimensions.radarItems
        GeometryReader { geo in
            let size = min(geo.size.width, geo.size.height)
            let center = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            let radius = size * 0.34

            ZStack {
                // 4 层六边形网格
                ForEach([0.25, 0.5, 0.75, 1.0], id: \.self) { level in
                    polygonPath(center: center, radius: radius * level, count: items.count)
                        .stroke(Color.white.opacity(0.14), lineWidth: 1)
                }

                // 轴线
                Path { path in
                    for i in 0..<items.count {
                        let p = point(center: center, radius: radius, index: i, total: items.count)
                        path.move(to: center)
                        path.addLine(to: p)
                    }
                }
                .stroke(Color.white.opacity(0.15), lineWidth: 1)

                // 数据多边形填充与描边
                let dataPath = dataPolygonPath(
                    center: center,
                    radius: radius,
                    scores: items.map { $0.score * Double(revealProgress) }
                )
                dataPath
                    .fill(
                        LinearGradient(
                            colors: [KTVTheme.neonPink.opacity(0.55), KTVTheme.neonCyan.opacity(0.45)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                dataPath
                    .stroke(KTVTheme.neonCyan, lineWidth: 2.5)

                // 顶点圆点
                ForEach(0..<items.count, id: \.self) { i in
                    let ratio = max(0.05, (items[i].score / 100.0) * Double(revealProgress))
                    let pt = point(center: center, radius: radius * ratio, index: i, total: items.count)
                    Circle()
                        .fill(KTVTheme.neonCyan)
                        .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
                        .frame(width: 8, height: 8)
                        .position(pt)
                }

                // 维度标签与数值
                ForEach(0..<items.count, id: \.self) { i in
                    let pt = point(center: center, radius: radius * 1.28, index: i, total: items.count)
                    VStack(spacing: 1) {
                        Text(items[i].label)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.85))
                        Text("\(Int(items[i].score.rounded()))")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(KTVTheme.neonCyan)
                    }
                    .position(pt)
                }
            }
            .drawingGroup()
        }
        .onAppear {
            withAnimation(.spring(response: 0.85, dampingFraction: 0.72)) {
                revealProgress = 1.0
            }
        }
    }

    private func point(center: CGPoint, radius: CGFloat, index: Int, total: Int) -> CGPoint {
        let angle = -Double.pi / 2.0 + (2.0 * Double.pi * Double(index) / Double(total))
        return CGPoint(
            x: center.x + radius * CGFloat(cos(angle)),
            y: center.y + radius * CGFloat(sin(angle))
        )
    }

    private func polygonPath(center: CGPoint, radius: CGFloat, count: Int) -> Path {
        Path { path in
            for i in 0..<count {
                let p = point(center: center, radius: radius, index: i, total: count)
                if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
            }
            path.closeSubpath()
        }
    }

    private func dataPolygonPath(center: CGPoint, radius: CGFloat, scores: [Double]) -> Path {
        Path { path in
            for (i, score) in scores.enumerated() {
                let ratio = max(0.05, min(1.0, score / 100.0))
                let p = point(center: center, radius: radius * ratio, index: i, total: scores.count)
                if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
            }
            path.closeSubpath()
        }
    }
}
