import SwiftUI

struct RootTabView: View {
    @State private var selectedTab: Int = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            LiveTunerView()
                .tabItem {
                    Label("练声仪", systemImage: "waveform.path.ecg")
                }
                .tag(0)

            SongLibraryView()
                .tabItem {
                    Label("曲库K歌", systemImage: "music.mic")
                }
                .tag(1)

            HistoryView()
                .tabItem {
                    Label("唱功报告", systemImage: "chart.bar.doc.horizontal")
                }
                .tag(2)

            AIExtensionsHubView()
                .tabItem {
                    Label("AI 扩展", systemImage: "sparkles")
                }
                .tag(3)
        }
        .tint(KTVTheme.neonPink)
    }
}
