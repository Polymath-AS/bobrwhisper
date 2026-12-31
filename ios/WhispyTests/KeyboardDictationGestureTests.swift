import AVFoundation
import CoreGraphics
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
}
