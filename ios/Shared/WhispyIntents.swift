import AppIntents
import Foundation

public enum WhispyIntentAction: Equatable, Sendable {
    case toggleDictation
}

public enum WhispyIntentOutcome: Equatable, Sendable {
    case started
    case stopped
    case forwardedStart
    case forwardedStop
    case unavailable(String)
}

/// Process-local and cross-process bridge for `ToggleWhispyDictationIntent`.
/// - When executed inside the Whispy host app (e.g. Action Button / Shortcuts /
///   Back Tap), calls the live `AppState` toggle handler directly.
/// - When executed from the Live Activity widget extension process, reads the
///   shared App Group snapshot and posts the matching Darwin notification command.
public enum WhispyIntentBridge {
    private static let lock = NSLock()
    private static var _inProcessHandler: (@Sendable (WhispyIntentAction) -> WhispyIntentOutcome)?
    private static var _darwinPoster: @Sendable (DarwinNotificationName) -> Void = { name in
        DarwinNotifier.post(name)
    }
    private static var _snapshotReader: @Sendable () -> SharedLiveSnapshot = {
        KeyboardSharedState.readSnapshot()
    }

    public static func registerInProcessHandler(
        _ handler: (@Sendable (WhispyIntentAction) -> WhispyIntentOutcome)?
    ) {
        lock.lock()
        defer { lock.unlock() }
        _inProcessHandler = handler
    }

    /// Test seam allowing deterministic unit tests of cross-process fallback behavior.
    public static func setCrossProcessHooks(
        snapshotReader: @escaping @Sendable () -> SharedLiveSnapshot,
        darwinPoster: @escaping @Sendable (DarwinNotificationName) -> Void
    ) {
        lock.lock()
        defer { lock.unlock() }
        _snapshotReader = snapshotReader
        _darwinPoster = darwinPoster
    }

    public static func resetCrossProcessHooks() {
        lock.lock()
        defer { lock.unlock() }
        _snapshotReader = { KeyboardSharedState.readSnapshot() }
        _darwinPoster = { DarwinNotifier.post($0) }
    }

    @discardableResult
    public static func dispatch(_ action: WhispyIntentAction) -> WhispyIntentOutcome {
        lock.lock()
        let handler = _inProcessHandler
        let readSnapshot = _snapshotReader
        let postDarwin = _darwinPoster
        lock.unlock()

        if let handler {
            return handler(action)
        }

        let snapshot = readSnapshot()
        if snapshot.isRecording {
            postDarwin(.cmdStop)
            return .forwardedStop
        } else {
            postDarwin(.cmdStart)
            return .forwardedStart
        }
    }
}

/// 100% public AppIntent bound to the iPhone Action Button, Shortcuts, Control Center,
/// Back Tap, and Live Activity interactive Stop controls.
public struct ToggleWhispyDictationIntent: AppIntent {
    public static var title: LocalizedStringResource = "Toggle Whispy Dictation"
    public static var description = IntentDescription(
        "Start or stop private, on-device voice dictation with Whispy."
    )
    public static var openAppWhenRun: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        _ = WhispyIntentBridge.dispatch(.toggleDictation)
        return .result()
    }
}

@available(iOS 18.0, *)
extension ToggleWhispyDictationIntent: AudioRecordingIntent, LiveActivityIntent {}

/// Exposes Whispy out of the box in Apple Shortcuts, Siri, Back Tap, and Action Button pickers.
public struct WhispyAppShortcuts: AppShortcutsProvider {
    public static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ToggleWhispyDictationIntent(),
            phrases: [
                "Toggle \(.applicationName) dictation",
                "Start \(.applicationName)",
                "Dictate with \(.applicationName)",
            ],
            shortTitle: "Toggle Dictation",
            systemImageName: "waveform"
        )
    }
}
