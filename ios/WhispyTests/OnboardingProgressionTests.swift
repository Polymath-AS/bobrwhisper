import XCTest
@testable import Whispy

final class OnboardingProgressionTests: XCTestCase {
    func testStepMetadataAndLinearProgression() {
        XCTAssertEqual(OnboardingStep.totalSteps, 4)
        XCTAssertEqual(OnboardingStep.voiceAndMic.counterLabel, "01 / 04")
        XCTAssertEqual(OnboardingStep.keyboardSetup.counterLabel, "02 / 04")
        XCTAssertEqual(OnboardingStep.testKeyboard.counterLabel, "03 / 04")
        XCTAssertEqual(OnboardingStep.instantTrigger.counterLabel, "04 / 04")
        XCTAssertEqual(OnboardingStep.voiceAndMic.silkscreenTitle, "01 · MODEL & MIC")
        XCTAssertEqual(OnboardingStep.keyboardSetup.silkscreenTitle, "02 · WHISPY KEYBOARD")
        XCTAssertEqual(OnboardingStep.testKeyboard.silkscreenTitle, "03 · TEST YOUR KEYBOARD")
        XCTAssertEqual(OnboardingStep.instantTrigger.silkscreenTitle, "04 · INSTANT TRIGGER")

        var progression = OnboardingProgression()
        XCTAssertEqual(progression.currentStep, .voiceAndMic)
        XCTAssertFalse(progression.isCompleted)

        progression.advance(nowUnixMs: 1_000)
        XCTAssertEqual(progression.currentStep, .keyboardSetup)

        progression.advance(nowUnixMs: 2_000)
        XCTAssertEqual(progression.currentStep, .testKeyboard)
        XCTAssertEqual(progression.sandboxEnteredAtUnixMs, 2_000)

        progression.goBack()
        XCTAssertEqual(progression.currentStep, .keyboardSetup)

        progression.skipCurrentStep(nowUnixMs: 3_000)
        XCTAssertEqual(progression.currentStep, .testKeyboard)

        progression.advance(nowUnixMs: 4_000)
        XCTAssertEqual(progression.currentStep, .instantTrigger)
        XCTAssertFalse(progression.isCompleted)

        progression.advance(nowUnixMs: 5_000)
        XCTAssertTrue(progression.isCompleted)
    }

    func testKeyboardSetupAutoAdvancesOnlyWhenBothTogglesAreOn() {
        var progression = OnboardingProgression(initialStep: .keyboardSetup)

        XCTAssertFalse(progression.evaluateKeyboardAutoAdvance(isKeyboardEnabled: false, isFullAccessGranted: false))
        XCTAssertFalse(progression.evaluateKeyboardAutoAdvance(isKeyboardEnabled: true, isFullAccessGranted: false))
        XCTAssertFalse(progression.evaluateKeyboardAutoAdvance(isKeyboardEnabled: false, isFullAccessGranted: true))

        // Both enabled -> fires once for the 600 ms Sage Ready beat.
        XCTAssertTrue(progression.evaluateKeyboardAutoAdvance(isKeyboardEnabled: true, isFullAccessGranted: true))
        // Repeated scenePhase activations do not double-trigger.
        XCTAssertFalse(progression.evaluateKeyboardAutoAdvance(isKeyboardEnabled: true, isFullAccessGranted: true))
    }

    func testKeyboardAutoAdvanceDoesNotFireOutsideKeyboardStep() {
        var progression = OnboardingProgression(initialStep: .voiceAndMic)
        XCTAssertFalse(progression.evaluateKeyboardAutoAdvance(isKeyboardEnabled: true, isFullAccessGranted: true))
    }

    func testSandboxChecklistDetectsKeyboardSwitchAndDictatedSentence() {
        var progression = OnboardingProgression(initialStep: .keyboardSetup)
        progression.advance(nowUnixMs: 100_000)
        XCTAssertEqual(progression.currentStep, .testKeyboard)

        // Never seen -> waiting
        XCTAssertFalse(progression.hasObservedWhispyKeyboard(keyboardLastSeenUnixMs: 0, nowUnixMs: 100_500))
        // Stale old timestamp -> waiting
        XCTAssertFalse(progression.hasObservedWhispyKeyboard(keyboardLastSeenUnixMs: 10_000, nowUnixMs: 100_500))
        // Fresh timestamp after entering sandbox -> ready
        XCTAssertTrue(progression.hasObservedWhispyKeyboard(keyboardLastSeenUnixMs: 100_250, nowUnixMs: 100_500))

        // Dictated sentence detection ignores blank whitespace
        XCTAssertFalse(progression.hasDictatedSentence(in: ""))
        XCTAssertFalse(progression.hasDictatedSentence(in: "   \n\t "))
        XCTAssertTrue(progression.hasDictatedSentence(in: "Hello from Whispy."))
    }
}
