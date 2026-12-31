import AppIntents
import Foundation

public enum WhispyIntentAction: Equatable, Sendable {
    case toggleDictation
    case stopDictation
}

public enum WhispyIntentOutcome: Equatable, Sendable {
    case started
    case stopped
    case forwardedStart
    case forwardedStop
    case unavailable(String)
}

/// Process-local and cross-process bridge for Whispy AppIntents
/// (`ToggleWhispyDictationIntent` and `StopWhispyDictationIntent`).
/// - When executed inside the Whispy host app (e.g. Action Button / Shortcuts /
///   Back Tap), calls the live `AppState` handler directly.
/// - When executed from the Live Activity widget extension process, reads the
///   shared App Group snapshot (for toggle) and posts the matching Darwin command.
public enum WhispyIntentBridge {
    private static let lock = NSLock()
    private static var _inProcessHandler: (@Sendable (WhispyIntentAction) -> WhispyIntentOutcome)?
    private static var _asyncInProcessHandler: (@Sendable (WhispyIntentAction) async -> WhispyIntentOutcome)?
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
        _asyncInProcessHandler = nil
    }

    public static func registerAsyncInProcessHandler(
        _ handler: (@Sendable (WhispyIntentAction) async -> WhispyIntentOutcome)?
    ) {
        lock.lock()
        defer { lock.unlock() }
        _asyncInProcessHandler = handler
        _inProcessHandler = nil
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

        return forwardCrossProcess(action, readSnapshot: readSnapshot, postDarwin: postDarwin)
    }

    @discardableResult
    public static func dispatchAsync(_ action: WhispyIntentAction) async -> WhispyIntentOutcome {
        lock.lock()
        let asyncHandler = _asyncInProcessHandler
        let syncHandler = _inProcessHandler
        let readSnapshot = _snapshotReader
        let postDarwin = _darwinPoster
        lock.unlock()

        if let asyncHandler {
            return await asyncHandler(action)
        }
        if let syncHandler {
            return syncHandler(action)
        }

        return forwardCrossProcess(action, readSnapshot: readSnapshot, postDarwin: postDarwin)
    }

    private static func forwardCrossProcess(
        _ action: WhispyIntentAction,
        readSnapshot: @Sendable () -> SharedLiveSnapshot,
        postDarwin: @Sendable (DarwinNotificationName) -> Void
    ) -> WhispyIntentOutcome {
        switch action {
        case .stopDictation:
            postDarwin(.cmdStop)
            return .forwardedStop
        case .toggleDictation:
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
}

/// Dedicated Stop intent bound to Live Activity and Dynamic Island interactive Stop controls.
/// Intentionally conforms to `LiveActivityIntent` ONLY (NOT `AudioRecordingIntent`), so
/// stopping dictation never triggers iOS 18+ `AudioRecordingIntent` policy verification.
public struct StopWhispyDictationIntent: AppIntent, LiveActivityIntent {
    public static var title: LocalizedStringResource = "Stop Whispy Dictation"
    public static var description = IntentDescription(
        "Stop an active Whispy dictation session."
    )
    public static var openAppWhenRun: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        _ = await WhispyIntentBridge.dispatchAsync(.stopDictation)
        return .result()
    }
}

/// 100% public AppIntent bound to the iPhone Action Button, Shortcuts, Control Center,
/// and Back Tap. Conforms to `AudioRecordingIntent` on iOS 18+ so starting dictation
/// works from the background with a Live Activity; when stopping or unable to start,
/// `AppState` guarantees `AVAudioSession` is deactivated before `perform()` returns.
public struct ToggleWhispyDictationIntent: AppIntent, LiveActivityIntent {
    public static var title: LocalizedStringResource = "Toggle Whispy Dictation"
    public static var description = IntentDescription(
        "Start or stop private, on-device voice dictation with Whispy."
    )
    public static var openAppWhenRun: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        _ = await WhispyIntentBridge.dispatchAsync(.toggleDictation)
        return .result()
    }
}

@available(iOS 18.0, *)
extension ToggleWhispyDictationIntent: AudioRecordingIntent {}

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
