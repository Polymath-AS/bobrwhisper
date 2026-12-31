import SwiftUI
import WhispyKit

@main
struct WhispyApp: App {
    @StateObject private var appState = AppState()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        #if targetEnvironment(simulator)
        setenv("GGML_METAL_DISABLE", "1", 1)
        #endif
        let result = whispy_init()
        guard result == 0 else {
            fatalError("Failed to initialize Whispy core")
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(appState)
                .onOpenURL { url in
                    appState.handleIncomingURL(url)
                }
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .background:
                        appState.handleSceneBackgrounded()
                    case .active:
                        appState.handleSceneActive()
                    default:
                        break
                    }
                }
        }
    }
}
