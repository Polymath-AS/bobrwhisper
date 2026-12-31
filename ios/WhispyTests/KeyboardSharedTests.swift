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

        XCTAssertFalse(AppState.resolveKeyboardFullAccess(hostReportedFullAccess: false, snapshotFullAccessGranted: false))
        XCTAssertTrue(AppState.resolveKeyboardFullAccess(hostReportedFullAccess: true, snapshotFullAccessGranted: false))
        XCTAssertTrue(AppState.resolveKeyboardFullAccess(hostReportedFullAccess: false, snapshotFullAccessGranted: true))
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
}
