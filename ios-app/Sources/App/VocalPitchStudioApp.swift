import SwiftUI

@main
struct VocalPitchStudioApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var libraryStore = SongLibraryStore()
    @State private var audioEngine = AudioEngineManager()

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environment(libraryStore)
                .environment(audioEngine)
                .preferredColorScheme(.dark)
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        ScreenAwakeKeeper.reapply(forceRefresh: true)
                    }
                }
        }
    }
}
