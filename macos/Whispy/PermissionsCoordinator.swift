import AppKit
import ApplicationServices
import AVFoundation
import Combine
import CoreGraphics
import Foundation

/// Tri-state for OS-granted privacy permissions.
///
/// `notDetermined` means the system has never prompted; this is the only state
/// from which `AVCaptureDevice.requestAccess` will trigger the OS prompt.
/// `denied` covers both user-denied and MDM-restricted; recovery in both cases
/// requires the user to flip the toggle in System Settings.
enum PermissionState: Equatable {
    case granted
    case denied
    case notDetermined
}

/// Tracks Microphone (mandatory), Accessibility (auto-paste & swallowing
/// `CGEventTap`), and Input Monitoring (`CGPreflightListenEventAccess` recovery)
/// permissions.
///
/// Tightens polling to `0.35 s` while `isOnboardingActive == true` so granted
/// toggles auto-advance without requiring a manual "Refresh" click, relaxes
/// to `2.0 s` while any permission is still missing, and stops the timer
/// completely once all three permissions are granted (0.0 TCC IPCs/sec at idle;
/// re-checked on app activation, onboarding, and Settings open).
final class PermissionsCoordinator: ObservableObject {
    struct PermissionsSnapshot: Equatable {
        let microphone: PermissionState
        let accessibility: PermissionState
        let inputMonitoring: PermissionState
    }

    static let activeOnboardingPollInterval: TimeInterval = 0.35
    static let idlePollInterval: TimeInterval = 2.0

    @Published private(set) var microphone: PermissionState = .notDetermined
    @Published private(set) var accessibility: PermissionState = .notDetermined
    @Published private(set) var inputMonitoring: PermissionState = .notDetermined

    private static let onboardingCompletedKey = "hasCompletedOnboarding"

    var hasCompletedOnboarding: Bool {
        UserDefaults.standard.bool(forKey: Self.onboardingCompletedKey)
    }

    var micGranted: Bool { microphone == .granted }
    var accessibilityGranted: Bool { accessibility == .granted }
    var inputMonitoringGranted: Bool { inputMonitoring == .granted }

    /// True once Microphone, Accessibility, and Input Monitoring are all granted.
    /// When true, the repeating TCC poll timer is invalidated for zero idle wakeups.
    var allPermissionsGranted: Bool {
        micGranted && accessibilityGranted && inputMonitoringGranted
    }

    var isPolling: Bool {
        pollTimer != nil
    }

    /// Surface an inline Input Monitoring recovery hint only when Accessibility
    /// is granted yet macOS still reports `CGPreflightListenEventAccess() == false`.
    var needsInputMonitoringRecovery: Bool {
        accessibilityGranted && !inputMonitoringGranted
    }

    /// True when the dashboard should render the onboarding flow instead of
    /// the transcript table. Mandatory permission missing OR the user has
    /// never completed the flow.
    @Published var isOnboardingActive: Bool = false {
        didSet {
            guard isOnboardingActive != oldValue else { return }
            reschedulePollTimer()
        }
    }

    var currentPollInterval: TimeInterval {
        isOnboardingActive ? Self.activeOnboardingPollInterval : Self.idlePollInterval
    }

    /// Whether the dashboard should auto-show on launch (because onboarding
    /// needs to run). Independent of `isOnboardingActive` so we can decide
    /// "open the window AND show onboarding" in one step.
    var shouldAutoShowOnLaunch: Bool {
        if !micGranted { return true }
        return !hasCompletedOnboarding
    }

    func beginOnboarding() {
        isOnboardingActive = true
        refresh()
    }

    func finishOnboarding() {
        markOnboardingComplete()
        isOnboardingActive = false
    }

    private let observeSystem: Bool
    private let permissionsProvider: () -> PermissionsSnapshot
    private var pollTimer: Timer?
    private var activationObserver: NSObjectProtocol?
    private var workspaceObserver: NSObjectProtocol?

    init(
        observeSystem: Bool = true,
        permissionsProvider: @escaping () -> PermissionsSnapshot = PermissionsCoordinator.systemPermissionsSnapshot
    ) {
        self.observeSystem = observeSystem
        self.permissionsProvider = permissionsProvider
        refresh()
        if observeSystem {
            startObserving()
        }
    }

    deinit {
        stopObserving()
    }

    static func systemPermissionsSnapshot() -> PermissionsSnapshot {
        let newMic: PermissionState
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: newMic = .granted
        case .denied, .restricted: newMic = .denied
        case .notDetermined: newMic = .notDetermined
        @unknown default: newMic = .notDetermined
        }

        let newAX: PermissionState = AXIsProcessTrusted() ? .granted : .denied
        let newInputMonitoring: PermissionState = CGPreflightListenEventAccess() ? .granted : .denied
        return PermissionsSnapshot(
            microphone: newMic,
            accessibility: newAX,
            inputMonitoring: newInputMonitoring
        )
    }

    /// Re-read permissions from the OS. Stops the poll timer once all 3
    /// permissions are granted and resumes it if any permission is revoked.
    func refresh() {
        let snapshot = permissionsProvider()

        if snapshot.microphone != microphone { microphone = snapshot.microphone }
        if snapshot.accessibility != accessibility { accessibility = snapshot.accessibility }
        if snapshot.inputMonitoring != inputMonitoring { inputMonitoring = snapshot.inputMonitoring }
        reschedulePollTimer()
    }

    #if DEBUG
    /// Deterministic state injection for previews and visual verification.
    func applyPreviewPermissions(
        microphone: PermissionState,
        accessibility: PermissionState,
        inputMonitoring: PermissionState = .granted
    ) {
        self.microphone = microphone
        self.accessibility = accessibility
        self.inputMonitoring = inputMonitoring
        reschedulePollTimer()
    }
    #endif

    /// Triggers the system microphone prompt. Only effective in `notDetermined`;
    /// after a denial the user has to toggle it in System Settings, so callers
    /// should fall back to `openMicrophoneSettings()` in that case.
    func requestMicrophone(completion: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            DispatchQueue.main.async {
                self?.refresh()
                completion(granted)
            }
        }
    }

    func openMicrophoneSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") else { return }
        NSWorkspace.shared.open(url)
    }

    /// Accessibility cannot be prompted programmatically — Apple intentionally
    /// requires a manual toggle. We deep-link to the right pane instead.
    func openAccessibilitySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else { return }
        NSWorkspace.shared.open(url)
    }

    func openInputMonitoringSettings() {
        _ = CGRequestListenEventAccess()
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") else { return }
        NSWorkspace.shared.open(url)
    }

    func markOnboardingComplete() {
        UserDefaults.standard.set(true, forKey: Self.onboardingCompletedKey)
    }

    func resetOnboarding() {
        UserDefaults.standard.set(false, forKey: Self.onboardingCompletedKey)
    }

    // MARK: - Observation

    private func startObserving() {
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refresh()
        }

        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, !self.allPermissionsGranted || self.isOnboardingActive else { return }
            self.refresh()
        }

        reschedulePollTimer()
    }

    private func reschedulePollTimer() {
        guard observeSystem else { return }
        if allPermissionsGranted {
            pollTimer?.invalidate()
            pollTimer = nil
            return
        }
        let interval = currentPollInterval
        if let existing = pollTimer, existing.isValid, abs(existing.timeInterval - interval) < 0.001 {
            return
        }
        pollTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func stopObserving() {
        if let obs = activationObserver {
            NotificationCenter.default.removeObserver(obs)
            activationObserver = nil
        }
        if let obs = workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            workspaceObserver = nil
        }
        pollTimer?.invalidate()
        pollTimer = nil
    }
}
