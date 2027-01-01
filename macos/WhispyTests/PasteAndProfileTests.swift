import AppKit
import Carbon.HIToolbox
import CoreAudio
import SwiftUI
import XCTest
@testable import Whispy

final class PasteAndProfileTests: XCTestCase {
    // MARK: - Bulletproof Paste & Dynamic Keyboard Layout

    func testKeyboardLayoutResolvesValidVKeyCode() {
        let code = KeyboardLayout.vKeyCode()
        XCTAssertLessThan(code, 128)
    }

    func testBulletproofPasteDetectsConflictingModifiersAndBuildsFourStepSequence() {
        XCTAssertTrue(BulletproofPaste.hasConflictingModifiers(.maskAlternate))
        XCTAssertTrue(BulletproofPaste.hasConflictingModifiers(.maskControl))
        XCTAssertTrue(BulletproofPaste.hasConflictingModifiers(.maskSecondaryFn))
        XCTAssertTrue(BulletproofPaste.hasConflictingModifiers(.maskShift))
        XCTAssertFalse(BulletproofPaste.hasConflictingModifiers(.maskCommand))
        XCTAssertFalse(BulletproofPaste.hasConflictingModifiers([]))

        // Verify explicit Cmd down -> V down -> V up -> Cmd up sequence using layout V keycode.
        let dvorakV = CGKeyCode(kVK_ANSI_Period)
        let steps = BulletproofPaste.pasteKeySequence(vKeyCode: dvorakV)
        XCTAssertEqual(steps.count, 4)
        XCTAssertEqual(steps[0], .init(virtualKey: CGKeyCode(kVK_Command), keyDown: true, flags: .maskCommand))
        XCTAssertEqual(steps[1], .init(virtualKey: dvorakV, keyDown: true, flags: .maskCommand))
        XCTAssertEqual(steps[2], .init(virtualKey: dvorakV, keyDown: false, flags: .maskCommand))
        XCTAssertEqual(steps[3], .init(virtualKey: CGKeyCode(kVK_Command), keyDown: false, flags: []))

        // Verify Electron-safe 450 ms clipboard restore delay and 120 ms modifier wait cap.
        XCTAssertEqual(BulletproofPaste.clipboardRestoreDelaySeconds, 0.45, accuracy: 0.001)
        XCTAssertEqual(BulletproofPaste.maxModifierWaitSeconds, 0.12, accuracy: 0.001)
    }

    func testModifierWaitExitsEarlyWhenReleasedAndCapsAt120ms() {
        // Case 1: Releases after 3 polls (30 ms).
        var clock: TimeInterval = 0
        var polls = 0
        let waitedRelease = BulletproofPaste.waitForModifiersToRelease(
            maxWait: 0.12,
            pollInterval: 0.01,
            flagsProvider: {
                polls += 1
                return polls <= 3 ? .maskAlternate : []
            },
            now: { clock },
            sleep: { clock += $0 }
        )
        XCTAssertEqual(waitedRelease, 0.03, accuracy: 0.001)

        // Case 2: Never releases -> caps cleanly at 120 ms.
        clock = 0
        let waitedCap = BulletproofPaste.waitForModifiersToRelease(
            maxWait: 0.12,
            pollInterval: 0.01,
            flagsProvider: { .maskSecondaryFn },
            now: { clock },
            sleep: { clock += $0 }
        )
        XCTAssertEqual(waitedCap, 0.12, accuracy: 0.001)
    }

    func testMissingAXFocusedElementFallsBackToFinalPasteForExternalApps() {
        XCTAssertEqual(
            FocusedFieldSession.chooseFallbackStrategyWithoutFocusedElement(
                insertionEnabled: true,
                frontmostBundleID: "com.mitchellh.ghostty",
                ownBundleID: "com.whispy.app"
            ),
            .finalPaste
        )
        XCTAssertEqual(
            FocusedFieldSession.chooseFallbackStrategyWithoutFocusedElement(
                insertionEnabled: true,
                frontmostBundleID: "com.whispy.app",
                ownBundleID: "com.whispy.app"
            ),
            .overlayOnly
        )
        XCTAssertEqual(
            FocusedFieldSession.chooseFallbackStrategyWithoutFocusedElement(
                insertionEnabled: false,
                frontmostBundleID: "com.mitchellh.ghostty",
                ownBundleID: "com.whispy.app"
            ),
            .overlayOnly
        )
    }

    // MARK: - System Audio Ducking & Media Pause

    func testAudioDuckingDebouncesAndRestoresExactOriginalVolume() {
        final class MockVolumeBackend: SystemVolumeBackend {
            var deviceID: AudioDeviceID = 42
            var currentVolume: Float = 0.72
            var setCalls: [Float] = []

            func defaultOutputDeviceID() -> AudioDeviceID? { deviceID }
            func getVolume(deviceID: AudioDeviceID) -> Float? { currentVolume }
            func setVolume(_ volume: Float, deviceID: AudioDeviceID) -> Bool {
                currentVolume = volume
                setCalls.append(volume)
                return true
            }
        }

        final class MockMediaBackend: MediaPlaybackBackend {
            func isRunning(_ player: ManagedMediaPlayer) -> Bool { false }
            func isPlaying(_ player: ManagedMediaPlayer) -> Bool { false }
            func pause(_ player: ManagedMediaPlayer) {}
            func play(_ player: ManagedMediaPlayer) {}
        }

        let volume = MockVolumeBackend()
        let queue = DispatchQueue(label: "com.whispy.tests.duck")

        // Short accidental tap cancelled before 250 ms debounce -> never touches volume!
        let debounced = RecordingAudioController(
            volumeBackend: volume,
            mediaBackend: MockMediaBackend(),
            debounceSeconds: 0.25,
            queue: queue
        )
        debounced.beginRecording(behavior: .duckVolume)
        debounced.endRecording(synchronous: true)
        XCTAssertTrue(volume.setCalls.isEmpty)
        XCTAssertEqual(volume.currentVolume, 0.72, accuracy: 0.001)

        // Active recording past debounce -> ducks to 15% and restores 72% on stop/terminate.
        let active = RecordingAudioController(
            volumeBackend: volume,
            mediaBackend: MockMediaBackend(),
            debounceSeconds: 0,
            queue: queue
        )
        active.beginRecording(behavior: .duckVolume)
        queue.sync {}
        XCTAssertEqual(volume.currentVolume, 0.15, accuracy: 0.001)

        active.endRecording(synchronous: true)
        XCTAssertEqual(volume.currentVolume, 0.72, accuracy: 0.001)

        // Idempotent second endRecording does not overwrite volume.
        let countAfterRestore = volume.setCalls.count
        active.endRecording(synchronous: true)
        XCTAssertEqual(volume.setCalls.count, countAfterRestore)

        // Volume already quieter than 15% is left untouched.
        volume.currentVolume = 0.08
        volume.setCalls.removeAll()
        active.beginRecording(behavior: .duckVolume)
        queue.sync {}
        XCTAssertTrue(volume.setCalls.isEmpty)
        active.endRecording(synchronous: true)
    }

    func testMediaPauseResumesOnlyPlayersPausedByWhispy() {
        final class MockVolumeBackend: SystemVolumeBackend {
            func defaultOutputDeviceID() -> AudioDeviceID? { nil }
            func getVolume(deviceID: AudioDeviceID) -> Float? { nil }
            func setVolume(_ volume: Float, deviceID: AudioDeviceID) -> Bool { false }
        }

        final class MockMediaBackend: MediaPlaybackBackend {
            var running: Set<ManagedMediaPlayer> = [.music, .spotify]
            var playing: Set<ManagedMediaPlayer> = [.spotify]
            var pausedEvents: [ManagedMediaPlayer] = []
            var resumedEvents: [ManagedMediaPlayer] = []

            func isRunning(_ player: ManagedMediaPlayer) -> Bool { running.contains(player) }
            func isPlaying(_ player: ManagedMediaPlayer) -> Bool { playing.contains(player) }
            func pause(_ player: ManagedMediaPlayer) {
                playing.remove(player)
                pausedEvents.append(player)
            }
            func play(_ player: ManagedMediaPlayer) {
                playing.insert(player)
                resumedEvents.append(player)
            }
        }

        let media = MockMediaBackend()
        let queue = DispatchQueue(label: "com.whispy.tests.media")
        let controller = RecordingAudioController(
            volumeBackend: MockVolumeBackend(),
            mediaBackend: media,
            debounceSeconds: 0,
            queue: queue
        )

        controller.beginRecording(behavior: .pauseMedia)
        queue.sync {}
        XCTAssertEqual(media.pausedEvents, [.spotify])
        XCTAssertTrue(media.resumedEvents.isEmpty)

        controller.endRecording(synchronous: true)
        XCTAssertEqual(media.resumedEvents, [.spotify])
        // Music was already paused before recording -> MUST NOT be resumed.
        XCTAssertFalse(media.playing.contains(.music))
    }

    // MARK: - Zero-Idle Tactile Sound Cues

    func testSoundCuesSynthesizeUnder35msWithCleanZeroTaper() {
        for cue in TactileSoundCue.allCases {
            XCTAssertLessThan(cue.durationSeconds, 0.035)
            let samples = TactileSoundCuePlayer.synthesizeSamples(for: cue)
            XCTAssertGreaterThan(samples.count, 500)
            XCTAssertLessThan(Double(samples.count) / TactileSoundCuePlayer.sampleRate, 0.035)
            XCTAssertTrue(samples.allSatisfy(\.isFinite))

            let peak = samples.map { abs($0) }.max() ?? 0
            XCTAssertGreaterThan(peak, 0.02)
            XCTAssertLessThanOrEqual(peak, 0.25)

            // Raised-cosine attack & release prevent start/end clicks.
            XCTAssertEqual(samples.first ?? 1, 0, accuracy: 0.001)
            XCTAssertEqual(samples.last ?? 1, 0, accuracy: 0.001)
        }

        let player = TactileSoundCuePlayer(idleShutdownSeconds: 0.05)
        XCTAssertFalse(player.isEngineActive)
        player.shutdownNow()
        XCTAssertFalse(player.isEngineActive)
    }

    // MARK: - Per-App Smart Style

    func testSmartAppStyleDefaultsOnAndSwitchesCodeAppsOnly() throws {
        let suiteName = "com.whispy.tests.smartstyle.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertTrue(AppState.initialSmartAppStyle(defaults: defaults))
        XCTAssertNil(defaults.object(forKey: AppState.smartAppStyleKey))

        defaults.set(false, forKey: AppState.smartAppStyleKey)
        XCTAssertFalse(AppState.initialSmartAppStyle(defaults: defaults))

        let expectedCodeApps = [
            "com.apple.dt.Xcode",
            "com.microsoft.VSCode",
            "com.todesktop.230313mzl4w4u92",
            "dev.zed.Zed",
            "com.mitchellh.ghostty",
            "com.apple.Terminal",
            "com.googlecode.iterm2",
            "net.kovidgoyal.kitty",
            "org.alacritty",
        ]
        for bundleID in expectedCodeApps {
            XCTAssertEqual(
                AppStyleResolver.effectiveMode(userDefault: .standard, bundleID: bundleID, smartAppStyleEnabled: true),
                .code,
                "Expected Code style for \(bundleID)"
            )
            // When Smart app style is turned OFF, user's default is preserved.
            XCTAssertEqual(
                AppStyleResolver.effectiveMode(userDefault: .standard, bundleID: bundleID, smartAppStyleEnabled: false),
                .standard
            )
        }

        // Non-code apps preserve user's default style.
        XCTAssertEqual(
            AppStyleResolver.effectiveMode(userDefault: .standard, bundleID: "com.tinyspeck.slackmacgap", smartAppStyleEnabled: true),
            .standard
        )
        XCTAssertEqual(
            AppStyleResolver.effectiveMode(userDefault: .literal, bundleID: "com.apple.mail", smartAppStyleEnabled: true),
            .literal
        )
    }

    // MARK: - Dictionary -> Replacements & => Snippets

    func testDictionaryParsesDisplaysAndRoundTripsReplacementAndSnippetRules() {
        let input = """
        # Custom rules
        * whisky -> Whispy
        whisper cpp -> whisper.cpp
        my calendly => https://cal.com/uzair
        Polymath
        """

        var doc = DictionaryDocument.parse(input)
        XCTAssertEqual(doc.entries.count, 4)

        let replacement = doc.entries[0]
        XCTAssertEqual(replacement.kind, .replacement)
        XCTAssertEqual(replacement.trigger, "whisky")
        XCTAssertEqual(replacement.target, "Whispy")
        XCTAssertEqual(replacement.promptPhrase, "Whispy")
        XCTAssertEqual(replacement.displayLabel, "whisky → Whispy")
        XCTAssertTrue(replacement.isStarred)

        let snippet = doc.entries[2]
        XCTAssertEqual(snippet.kind, .snippet)
        XCTAssertEqual(snippet.trigger, "my calendly")
        XCTAssertEqual(snippet.target, "https://cal.com/uzair")
        XCTAssertEqual(snippet.displayLabel, "my calendly → https://cal.com/uzair")

        // Prompt preview injects replacement targets, starred first.
        let budget = doc.promptBudget()
        XCTAssertEqual(budget.promptPreview, "Whispy, whisper.cpp, https://cal.com/uzair, Polymath")

        // Adding canonicalizes spacing and rejects malformed arrows & duplicate triggers.
        XCTAssertTrue(doc.add(phrase: "zig lang->Zig", starred: false))
        XCTAssertEqual(doc.entries.last?.phrase, "zig lang -> Zig")
        XCTAssertFalse(doc.add(phrase: "WHISKY -> SomethingElse", starred: false))
        XCTAssertFalse(doc.add(phrase: "incomplete ->", starred: false))
        XCTAssertFalse(doc.add(phrase: "=> missing trigger", starred: false))

        let serialized = doc.serialize()
        XCTAssertTrue(serialized.contains("* whisky -> Whispy"))
        XCTAssertTrue(serialized.contains("my calendly => https://cal.com/uzair"))
        XCTAssertTrue(serialized.contains("zig lang -> Zig"))
    }

    func testHotkeyKeycapsSupportsFnAndRightOption() {
        XCTAssertTrue(HotkeyKeycaps.allCombos.contains("fn"))
        XCTAssertTrue(HotkeyKeycaps.allCombos.contains("right_option"))
        XCTAssertEqual(HotkeyKeycaps.tokens(for: "fn"), ["fn"])
        XCTAssertEqual(HotkeyKeycaps.tokens(for: "right_option"), ["Right ⌥"])
    }

    // MARK: - 3-Step Onboarding & Fast Permission Polling

    func testPermissionsCoordinatorTightensPollIntervalDuringOnboarding() {
        let coordinator = PermissionsCoordinator(observeSystem: false)
        XCTAssertFalse(coordinator.isOnboardingActive)
        XCTAssertEqual(coordinator.currentPollInterval, 2.0, accuracy: 0.001)

        coordinator.beginOnboarding()
        XCTAssertTrue(coordinator.isOnboardingActive)
        XCTAssertEqual(coordinator.currentPollInterval, 0.35, accuracy: 0.001)

        coordinator.finishOnboarding()
        XCTAssertFalse(coordinator.isOnboardingActive)
        XCTAssertEqual(coordinator.currentPollInterval, 2.0, accuracy: 0.001)
    }

    func testPermissionsCoordinatorStopsPollTimerWhenAllPermissionsGrantedAndResumesOnRevocation() {
        var snapshot = PermissionsCoordinator.PermissionsSnapshot(
            microphone: .granted,
            accessibility: .denied,
            inputMonitoring: .granted
        )
        let coordinator = PermissionsCoordinator(
            observeSystem: true,
            permissionsProvider: { snapshot }
        )

        // Missing Accessibility -> timer must be active.
        XCTAssertFalse(coordinator.allPermissionsGranted)
        XCTAssertTrue(coordinator.isPolling)
        XCTAssertEqual(coordinator.currentPollInterval, 2.0, accuracy: 0.001)

        // Onboarding tightens interval while still missing a permission.
        coordinator.beginOnboarding()
        XCTAssertTrue(coordinator.isPolling)
        XCTAssertEqual(coordinator.currentPollInterval, 0.35, accuracy: 0.001)

        // Once all 3 permissions are granted -> poll timer stops completely (0.0 TCC IPCs/sec).
        snapshot = PermissionsCoordinator.PermissionsSnapshot(
            microphone: .granted,
            accessibility: .granted,
            inputMonitoring: .granted
        )
        coordinator.refresh()
        XCTAssertTrue(coordinator.allPermissionsGranted)
        XCTAssertFalse(coordinator.isPolling)

        coordinator.finishOnboarding()
        XCTAssertFalse(coordinator.isPolling)

        // If a permission is later revoked and detected on activation/Settings refresh, polling resumes.
        snapshot = PermissionsCoordinator.PermissionsSnapshot(
            microphone: .granted,
            accessibility: .granted,
            inputMonitoring: .denied
        )
        coordinator.refresh()
        XCTAssertFalse(coordinator.allPermissionsGranted)
        XCTAssertTrue(coordinator.isPolling)

        // Launching with all 3 permissions already granted never starts a poll timer.
        let alreadyGranted = PermissionsCoordinator(
            observeSystem: true,
            permissionsProvider: {
                PermissionsCoordinator.PermissionsSnapshot(
                    microphone: .granted,
                    accessibility: .granted,
                    inputMonitoring: .granted
                )
            }
        )
        XCTAssertTrue(alreadyGranted.allPermissionsGranted)
        XCTAssertFalse(alreadyGranted.isPolling)
    }

    func testOnboardingStepProgressionAndFlowHelpers() {
        XCTAssertEqual(OnboardingStep.permissions.indexLabel, "01 / 03")
        XCTAssertEqual(OnboardingStep.sandbox.indexLabel, "02 / 03")
        XCTAssertEqual(OnboardingStep.ready.indexLabel, "03 / 03")
        XCTAssertEqual(OnboardingStep.permissions.next, .sandbox)
        XCTAssertEqual(OnboardingStep.sandbox.next, .ready)
        XCTAssertNil(OnboardingStep.ready.next)

        XCTAssertEqual(OnboardingFlowLogic.autoAdvanceBeatSeconds, 0.60, accuracy: 0.001)
        XCTAssertFalse(OnboardingFlowLogic.shouldAutoAdvanceFromPermissions(micGranted: true, accessibilityGranted: false))
        XCTAssertFalse(OnboardingFlowLogic.shouldAutoAdvanceFromPermissions(micGranted: false, accessibilityGranted: true))
        XCTAssertTrue(OnboardingFlowLogic.shouldAutoAdvanceFromPermissions(micGranted: true, accessibilityGranted: true))

        XCTAssertEqual(OnboardingFlowLogic.holdPromptLabel(for: "option+space"), "HOLD ⌥ SPACE TO SPEAK")
        XCTAssertEqual(OnboardingFlowLogic.holdPromptLabel(for: "right_option"), "HOLD RIGHT ⌥ TO SPEAK")
        XCTAssertEqual(OnboardingFlowLogic.holdPromptLabel(for: "fn"), "HOLD FN TO SPEAK")
        XCTAssertEqual(OnboardingFlowLogic.modelDownloadPillLabel(shortName: "tinyasr", progress: 0.64), "TINYASR · 64%")

        // Sandbox transcript mirroring appends cleanly and avoids duplicates.
        XCTAssertEqual(
            OnboardingFlowLogic.mergedSandboxText(existing: "", finalTranscript: "Move the design review to 4."),
            "Move the design review to 4."
        )
        XCTAssertEqual(
            OnboardingFlowLogic.mergedSandboxText(
                existing: "Move the design review to 4.",
                finalTranscript: "Move the design review to 4."
            ),
            "Move the design review to 4."
        )
        XCTAssertEqual(
            OnboardingFlowLogic.mergedSandboxText(existing: "First sentence.", finalTranscript: "Second sentence."),
            "First sentence. Second sentence."
        )
    }

    @MainActor
    func testCaptureVisualScreenshotsWhenRequested() throws {
        guard let outputDir = ProcessInfo.processInfo.environment["WHISPY_CAPTURE_SCREENSHOTS_DIR"],
              !outputDir.isEmpty else {
            return
        }

        let dirURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        let defaults = UserDefaults.standard
        let savedSmartStyle = defaults.object(forKey: AppState.smartAppStyleKey)
        let savedAudioBehavior = defaults.object(forKey: AppState.recordingAudioBehaviorKey)
        let savedSoundCues = defaults.object(forKey: AppState.soundCuesEnabledKey)
        let savedHotkey = defaults.object(forKey: "hotkeyCombo")
        defer {
            if let v = savedSmartStyle { defaults.set(v, forKey: AppState.smartAppStyleKey) } else { defaults.removeObject(forKey: AppState.smartAppStyleKey) }
            if let v = savedAudioBehavior { defaults.set(v, forKey: AppState.recordingAudioBehaviorKey) } else { defaults.removeObject(forKey: AppState.recordingAudioBehaviorKey) }
            if let v = savedSoundCues { defaults.set(v, forKey: AppState.soundCuesEnabledKey) } else { defaults.removeObject(forKey: AppState.soundCuesEnabledKey) }
            if let v = savedHotkey { defaults.set(v, forKey: "hotkeyCombo") } else { defaults.removeObject(forKey: "hotkeyCombo") }
        }
        defaults.set("right_option", forKey: "hotkeyCombo")

        let appState = AppState()
        appState.smartAppStyle = true
        appState.recordingAudioBehavior = .duckVolume
        appState.soundCuesEnabled = true

        let permissions = PermissionsCoordinator(observeSystem: false)
        permissions.applyPreviewPermissions(microphone: .granted, accessibility: .denied, inputMonitoring: .granted)

        let launchAtLogin = LaunchAtLoginController(observeActivation: false)

        let tempDictURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("whispy-preview-dict-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: tempDictURL) }
        let dictionary = DictionaryStore(fileURL: tempDictURL)
        _ = dictionary.addPhrase("Whispy", starred: true)
        _ = dictionary.addPhrase("Polymath", starred: true)
        _ = dictionary.addPhrase("whisky -> Whispy", starred: true)
        _ = dictionary.addPhrase("whisper cpp -> whisper.cpp", starred: false)
        _ = dictionary.addPhrase("my calendly => https://cal.com/uzair", starred: false)
        _ = dictionary.addPhrase("TinyASR", starred: false)

        let onboarding1 = OnboardingView(initialStep: .permissions)
            .environmentObject(appState)
            .environmentObject(permissions)
            .environmentObject(launchAtLogin)
        try renderSnapshot(
            view: onboarding1,
            size: CGSize(width: 920, height: 600),
            to: dirURL.appendingPathComponent("macos-onboarding-step1-permissions.png")
        )

        let onboarding2 = OnboardingView(
            initialStep: .sandbox,
            initialSandboxText: "Move the design review to 4.",
            initialLanded: true
        )
        .environmentObject(appState)
        .environmentObject(permissions)
        .environmentObject(launchAtLogin)
        try renderSnapshot(
            view: onboarding2,
            size: CGSize(width: 920, height: 600),
            to: dirURL.appendingPathComponent("macos-onboarding-step2-sandbox.png")
        )

        let settingsGeneral = SettingsView(initialTab: .general)
            .environmentObject(appState)
            .environmentObject(permissions)
            .environmentObject(dictionary)
            .environmentObject(launchAtLogin)
        try renderSnapshot(
            view: settingsGeneral,
            size: CGSize(width: 540, height: 684),
            to: dirURL.appendingPathComponent("macos-settings-general.png")
        )

        let settingsDictionary = SettingsView(initialTab: .dictionary)
            .environmentObject(appState)
            .environmentObject(permissions)
            .environmentObject(dictionary)
            .environmentObject(launchAtLogin)
        try renderSnapshot(
            view: settingsDictionary,
            size: CGSize(width: 540, height: 538),
            to: dirURL.appendingPathComponent("macos-settings-dictionary.png")
        )
    }

    @MainActor
    private func renderSnapshot<V: View>(view: V, size: CGSize, to url: URL) throws {
        let hosting = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.appearance = NSAppearance(named: .aqua)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = hosting
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        hosting.layoutSubtreeIfNeeded()

        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            throw NSError(domain: "WhispySnapshot", code: 1)
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        guard let pngData = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "WhispySnapshot", code: 2)
        }
        try pngData.write(to: url, options: .atomic)
        window.orderOut(nil)
    }
}
