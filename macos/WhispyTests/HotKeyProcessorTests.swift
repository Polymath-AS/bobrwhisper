import Carbon.HIToolbox
import XCTest
@testable import Whispy

final class HotKeyProcessorTests: XCTestCase {
    // MARK: - Single-Modifier Hold & Debounce (Fn / Right Option)

    func testFnHoldAboveThresholdStartsAndStopsOnRelease() {
        let processor = HotKeyProcessor(binding: .fn)

        let press = processor.process(.flagsChanged(modifiers: [.function], keyCode: UInt16(kVK_Function)), now: 1.00)
        XCTAssertEqual(press, HotKeyDecision(action: .startRecording(locked: false), shouldConsume: false))
        XCTAssertEqual(processor.state, .holding(startedAt: 1.00))

        let release = processor.process(.flagsChanged(modifiers: [], keyCode: UInt16(kVK_Function)), now: 1.40)
        XCTAssertEqual(release, HotKeyDecision(action: .stopRecording, shouldConsume: false))
        XCTAssertEqual(processor.state, .idle)
    }

    func testFnQuickTapBelowThresholdStartsImmediatelyThenCancelsSilently() {
        let processor = HotKeyProcessor(binding: .fn)

        let press = processor.process(.flagsChanged(modifiers: [.function]), now: 10.00)
        XCTAssertEqual(press.action, .startRecording(locked: false))

        // Released at 0.12s (< 0.25s threshold) -> silent cancel (not stop/transcribe).
        let release = processor.process(.flagsChanged(modifiers: []), now: 10.12)
        XCTAssertEqual(release.action, .cancelRecording(silent: true))
        XCTAssertEqual(processor.state, .idle)

        // Pressing again after the 0.32s double-tap window starts a fresh hold (not locked).
        let laterPress = processor.process(.flagsChanged(modifiers: [.function]), now: 10.60)
        XCTAssertEqual(laterPress.action, .startRecording(locked: false))
        XCTAssertFalse(processor.isLocked)
    }

    func testRightOptionMatchesOnlyRightOptionNotLeftOption() {
        let processor = HotKeyProcessor(binding: .rightOption)

        // Left Option must NOT trigger Right Option binding and marks state dirty until release.
        let leftDown = processor.process(.flagsChanged(modifiers: [.leftOption], keyCode: UInt16(kVK_Option)), now: 1.00)
        XCTAssertEqual(leftDown.action, .none)
        XCTAssertEqual(processor.state, .dirty)

        // Adding Right Option while Left Option is held stays dirty.
        let bothDown = processor.process(.flagsChanged(modifiers: [.leftOption, .rightOption]), now: 1.05)
        XCTAssertEqual(bothDown.action, .none)
        XCTAssertEqual(processor.state, .dirty)

        // Releasing Left Option while Right Option stays held still stays dirty (no backslide!).
        let onlyRightLeft = processor.process(.flagsChanged(modifiers: [.rightOption]), now: 1.10)
        XCTAssertEqual(onlyRightLeft.action, .none)
        XCTAssertEqual(processor.state, .dirty)

        // Releasing all modifiers clears dirty state.
        let allUp = processor.process(.flagsChanged(modifiers: []), now: 1.15)
        XCTAssertEqual(allUp.action, .none)
        XCTAssertEqual(processor.state, .idle)

        // Fresh Right Option press now works cleanly.
        let rightDown = processor.process(.flagsChanged(modifiers: [.rightOption], keyCode: UInt16(kVK_RightOption)), now: 1.20)
        XCTAssertEqual(rightDown.action, .startRecording(locked: false))

        let rightUp = processor.process(.flagsChanged(modifiers: []), now: 1.60)
        XCTAssertEqual(rightUp.action, .stopRecording)
    }

    func testCGFlagsDistinguishesLeftAndRightOptionDeviceBits() {
        let leftRaw = CGEventFlags.maskAlternate.rawValue | 0x0000_0020
        let rightRaw = CGEventFlags.maskAlternate.rawValue | 0x0000_0040

        let leftMods = HotKeyModifiers.from(cgFlags: CGEventFlags(rawValue: leftRaw))
        let rightMods = HotKeyModifiers.from(cgFlags: CGEventFlags(rawValue: rightRaw))

        XCTAssertEqual(leftMods, [.leftOption])
        XCTAssertEqual(rightMods, [.rightOption])
    }

    // MARK: - Hybrid Double-Tap Hands-Free Lock

    func testSingleModifierDoubleTapLocksHandsFreeUntilTappedAgain() {
        let processor = HotKeyProcessor(binding: .fn)

        // Tap 1 (0.08s) -> starts then silent-cancels.
        XCTAssertEqual(
            processor.process(.flagsChanged(modifiers: [.function]), now: 2.00).action,
            .startRecording(locked: false)
        )
        XCTAssertEqual(
            processor.process(.flagsChanged(modifiers: []), now: 2.08).action,
            .cancelRecording(silent: true)
        )

        // Tap 2 within 0.32s (0.14s gap) -> locks hands-free!
        XCTAssertEqual(
            processor.process(.flagsChanged(modifiers: [.function]), now: 2.22).action,
            .startRecording(locked: true)
        )
        XCTAssertTrue(processor.isLocked)

        // Releasing tap 2 stays locked.
        XCTAssertEqual(
            processor.process(.flagsChanged(modifiers: []), now: 2.30).action,
            .none
        )
        XCTAssertTrue(processor.isLocked)

        // Mouse click while locked does NOT cancel hands-free recording.
        XCTAssertEqual(
            processor.process(.mouseDown(modifiers: []), now: 3.00).action,
            .none
        )
        XCTAssertTrue(processor.isLocked)

        // Tap 3 stops recording; releasing tap 3 returns to idle cleanly.
        XCTAssertEqual(
            processor.process(.flagsChanged(modifiers: [.function]), now: 5.00).action,
            .stopRecording
        )
        XCTAssertEqual(
            processor.process(.flagsChanged(modifiers: []), now: 5.08).action,
            .none
        )
        XCTAssertEqual(processor.state, .idle)
    }

    func testChordOptionSpaceSwallowsEventsAndSupportsHoldAndDoubleTapLock() {
        let processor = HotKeyProcessor(binding: .optionSpace)
        let space = UInt16(kVK_Space)

        // Press Option (prefix) -> pass through
        XCTAssertEqual(
            processor.process(.flagsChanged(modifiers: [.leftOption]), now: 1.00),
            .passThrough
        )

        // Press Space while Option held -> starts recording AND consumes Space (no leaked \u{00A0}!)
        let down = processor.process(.keyDown(keyCode: space, modifiers: [.leftOption]), now: 1.02)
        XCTAssertEqual(down, HotKeyDecision(action: .startRecording(locked: false), shouldConsume: true))

        // Key repeat while held -> consumed silently
        let rep = processor.process(.keyDown(keyCode: space, modifiers: [.leftOption], isRepeat: true), now: 1.30)
        XCTAssertEqual(rep, HotKeyDecision(action: .none, shouldConsume: true))

        // Release Space after 0.48s -> stops recording and consumes keyUp
        let up = processor.process(.keyUp(keyCode: space, modifiers: [.leftOption]), now: 1.50)
        XCTAssertEqual(up, HotKeyDecision(action: .stopRecording, shouldConsume: true))
        XCTAssertEqual(processor.state, .idle)

        // Double-tap ⌥Space within 0.32s -> locks hands-free
        XCTAssertEqual(
            processor.process(.keyDown(keyCode: space, modifiers: [.leftOption]), now: 3.00),
            HotKeyDecision(action: .startRecording(locked: false), shouldConsume: true)
        )
        XCTAssertEqual(
            processor.process(.keyUp(keyCode: space, modifiers: [.leftOption]), now: 3.07),
            HotKeyDecision(action: .cancelRecording(silent: true), shouldConsume: true)
        )
        XCTAssertEqual(
            processor.process(.keyDown(keyCode: space, modifiers: [.leftOption]), now: 3.20),
            HotKeyDecision(action: .startRecording(locked: true), shouldConsume: true)
        )
        XCTAssertEqual(
            processor.process(.keyUp(keyCode: space, modifiers: [.leftOption]), now: 3.26),
            HotKeyDecision(action: .none, shouldConsume: true)
        )
        XCTAssertTrue(processor.isLocked)

        // Tap ⌥Space once more to stop locked recording
        XCTAssertEqual(
            processor.process(.keyDown(keyCode: space, modifiers: [.leftOption]), now: 6.00),
            HotKeyDecision(action: .stopRecording, shouldConsume: true)
        )
        XCTAssertEqual(
            processor.process(.keyUp(keyCode: space, modifiers: [.leftOption]), now: 6.08),
            HotKeyDecision(action: .none, shouldConsume: true)
        )
        XCTAssertEqual(processor.state, .idle)
    }

    // MARK: - Accidental-Trigger Guards (Mouse Click + Dirty State)

    func testMouseClickWhileHoldingDiscardsSilentlyAndEntersDirtyState() {
        let processor = HotKeyProcessor(binding: .rightOption)

        XCTAssertEqual(
            processor.process(.flagsChanged(modifiers: [.rightOption]), now: 1.00).action,
            .startRecording(locked: false)
        )

        // Option+Click cancels silently and marks dirty until Right ⌥ releases.
        let click = processor.process(.mouseDown(modifiers: [.rightOption]), now: 1.10)
        XCTAssertEqual(click, HotKeyDecision(action: .cancelRecording(silent: true), shouldConsume: false))
        XCTAssertEqual(processor.state, .dirty)

        // Still dirty while held; clears once released.
        XCTAssertEqual(processor.process(.flagsChanged(modifiers: [.rightOption]), now: 1.20).action, .none)
        XCTAssertEqual(processor.process(.flagsChanged(modifiers: []), now: 1.30).action, .none)
        XCTAssertEqual(processor.state, .idle)
    }

    func testDifferentKeyWhileHoldingCancelsSilentlyAndStaysDirtyUntilRelease() {
        let processor = HotKeyProcessor(binding: .rightOption)

        XCTAssertEqual(
            processor.process(.flagsChanged(modifiers: [.rightOption]), now: 1.00).action,
            .startRecording(locked: false)
        )

        // Pressing 'C' while holding Right ⌥ (e.g. typing 'ç') cancels silently & marks dirty.
        let keyC = processor.process(.keyDown(keyCode: UInt16(kVK_ANSI_C), modifiers: [.rightOption]), now: 1.08)
        XCTAssertEqual(keyC, HotKeyDecision(action: .cancelRecording(silent: true), shouldConsume: false))
        XCTAssertEqual(processor.state, .dirty)

        // Releasing 'C' while Right ⌥ still down must NOT restart recording.
        XCTAssertEqual(
            processor.process(.keyUp(keyCode: UInt16(kVK_ANSI_C), modifiers: [.rightOption]), now: 1.12).action,
            .none
        )
        XCTAssertEqual(processor.state, .dirty)

        // Releasing Right ⌥ resets to idle.
        XCTAssertEqual(processor.process(.flagsChanged(modifiers: []), now: 1.20).action, .none)
        XCTAssertEqual(processor.state, .idle)
    }

    func testAddingExtraModifierWhileHoldingPreventsBackslide() {
        let processor = HotKeyProcessor(binding: .rightOption)

        XCTAssertEqual(
            processor.process(.flagsChanged(modifiers: [.rightOption]), now: 1.00).action,
            .startRecording(locked: false)
        )

        // User adds Command (⌥⌘ shortcut) -> cancels silently & dirty.
        XCTAssertEqual(
            processor.process(.flagsChanged(modifiers: [.rightOption, .command]), now: 1.05).action,
            .cancelRecording(silent: true)
        )
        XCTAssertEqual(processor.state, .dirty)

        // Releasing Command first leaves Right ⌥ held -> MUST NOT backslide into recording!
        XCTAssertEqual(
            processor.process(.flagsChanged(modifiers: [.rightOption]), now: 1.15).action,
            .none
        )
        XCTAssertEqual(processor.state, .dirty)

        // Full release restores idle.
        XCTAssertEqual(processor.process(.flagsChanged(modifiers: []), now: 1.25).action, .none)
        XCTAssertEqual(processor.state, .idle)
    }

    // MARK: - ESC Always Cancels & Global ⌥⇧V Paste Last

    func testEscapeCancelsHoldingLockedAndExternalRecordingAndPassesThroughWhenIdle() {
        let processor = HotKeyProcessor(binding: .fn)
        let esc = UInt16(kVK_Escape)

        // Idle -> ESC passes through unconsumed.
        XCTAssertEqual(
            processor.process(.keyDown(keyCode: esc, modifiers: []), now: 1.00),
            .passThrough
        )

        // Holding -> ESC cancels non-silently and consumes event.
        _ = processor.process(.flagsChanged(modifiers: [.function]), now: 2.00)
        let cancelHold = processor.process(.keyDown(keyCode: esc, modifiers: [.function]), now: 2.50)
        XCTAssertEqual(cancelHold, HotKeyDecision(action: .cancelRecording(silent: false), shouldConsume: true))
        XCTAssertEqual(processor.state, .dirty)
        _ = processor.process(.flagsChanged(modifiers: []), now: 2.60)

        // Locked -> ESC cancels non-silently and consumes event.
        _ = processor.process(.flagsChanged(modifiers: [.function]), now: 3.00)
        _ = processor.process(.flagsChanged(modifiers: []), now: 3.05)
        _ = processor.process(.flagsChanged(modifiers: [.function]), now: 3.15)
        _ = processor.process(.flagsChanged(modifiers: []), now: 3.20)
        XCTAssertTrue(processor.isLocked)

        let cancelLocked = processor.process(.keyDown(keyCode: esc, modifiers: []), now: 4.00)
        XCTAssertEqual(cancelLocked, HotKeyDecision(action: .cancelRecording(silent: false), shouldConsume: true))
        XCTAssertEqual(processor.state, .idle)

        // External UI-initiated recording -> ESC still cancels and consumes!
        let cancelExternal = processor.process(
            .keyDown(keyCode: esc, modifiers: []),
            now: 5.00,
            isRecordingExternally: true
        )
        XCTAssertEqual(cancelExternal, HotKeyDecision(action: .cancelRecording(silent: false), shouldConsume: true))
    }

    func testGlobalOptionShiftVPasteLastShortcutAndLayoutKeyCode() {
        // Simulate Dvorak layout where 'v' is on physical Period key (47).
        var config = HotKeyProcessor.Configuration()
        config.pasteLastKeyCode = UInt16(kVK_ANSI_Period)
        let processor = HotKeyProcessor(binding: .optionSpace, configuration: config)

        // Pressing ⌥⇧ + Dvorak 'v' keycode triggers pasteLastDictation and swallows event.
        let trigger = processor.process(
            .keyDown(keyCode: UInt16(kVK_ANSI_Period), modifiers: [.leftOption, .shift]),
            now: 1.00
        )
        XCTAssertEqual(trigger, HotKeyDecision(action: .pasteLastDictation, shouldConsume: true))
        XCTAssertEqual(processor.state, .dirty)
        _ = processor.process(.flagsChanged(modifiers: []), now: 1.10)

        // Extra Command modifier (⌘⌥⇧V) must NOT trigger pasteLastDictation.
        let withCmd = processor.process(
            .keyDown(keyCode: UInt16(kVK_ANSI_Period), modifiers: [.leftOption, .shift, .command]),
            now: 2.00
        )
        XCTAssertEqual(withCmd, .passThrough)
        _ = processor.process(.flagsChanged(modifiers: []), now: 2.10)

        // While recording externally, ⌥⇧V must NOT trigger pasteLastDictation.
        let whileRecording = processor.process(
            .keyDown(keyCode: UInt16(kVK_ANSI_Period), modifiers: [.rightOption, .shift]),
            now: 3.00,
            isRecordingExternally: true
        )
        XCTAssertEqual(whileRecording.action, .none)
    }

    func testSyncExternalRecordingEndedClearsLockedState() {
        let processor = HotKeyProcessor(binding: .fn)
        _ = processor.process(.flagsChanged(modifiers: [.function]), now: 1.00)
        _ = processor.process(.flagsChanged(modifiers: []), now: 1.06)
        _ = processor.process(.flagsChanged(modifiers: [.function]), now: 1.18)
        _ = processor.process(.flagsChanged(modifiers: []), now: 1.24)
        XCTAssertTrue(processor.isLocked)

        processor.syncExternalRecordingEnded()
        XCTAssertEqual(processor.state, .idle)
    }

    // MARK: - Cached HotKeyBinding in GlobalHotKeyController

    func testGlobalHotKeyControllerCachesBindingWithoutPerEventDefaultsReadsAndReactsToDefaultsChange() throws {
        let suiteName = "com.whispy.tests.hotkey.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set("right_option", forKey: GlobalHotKeyController.hotkeyComboDefaultsKey)

        let controller = GlobalHotKeyController(userDefaults: defaults)
        defer { controller.stop() }

        controller.refreshBindingFromDefaults()
        XCTAssertEqual(controller.processor.binding, .rightOption)
        let refreshesAfterInit = controller.defaultsRefreshCount
        XCTAssertEqual(refreshesAfterInit, 1)

        // Dispatch synthetic key events -> MUST NOT touch UserDefaults per event!
        let keyDown = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            characters: "a",
            charactersIgnoringModifiers: "a",
            isARepeat: false,
            keyCode: UInt16(kVK_ANSI_A)
        ))
        let keyUp = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyUp,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            characters: "a",
            charactersIgnoringModifiers: "a",
            isARepeat: false,
            keyCode: UInt16(kVK_ANSI_A)
        ))

        for _ in 0..<25 {
            _ = controller.handleNSEvent(keyDown)
            _ = controller.handleNSEvent(keyUp)
        }
        XCTAssertEqual(
            controller.defaultsRefreshCount,
            refreshesAfterInit,
            "Event callbacks must use cached HotKeyBinding with 0 UserDefaults reads"
        )

        // Changing UserDefaults posts UserDefaults.didChangeNotification -> updates cached binding.
        defaults.set("fn", forKey: GlobalHotKeyController.hotkeyComboDefaultsKey)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(controller.processor.binding, .fn)
        XCTAssertGreaterThan(controller.defaultsRefreshCount, refreshesAfterInit)

        // Explicit setter updates cached binding directly without extra UserDefaults reads.
        let refreshesBeforeSetter = controller.defaultsRefreshCount
        controller.setBinding(.optionSpace)
        XCTAssertEqual(controller.processor.binding, .optionSpace)
        XCTAssertEqual(controller.defaultsRefreshCount, refreshesBeforeSetter)

        // After stop(), defaults observer is removed cleanly.
        controller.stop()
        let refreshesAfterStop = controller.defaultsRefreshCount
        defaults.set("control+option", forKey: GlobalHotKeyController.hotkeyComboDefaultsKey)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(controller.defaultsRefreshCount, refreshesAfterStop)
    }
}
