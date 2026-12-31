import AppKit
import Combine
import SwiftUI
import Carbon.HIToolbox
import WhispyKit

class AppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    let appState = AppState()
    let permissions = PermissionsCoordinator()
    let dictionary = DictionaryStore()
    let launchAtLogin = LaunchAtLoginController()
    let hotKeyController = GlobalHotKeyController()

    private var accessibilityCancellable: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Initialize Zig core
        let result = whispy_init()
        guard result == 0 else {
            fatalError("Failed to initialize Whispy core")
        }

        // Create app with runtime config
        appState.createApp()
        appState.overlayController = OverlayPanelController(appState: appState)

        // Register global CGEventTap hotkey state machine (with NSEvent fallback)
        setupHotkey()

        // Onboarding lives inside the dashboard window now. If permissions
        // need attention on launch, flip the coordinator into onboarding mode
        // and ask SwiftUI to open the dashboard so the user actually sees it.
        #if DEBUG
        let skipAutoOnboarding = ProcessInfo.processInfo.arguments.contains("--show-dashboard")
        #else
        let skipAutoOnboarding = false
        #endif

        if skipAutoOnboarding {
            DispatchQueue.main.async { [weak self] in
                self?.openDashboardWindow()
            }
        } else if permissions.shouldAutoShowOnLaunch {
            permissions.beginOnboarding()
            DispatchQueue.main.async { [weak self] in
                self?.openDashboardWindow()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        accessibilityCancellable?.cancel()
        accessibilityCancellable = nil
        hotKeyController.stop()
        appState.destroyApp()
        whispy_deinit()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    private func setupHotkey() {
        appState.onRecordingEnded = { [weak self] in
            self?.hotKeyController.processor.syncExternalRecordingEnded()
        }

        hotKeyController.isRecordingProvider = { [weak self] in
            self?.appState.isRecording ?? false
        }

        hotKeyController.onAction = { [weak self] action in
            guard let self else { return }
            switch action {
            case .none:
                break
            case let .startRecording(locked):
                self.appState.startRecording(locked: locked)
            case .stopRecording:
                self.appState.stopRecording()
            case let .cancelRecording(silent):
                self.appState.cancelRecording(silent: silent)
            case .pasteLastDictation:
                self.appState.pasteLastDictation()
            }
        }

        hotKeyController.start()

        // Automatically upgrade from NSEvent fallback to swallowing CGEventTap
        // the instant Accessibility permission flips on in System Settings.
        accessibilityCancellable = permissions.$accessibility
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                if state == .granted {
                    self?.hotKeyController.upgradeToEventTapIfPossible()
                }
            }
    }

    /// Open (or focus) the dashboard `WindowGroup`. Used on launch when
    /// onboarding needs to run, and from the menubar's "Open Dashboard" entry.
    /// Walks the existing window list first to focus an already-open dashboard
    /// instead of leaning on SwiftUI to create a duplicate.
    func openDashboardWindow() {
        permissions.refresh()
        NSApp.activate(ignoringOtherApps: true)

        for window in NSApplication.shared.windows
        where window.identifier?.rawValue == "dashboard" {
            window.makeKeyAndOrderFront(nil)
            return
        }

        // SwiftUI registers the WindowGroup with id "dashboard" via a
        // discoverable URL handler under the hood. The standard
        // `NSWorkspace.OpenConfiguration` route does not work for in-process
        // scenes, so post a notification that the SwiftUI commands listener
        // (in `App.swift`) acts on.
        NotificationCenter.default.post(
            name: .whispyOpenDashboard,
            object: nil
        )
    }

    /// Reset the "I've completed onboarding" flag and re-show the dashboard
    /// in onboarding mode. Bound to the menubar / settings re-run actions.
    func relaunchOnboarding() {
        permissions.resetOnboarding()
        permissions.beginOnboarding()
        openDashboardWindow()
    }
}

extension Notification.Name {
    /// Posted by `AppDelegate.openDashboardWindow` when a SwiftUI surface needs
    /// to call `openWindow(id: "dashboard")` on its behalf. Subscribed to from
    /// the App scene, which is the only place with access to the
    /// `\.openWindow` environment.
    static let whispyOpenDashboard = Notification.Name("whispyOpenDashboard")
}
