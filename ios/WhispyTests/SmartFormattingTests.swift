import XCTest
@testable import Whispy

final class SmartFormattingTests: XCTestCase {
    private var savedSmartFormatting: Any?
    private var savedTone: Any?

    override func setUp() {
        super.setUp()
        let defaults = UserDefaults.standard
        savedSmartFormatting = defaults.object(forKey: "smartFormattingEnabled")
        savedTone = defaults.object(forKey: "tone")
    }

    override func tearDown() {
        let defaults = UserDefaults.standard
        if let savedSmartFormatting {
            defaults.set(savedSmartFormatting, forKey: "smartFormattingEnabled")
        } else {
            defaults.removeObject(forKey: "smartFormattingEnabled")
        }
        if let savedTone {
            defaults.set(savedTone, forKey: "tone")
        } else {
            defaults.removeObject(forKey: "tone")
        }
        super.tearDown()
    }

    // MARK: - Tier 0 Bypass Gate

    func testBypassSkipsRawModeAndEmptyText() {
        XCTAssertFalse(
            AppleIntelligenceFormatter.shouldFormat(
                raw: "uh first buy milk second buy eggs and also check https://example.com",
                cleaned: "First buy milk, second buy eggs, and also check https://example.com.",
                mode: .raw
            )
        )
        XCTAssertFalse(
            AppleIntelligenceFormatter.shouldFormat(raw: "", cleaned: "", mode: .standard)
        )
        XCTAssertFalse(
            AppleIntelligenceFormatter.shouldFormat(raw: "   ", cleaned: "  \n\t ", mode: .standard)
        )
    }

    func testBypassSkipsShortCleanVoiceCommands() {
        let shortCleanCommands: [(raw: String, cleaned: String)] = [
            ("Open settings", "Open settings."),
            ("Turn on the living room lights", "Turn on the living room lights."),
            ("Remind me to call Sarah at five", "Remind me to call Sarah at five."),
            ("Send message to Mom on iPhone", "Send message to Mom on iPhone."),
            ("What time is the meeting tomorrow", "What time is the meeting tomorrow?"),
            ("Set timer for ten minutes", "Set timer for ten minutes."),
        ]

        for sample in shortCleanCommands {
            XCTAssertFalse(
                AppleIntelligenceFormatter.shouldFormat(
                    raw: sample.raw,
                    cleaned: sample.cleaned,
                    mode: .standard
                ),
                "Expected Tier 0 bypass for short clean command: \(sample.cleaned)"
            )
        }
    }

    func testBypassRoutesLongMessyListAndTechnicalUtterances() {
        // Long (> 8 words)
        XCTAssertTrue(
            AppleIntelligenceFormatter.shouldFormat(
                raw: "We need to ship the updated release notes before the team standup tomorrow morning",
                cleaned: "We need to ship the updated release notes before the team standup tomorrow morning.",
                mode: .standard
            )
        )

        // Residual filler in raw
        XCTAssertTrue(
            AppleIntelligenceFormatter.shouldFormat(
                raw: "uh send that to Alex",
                cleaned: "Send that to Alex.",
                mode: .standard
            )
        )

        // Restart / self-correction cue
        XCTAssertTrue(
            AppleIntelligenceFormatter.shouldFormat(
                raw: "Meet Tuesday wait no Wednesday",
                cleaned: "Meet Tuesday wait no Wednesday.",
                mode: .standard
            )
        )

        // Stutter repetition cue
        XCTAssertTrue(
            AppleIntelligenceFormatter.shouldFormat(
                raw: "check the the logs",
                cleaned: "Check the the logs.",
                mode: .standard
            )
        )

        // Spoken enumeration / list cue
        XCTAssertTrue(
            AppleIntelligenceFormatter.shouldFormat(
                raw: "First buy milk second buy eggs",
                cleaned: "First buy milk second buy eggs.",
                mode: .standard
            )
        )
        XCTAssertTrue(
            AppleIntelligenceFormatter.shouldFormat(
                raw: "Number one run the tests",
                cleaned: "Number one run the tests.",
                mode: .standard
            )
        )

        // Technical cues (CLI flag, URL, file path)
        XCTAssertTrue(
            AppleIntelligenceFormatter.shouldFormat(
                raw: "Run git status --short",
                cleaned: "Run git status --short.",
                mode: .standard
            )
        )
        XCTAssertTrue(
            AppleIntelligenceFormatter.shouldFormat(
                raw: "Open https://example.com/docs",
                cleaned: "Open https://example.com/docs.",
                mode: .standard
            )
        )
        XCTAssertTrue(
            AppleIntelligenceFormatter.shouldFormat(
                raw: "Edit src/main.zig now",
                cleaned: "Edit src/main.zig now.",
                mode: .standard
            )
        )
    }

    // MARK: - Output Validator

    func testValidatorAcceptsCleanProseAndMarkdownLists() {
        XCTAssertTrue(
            AppleIntelligenceFormatter.validateFormattedOutput(
                input: "We need to meet Thursday wait no Friday at 10:30 to review the roadmap.",
                candidate: "We need to meet Friday at 10:30 to review the roadmap."
            )
        )

        // Numbered Markdown list
        let numberedInput = "For the release checklist first run zig build lint second run zig build test third upload build 5."
        let numberedCandidate = """
        For the release checklist:
        1. Run zig build lint
        2. Run zig build test
        3. Upload build 5
        """
        XCTAssertTrue(
            AppleIntelligenceFormatter.validateFormattedOutput(
                input: numberedInput,
                candidate: numberedCandidate
            )
        )

        // Bulleted Markdown list with URL, CLI flag, and number preserved
        let bulletInput = "Remember two things check https://github.com/polymath-as/bobrwhisper and run zig build --release=fast on port 8080."
        let bulletCandidate = """
        Remember two things:
        - Check https://github.com/polymath-as/bobrwhisper
        - Run zig build --release=fast on port 8080
        """
        XCTAssertTrue(
            AppleIntelligenceFormatter.validateFormattedOutput(
                input: bulletInput,
                candidate: bulletCandidate
            )
        )
    }

    func testValidatorRejectsEmptyChattyPreamblesAndRefusals() {
        let input = "Please schedule the architecture review for Thursday at 2pm with the mobile team."

        XCTAssertFalse(
            AppleIntelligenceFormatter.validateFormattedOutput(input: input, candidate: "")
        )
        XCTAssertFalse(
            AppleIntelligenceFormatter.validateFormattedOutput(input: input, candidate: "   \n ")
        )
        XCTAssertFalse(
            AppleIntelligenceFormatter.validateFormattedOutput(
                input: input,
                candidate: "Sure, here is the cleaned transcript: Please schedule the architecture review for Thursday at 2pm."
            )
        )
        XCTAssertFalse(
            AppleIntelligenceFormatter.validateFormattedOutput(
                input: input,
                candidate: "Here is your formatted text:\nPlease schedule the architecture review."
            )
        )
        XCTAssertFalse(
            AppleIntelligenceFormatter.validateFormattedOutput(
                input: input,
                candidate: "I cannot assist with scheduling meetings."
            )
        )
        XCTAssertFalse(
            AppleIntelligenceFormatter.validateFormattedOutput(
                input: input,
                candidate: "```\nPlease schedule the architecture review for Thursday at 2pm.\n```"
            )
        )
    }

    func testValidatorRejectsExcessiveExpansionAndSevereTruncation() {
        let longInput = "We should finalize the onboarding copy, test keyboard dictation on iPhone, and verify Live Activity updates before shipping."

        // Severe truncation (< 0.55x on long input)
        XCTAssertFalse(
            AppleIntelligenceFormatter.validateFormattedOutput(
                input: longInput,
                candidate: "We should finalize the onboarding copy."
            )
        )

        // Excessive expansion (> 1.45x + 12 chars)
        let bloated = longInput + " Additionally, I have taken the liberty of adding extra action items, detailed project milestones, stakeholder follow-ups, and comprehensive QA sign-off steps."
        XCTAssertFalse(
            AppleIntelligenceFormatter.validateFormattedOutput(
                input: longInput,
                candidate: bloated
            )
        )
    }

    func testValidatorRejectsDroppedFlagsURLsEmailsAndNumbers() {
        // Dropped CLI flag
        XCTAssertFalse(
            AppleIntelligenceFormatter.validateFormattedOutput(
                input: "Run xcodebuild test --verbose on the simulator target right now.",
                candidate: "Run xcodebuild test on the simulator target right now."
            )
        )

        // Dropped URL
        XCTAssertFalse(
            AppleIntelligenceFormatter.validateFormattedOutput(
                input: "Send them the docs link at https://example.com/v2/guide before noon.",
                candidate: "Send them the docs link before noon."
            )
        )

        // Dropped number
        XCTAssertFalse(
            AppleIntelligenceFormatter.validateFormattedOutput(
                input: "Invoice number 4829 is due on April 15 for $1250.",
                candidate: "Invoice number is due on April 15 for $1250."
            )
        )

        // Dropped email
        XCTAssertFalse(
            AppleIntelligenceFormatter.validateFormattedOutput(
                input: "Forward the build notes to team@whispy.dev after lunch.",
                candidate: "Forward the build notes after lunch."
            )
        )
    }

    // MARK: - Timeout, Availability & Fallback Behavior

    func testTimeoutFallsBackToDeterministicCleanText() async {
        let deterministic = "First update the roadmap, second sync with engineering, and third publish build 7."
        let formatter = AppleIntelligenceFormatter(
            timeoutSeconds: 0.05,
            availabilityProvider: { .available },
            backend: { _ in
                try await Task.sleep(nanoseconds: 500_000_000)
                return "Should have timed out."
            }
        )

        let result = await formatter.format(raw: deterministic, cleaned: deterministic, mode: .standard)
        XCTAssertEqual(result, deterministic)
    }

    func testUnavailableModelFallsBackWithoutInvokingBackend() async {
        final class CallCounter: @unchecked Sendable {
            var count = 0
        }
        let counter = CallCounter()
        let deterministic = "First update the roadmap, second sync with engineering, and third publish build 7."

        let formatter = AppleIntelligenceFormatter(
            timeoutSeconds: 1.0,
            availabilityProvider: { .deviceNotEligible },
            backend: { text in
                counter.count += 1
                return text
            }
        )

        let result = await formatter.format(raw: deterministic, cleaned: deterministic, mode: .standard)
        XCTAssertEqual(result, deterministic)
        XCTAssertEqual(counter.count, 0)
    }

    func testTier0BypassNeverInvokesBackend() async {
        final class CallCounter: @unchecked Sendable {
            var count = 0
        }
        let counter = CallCounter()

        let formatter = AppleIntelligenceFormatter(
            timeoutSeconds: 1.0,
            availabilityProvider: { .available },
            backend: { _ in
                counter.count += 1
                return "Mutated"
            }
        )

        let result = await formatter.format(
            raw: "Open settings",
            cleaned: "Open settings.",
            mode: .standard
        )
        XCTAssertEqual(result, "Open settings.")
        XCTAssertEqual(counter.count, 0)
    }

    func testValidBackendOutputIsAcceptedAndInvalidOutputFallsBack() async {
        let messyInput = "For groceries first buy milk second buy 2 loaves of bread third pick up apples."
        let expectedList = """
        For groceries:
        1. Buy milk
        2. Buy 2 loaves of bread
        3. Pick up apples
        """

        let goodFormatter = AppleIntelligenceFormatter(
            timeoutSeconds: 1.0,
            availabilityProvider: { .available },
            backend: { _ in expectedList }
        )
        let accepted = await goodFormatter.format(raw: messyInput, cleaned: messyInput, mode: .standard)
        XCTAssertEqual(accepted, expectedList)

        let chattyFormatter = AppleIntelligenceFormatter(
            timeoutSeconds: 1.0,
            availabilityProvider: { .available },
            backend: { _ in "Sure, here is your list:\n\(expectedList)" }
        )
        let rejectedFallback = await chattyFormatter.format(raw: messyInput, cleaned: messyInput, mode: .standard)
        XCTAssertEqual(rejectedFallback, messyInput)
    }

    func testAvailabilitySubtitleCopyIsUserFriendly() {
        XCTAssertEqual(
            AppleIntelligenceAvailability.available.settingsSubtitle,
            "Uses on-device Apple Intelligence for messy speech & lists"
        )
        XCTAssertEqual(
            AppleIntelligenceAvailability.deviceNotEligible.settingsSubtitle,
            "Requires Apple Intelligence on this iPhone"
        )
        XCTAssertEqual(
            AppleIntelligenceAvailability.unsupportedOS.settingsSubtitle,
            "Requires Apple Intelligence on this iPhone"
        )
    }

    // MARK: - AppState & Keyboard Live Insertion Integration

    @MainActor
    func testAppStateSmartFormattingPreservesKeyboardLiveInsertionWithoutDuplication() {
        let appState = AppState()
        appState.tone = .standard
        appState.smartFormattingEnabled = true

        let messyFinal = "For groceries first buy milk second buy 2 loaves of bread third pick up apples."
        let expectedPolished = """
        For groceries:
        1. Buy milk
        2. Buy 2 loaves of bread
        3. Pick up apples
        """

        let doneExpectation = expectation(description: "Smart formatting completes")
        appState.smartFormatter = AppleIntelligenceFormatter(
            timeoutSeconds: 1.0,
            availabilityProvider: { .available },
            backend: { _ in expectedPolished }
        )
        appState.smartFormatCompletionHook = { polished in
            XCTAssertEqual(polished, expectedPolished)
            doneExpectation.fulfill()
        }

        // Simulate Keyboard LiveInsertionTracker observing App Group snapshots.
        var tracker = LiveInsertionTracker()
        var buffer = ""
        func applyLatestSnapshot() {
            let snap = KeyboardSharedState.readSnapshot()
            switch tracker.apply(snapshot: snap, documentContextBeforeInput: buffer) {
            case .none:
                break
            case let .edit(deleteBackwardCount, insertText):
                buffer.removeLast(deleteBackwardCount)
                buffer.append(insertText)
            case .detached:
                XCTFail("Keyboard tracker should never detach during smart formatting transition")
            }
        }

        let sessionID: UInt64 = 777
        appState.beginTranscriptSessionForTesting(sessionID)

        // 1. Streaming update
        appState.handleTranscriptUpdate(
            sessionID: sessionID,
            revision: 1,
            phase: .recognizing,
            stable: "For groceries first buy milk ",
            unstable: "second buy 2"
        )
        applyLatestSnapshot()
        XCTAssertEqual(buffer, "For groceries first buy milk second buy 2")

        // 2. Zig emits FINAL -> AppState immediately surfaces deterministic text as `.cleaning`
        // and enters `.formatting` without blocking UI.
        appState.handleTranscriptUpdate(
            sessionID: sessionID,
            revision: 2,
            phase: .final,
            stable: messyFinal,
            unstable: ""
        )
        XCTAssertEqual(appState.status, .formatting)
        XCTAssertEqual(appState.lastTranscript, messyFinal)
        XCTAssertFalse(appState.isAudioSessionActive)
        applyLatestSnapshot()
        XCTAssertEqual(buffer, messyFinal)
        XCTAssertEqual(tracker.activeSessionID, sessionID)

        // 3. Apple Intelligence finishes -> AppState publishes revision 3 as `.final`.
        wait(for: [doneExpectation], timeout: 2.0)

        XCTAssertEqual(appState.status, .ready)
        XCTAssertEqual(appState.lastTranscript, expectedPolished)
        XCTAssertEqual(appState.transcriptLog.first?.text, expectedPolished)
        applyLatestSnapshot()
        XCTAssertEqual(buffer, expectedPolished)
        XCTAssertEqual(tracker.lastCommittedText, expectedPolished)
    }

    @MainActor
    func testAppStateSkipsSmartFormattingWhenDisabledOrBypassed() {
        final class CallCounter: @unchecked Sendable {
            var count = 0
        }
        let counter = CallCounter()
        let appState = AppState()
        appState.tone = .standard
        appState.smartFormattingEnabled = false
        appState.smartFormatter = AppleIntelligenceFormatter(
            timeoutSeconds: 1.0,
            availabilityProvider: { .available },
            backend: { text in
                counter.count += 1
                return text
            }
        )

        let sessionID: UInt64 = 778
        appState.beginTranscriptSessionForTesting(sessionID)
        let longText = "First update the roadmap, second sync with engineering, and third publish build 7."
        appState.handleTranscriptUpdate(
            sessionID: sessionID,
            revision: 1,
            phase: .final,
            stable: longText,
            unstable: ""
        )

        XCTAssertNotEqual(appState.status, .formatting)
        XCTAssertEqual(appState.lastTranscript, longText)
        XCTAssertEqual(appState.transcriptLog.first?.text, longText)
        XCTAssertEqual(counter.count, 0)
    }
}
