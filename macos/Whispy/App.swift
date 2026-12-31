import SwiftUI
import WhispyKit

@main
struct WhispyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup("Whispy", id: "dashboard") {
            MainWindowView()
                .environmentObject(appDelegate.appState)
                .environmentObject(appDelegate.permissions)
                .environmentObject(appDelegate.dictionary)
                .environmentObject(appDelegate.launchAtLogin)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 920, height: 600)

        Settings {
            SettingsView()
                .environmentObject(appDelegate.appState)
                .environmentObject(appDelegate.permissions)
                .environmentObject(appDelegate.dictionary)
                .environmentObject(appDelegate.launchAtLogin)
        }

        MenuBarExtra {
            MenuBarView()
                .environmentObject(appDelegate.appState)
                .environmentObject(appDelegate.permissions)
                .environmentObject(appDelegate.dictionary)
                .environmentObject(appDelegate.launchAtLogin)
        } label: {
            Image(nsImage: MenuBarBreathImage.make(isRecording: menuBarShowsRecording))
                .overlay(DashboardOpener().allowsHitTesting(false))
        }
        .menuBarExtraStyle(.window)
    }

    private var menuBarShowsRecording: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--preview-menubar-recording") {
            return true
        }
        #endif
        return appDelegate.appState.isRecording
    }
}

/// SwiftUI bridge that AppKit code reaches via NotificationCenter to programmatically
/// open the dashboard `WindowGroup`. Mounted as an overlay in the always-alive
/// menubar label so `AppDelegate` can open the Logbook window via NotificationCenter.
struct DashboardOpener: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onReceive(NotificationCenter.default.publisher(for: .whispyOpenDashboard)) { _ in
                openWindow(id: "dashboard")
            }
    }
}
