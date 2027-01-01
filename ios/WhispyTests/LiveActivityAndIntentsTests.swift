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

    func testCompactWindowPreservesCommittedAndPartialSplitForDynamicIsland() {
        let empty = LiveTickerFormatter.compactWindow(stableText: "   ", unstableText: "\n")
        XCTAssertTrue(empty.isEmpty)

        let short = LiveTickerFormatter.compactWindow(
            stableText: "Hello ",
            unstableText: "world"
        )
        XCTAssertFalse(short.isEmpty)
        XCTAssertEqual(short.committed, "Hello ")
        XCTAssertEqual(short.partial, "world")
        XCTAssertFalse(short.hasLeadingTrim)

        let long = LiveTickerFormatter.compactWindow(
            stableText: "Move the design review to ten, ",
            unstableText: "and ask the team to bring sketches",
            maxCharacters: DynamicIslandCompactTrailingView.compactMaxCharacters
        )
        XCTAssertTrue(long.hasLeadingTrim)
        XCTAssertLessThanOrEqual(long.combined.count, DynamicIslandCompactTrailingView.compactMaxCharacters)
        XCTAssertTrue(long.combined.hasSuffix("bring sketches"))
        XCTAssertEqual(long.committed, "")
        XCTAssertEqual(long.partial, long.combined)

        let mixed = LiveTickerFormatter.compactWindow(
            stableText: "Ask the team to ",
            unstableText: "bring sketches",
            maxCharacters: DynamicIslandCompactTrailingView.compactMaxCharacters
        )
        XCTAssertTrue(mixed.hasLeadingTrim)
        XCTAssertTrue(mixed.combined.hasSuffix("bring sketches"))
        XCTAssertFalse(mixed.committed.isEmpty)
        XCTAssertEqual(mixed.partial, "bring sketches")
    }

    func testContentStateDefaultMaxCharactersIsTightenedTo36() {
        let state = WhispyActivityAttributes.ContentState.from(
            stableText: "Okay quick note for Thursday: move the design review to ten, ",
            unstableText: "and ask the team to bring sketches",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.1
        )
        let combined = state.committedTail + state.partialTail
        XCTAssertLessThanOrEqual(combined.count, 36)
        XCTAssertTrue(combined.hasSuffix("bring sketches"))
    }

    func testBreathCurveShapeHonorsConfigurableStepsForLiveActivity() {
        let rect = CGRect(x: 0, y: 0, width: 220, height: 18)
        let livePath = BreathCurveShape(steps: BreathGeometry.liveActivitySteps).path(in: rect)
        let appPath = BreathCurveShape(steps: BreathGeometry.defaultSteps).path(in: rect)

        var liveCount = 0
        livePath.cgPath.applyWithBlock { _ in liveCount += 1 }
        var appCount = 0
        appPath.cgPath.applyWithBlock { _ in appCount += 1 }

        XCTAssertEqual(BreathGeometry.liveActivitySteps, 32)
        XCTAssertEqual(liveCount, BreathGeometry.liveActivitySteps + 1)
        XCTAssertEqual(appCount, BreathGeometry.defaultSteps + 1)
        XCTAssertLessThan(liveCount, appCount)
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

    func testStopCancelAndCopyIntentsConformToLiveActivityIntentOnlyAndNotAudioRecordingIntent() {
        let stopIntent: Any = StopWhispyDictationIntent()
        let cancelIntent: Any = CancelWhispyDictationIntent()
        let copyIntent: Any = CopyLastTranscriptIntent()
        let toggleIntent: Any = ToggleWhispyDictationIntent()

        XCTAssertTrue(stopIntent is any LiveActivityIntent)
        XCTAssertTrue(cancelIntent is any LiveActivityIntent)
        XCTAssertTrue(copyIntent is any LiveActivityIntent)
        XCTAssertTrue(toggleIntent is any LiveActivityIntent)
        XCTAssertFalse(CancelWhispyDictationIntent.openAppWhenRun)
        XCTAssertFalse(CopyLastTranscriptIntent.openAppWhenRun)

        if #available(iOS 18.0, *) {
            XCTAssertFalse(
                stopIntent is any AudioRecordingIntent,
                "StopWhispyDictationIntent must NOT conform to AudioRecordingIntent to avoid iOS 18+ policy SIGTRAP"
            )
            XCTAssertFalse(
                cancelIntent is any AudioRecordingIntent,
                "CancelWhispyDictationIntent must NOT conform to AudioRecordingIntent"
            )
            XCTAssertFalse(
                copyIntent is any AudioRecordingIntent,
                "CopyLastTranscriptIntent must NOT conform to AudioRecordingIntent"
            )
            XCTAssertTrue(toggleIntent is any AudioRecordingIntent)
        }
    }

    func testCancelIntentDispatchesInProcessAndCrossProcess() async throws {
        var receivedActions: [WhispyIntentAction] = []
        WhispyIntentBridge.registerInProcessHandler { action in
            receivedActions.append(action)
            return .cancelled
        }

        let cancelIntent = CancelWhispyDictationIntent()
        _ = try await cancelIntent.perform()
        XCTAssertEqual(receivedActions, [.cancelDictation])

        var posted: [DarwinNotificationName] = []
        WhispyIntentBridge.registerInProcessHandler(nil)
        WhispyIntentBridge.setCrossProcessHooks(
            snapshotReader: { SharedLiveSnapshot(isRecording: true) },
            darwinPoster: { posted.append($0) }
        )

        let outcome = await WhispyIntentBridge.dispatchAsync(.cancelDictation)
        XCTAssertEqual(outcome, .forwardedCancel)
        XCTAssertEqual(posted, [.cmdCancel])
    }

    func testCopyLastTranscriptIntentCopiesSharedSnapshotInWidgetProcess() async throws {
        var copiedStrings: [String] = []
        WhispyIntentBridge.registerInProcessHandler(nil)
        WhispyIntentBridge.setCrossProcessHooks(
            snapshotReader: {
                SharedLiveSnapshot(
                    stableText: "Fallback text",
                    lastTranscript: "Ship build six tonight."
                )
            },
            darwinPoster: { _ in },
            pasteboardWriter: { copiedStrings.append($0) }
        )

        let copyIntent = CopyLastTranscriptIntent()
        _ = try await copyIntent.perform()
        XCTAssertEqual(copiedStrings, ["Ship build six tonight."])

        // Falls back to stable+unstable when lastTranscript is empty.
        WhispyIntentBridge.setCrossProcessHooks(
            snapshotReader: {
                SharedLiveSnapshot(stableText: "Hello ", unstableText: "world", lastTranscript: "")
            },
            darwinPoster: { _ in },
            pasteboardWriter: { copiedStrings.append($0) }
        )
        let fallbackOutcome = await WhispyIntentBridge.dispatchAsync(.copyLastTranscript)
        XCTAssertEqual(fallbackOutcome, .copied("Hello world"))
        XCTAssertEqual(copiedStrings, ["Ship build six tonight.", "Hello world"])

        // Empty snapshot returns unavailable without overwriting clipboard.
        WhispyIntentBridge.setCrossProcessHooks(
            snapshotReader: { SharedLiveSnapshot() },
            darwinPoster: { _ in },
            pasteboardWriter: { copiedStrings.append($0) }
        )
        let emptyOutcome = await WhispyIntentBridge.dispatchAsync(.copyLastTranscript)
        if case .unavailable = emptyOutcome {
            // expected
        } else {
            XCTFail("Expected unavailable when no transcript exists, got \(emptyOutcome)")
        }
        XCTAssertEqual(copiedStrings.count, 2)
    }

    @MainActor
    func testCancelIntentDeactivatesAudioSessionCleanly() async {
        let appState = AppState()
        var hookFired = 0
        appState.audioSessionDeactivateHook = {
            hookFired += 1
        }

        let outcome = await appState.handleIntentAction(.cancelDictation)
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertFalse(appState.isRecording)
        XCTAssertFalse(appState.isAudioSessionActive)
        XCTAssertGreaterThanOrEqual(hookFired, 0)
    }

    // MARK: - LiveActivityController Deduplication & Decoupled Word Updates

    func testLiveActivityControllerDeduplicatesAndDecouplesWordsFromAudioTicks() {
        let controller = LiveActivityController()
        var pushedStates: [WhispyActivityAttributes.ContentState] = []
        var ended: (WhispyActivityAttributes.ContentState, TimeInterval?)?
        controller.pushSink = { pushedStates.append($0) }
        controller.endSink = { state, delay in ended = (state, delay) }
        controller.resetSchedulingState(
            initialState: WhispyActivityAttributes.ContentState(isRecording: true, audioLevel: 0)
        )

        // Identical initial state is deduplicated.
        let dupResult = controller.update(
            stableText: "",
            unstableText: "",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0,
            trigger: .lifecycle,
            now: 1.0
        )
        XCTAssertEqual(dupResult, .deduplicated)
        XCTAssertEqual(pushedStates.count, 0)

        // Small audio change (< 0.10) is ignored.
        let quietAudio = controller.update(
            stableText: "",
            unstableText: "",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.05,
            trigger: .audioLevel,
            now: 1.1
        )
        XCTAssertEqual(quietAudio, .ignored)
        XCTAssertEqual(pushedStates.count, 0)

        // Large audio jump (>= 0.10) pushes and advances wavePhase.
        let loudAudio = controller.update(
            stableText: "",
            unstableText: "",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.14,
            trigger: .audioLevel,
            now: 1.2
        )
        guard case let .pushed(audioState) = loudAudio else {
            return XCTFail("Expected loud audio update to push, got \(loudAudio)")
        }
        XCTAssertGreaterThan(audioState.wavePhase, 0)

        // Immediate word update 0.05s later MUST NOT be suppressed by the audio push at t=1.2!
        let wordPush = controller.update(
            stableText: "Hello ",
            unstableText: "world",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.14,
            trigger: .transcript,
            now: 1.25
        )
        guard case let .pushed(wordState) = wordPush else {
            return XCTFail("Expected transcript update to bypass audio timer, got \(wordPush)")
        }
        XCTAssertEqual(wordState.committedTail, "Hello ")
        XCTAssertEqual(wordState.partialTail, "world")
        XCTAssertGreaterThan(wordState.wavePhase, audioState.wavePhase)

        // Identical transcript update is deduplicated.
        let sameWord = controller.update(
            stableText: "Hello ",
            unstableText: "world",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.14,
            trigger: .transcript,
            now: 1.30
        )
        XCTAssertEqual(sameWord, .deduplicated)

        // Rapid second transcript update within 0.40s is throttled cleanly.
        let rapidWord = controller.update(
            stableText: "Hello world ",
            unstableText: "again",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.14,
            trigger: .transcript,
            now: 1.35
        )
        if case let .throttled(retryAfter) = rapidWord {
            XCTAssertGreaterThan(retryAfter, 0.25)
        } else {
            XCTFail("Expected rapid word update to throttle, got \(rapidWord)")
        }

        // Still throttled at 0.30s (< 0.40s).
        let midThrottleWord = controller.update(
            stableText: "Hello world ",
            unstableText: "again",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.14,
            trigger: .transcript,
            now: 1.55
        )
        if case let .throttled(retryAfter) = midThrottleWord {
            XCTAssertGreaterThan(retryAfter, 0.05)
        } else {
            XCTFail("Expected word update at 0.30s to remain throttled, got \(midThrottleWord)")
        }

        // After 0.40s from previous transcript push (t >= 1.65), word pushes immediately.
        let nextWord = controller.update(
            stableText: "Hello world ",
            unstableText: "again",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.14,
            trigger: .transcript,
            now: 1.67
        )
        guard case let .pushed(nextWordState) = nextWord else {
            return XCTFail("Expected word update after 0.40s to push, got \(nextWord)")
        }
        XCTAssertGreaterThan(nextWordState.wavePhase, wordState.wavePhase)

        // Audio-only tick within 2.0s of a word push (t=1.67) is suppressed completely
        // so it never cancels or starves chronod word reloads.
        let suppressedAudioEarly = controller.update(
            stableText: "Hello world ",
            unstableText: "again",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.30,
            trigger: .audioLevel,
            now: 2.25
        )
        XCTAssertEqual(suppressedAudioEarly, .ignored)

        let suppressedAudioLate = controller.update(
            stableText: "Hello world ",
            unstableText: "again",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.30,
            trigger: .audioLevel,
            now: 3.60
        )
        XCTAssertEqual(suppressedAudioLate, .ignored)

        // Once >= 2.0s has elapsed since the last word push (t >= 3.67), eligible audio pushes again.
        let eligibleAudio = controller.update(
            stableText: "Hello world ",
            unstableText: "again",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.30,
            trigger: .audioLevel,
            now: 3.70
        )
        if case let .pushed(s) = eligibleAudio {
            XCTAssertGreaterThan(s.wavePhase, nextWordState.wavePhase)
        } else {
            XCTFail("Expected eligible audio update after 2.0s silence to push, got \(eligibleAudio)")
        }

        // Subsequent audio-only tick < 0.50s after last audio push (t=3.70) is throttled.
        let fastAudio = controller.update(
            stableText: "Hello world ",
            unstableText: "again",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.45,
            trigger: .audioLevel,
            now: 4.00
        )
        if case .throttled = fastAudio {
            // expected
        } else {
            XCTFail("Expected audio-only update within 0.50s to throttle, got \(fastAudio)")
        }

        // Finalizing end keeps finalized transcript visible for ~4s with frozen elapsed time.
        controller.end(
            stableText: "Hello world again.",
            unstableText: "",
            finalElapsedSeconds: 8,
            immediately: false
        )
        XCTAssertEqual(ended?.0.isRecording, false)
        XCTAssertEqual(ended?.0.isFinalizing, false)
        XCTAssertEqual(ended?.0.finalElapsedSeconds, 8)
        XCTAssertEqual(ended?.1, 4.0)
    }

    func testLiveElapsedTimerFreezesWhenNotRecording() {
        XCTAssertEqual(LiveElapsedTimerText.frozenLabel(isFinalizing: false, finalElapsedSeconds: 7), "0:07")
        XCTAssertEqual(LiveElapsedTimerText.frozenLabel(isFinalizing: false, finalElapsedSeconds: 65), "1:05")
        XCTAssertEqual(LiveElapsedTimerText.frozenLabel(isFinalizing: true, finalElapsedSeconds: 12), "0:12")
        XCTAssertEqual(LiveElapsedTimerText.frozenLabel(isFinalizing: true, finalElapsedSeconds: nil), "…")
        XCTAssertEqual(LiveElapsedTimerText.frozenLabel(isFinalizing: false, finalElapsedSeconds: nil), "DONE")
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
