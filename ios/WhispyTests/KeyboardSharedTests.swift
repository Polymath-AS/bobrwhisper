import AVFoundation
import XCTest
@testable import Whispy

final class KeyboardSharedTests: XCTestCase {
    private var tempDirectory: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WhispySharedTests-\(UUID().uuidString)", isDirectory: true)
        suiteName = "com.whispy.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        super.tearDown()
    }

    func testSnapshotAtomicFileAndDefaultsRoundTrip() {
        let store = SharedStateStore(directoryURL: tempDirectory, userDefaults: defaults)
        let original = SharedLiveSnapshot(
            sessionID: 42,
            revision: 7,
            stableText: "Hello ",
            unstableText: "world",
            phase: .recognizing,
            isRecording: true,
            statusRaw: KeyboardStatus.recording.rawValue,
            audioLevel: 0.42,
            warning: "Bluetooth mic active",
            hostHeartbeatUnixMs: 1_700_000_000_000,
            selectedModelID: "tinyasr-en",
            isModelLoaded: true,
            updatedAtUnixMs: 1_700_000_000_123
        )

        store.write(original)
        let restored = store.read()

        XCTAssertEqual(restored, original)
        XCTAssertEqual(restored.fullText, "Hello world")
        XCTAssertEqual(restored.status, .recording)
        XCTAssertTrue(restored.canRecord)
    }

    func testStoreFallsBackToUserDefaultsWhenContainerMissing() {
        let store = SharedStateStore(directoryURL: nil, userDefaults: defaults)
        let snapshot = SharedLiveSnapshot(
            sessionID: 9,
            revision: 2,
            stableText: "Test",
            unstableText: "",
            phase: .final,
            isRecording: false,
            statusRaw: KeyboardStatus.ready.rawValue,
            selectedModelID: "whisper-base.en",
            isModelLoaded: true
        )

        store.write(snapshot)
        XCTAssertEqual(store.read(), snapshot)
    }

    func testStorePrefersNewerTimestampBetweenFileAndDefaults() {
        let fileOnlyStore = SharedStateStore(directoryURL: tempDirectory, userDefaults: nil)
        let defaultsOnlyStore = SharedStateStore(directoryURL: nil, userDefaults: defaults)
        let combinedStore = SharedStateStore(directoryURL: tempDirectory, userDefaults: defaults)

        let older = SharedLiveSnapshot(sessionID: 1, revision: 1, stableText: "older", updatedAtUnixMs: 1_000)
        let newer = SharedLiveSnapshot(sessionID: 1, revision: 2, stableText: "newer", updatedAtUnixMs: 2_000)

        fileOnlyStore.write(older)
        defaultsOnlyStore.write(newer)

        XCTAssertEqual(combinedStore.read().stableText, "newer")
    }

    func testWarmHostHeartbeatWindow() {
        let warm = SharedLiveSnapshot(hostHeartbeatUnixMs: 10_000)
        XCTAssertTrue(warm.isHostWarm(nowUnixMs: 12_500, thresholdMs: 4_000))
        XCTAssertFalse(warm.isHostWarm(nowUnixMs: 15_000, thresholdMs: 4_000))

        let cold = SharedLiveSnapshot(hostHeartbeatUnixMs: 0)
        XCTAssertFalse(cold.isHostWarm(nowUnixMs: 10_000, thresholdMs: 4_000))
    }

    func testColdStartPendingModelLoadRecordingGate() {
        var gate = PendingModelLoadRecordingGate()
        XCTAssertFalse(gate.hasPendingKeyboardStart)
        XCTAssertFalse(gate.completeModelLoad(succeeded: true))

        // Queued keyboard start triggers once model load succeeds.
        gate.enqueueKeyboardStart()
        XCTAssertTrue(gate.hasPendingKeyboardStart)
        XCTAssertTrue(gate.completeModelLoad(succeeded: true))
        XCTAssertFalse(gate.hasPendingKeyboardStart)

        // Failed model load clears pending request without starting.
        gate.enqueueKeyboardStart()
        XCTAssertFalse(gate.completeModelLoad(succeeded: false))
        XCTAssertFalse(gate.hasPendingKeyboardStart)

        // Explicit cancel/clear cancels pending start.
        gate.enqueueKeyboardStart()
        gate.clear()
        XCTAssertFalse(gate.completeModelLoad(succeeded: true))
    }

    func testSnapshotKeyboardDetectionFieldsRoundTripAndLegacyDecode() throws {
        let store = SharedStateStore(directoryURL: tempDirectory, userDefaults: defaults)
        let snapshot = SharedLiveSnapshot(
            sessionID: 3,
            revision: 1,
            selectedModelID: "tinyasr-en",
            isModelLoaded: true,
            keyboardFullAccessGranted: true,
            keyboardLastSeenUnixMs: 1_735_660_000_000,
            updatedAtUnixMs: 1_735_660_000_100
        )

        store.write(snapshot)
        let restored = store.read()
        XCTAssertTrue(restored.keyboardFullAccessGranted)
        XCTAssertEqual(restored.keyboardLastSeenUnixMs, 1_735_660_000_000)

        // Legacy JSON missing the new fields must decode cleanly with safe defaults.
        let legacyJSON = """
        {
          "sessionID": 1,
          "revision": 2,
          "stableText": "hi",
          "unstableText": "",
          "phase": 2,
          "isRecording": false,
          "statusRaw": 0,
          "audioLevel": 0,
          "hostHeartbeatUnixMs": 0,
          "isModelLoaded": true,
          "updatedAtUnixMs": 100
        }
        """
        let decodedLegacy = try JSONDecoder().decode(SharedLiveSnapshot.self, from: Data(legacyJSON.utf8))
        XCTAssertFalse(decodedLegacy.keyboardFullAccessGranted)
        XCTAssertEqual(decodedLegacy.keyboardLastSeenUnixMs, 0)
        XCTAssertEqual(decodedLegacy.stableText, "hi")
    }

    func testRealKeyboardDetectionHelpers() {
        XCTAssertFalse(
            AppState.detectWhispyKeyboardEnabled(
                activeInputModeDescriptions: ["<UIKeyboardInputMode: en_US>"],
                appleKeyboards: ["en_US@sw=QWERTY"]
            )
        )
        XCTAssertTrue(
            AppState.detectWhispyKeyboardEnabled(
                activeInputModeDescriptions: ["<UIKeyboardExtensionInputMode: com.whispy.ios.keyboard>"],
                appleKeyboards: []
            )
        )
        XCTAssertTrue(
            AppState.detectWhispyKeyboardEnabled(
                activeInputModeDescriptions: [],
                appleKeyboards: ["en_US@sw=QWERTY", "com.whispy.ios.keyboard"]
            )
        )

        XCTAssertFalse(AppState.resolveKeyboardFullAccess(snapshotFullAccessGranted: false))
        XCTAssertTrue(AppState.resolveKeyboardFullAccess(snapshotFullAccessGranted: true))
    }

    func testDownloadBackgroundTaskGuardEndsSynchronouslyWithoutDoubleEnd() {
        let taskGuard = DownloadBackgroundTaskGuard()
        var endedIDs: [UIBackgroundTaskIdentifier] = []
        let fakeID = UIBackgroundTaskIdentifier(rawValue: 42)
        taskGuard.store(fakeID) { endedIDs.append($0) }

        // Synchronous expiration ends the task immediately before returning.
        XCTAssertTrue(taskGuard.endSynchronously { endedIDs.append($0) })
        XCTAssertEqual(endedIDs, [fakeID])

        // Subsequent end calls (e.g., from async catch/cleanup) must never double-end.
        XCTAssertFalse(taskGuard.endSynchronously { endedIDs.append($0) })
        XCTAssertEqual(endedIDs, [fakeID])

        // Early expiration before store(_:) still ends synchronously once when store(_:) completes.
        let earlyGuard = DownloadBackgroundTaskGuard()
        var earlyEndedIDs: [UIBackgroundTaskIdentifier] = []
        let earlyID = UIBackgroundTaskIdentifier(rawValue: 99)
        XCTAssertFalse(earlyGuard.endSynchronously { earlyEndedIDs.append($0) })
        earlyGuard.store(earlyID) { earlyEndedIDs.append($0) }
        XCTAssertEqual(earlyEndedIDs, [earlyID])

        // Concurrent end calls from multiple threads end strictly once.
        let raceGuard = DownloadBackgroundTaskGuard()
        let raceID = UIBackgroundTaskIdentifier(rawValue: 77)
        let lock = NSLock()
        var raceCount = 0
        raceGuard.store(raceID)
        DispatchQueue.concurrentPerform(iterations: 32) { _ in
            raceGuard.endSynchronously { _ in
                lock.lock()
                raceCount += 1
                lock.unlock()
            }
        }
        XCTAssertEqual(raceCount, 1)
    }

    func testModelLoadSerializerAndConcurrentLoadModelCoalescing() {
        // Pure state machine verification
        var serializer = ModelLoadSerializer()
        XCTAssertFalse(serializer.isLoading)
        XCTAssertTrue(serializer.beginLoad(modelID: "tinyasr-en"))
        XCTAssertTrue(serializer.isLoading)
        XCTAssertEqual(serializer.activeModelID, "tinyasr-en")
        XCTAssertNil(serializer.pendingModelID)

        // Concurrent requests coalesce to latest distinct model ID.
        XCTAssertFalse(serializer.beginLoad(modelID: "whisper-tiny.en"))
        XCTAssertEqual(serializer.pendingModelID, "whisper-tiny.en")
        XCTAssertFalse(serializer.beginLoad(modelID: "whisper-base.en"))
        XCTAssertEqual(serializer.pendingModelID, "whisper-base.en")

        // Requesting the already-loading model clears pending override.
        XCTAssertFalse(serializer.beginLoad(modelID: "tinyasr-en"))
        XCTAssertNil(serializer.pendingModelID)

        // Re-enqueue whisper-base.en and verify finishLoad hands it off cleanly.
        XCTAssertFalse(serializer.beginLoad(modelID: "whisper-base.en"))
        XCTAssertEqual(serializer.finishLoad(), "whisper-base.en")
        XCTAssertFalse(serializer.isLoading)
        XCTAssertTrue(serializer.beginLoad(modelID: "whisper-base.en"))
        XCTAssertNil(serializer.finishLoad())

        // End-to-end async AppState.loadModel() serialization verification
        let appState = AppState()
        let stateLock = NSLock()
        var activeLoads = 0
        var maxConcurrentLoads = 0
        var executedIDs: [String] = []
        let firstLoadEntered = expectation(description: "first load started")
        let allowFirstLoadToFinish = DispatchSemaphore(value: 0)
        let allLoadsCompleted = expectation(description: "coalesced second load finished")

        appState.modelLoadExecutorOverride = { modelID in
            stateLock.lock()
            activeLoads += 1
            maxConcurrentLoads = max(maxConcurrentLoads, activeLoads)
            executedIDs.append(modelID)
            let isFirst = executedIDs.count == 1
            stateLock.unlock()

            if isFirst {
                firstLoadEntered.fulfill()
                _ = allowFirstLoadToFinish.wait(timeout: .now() + 5)
            }

            stateLock.lock()
            activeLoads -= 1
            let finishedAll = executedIDs.count == 2
            stateLock.unlock()

            if finishedAll {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    allLoadsCompleted.fulfill()
                }
            }
            return true
        }

        appState.selectedModelID = "model-a"
        appState.loadModel()
        wait(for: [firstLoadEntered], timeout: 2.0)

        // While model-a is still loading, fire two rapid model switches.
        appState.selectedModelID = "model-b"
        appState.loadModel()
        appState.selectedModelID = "model-c"
        appState.loadModel()

        allowFirstLoadToFinish.signal()
        wait(for: [allLoadsCompleted], timeout: 2.0)

        XCTAssertEqual(maxConcurrentLoads, 1, "whispy_model_load_id must NEVER run concurrently")
        XCTAssertEqual(executedIDs, ["model-a", "model-c"], "Intermediate concurrent load must coalesce to latest model")
        XCTAssertEqual(appState.selectedModelID, "model-c")
        XCTAssertTrue(appState.isModelLoaded)
        XCTAssertFalse(appState.isLoadingModel)
    }

    func testSharedStateStoreConcurrentReadsAndWritesAreThreadSafe() {
        let store = SharedStateStore(directoryURL: tempDirectory, userDefaults: defaults)
        DispatchQueue.concurrentPerform(iterations: 120) { index in
            if index % 3 == 0 {
                let snapshot = SharedLiveSnapshot(
                    sessionID: UInt64(index),
                    revision: UInt64(index),
                    stableText: "Turn \(index)",
                    isRecording: index % 2 == 0,
                    updatedAtUnixMs: Int64(1_700_000_000_000 + index)
                )
                store.write(snapshot)
            } else if index % 3 == 1 {
                _ = store.update { snap in
                    snap.revision += 1
                }
            } else {
                _ = store.read()
            }
        }
        let finalSnapshot = store.read()
        XCTAssertGreaterThanOrEqual(finalSnapshot.updatedAtUnixMs, 0)
    }

    func testHeartbeatTimerInactiveDuringIdleAndStopsOnBackground() {
        var now: TimeInterval = 100.0
        let appState = AppState()
        appState.nowProvider = { now }

        // Idle in foreground -> heartbeat timer must stay inactive (0 background JSON/Darwin churn).
        XCTAssertFalse(appState.isHeartbeatActive)
        XCTAssertFalse(appState.shouldRunHeartbeat(at: now))
        appState.handleSceneActive()
        XCTAssertFalse(appState.isHeartbeatActive)

        // Active recording -> heartbeat timer runs, including across background transition.
        appState.setHeartbeatTestState(isRecording: true, isWarmForKeyboard: true, lastKeyboardPingAt: nil, now: now)
        XCTAssertTrue(appState.shouldRunHeartbeat(at: now))
        XCTAssertTrue(appState.isHeartbeatActive)
        appState.handleSceneBackgrounded()
        XCTAssertTrue(appState.isHeartbeatActive)

        // Warm keyboard window (within 60s of keyboard ping) -> heartbeat runs in foreground,
        // but stops immediately when scene backgrounds while not recording.
        appState.setHeartbeatTestState(isRecording: false, isWarmForKeyboard: true, lastKeyboardPingAt: 100.0, now: 130.0)
        now = 130.0
        XCTAssertTrue(appState.isWithinWarmKeyboardWindow(at: now))
        XCTAssertTrue(appState.shouldRunHeartbeat(at: now))
        XCTAssertTrue(appState.isHeartbeatActive)

        appState.handleSceneBackgrounded()
        XCTAssertFalse(appState.isHeartbeatActive, "Heartbeat timer must stop on background when not recording")

        // Fresh keyboard ping while warm re-enables heartbeat for 60s window.
        now = 135.0
        appState.handleKeyboardPing(at: now)
        XCTAssertTrue(appState.isHeartbeatActive)

        // After 60s window expires without recording -> heartbeat stops automatically.
        now = 135.0 + AppState.warmKeyboardHeartbeatWindowSeconds + 0.5
        appState.syncHeartbeatState(at: now)
        XCTAssertFalse(appState.isWithinWarmKeyboardWindow(at: now))
        XCTAssertFalse(appState.shouldRunHeartbeat(at: now))
        XCTAssertFalse(appState.isHeartbeatActive)

        // Warm flag without any keyboard ping does not run idle heartbeat.
        appState.setHeartbeatTestState(isRecording: false, isWarmForKeyboard: true, lastKeyboardPingAt: nil, now: now)
        XCTAssertFalse(appState.isHeartbeatActive)
    }

    func testBluetoothInputPortTypeHelperAndAudioSessionMode() {
        XCTAssertTrue(AppState.isBluetoothInputPortType(.bluetoothHFP))
        XCTAssertTrue(AppState.isBluetoothInputPortType(.bluetoothLE))
        XCTAssertTrue(AppState.isBluetoothInputPortType(.bluetoothA2DP))

        XCTAssertFalse(AppState.isBluetoothInputPortType(.builtInMic))
        XCTAssertFalse(AppState.isBluetoothInputPortType(.headsetMic))
        XCTAssertFalse(AppState.isBluetoothInputPortType(.usbAudio))

        XCTAssertFalse(AppState.hasBluetoothInput(portTypes: []))
        XCTAssertFalse(AppState.hasBluetoothInput(portTypes: [.builtInMic]))
        XCTAssertTrue(AppState.hasBluetoothInput(portTypes: [.builtInMic, .bluetoothHFP]))
        XCTAssertTrue(AppState.hasBluetoothInput(portTypes: [.bluetoothLE]))

        XCTAssertFalse(AppState.effectiveWhisperMode(userWhisperMode: false, isBluetoothInputActive: false))
        XCTAssertTrue(AppState.effectiveWhisperMode(userWhisperMode: true, isBluetoothInputActive: false))
        XCTAssertTrue(AppState.effectiveWhisperMode(userWhisperMode: false, isBluetoothInputActive: true))
        XCTAssertTrue(AppState.effectiveWhisperMode(userWhisperMode: true, isBluetoothInputActive: true))

        XCTAssertEqual(AppState.audioSessionMode, .default)
    }
}
