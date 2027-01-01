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

    func testCompactSplitEmptyAndWhitespaceInputReturnsEmptySides() {
        let empty = LiveTickerFormatter.compactSplit(stableText: "", unstableText: "")
        XCTAssertTrue(empty.isEmpty)
        XCTAssertTrue(empty.leading.isEmpty)
        XCTAssertTrue(empty.trailing.isEmpty)

        let whitespace = LiveTickerFormatter.compactSplit(stableText: "   \n\t ", unstableText: " \r\n ")
        XCTAssertTrue(whitespace.isEmpty)
        XCTAssertTrue(whitespace.leading.isEmpty)
        XCTAssertTrue(whitespace.trailing.isEmpty)
    }

    func testCompactSplitShortTextKeepsLeadingEmptyAndPopulatesTrailing() {
        let short = LiveTickerFormatter.compactSplit(
            stableText: "  Hello ",
            unstableText: "world  "
        )
        XCTAssertFalse(short.isEmpty)
        XCTAssertTrue(short.leading.isEmpty)
        XCTAssertEqual(short.trailing.committed, "Hello ")
        XCTAssertEqual(short.trailing.partial, "world")
        XCTAssertEqual(short.trailing.combined, "Hello world")
        XCTAssertFalse(short.trailing.hasLeadingTrim)

        // Exact 13-char boundary still stays solely on trailing so the minimal status LED stays visible.
        let exactBoundary = LiveTickerFormatter.compactSplit(
            stableText: "Quick note ",
            unstableText: "ok"
        )
        XCTAssertEqual(exactBoundary.trailing.combined.count, 13)
        XCTAssertTrue(exactBoundary.leading.isEmpty)
        XCTAssertEqual(exactBoundary.trailing.committed, "Quick note ")
        XCTAssertEqual(exactBoundary.trailing.partial, "ok")

        // 14-char phrase spills cleanly across the camera cutout instead of clipping its leading letter.
        let spillsAt14 = LiveTickerFormatter.compactSplit(
            stableText: "Quick note ",
            unstableText: "now"
        )
        XCTAssertEqual(spillsAt14.leading.committed, "Quick")
        XCTAssertEqual(spillsAt14.leading.partial, "")
        XCTAssertEqual(spillsAt14.trailing.committed, "note ")
        XCTAssertEqual(spillsAt14.trailing.partial, "now")
        XCTAssertEqual("\(spillsAt14.leading.combined) \(spillsAt14.trailing.combined)", "Quick note now")
    }

    func testCompactSplitLongMultiWordSplitsCleanlyWithoutOverlapOrGap() {
        let split = LiveTickerFormatter.compactSplit(
            stableText: "the design review to ",
            unstableText: "ten"
        )
        XCTAssertEqual(split.leading.committed, "the design")
        XCTAssertEqual(split.leading.partial, "")
        XCTAssertEqual(split.trailing.committed, "review to ")
        XCTAssertEqual(split.trailing.partial, "ten")
        XCTAssertFalse(split.leading.hasLeadingTrim)
        XCTAssertTrue(split.trailing.hasLeadingTrim)
        // Zero duplicated words, zero skipped gap, zero stray boundary spaces.
        XCTAssertEqual("\(split.leading.combined) \(split.trailing.combined)", "the design review to ten")
        XCTAssertFalse(split.leading.combined.hasPrefix(" "))
        XCTAssertFalse(split.leading.combined.hasSuffix(" "))
        XCTAssertFalse(split.trailing.combined.hasPrefix(" "))
        XCTAssertFalse(split.trailing.combined.hasSuffix(" "))

        // Longer sentence trims older words off leading while preserving exact continuity across camera.
        let fullSentence = "Okay, quick note for Thursday: move the design review to ten, and ask"
        let longSplit = LiveTickerFormatter.compactSplit(
            stableText: "Okay, quick note for Thursday: move the design review to ten, ",
            unstableText: "and ask"
        )
        XCTAssertTrue(longSplit.leading.hasLeadingTrim)
        XCTAssertTrue(longSplit.trailing.hasLeadingTrim)
        XCTAssertLessThanOrEqual(longSplit.leading.combined.count, 14)
        XCTAssertLessThanOrEqual(longSplit.trailing.combined.count, 13)
        XCTAssertEqual(longSplit.leading.committed, "review to")
        XCTAssertEqual(longSplit.leading.partial, "")
        XCTAssertEqual(longSplit.trailing.committed, "ten, ")
        XCTAssertEqual(longSplit.trailing.partial, "and ask")
        XCTAssertTrue(fullSentence.hasSuffix("\(longSplit.leading.combined) \(longSplit.trailing.combined)"))
    }

    func testCompactSplitPreservesCommittedAndPartialSplitAcrossBothSides() {
        // Partial text starts inside `leading` and continues through `trailing`.
        let split = LiveTickerFormatter.compactSplit(
            stableText: "the ",
            unstableText: "design review to ten"
        )
        XCTAssertEqual(split.leading.committed, "the ")
        XCTAssertEqual(split.leading.partial, "design")
        XCTAssertEqual(split.trailing.committed, "")
        XCTAssertEqual(split.trailing.partial, "review to ten")
        XCTAssertEqual("\(split.leading.combined) \(split.trailing.combined)", "the design review to ten")

        // Newlines collapse cleanly and boundary whitespace between sides is trimmed.
        let multiline = LiveTickerFormatter.compactSplit(
            stableText: "the design\n\n",
            unstableText: "review\r\nto ten"
        )
        XCTAssertEqual(multiline.leading.committed, "the design")
        XCTAssertEqual(multiline.leading.partial, "")
        XCTAssertEqual(multiline.trailing.committed, "")
        XCTAssertEqual(multiline.trailing.partial, "review to ten")
    }

    func testCompactSplitUltraLongSingleTokenFallback() {
        let token = "abcdefghijklmnopqrstuvwxyz0123456789"
        let split = LiveTickerFormatter.compactSplit(
            stableText: "abcdefghijklmnopqrstuvwxy",
            unstableText: "z0123456789"
        )
        XCTAssertEqual(split.leading.combined.count, 14)
        XCTAssertEqual(split.trailing.combined.count, 13)
        XCTAssertEqual(split.leading.combined + split.trailing.combined, String(token.suffix(27)))
        XCTAssertEqual(split.leading.committed, "jklmnopqrstuvw")
        XCTAssertEqual(split.leading.partial, "")
        XCTAssertEqual(split.trailing.committed, "xy")
        XCTAssertEqual(split.trailing.partial, "z0123456789")
        XCTAssertTrue(split.leading.hasLeadingTrim)
        XCTAssertTrue(split.trailing.hasLeadingTrim)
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

        // Tiny noise change (< 0.015) is ignored.
        let quietAudio = controller.update(
            stableText: "",
            unstableText: "",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.008,
            trigger: .audioLevel,
            now: 1.1
        )
        XCTAssertEqual(quietAudio, .ignored)
        XCTAssertEqual(pushedStates.count, 0)

        // Normal speech RMS jump (>= 0.015) pushes and advances wavePhase.
        let speechAudio = controller.update(
            stableText: "",
            unstableText: "",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.035,
            trigger: .audioLevel,
            now: 1.2
        )
        guard case let .pushed(audioState) = speechAudio else {
            return XCTFail("Expected speech audio update to push, got \(speechAudio)")
        }
        XCTAssertGreaterThan(audioState.wavePhase, 0)

        // Immediate word update 0.05s later MUST NOT be suppressed by the audio push at t=1.2!
        let wordPush = controller.update(
            stableText: "Hello ",
            unstableText: "world",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.035,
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
            audioLevel: 0.035,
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
            audioLevel: 0.035,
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
            audioLevel: 0.035,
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
            audioLevel: 0.035,
            trigger: .transcript,
            now: 1.67
        )
        guard case let .pushed(nextWordState) = nextWord else {
            return XCTFail("Expected word update after 0.40s to push, got \(nextWord)")
        }
        XCTAssertGreaterThan(nextWordState.wavePhase, wordState.wavePhase)

        // Audio-only tick within 0.45s of a word push (t=1.67) is suppressed briefly
        // so it never cancels or starves chronod word reloads.
        let suppressedAudioEarly = controller.update(
            stableText: "Hello world ",
            unstableText: "again",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.075,
            trigger: .audioLevel,
            now: 1.95
        )
        XCTAssertEqual(suppressedAudioEarly, .ignored)

        let suppressedAudioJustBeforeWindow = controller.update(
            stableText: "Hello world ",
            unstableText: "again",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.075,
            trigger: .audioLevel,
            now: 2.10
        )
        XCTAssertEqual(suppressedAudioJustBeforeWindow, .ignored)

        // Once >= 0.45s has elapsed since the last word push (t >= 2.12), eligible audio pushes again.
        let eligibleAudio = controller.update(
            stableText: "Hello world ",
            unstableText: "again",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.075,
            trigger: .audioLevel,
            now: 2.15
        )
        if case let .pushed(s) = eligibleAudio {
            XCTAssertGreaterThan(s.wavePhase, nextWordState.wavePhase)
        } else {
            XCTFail("Expected eligible audio update after 0.45s window to push, got \(eligibleAudio)")
        }

        // Subsequent audio-only tick < 0.50s after last audio push (t=2.15) is throttled.
        let fastAudio = controller.update(
            stableText: "Hello world ",
            unstableText: "again",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.040,
            trigger: .audioLevel,
            now: 2.45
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

    func testLiveActivityControllerSilentPauseHeartbeatAdvancesWavePhase() {
        XCTAssertEqual(LiveActivityController.audioLevelDeltaThreshold, 0.015, accuracy: 0.0001)
        XCTAssertEqual(LiveActivityController.audioSuppressAfterTranscriptInterval, 0.45, accuracy: 0.0001)
        XCTAssertEqual(LiveActivityController.recordingHeartbeatInterval, 0.85, accuracy: 0.0001)

        let controller = LiveActivityController()
        var pushedStates: [WhispyActivityAttributes.ContentState] = []
        controller.pushSink = { pushedStates.append($0) }
        controller.resetSchedulingState(
            initialState: WhispyActivityAttributes.ContentState(isRecording: true, audioLevel: 0.0005),
            now: 10.0
        )

        // Before 0.85s during steady silence, identical state is deduplicated.
        let earlyQuiet = controller.update(
            stableText: "",
            unstableText: "",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.0005,
            trigger: .audioLevel,
            now: 10.60
        )
        XCTAssertEqual(earlyQuiet, .deduplicated)
        XCTAssertEqual(pushedStates.count, 0)

        // At >= 0.85s of steady silence while recording, heartbeat advances wavePhase!
        let firstHeartbeat = controller.update(
            stableText: "",
            unstableText: "",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.0005,
            trigger: .audioLevel,
            now: 10.85
        )
        guard case let .pushed(beat1) = firstHeartbeat else {
            return XCTFail("Expected silent-pause heartbeat to push at 0.85s, got \(firstHeartbeat)")
        }
        XCTAssertGreaterThan(beat1.wavePhase, 0)

        // Immediately after heartbeat, silence deduplicates again until another 0.85s elapses.
        let betweenBeats = controller.update(
            stableText: "",
            unstableText: "",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.0005,
            trigger: .audioLevel,
            now: 11.20
        )
        XCTAssertEqual(betweenBeats, .deduplicated)

        // After a word push at t=11.30, heartbeat waits 0.85s from the word push (t >= 12.15).
        let wordPush = controller.update(
            stableText: "Testing pause",
            unstableText: "",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.0005,
            trigger: .transcript,
            now: 11.30
        )
        guard case let .pushed(wordState) = wordPush else {
            return XCTFail("Expected word push to succeed, got \(wordPush)")
        }

        let beforePostWordBeat = controller.update(
            stableText: "Testing pause",
            unstableText: "",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.0005,
            trigger: .audioLevel,
            now: 12.00
        )
        XCTAssertEqual(beforePostWordBeat, .deduplicated)

        let postWordBeat = controller.update(
            stableText: "Testing pause",
            unstableText: "",
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0.0005,
            trigger: .audioLevel,
            now: 12.15
        )
        guard case let .pushed(beat2) = postWordBeat else {
            return XCTFail("Expected post-word silent heartbeat to push at +0.85s, got \(postWordBeat)")
        }
        XCTAssertGreaterThan(beat2.wavePhase, wordState.wavePhase)

        // When NOT recording, silent heartbeat must NEVER fire.
        _ = controller.update(
            stableText: "Testing pause",
            unstableText: "",
            isRecording: false,
            isFinalizing: true,
            audioLevel: 0,
            trigger: .lifecycle,
            now: 12.50
        )
        let idleCheck = controller.update(
            stableText: "Testing pause",
            unstableText: "",
            isRecording: false,
            isFinalizing: true,
            audioLevel: 0,
            trigger: .audioLevel,
            now: 15.00
        )
        XCTAssertEqual(idleCheck, .deduplicated)
    }

    func testDynamicIslandCompactTrailingMinimumWidthPreventsZeroCollapse() {
        XCTAssertEqual(DynamicIslandCompactTrailingView.compactMinWidth, 48)
        XCTAssertEqual(DynamicIslandCompactTrailingView.compactMaxWidth, 92)
        XCTAssertEqual(DynamicIslandCompactTrailingView.compactFixedWidth, 92)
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
