import AppIntents
import Foundation
#if canImport(UIKit)
import UIKit
#endif

public enum WhispyIntentAction: Equatable, Sendable {
    case toggleDictation
    case stopDictation
    case cancelDictation
    case copyLastTranscript
}

public enum WhispyIntentOutcome: Equatable, Sendable {
    case started
    case stopped
    case cancelled
    case copied(String)
    case forwardedStart
    case forwardedStop
    case forwardedCancel
    case unavailable(String)
}

/// Process-local and cross-process bridge for Whispy AppIntents
/// (`ToggleWhispyDictationIntent`, `StopWhispyDictationIntent`,
/// `CancelWhispyDictationIntent`, and `CopyLastTranscriptIntent`).
/// - When executed inside the Whispy host app (e.g. Action Button / Shortcuts /
///   Back Tap), calls the live `AppState` handler directly.
/// - When executed from the Live Activity widget extension process, reads the
///   shared App Group snapshot (for toggle/copy) and posts the matching Darwin command.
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
    private static var _pasteboardWriter: @Sendable (String) -> Void = { text in
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #endif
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
        darwinPoster: @escaping @Sendable (DarwinNotificationName) -> Void,
        pasteboardWriter: (@Sendable (String) -> Void)? = nil
    ) {
        lock.lock()
        defer { lock.unlock() }
        _snapshotReader = snapshotReader
        _darwinPoster = darwinPoster
        if let pasteboardWriter {
            _pasteboardWriter = pasteboardWriter
        }
    }

    public static func resetCrossProcessHooks() {
        lock.lock()
        defer { lock.unlock() }
        _snapshotReader = { KeyboardSharedState.readSnapshot() }
        _darwinPoster = { DarwinNotifier.post($0) }
        _pasteboardWriter = { text in
            #if canImport(UIKit)
            UIPasteboard.general.string = text
            #endif
        }
    }

    @discardableResult
    public static func dispatch(_ action: WhispyIntentAction) -> WhispyIntentOutcome {
        lock.lock()
        let handler = _inProcessHandler
        let readSnapshot = _snapshotReader
        let postDarwin = _darwinPoster
        let writePasteboard = _pasteboardWriter
        lock.unlock()

        if let handler {
            return handler(action)
        }

        return forwardCrossProcess(
            action,
            readSnapshot: readSnapshot,
            postDarwin: postDarwin,
            writePasteboard: writePasteboard
        )
    }

    @discardableResult
    public static func dispatchAsync(_ action: WhispyIntentAction) async -> WhispyIntentOutcome {
        lock.lock()
        let asyncHandler = _asyncInProcessHandler
        let syncHandler = _inProcessHandler
        let readSnapshot = _snapshotReader
        let postDarwin = _darwinPoster
        let writePasteboard = _pasteboardWriter
        lock.unlock()

        if let asyncHandler {
            return await asyncHandler(action)
        }
        if let syncHandler {
            return syncHandler(action)
        }

        return forwardCrossProcess(
            action,
            readSnapshot: readSnapshot,
            postDarwin: postDarwin,
            writePasteboard: writePasteboard
        )
    }

    private static func forwardCrossProcess(
        _ action: WhispyIntentAction,
        readSnapshot: @Sendable () -> SharedLiveSnapshot,
        postDarwin: @Sendable (DarwinNotificationName) -> Void,
        writePasteboard: @Sendable (String) -> Void
    ) -> WhispyIntentOutcome {
        switch action {
        case .stopDictation:
            postDarwin(.cmdStop)
            return .forwardedStop
        case .cancelDictation:
            postDarwin(.cmdCancel)
            return .forwardedCancel
        case .copyLastTranscript:
            let text = readSnapshot().bestTranscriptText
            guard !text.isEmpty else {
                return .unavailable("No transcript available")
            }
            writePasteboard(text)
            return .copied(text)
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

/// Dedicated Cancel intent bound to Live Activity and Dynamic Island interactive Cancel controls.
/// Intentionally conforms to `LiveActivityIntent` ONLY (NOT `AudioRecordingIntent`).
public struct CancelWhispyDictationIntent: AppIntent, LiveActivityIntent {
    public static var title: LocalizedStringResource = "Cancel Whispy Dictation"
    public static var description = IntentDescription(
        "Cancel an active Whispy dictation session without saving."
    )
    public static var openAppWhenRun: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        _ = await WhispyIntentBridge.dispatchAsync(.cancelDictation)
        return .result()
    }
}

/// Dedicated Copy intent bound to the finalized Live Activity / Dynamic Island Copy control.
/// Intentionally conforms to `LiveActivityIntent` ONLY (NOT `AudioRecordingIntent`).
/// Reads the latest finalized transcript from `SharedStateStore` when run in the widget
/// extension process and copies it directly to `UIPasteboard.general`.
public struct CopyLastTranscriptIntent: AppIntent, LiveActivityIntent {
    public static var title: LocalizedStringResource = "Copy Last Whispy Transcript"
    public static var description = IntentDescription(
        "Copy the latest Whispy transcript to the clipboard."
    )
    public static var openAppWhenRun: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        _ = await WhispyIntentBridge.dispatchAsync(.copyLastTranscript)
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
