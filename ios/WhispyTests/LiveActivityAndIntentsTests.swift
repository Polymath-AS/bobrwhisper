import AppIntents
import XCTest
@testable import Whispy

final class LiveActivityAndIntentsTests: XCTestCase {
    override func tearDown() {
        WhispyIntentBridge.registerInProcessHandler(nil)
        WhispyIntentBridge.resetCrossProcessHooks()
        super.tearDown()
    }

    // MARK: - LiveTickerFormatter

    func testEmptyAndWhitespaceInputReturnsEmptyWindow() {
        let empty = LiveTickerFormatter.format(stableText: "", unstableText: "", maxCharacters: 44)
        XCTAssertTrue(empty.isEmpty)
        XCTAssertFalse(empty.hasLeadingTrim)
        XCTAssertEqual(empty.wordCount, 0)

        let whitespace = LiveTickerFormatter.format(stableText: "   \n\t ", unstableText: "  ", maxCharacters: 44)
        XCTAssertTrue(whitespace.isEmpty)
        XCTAssertEqual(whitespace.wordCount, 0)
    }

    func testShortTextPreservesCommittedAndPartialSplitWithoutTrim() {
        let window = LiveTickerFormatter.format(
            stableText: "Okay, quick note ",
            unstableText: "for Thursday",
            maxCharacters: 44
        )
        XCTAssertEqual(window.committed, "Okay, quick note ")
        XCTAssertEqual(window.partial, "for Thursday")
        XCTAssertFalse(window.hasLeadingTrim)
        XCTAssertEqual(window.wordCount, 5)
    }

    func testLongTextSlicesRightAnchoredWindowAndSnapsWordBoundary() {
        let stable = "Okay, quick note for Thursday: move the design review to ten, "
        let unstable = "and ask"
        let window = LiveTickerFormatter.format(
            stableText: stable,
            unstableText: unstable,
            maxCharacters: 34
        )

        XCTAssertTrue(window.hasLeadingTrim)
        XCTAssertLessThanOrEqual(window.combined.count, 34)
        XCTAssertEqual(window.partial, "and ask")
        XCTAssertTrue(window.committed.hasSuffix("to ten, "))
        XCTAssertEqual(window.wordCount, 13)
        // Must not start mid-word when a clean word boundary exists
        XCTAssertFalse(window.combined.hasPrefix("sign"))
    }

    func testEntirelyPartialLongTextStaysInPartialSegment() {
        let window = LiveTickerFormatter.format(
            stableText: "",
            unstableText: "one two three four five six seven eight nine ten",
            maxCharacters: 20
        )
        XCTAssertTrue(window.hasLeadingTrim)
        XCTAssertEqual(window.committed, "")
        XCTAssertTrue(window.partial.hasSuffix("nine ten"))
        XCTAssertLessThanOrEqual(window.partial.count, 20)
        XCTAssertEqual(window.wordCount, 10)
    }

    func testNewlinesCollapseToSingleLineSpaces() {
        let window = LiveTickerFormatter.format(
            stableText: "Line one\nLine two ",
            unstableText: "line\r\nthree",
            maxCharacters: 44
        )
        XCTAssertFalse(window.combined.contains("\n"))
        XCTAssertFalse(window.combined.contains("\r"))
        XCTAssertEqual(window.combined, "Line one Line two line three")
        XCTAssertEqual(window.wordCount, 6)
    }

    func testCompactTailReturnsShortTrailingSnippet() {
        let tail = LiveTickerFormatter.compactTail(
            stableText: "Move the design review to ",
            unstableText: "ten sharp",
            maxCharacters: 16
        )
        XCTAssertLessThanOrEqual(tail.count, 16)
        XCTAssertTrue(tail.hasSuffix("ten sharp"))
    }

    // MARK: - WhispyActivityAttributes State Transitions

    func testActivityContentStateTransitionsAndCodableRoundTrip() throws {
        let started = WhispyActivityAttributes.ContentState.from(
            stableText: "",
            unstableText: "",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.02
        )
        XCTAssertTrue(started.isRecording)
        XCTAssertFalse(started.isFinalizing)
        XCTAssertEqual(started.wordCount, 0)

        let streaming = WhispyActivityAttributes.ContentState.from(
            stableText: "Running late. Move the design review to ten, ",
            unstableText: "and ask",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.14,
            maxCharacters: 32
        )
        XCTAssertTrue(streaming.isRecording)
        XCTAssertTrue(streaming.hasLeadingTrim)
        XCTAssertEqual(streaming.partialTail, "and ask")
        XCTAssertEqual(streaming.wordCount, 10)

        let finalizing = WhispyActivityAttributes.ContentState.from(
            stableText: "Running late. Move the design review to ten, and ask.",
            unstableText: "",
            isRecording: false,
            isFinalizing: true,
            audioLevel: 0
        )
        XCTAssertFalse(finalizing.isRecording)
        XCTAssertTrue(finalizing.isFinalizing)
        XCTAssertEqual(finalizing.partialTail, "")

        let data = try JSONEncoder().encode(streaming)
        let decoded = try JSONDecoder().decode(WhispyActivityAttributes.ContentState.self, from: data)
        XCTAssertEqual(decoded, streaming)
    }

    // MARK: - Action Button / Live Activity Intent Dispatch

    func testToggleIntentInvokesInProcessHandler() async throws {
        var receivedActions: [WhispyIntentAction] = []
        WhispyIntentBridge.registerInProcessHandler { action in
            receivedActions.append(action)
            return .started
        }

        let intent = ToggleWhispyDictationIntent()
        _ = try await intent.perform()

        XCTAssertEqual(receivedActions, [.toggleDictation])
    }

    func testToggleIntentCrossProcessFallbackStartsWhenIdleAndStopsWhenRecording() {
        var posted: [DarwinNotificationName] = []

        WhispyIntentBridge.registerInProcessHandler(nil)
        WhispyIntentBridge.setCrossProcessHooks(
            snapshotReader: { SharedLiveSnapshot(isRecording: false) },
            darwinPoster: { posted.append($0) }
        )

        let startOutcome = WhispyIntentBridge.dispatch(.toggleDictation)
        XCTAssertEqual(startOutcome, .forwardedStart)
        XCTAssertEqual(posted, [.cmdStart])

        WhispyIntentBridge.setCrossProcessHooks(
            snapshotReader: { SharedLiveSnapshot(isRecording: true) },
            darwinPoster: { posted.append($0) }
        )

        let stopOutcome = WhispyIntentBridge.dispatch(.toggleDictation)
        XCTAssertEqual(stopOutcome, .forwardedStop)
        XCTAssertEqual(posted, [.cmdStart, .cmdStop])
    }

    func testAppShortcutsProviderExposesDictationShortcut() {
        XCTAssertFalse(WhispyAppShortcuts.appShortcuts.isEmpty)
        XCTAssertFalse(ToggleWhispyDictationIntent.openAppWhenRun)
        XCTAssertFalse(StopWhispyDictationIntent.openAppWhenRun)
        XCTAssertEqual(DarwinNotificationName.keyboardConsumed.rawValue, "com.whispy.keyboard.consumed")
    }

    func testStopIntentConformsToLiveActivityIntentOnlyAndNotAudioRecordingIntent() {
        let stopIntent: Any = StopWhispyDictationIntent()
        let toggleIntent: Any = ToggleWhispyDictationIntent()

        XCTAssertTrue(stopIntent is any LiveActivityIntent)
        XCTAssertTrue(toggleIntent is any LiveActivityIntent)

        if #available(iOS 18.0, *) {
            XCTAssertFalse(
                stopIntent is any AudioRecordingIntent,
                "StopWhispyDictationIntent must NOT conform to AudioRecordingIntent to avoid iOS 18+ policy SIGTRAP"
            )
            XCTAssertTrue(toggleIntent is any AudioRecordingIntent)
        }
    }

    func testStopIntentDispatchesStopInProcessAndCrossProcess() async throws {
        var receivedActions: [WhispyIntentAction] = []
        WhispyIntentBridge.registerInProcessHandler { action in
            receivedActions.append(action)
            return .stopped
        }

        let stopIntent = StopWhispyDictationIntent()
        _ = try await stopIntent.perform()
        XCTAssertEqual(receivedActions, [.stopDictation])

        // Cross-process fallback for explicit stop must always post cmdStop even if snapshot looks idle.
        var posted: [DarwinNotificationName] = []
        WhispyIntentBridge.registerInProcessHandler(nil)
        WhispyIntentBridge.setCrossProcessHooks(
            snapshotReader: { SharedLiveSnapshot(isRecording: false) },
            darwinPoster: { posted.append($0) }
        )

        let outcome = await WhispyIntentBridge.dispatchAsync(.stopDictation)
        XCTAssertEqual(outcome, .forwardedStop)
        XCTAssertEqual(posted, [.cmdStop])
    }

    @MainActor
    func testStopIntentAndAudioDeactivationLeaveAudioSessionInactive() async {
        let appState = AppState()
        var hookFired = 0
        appState.audioSessionDeactivateHook = {
            hookFired += 1
        }

        let stopOutcome = await appState.handleIntentAction(.stopDictation)
        XCTAssertEqual(stopOutcome, .stopped)
        XCTAssertFalse(appState.isAudioSessionActive)

        appState.deactivateAudioSession()
        XCTAssertFalse(appState.isAudioSessionActive)
        XCTAssertGreaterThanOrEqual(hookFired, 1)
    }

    @MainActor
    func testToggleIntentNeverLeavesAudioSessionActiveWhenLiveActivityFails() async {
        let appState = AppState()
        appState.liveActivityStartOverride = { false }

        let outcome = await appState.handleIntentAction(.toggleDictation)
        if case .started = outcome {
            XCTFail("Toggle intent must not report started when Live Activity cannot be started")
        }
        XCTAssertFalse(appState.isAudioSessionActive)
        XCTAssertFalse(appState.isRecording)
    }
}
