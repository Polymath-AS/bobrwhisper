import AVFoundation
import CoreGraphics
import WhispyKit
import XCTest
@testable import Whispy

final class KeyboardDictationGestureTests: XCTestCase {
    func testHoldAndReleaseStopsRecording() {
        var gesture = KeyboardDictationGesture()
        XCTAssertEqual(gesture.state, .idle)

        XCTAssertEqual(gesture.touchDown(at: 10.0), .startRecording)
        XCTAssertEqual(gesture.state, .pressing)

        XCTAssertEqual(gesture.holdTimerFired(at: 10.20), .none)
        XCTAssertEqual(gesture.state, .pressing)

        XCTAssertEqual(gesture.holdTimerFired(at: 10.35), .none)
        XCTAssertEqual(gesture.state, .holding)

        XCTAssertEqual(gesture.touchUp(at: 10.80), .stopRecording)
        XCTAssertEqual(gesture.state, .idle)
    }

    func testHoldThresholdReachedAtReleaseWithoutTimerTickStopsRecording() {
        var gesture = KeyboardDictationGesture()
        XCTAssertEqual(gesture.touchDown(at: 1.0), .startRecording)
        XCTAssertEqual(gesture.state, .pressing)

        XCTAssertEqual(gesture.touchUp(at: 1.35), .stopRecording)
        XCTAssertEqual(gesture.state, .idle)
    }

    func testQuickTapLocksHandsFreeAndSecondTapStops() {
        var gesture = KeyboardDictationGesture()

        XCTAssertEqual(gesture.touchDown(at: 2.0), .startRecording)
        XCTAssertEqual(gesture.state, .pressing)

        // Release before 0.35 s locks into hands-free recording.
        XCTAssertEqual(gesture.touchUp(at: 2.18), .none)
        XCTAssertEqual(gesture.state, .locked)

        // Second tap stops recording cleanly.
        XCTAssertEqual(gesture.touchDown(at: 5.0), .none)
        XCTAssertEqual(gesture.state, .locked)
        XCTAssertEqual(gesture.touchUp(at: 5.12), .stopRecording)
        XCTAssertEqual(gesture.state, .idle)
    }

    func testDragLeftEntersCancelZoneAndReleaseCancels() {
        var gesture = KeyboardDictationGesture()
        XCTAssertEqual(gesture.touchDown(at: 0.0), .startRecording)
        XCTAssertEqual(gesture.holdTimerFired(at: 0.40), .none)
        XCTAssertEqual(gesture.state, .holding)

        // Below 45 pt threshold stays in holding.
        XCTAssertEqual(gesture.dragChanged(translationX: -24, translationY: 0, at: 0.45), .none)
        XCTAssertEqual(gesture.state, .holding)

        // Crossing 45 pt left enters cancel zone once.
        XCTAssertEqual(gesture.dragChanged(translationX: -45, translationY: 0, at: 0.50), .enterCancelZone)
        XCTAssertEqual(gesture.state, .cancelling)

        // Further movement inside cancel zone does not re-emit warning haptic effect.
        XCTAssertEqual(gesture.dragChanged(translationX: -72, translationY: -8, at: 0.55), .none)
        XCTAssertEqual(gesture.state, .cancelling)

        XCTAssertEqual(gesture.touchUp(at: 0.60), .cancelRecording)
        XCTAssertEqual(gesture.state, .idle)
    }

    func testDragUpEntersCancelZoneAndReleaseCancels() {
        var gesture = KeyboardDictationGesture()
        XCTAssertEqual(gesture.touchDown(at: 0.0), .startRecording)

        XCTAssertEqual(gesture.dragChanged(translationX: 0, translationY: -45, at: 0.18), .enterCancelZone)
        XCTAssertEqual(gesture.state, .cancelling)

        XCTAssertEqual(gesture.touchUp(at: 0.22), .cancelRecording)
        XCTAssertEqual(gesture.state, .idle)
    }

    func testDragBackOutOfCancelZoneResumesHoldAndStopsOnRelease() {
        var gesture = KeyboardDictationGesture()
        XCTAssertEqual(gesture.touchDown(at: 0.0), .startRecording)
        XCTAssertEqual(gesture.dragChanged(translationX: -50, translationY: 0, at: 0.40), .enterCancelZone)
        XCTAssertEqual(gesture.state, .cancelling)

        // Sliding finger back inside cancels the cancel state.
        XCTAssertEqual(gesture.dragChanged(translationX: -10, translationY: 0, at: 0.50), .exitCancelZone)
        XCTAssertEqual(gesture.state, .holding)

        // Re-entering cancel zone triggers warning again.
        XCTAssertEqual(gesture.dragChanged(translationX: 0, translationY: -50, at: 0.55), .enterCancelZone)
        XCTAssertEqual(gesture.state, .cancelling)

        // Exiting again before release commits recording normally.
        XCTAssertEqual(gesture.dragChanged(translationX: 0, translationY: 0, at: 0.60), .exitCancelZone)
        XCTAssertEqual(gesture.state, .holding)
        XCTAssertEqual(gesture.touchUp(at: 0.65), .stopRecording)
        XCTAssertEqual(gesture.state, .idle)
    }

    func testDragRightOrDownDoesNotCancel() {
        var gesture = KeyboardDictationGesture()
        XCTAssertEqual(gesture.touchDown(at: 0.0), .startRecording)
        XCTAssertEqual(gesture.dragChanged(translationX: 90, translationY: 90, at: 0.40), .none)
        XCTAssertEqual(gesture.state, .holding)
        XCTAssertEqual(gesture.touchUp(at: 0.45), .stopRecording)
        XCTAssertEqual(gesture.state, .idle)
    }

    func testSyncHostRecordingHandlesExternalTransitionsWithoutDroppingPress() {
        var gesture = KeyboardDictationGesture()

        // Host started externally (e.g. cold whispy://record or Action Button) -> locked hands-free.
        gesture.syncHostRecording(isRecording: true, wasRecording: false)
        XCTAssertEqual(gesture.state, .locked)

        // Host stopped externally -> returns to idle.
        gesture.syncHostRecording(isRecording: false, wasRecording: true)
        XCTAssertEqual(gesture.state, .idle)

        // While touchDown is waiting for host IPC to flip isRecording=true,
        // non-transitioning isRecording=false must not drop the active press.
        XCTAssertEqual(gesture.touchDown(at: 1.0), .startRecording)
        gesture.syncHostRecording(isRecording: false, wasRecording: false)
        XCTAssertEqual(gesture.state, .pressing)
    }

    func testKeyboardViewModelStatusLabelsAndCallbacks() {
        let vm = KeyboardViewModel()
        vm.hasFullAccess = true
        vm.isHostWarm = true
        vm.snapshot = SharedLiveSnapshot(
            isRecording: false,
            statusRaw: KeyboardStatus.idle.rawValue,
            hostHeartbeatUnixMs: SharedLiveSnapshot.nowUnixMs(),
            selectedModelID: "tinyasr-en",
            isModelLoaded: true
        )

        var startCount = 0
        var stopCount = 0
        var cancelCount = 0
        var cancelZoneCount = 0
        vm.onStartWarm = { startCount += 1 }
        vm.onStop = { stopCount += 1 }
        vm.onCancel = { cancelCount += 1 }
        vm.onEnterCancelZone = { cancelZoneCount += 1 }

        XCTAssertEqual(vm.statusLabel, "Hold to speak")

        // Quick tap -> locked hands-free
        vm.handleKeycapTouchDown(at: 10.0)
        XCTAssertEqual(startCount, 1)
        XCTAssertEqual(vm.statusLabel, "Listening…")
        vm.handleKeycapTouchUp(at: 10.12)
        XCTAssertEqual(vm.gestureState, .locked)
        XCTAssertEqual(vm.statusLabel, "Listening… · Tap to stop")

        // Second tap -> stops
        vm.handleKeycapTouchDown(at: 12.0)
        vm.handleKeycapTouchUp(at: 12.10)
        XCTAssertEqual(stopCount, 1)
        XCTAssertEqual(vm.gestureState, .idle)

        // Hold + drag left -> cancel zone -> release cancels
        vm.handleKeycapTouchDown(at: 20.0)
        vm.handleKeycapHoldTimer(at: 20.36)
        XCTAssertEqual(vm.statusLabel, "Release to stop")
        vm.handleKeycapDragChanged(translation: CGSize(width: -50, height: 0), at: 20.45)
        XCTAssertEqual(cancelZoneCount, 1)
        XCTAssertEqual(vm.statusLabel, "Release to cancel")
        vm.handleKeycapTouchUp(at: 20.55)
        XCTAssertEqual(cancelCount, 1)
        XCTAssertEqual(vm.gestureState, .idle)

        // Cold host preserves Tap to speak label
        vm.isHostWarm = false
        XCTAssertEqual(vm.statusLabel, "Tap to speak")
    }

    func testAudioSessionOptionsDuckOthersOnlyDuringActiveRecording() {
        let recordingOptions = AppState.audioSessionOptions(forActiveRecording: true)
        XCTAssertTrue(recordingOptions.contains(.duckOthers))
        XCTAssertTrue(recordingOptions.contains(.mixWithOthers))
        XCTAssertTrue(recordingOptions.contains(.defaultToSpeaker))
        XCTAssertTrue(recordingOptions.contains(.allowBluetoothHFP))

        let idleOptions = AppState.audioSessionOptions(forActiveRecording: false)
        XCTAssertFalse(idleOptions.contains(.duckOthers))
        XCTAssertTrue(idleOptions.contains(.mixWithOthers))
        XCTAssertTrue(idleOptions.contains(.defaultToSpeaker))
        XCTAssertTrue(idleOptions.contains(.allowBluetoothHFP))
    }

    // MARK: - Main Recorder Hold + Slide Left to Lock Gesture

    func testRecorderThumbHoldAndReleaseStopsRecording() {
        var gesture = RecorderThumbGesture()
        XCTAssertEqual(gesture.phase, .idle)

        XCTAssertEqual(gesture.touchDown(at: 10.0, isCurrentlyRecording: false), .startRecording)
        XCTAssertEqual(gesture.phase, .holding)
        XCTAssertTrue(gesture.isHolding)
        XCTAssertFalse(gesture.isLocked)

        // Small leftward movement below 48 pt does not lock.
        XCTAssertEqual(gesture.dragChanged(translationX: -24.0, at: 10.15), .none)
        XCTAssertEqual(gesture.phase, .holding)
        XCTAssertEqual(gesture.lockProgress, 0.5, accuracy: 0.001)

        // Releasing after >= 0.25s while unlocked stops and finalizes recording.
        XCTAssertEqual(gesture.touchUp(at: 10.45, isCurrentlyRecording: true), .stopRecording)
        XCTAssertEqual(gesture.phase, .idle)
        XCTAssertEqual(gesture.lockProgress, 0.0, accuracy: 0.001)
    }

    func testRecorderThumbSlideLeftLocksHandsFreeAndSecondTapStops() {
        var gesture = RecorderThumbGesture()

        XCTAssertEqual(gesture.touchDown(at: 1.0, isCurrentlyRecording: false), .startRecording)
        XCTAssertEqual(gesture.phase, .holding)

        // Sliding right does not progress lock.
        XCTAssertEqual(gesture.dragChanged(translationX: 40.0, at: 1.1), .none)
        XCTAssertEqual(gesture.lockProgress, 0.0, accuracy: 0.001)

        // Sliding left >= 48 pt snaps into locked hands-free recording.
        XCTAssertEqual(gesture.dragChanged(translationX: -48.0, at: 1.2), .lockRecording)
        XCTAssertEqual(gesture.phase, .locked)
        XCTAssertTrue(gesture.isLocked)

        // Releasing finger after locking keeps recording active.
        XCTAssertEqual(gesture.touchUp(at: 1.5, isCurrentlyRecording: true), .none)
        XCTAssertEqual(gesture.phase, .locked)

        // Subsequent tap stops locked recording immediately.
        XCTAssertEqual(gesture.touchDown(at: 4.0, isCurrentlyRecording: true), .none)
        XCTAssertEqual(gesture.touchUp(at: 4.1, isCurrentlyRecording: true), .stopRecording)
        XCTAssertEqual(gesture.phase, .idle)
    }

    func testRecorderThumbQuickTapLocksHandsFreeAndSecondTapStops() {
        var gesture = RecorderThumbGesture()

        XCTAssertEqual(gesture.touchDown(at: 5.0, isCurrentlyRecording: false), .startRecording)
        XCTAssertEqual(gesture.phase, .holding)

        // Releasing in < 0.25s locks hands-free so a quick tap never drops words.
        XCTAssertEqual(gesture.touchUp(at: 5.12, isCurrentlyRecording: true), .lockRecording)
        XCTAssertEqual(gesture.phase, .locked)

        // Second tap stops cleanly.
        XCTAssertEqual(gesture.touchDown(at: 7.0, isCurrentlyRecording: true), .none)
        XCTAssertEqual(gesture.touchUp(at: 7.10, isCurrentlyRecording: true), .stopRecording)
        XCTAssertEqual(gesture.phase, .idle)
    }

    func testRecorderThumbCancelAndExternalRecordingSync() {
        var gesture = RecorderThumbGesture()
        XCTAssertEqual(gesture.cancel(), .none)

        // External start (e.g. Action Button) moves gesture state into locked.
        gesture.syncRecordingState(isRecording: true)
        XCTAssertEqual(gesture.phase, .locked)

        // Explicit cancel resets to idle and emits cancelRecording.
        XCTAssertEqual(gesture.cancel(), .cancelRecording)
        XCTAssertEqual(gesture.phase, .idle)

        // External stop while holding resets cleanly to idle.
        XCTAssertEqual(gesture.touchDown(at: 2.0, isCurrentlyRecording: false), .startRecording)
        gesture.syncRecordingState(isRecording: false)
        XCTAssertEqual(gesture.phase, .idle)
        XCTAssertFalse(gesture.isPressActive)
    }

    // MARK: - Locale-Aware Date & Time Formatting

    func testLocaleAwareMetadataDateFormattingAdaptsToRegionAndClock() {
        // Fixed UTC date: Thursday, 31 December 2026 at 21:26:00 UTC
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = TimeZone(secondsFromGMT: 0)
        components.year = 2026
        components.month = 12
        components.day = 31
        components.hour = 21
        components.minute = 26
        let fixedDate = components.date!
        let utc = TimeZone(secondsFromGMT: 0)!

        let usFormatted = WhispyDateFormatter.metadataTimestamp(
            for: fixedDate,
            locale: Locale(identifier: "en_US"),
            timeZone: utc
        )
        let noFormatted = WhispyDateFormatter.metadataTimestamp(
            for: fixedDate,
            locale: Locale(identifier: "nb_NO"),
            timeZone: utc
        )
        let deFormatted = WhispyDateFormatter.metadataTimestamp(
            for: fixedDate,
            locale: Locale(identifier: "de_DE"),
            timeZone: utc
        )

        XCTAssertTrue(usFormatted.contains("Dec"), "Expected en_US month abbreviation in: \(usFormatted)")
        XCTAssertTrue(usFormatted.contains("9:26"), "Expected en_US 12-hour clock in: \(usFormatted)")

        XCTAssertTrue(noFormatted.lowercased().contains("des"), "Expected nb_NO month abbreviation in: \(noFormatted)")
        XCTAssertTrue(noFormatted.contains("21:26"), "Expected nb_NO 24-hour clock in: \(noFormatted)")

        XCTAssertTrue(deFormatted.lowercased().contains("dez"), "Expected de_DE month abbreviation in: \(deFormatted)")
        XCTAssertTrue(deFormatted.contains("21:26"), "Expected de_DE 24-hour clock in: \(deFormatted)")

        XCTAssertNotEqual(usFormatted, noFormatted)
        XCTAssertNotEqual(noFormatted, deFormatted)
        XCTAssertNotEqual(usFormatted, deFormatted)
    }

    func testLocaleAwareHistoryTimeAdaptsToClockPreference() {
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = TimeZone(secondsFromGMT: 0)
        components.year = 2026
        components.month = 12
        components.day = 31
        components.hour = 21
        components.minute = 26
        let fixedDate = components.date!
        let utc = TimeZone(secondsFromGMT: 0)!

        let usTime = WhispyDateFormatter.historyTime(
            for: fixedDate,
            locale: Locale(identifier: "en_US"),
            timeZone: utc
        )
        let noTime = WhispyDateFormatter.historyTime(
            for: fixedDate,
            locale: Locale(identifier: "nb_NO"),
            timeZone: utc
        )

        XCTAssertTrue(usTime.contains("9:26"), "Expected 12-hour clock for en_US, got: \(usTime)")
        XCTAssertTrue(noTime.contains("21:26"), "Expected 24-hour clock for nb_NO, got: \(noTime)")
        XCTAssertNotEqual(usTime, noTime)
    }

    // MARK: - Formatting Modes & Legacy Preference Migration

    func testFormattingModesAreHonestCleanAndRawWithLegacyCodeMigration() {
        XCTAssertEqual(Tone.allCases, [.standard, .raw])

        XCTAssertEqual(Tone.standard.rawValue, "Standard")
        XCTAssertEqual(Tone.standard.displayName, "Clean")
        XCTAssertEqual(Tone.standard.description, "Removes filler words & cleans punctuation")
        XCTAssertEqual(Tone.standard.postprocessMode, WHISPY_POSTPROCESS_CONSERVATIVE)

        XCTAssertEqual(Tone.raw.rawValue, "Raw")
        XCTAssertEqual(Tone.raw.displayName, "Raw")
        XCTAssertEqual(Tone.raw.description, "Exact verbatim transcript, no edits")
        XCTAssertEqual(Tone.raw.postprocessMode, WHISPY_POSTPROCESS_LITERAL)

        // Legacy stored raw values migrate without breaking saved user prefs.
        XCTAssertEqual(Tone(storedRawValue: "Standard"), .standard)
        XCTAssertEqual(Tone(storedRawValue: "Clean"), .standard)
        XCTAssertEqual(Tone(storedRawValue: "Code"), .standard)
        XCTAssertEqual(Tone(storedRawValue: "Raw"), .raw)
        XCTAssertEqual(Tone(storedRawValue: "UnknownLegacy"), .standard)
    }

    // MARK: - Recorder Readout Lines (No Redundant READY, Honest Transcribing/Error)

    func testRecorderReadoutDropsReadyAndFixesTranscribingAndErrorStates() {
        // Idle & ready: show only the active model label (no "READY · ").
        let idlePrimary = RecorderReadoutFormatter.primaryLine(
            isRecording: false,
            status: .idle,
            formattedElapsedDuration: "00:00",
            liveWordCount: 0,
            modelLabel: "TINYASR EN"
        )
        XCTAssertEqual(idlePrimary, "TINYASR EN")
        XCTAssertFalse(idlePrimary.contains("READY"))

        let readyPrimary = RecorderReadoutFormatter.primaryLine(
            isRecording: false,
            status: .ready,
            formattedElapsedDuration: "00:00",
            liveWordCount: 0,
            modelLabel: "TINYASR EN"
        )
        XCTAssertEqual(readyPrimary, "TINYASR EN")
        XCTAssertEqual(
            RecorderReadoutFormatter.secondaryLine(isRecording: false, isHoldingThumb: false, status: .ready),
            "HOLD TO TALK · SLIDE LEFT TO LOCK"
        )

        // Transcribing: shows FINALIZING... instead of stale HOLD TO TALK hint.
        XCTAssertEqual(
            RecorderReadoutFormatter.primaryLine(
                isRecording: false,
                status: .transcribing,
                formattedElapsedDuration: "00:05",
                liveWordCount: 8,
                modelLabel: "TINYASR EN"
            ),
            "TRANSCRIBING · TINYASR EN"
        )
        XCTAssertEqual(
            RecorderReadoutFormatter.secondaryLine(isRecording: false, isHoldingThumb: false, status: .transcribing),
            "FINALIZING..."
        )

        // Error: does not show idle ready copy.
        XCTAssertEqual(
            RecorderReadoutFormatter.primaryLine(
                isRecording: false,
                status: .error,
                formattedElapsedDuration: "00:00",
                liveWordCount: 0,
                modelLabel: "TINYASR EN"
            ),
            "ERROR · TINYASR EN"
        )
        XCTAssertEqual(
            RecorderReadoutFormatter.secondaryLine(isRecording: false, isHoldingThumb: false, status: .error),
            ""
        )

        // Recording: shows elapsed duration, word count, and gesture-appropriate hint.
        XCTAssertEqual(
            RecorderReadoutFormatter.primaryLine(
                isRecording: true,
                status: .recording,
                formattedElapsedDuration: "00:07",
                liveWordCount: 1,
                modelLabel: "TINYASR EN"
            ),
            "00:07 · 1 WORD · TINYASR EN"
        )
        XCTAssertEqual(
            RecorderReadoutFormatter.secondaryLine(isRecording: true, isHoldingThumb: true, status: .recording),
            "RELEASE TO STOP · SLIDE LEFT TO LOCK"
        )
        XCTAssertEqual(
            RecorderReadoutFormatter.secondaryLine(isRecording: true, isHoldingThumb: false, status: .recording),
            "LOCKED · TAP TO STOP"
        )
    }
}
