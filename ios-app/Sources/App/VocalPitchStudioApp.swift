import SwiftUI

@main
struct VocalPitchStudioApp: App {
    @State private var libraryStore = SongLibraryStore()
    @State private var audioEngine = AudioEngineManager()

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environment(libraryStore)
                .environment(audioEngine)
                .preferredColorScheme(.dark)
        }
    }
}
