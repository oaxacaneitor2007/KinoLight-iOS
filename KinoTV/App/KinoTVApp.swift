import SwiftUI
import AVFoundation

@main
struct KinoTVApp: App {
    @StateObject private var store = PluginStore()
    @StateObject private var ui = UIState()
    @StateObject private var m3u = M3UStore()

    init() {
        // Cache de imagenes y respuestas mas grande para desplazarse con fluidez.
        URLCache.shared = URLCache(memoryCapacity: 64 << 20, diskCapacity: 256 << 20)
        try? AVAudioSession.sharedInstance().setCategory(.playback)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .environmentObject(ui)
                .environmentObject(m3u)
                .preferredColorScheme(.dark)
                .task { await store.load() }
                .onOpenURL { url in store.handleIncoming(url) }
        }
    }
}
