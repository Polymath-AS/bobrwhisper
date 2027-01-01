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

    func testStepOneAndStepThreeModelReadinessGate() {
        // Model readiness resolution
        let notDownloaded = OnboardingProgression.resolveModelReadiness(
            isModelLoaded: false,
            isDownloading: false,
            downloadProgress: 0,
            isLoadingModel: false,
            errorMessage: nil,
            isValidOnDisk: false
        )
        XCTAssertEqual(notDownloaded, .notDownloaded)
        XCTAssertEqual(notDownloaded.statusBadgeText, "NOT DOWNLOADED")

        let downloading = OnboardingProgression.resolveModelReadiness(
            isModelLoaded: false,
            isDownloading: true,
            downloadProgress: 0.42,
            isLoadingModel: false,
            errorMessage: nil,
            isValidOnDisk: false
        )
        XCTAssertEqual(downloading, .downloading(progress: 0.42))
        XCTAssertEqual(downloading.statusBadgeText, "DOWNLOADING 42%")
        XCTAssertTrue(downloading.isBusy)

        let loading = OnboardingProgression.resolveModelReadiness(
            isModelLoaded: false,
            isDownloading: false,
            downloadProgress: 1.0,
            isLoadingModel: true,
            errorMessage: nil,
            isValidOnDisk: true
        )
        XCTAssertEqual(loading, .loading)
        XCTAssertEqual(loading.statusBadgeText, "LOADING...")
        XCTAssertTrue(loading.isBusy)

        let failed = OnboardingProgression.resolveModelReadiness(
            isModelLoaded: false,
            isDownloading: false,
            downloadProgress: 0,
            isLoadingModel: false,
            errorMessage: "HTTP 404 downloading en-ru-uk.tzf.gz",
            isValidOnDisk: false
        )
        XCTAssertEqual(failed, .failed(message: "HTTP 404 downloading en-ru-uk.tzf.gz"))
        XCTAssertEqual(failed.statusBadgeText, "FAILED")

        let ready = OnboardingProgression.resolveModelReadiness(
            isModelLoaded: true,
            isDownloading: false,
            downloadProgress: 1.0,
            isLoadingModel: false,
            errorMessage: nil,
            isValidOnDisk: true
        )
        XCTAssertEqual(ready, .ready)
        XCTAssertEqual(ready.statusBadgeText, "READY")

        // Step 1 CTA labels enforce download before advancing
        XCTAssertEqual(
            OnboardingProgression.stepOnePrimaryButtonTitle(readiness: .notDownloaded, isModelLoaded: false, micGranted: false, micDenied: false),
            "Allow Mic & Download"
        )
        XCTAssertEqual(
            OnboardingProgression.stepOnePrimaryButtonTitle(readiness: .notDownloaded, isModelLoaded: false, micGranted: true, micDenied: false),
            "Download TinyASR"
        )
        XCTAssertEqual(
            OnboardingProgression.stepOnePrimaryButtonTitle(readiness: .downloading(progress: 0.42), isModelLoaded: false, micGranted: true, micDenied: false),
            "Downloading… 42%"
        )
        XCTAssertEqual(
            OnboardingProgression.stepOnePrimaryButtonTitle(readiness: .loading, isModelLoaded: false, micGranted: true, micDenied: false),
            "Loading model…"
        )
        XCTAssertEqual(
            OnboardingProgression.stepOnePrimaryButtonTitle(readiness: failed, isModelLoaded: false, micGranted: true, micDenied: false),
            "Retry Download"
        )
        XCTAssertEqual(
            OnboardingProgression.stepOnePrimaryButtonTitle(readiness: .ready, isModelLoaded: true, micGranted: true, micDenied: false),
            "Continue →"
        )

        // Step 1 auto-advance requires BOTH mic granted AND model loaded after CTA engagement
        var progression = OnboardingProgression(initialStep: .voiceAndMic)
        XCTAssertFalse(progression.evaluateStepOneAutoAdvance(isMicGranted: true, isModelLoaded: false, awaitingModelAfterCTA: true))
        XCTAssertFalse(progression.evaluateStepOneAutoAdvance(isMicGranted: false, isModelLoaded: true, awaitingModelAfterCTA: true))
        XCTAssertFalse(progression.evaluateStepOneAutoAdvance(isMicGranted: true, isModelLoaded: true, awaitingModelAfterCTA: false))
        XCTAssertTrue(progression.evaluateStepOneAutoAdvance(isMicGranted: true, isModelLoaded: true, awaitingModelAfterCTA: true))
        // Does not double-trigger
        XCTAssertFalse(progression.evaluateStepOneAutoAdvance(isMicGranted: true, isModelLoaded: true, awaitingModelAfterCTA: true))

        // Step 3 hard sandbox gate: CANNOT enter live demo without loaded model
        XCTAssertFalse(OnboardingProgression.canEnterLiveSandbox(isModelLoaded: false))
        XCTAssertTrue(OnboardingProgression.canEnterLiveSandbox(isModelLoaded: true))
    }

    func testOnboardingStepPersistenceAcrossRestartAndClearOnCompleteOrReplay() {
        let suiteName = "com.whispy.tests.onboarding.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(OnboardingStepStorage.key, "whispy.onboardingStepRaw")
        XCTAssertEqual(OnboardingStepStorage.loadStep(from: defaults), .voiceAndMic)

        // Simulates iOS TCC SIGKILL while user is in Settings on Step 2 or Step 3.
        OnboardingStepStorage.saveStep(.keyboardSetup, to: defaults)
        XCTAssertEqual(OnboardingStepStorage.loadStep(from: defaults), .keyboardSetup)

        OnboardingStepStorage.saveStep(.testKeyboard, to: defaults)
        XCTAssertEqual(OnboardingStepStorage.loadStep(from: defaults), .testKeyboard)

        // Corrupt/out-of-range raw value safely falls back to Step 1.
        defaults.set(999, forKey: OnboardingStepStorage.key)
        XCTAssertEqual(OnboardingStepStorage.loadStep(from: defaults), .voiceAndMic)

        // Clearing on onboarding completion or replay resets back to Step 1.
        OnboardingStepStorage.saveStep(.instantTrigger, to: defaults)
        XCTAssertEqual(OnboardingStepStorage.loadStep(from: defaults), .instantTrigger)
        OnboardingStepStorage.clear(in: defaults)
        XCTAssertNil(defaults.object(forKey: OnboardingStepStorage.key))
        XCTAssertEqual(OnboardingStepStorage.loadStep(from: defaults), .voiceAndMic)
    }

    func testStepTwoAllowsContinueWhenKeyboardEnabledWithoutFullAccessSignal() {
        XCTAssertFalse(OnboardingProgression.canContinueFromKeyboardSetup(isKeyboardEnabled: false))
        XCTAssertEqual(
            OnboardingProgression.stepTwoPrimaryButtonTitle(isKeyboardEnabled: false),
            "Open Whispy Settings ↗"
        )
        XCTAssertEqual(
            OnboardingProgression.stepTwoFullAccessStatusText(isKeyboardEnabled: false, isFullAccessGranted: false),
            "NOT GRANTED"
        )

        // Once Whispy Keyboard is enabled in Settings, Continue -> is unlocked even before
        // WhispyKeyboard has launched on Step 3 to report hasFullAccess.
        XCTAssertTrue(OnboardingProgression.canContinueFromKeyboardSetup(isKeyboardEnabled: true))
        XCTAssertEqual(
            OnboardingProgression.stepTwoPrimaryButtonTitle(isKeyboardEnabled: true),
            "Continue →"
        )
        XCTAssertEqual(
            OnboardingProgression.stepTwoFullAccessStatusText(isKeyboardEnabled: true, isFullAccessGranted: false),
            "VERIFY ON NEXT STEP"
        )
        XCTAssertEqual(
            OnboardingProgression.stepTwoFullAccessStatusText(isKeyboardEnabled: true, isFullAccessGranted: true),
            "GRANTED"
        )
    }
}
