import AVFoundation
import Foundation
import UIKit
import WhispyKit

#if canImport(ActivityKit)
import ActivityKit
#endif

final class AppState: ObservableObject {
    @Published private(set) var status: Status = .idle
    @Published private(set) var isRecording: Bool = false
    @Published private(set) var recordingStartedAt: Date?
    @Published private(set) var elapsedSeconds: TimeInterval = 0
    @Published private(set) var stableTranscript: String = ""
    @Published private(set) var unstableTranscript: String = ""
    @Published private(set) var lastTranscript: String = ""
    @Published private(set) var errorMessage: String?
    @Published private(set) var warningMessage: String?
    @Published private(set) var isModelLoaded: Bool = false
    @Published private(set) var isLoadingModel: Bool = false
    @Published private(set) var isDownloading: Bool = false
    @Published private(set) var downloadingModelID: String?
    @Published var downloadProgress: Double = 0
    @Published private(set) var audioLevel: Float = 0
    @Published private(set) var transcriptLog: [TranscriptLogEntry] = []
    @Published private(set) var launchedFromKeyboard: Bool = false
    @Published private(set) var isWarmForKeyboard: Bool = false
    @Published private(set) var triggeredByActionIntent: Bool = false
    @Published private(set) var isKeyboardEnabled: Bool = false
    @Published private(set) var isKeyboardFullAccessGranted: Bool = false
    @Published private(set) var keyboardLastSeenUnixMs: Int64 = 0
    @Published var shouldPresentSettings: Bool = false

    @Published private(set) var availableModels: [SpeechModelDescriptor] = []
    @Published var selectedModelID: String = defaultMobileSpeechModelID
    @Published var tone: Tone = .standard {
        didSet {
            UserDefaults.standard.set(tone.rawValue, forKey: "tone")
            persistSettings()
        }
    }
    @Published var whisperMode: Bool = false {
        didSet {
            UserDefaults.standard.set(whisperMode, forKey: "whisperMode")
            persistSettings()
        }
    }
    @Published var smartFormattingEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(smartFormattingEnabled, forKey: "smartFormattingEnabled")
        }
    }
    @Published private(set) var appleIntelligenceAvailability: AppleIntelligenceAvailability = AppleIntelligenceFormatter.availabilityStatus()

    var isSmartFormattingAvailable: Bool {
        appleIntelligenceAvailability.isAvailable
    }

    var smartFormatter: AppleIntelligenceFormatter = AppleIntelligenceFormatter()

    private var app: whispy_app_t?
    private let downloadTaskLock = NSLock()
    private var activeDownloadTask: Task<Void, Never>?
    private var downloadBackgroundTaskGuard: DownloadBackgroundTaskGuard?
    private var modelsDirCString: UnsafeMutablePointer<CChar>?
    private var configDomainCString: UnsafeMutablePointer<CChar>?
    private var vadModelPathCString: UnsafeMutablePointer<CChar>?
    private let transcriptLogLimit: Int = 100

    private var activeSessionID: UInt64 = 0
    private var latestSessionRevision: UInt64 = 0
    private var activeTranscriptPhase: TranscriptPhase = .recognizing
    private var lastRawStreamingTranscript: String = ""
    private var activeSmartFormatTask: Task<Void, Never>?
    private var smartFormattingSessionID: UInt64 = 0
    private var keyboardConsumedActiveSession: Bool = false
    var pendingModelLoadGate = PendingModelLoadRecordingGate()
    var modelLoadSerializer = ModelLoadSerializer()

    static let warmKeyboardHeartbeatWindowSeconds: TimeInterval = 60.0
    static let audioSessionMode: AVAudioSession.Mode = .default

    private var audioLevelTimer: Timer?
    private var lastSharedAudioLevelPush: TimeInterval = 0
    private let liveActivityController = LiveActivityController()
    private var liveActivityTranscriptCoalesceWorkItem: DispatchWorkItem?
    private var warningClearWorkItem: DispatchWorkItem?
    private var heartbeatTimer: Timer?
    private var lastKeyboardPingAt: TimeInterval?
    private var isDuckingOthers: Bool = false
    private(set) var isAudioSessionActive: Bool = false
    private(set) var audioSessionDeactivationCount: Int = 0
    private var isStoppingRecording: Bool = false
    private var postStopCallbacks: [() -> Void] = []
    private var darwinTokens: [DarwinNotificationToken] = []
    private var audioSessionObservers: [NSObjectProtocol] = []

    /// Optional test seams for deterministic unit tests of Live Activity failure
    /// fallback, smart formatting completion, model load serialization, heartbeat
    /// gating, and AVAudioSession deactivation without touching system hardware.
    var liveActivityStartOverride: (() -> Bool)?
    var audioSessionDeactivateHook: (() -> Void)?
    var smartFormatCompletionHook: ((String) -> Void)?
    var modelLoadExecutorOverride: ((String) -> Bool)?
    var nowProvider: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    var isHeartbeatActive: Bool {
        heartbeatTimer != nil
    }

    var statusText: String {
        switch status {
        case .idle: return isModelLoaded ? "Ready" : "Set up speech model"
        case .recording: return "Listening…"
        case .transcribing: return "Finishing up…"
        case .formatting: return "Polishing…"
        case .ready: return "Ready"
        case .error: return errorMessage ?? "Error"
        }
    }

    var statusIcon: String {
        switch status {
        case .idle: return "waveform"
        case .recording: return "waveform.circle.fill"
        case .transcribing: return "text.bubble"
        case .formatting: return "sparkles"
        case .ready: return "checkmark.circle.fill"
        case .error: return "exclamationmark.triangle.fill"
        }
    }

    var statusColor: UIColor {
        switch status {
        case .idle: return .secondaryLabel
        case .recording: return .systemRed
        case .transcribing, .formatting: return .systemBlue
        case .ready: return .systemGreen
        case .error: return .systemOrange
        }
    }

    var latestTranscriptText: String {
        transcriptLog.first?.text ?? lastTranscript
    }

    var activeModelDisplayName: String {
        resolveModel(id: selectedModelID)?.shortLabel ?? selectedModelID
    }

    var activeModelMonoLabel: String {
        if let model = resolveModel(id: selectedModelID) {
            if model.runtime == .tinyasr { return "TINYASR EN" }
            return model.cleanDisplayName.uppercased()
        }
        return activeModelDisplayName.uppercased()
    }

    var formattedElapsedDuration: String {
        let total = max(0, Int(elapsedSeconds.rounded(.down)))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    var liveWordCount: Int {
        LiveTickerFormatter.countWords(in: stableTranscript + unstableTranscript)
    }

    static let keyboardBundleIdentifier = "com.whispy.ios.keyboard"

    static func detectWhispyKeyboardEnabled(
        activeInputModeDescriptions: [String],
        appleKeyboards: [String]
    ) -> Bool {
        if activeInputModeDescriptions.contains(where: { $0.contains(keyboardBundleIdentifier) }) {
            return true
        }
        return appleKeyboards.contains(where: { $0.contains(keyboardBundleIdentifier) })
    }

    static func resolveKeyboardFullAccess(
        snapshotFullAccessGranted: Bool
    ) -> Bool {
        snapshotFullAccessGranted
    }

    var isWhispyKeyboardEnabled: Bool {
        isKeyboardEnabled
    }

    func refreshKeyboardInstallationStatus() {
        let snapshot = KeyboardSharedState.readSnapshot()
        if snapshot.keyboardLastSeenUnixMs > keyboardLastSeenUnixMs {
            keyboardLastSeenUnixMs = snapshot.keyboardLastSeenUnixMs
        }
        let activeDescriptions = UITextInputMode.activeInputModes.map { String(describing: $0) }
        let appleKeyboards = UserDefaults.standard.stringArray(forKey: "AppleKeyboards") ?? []
        isKeyboardEnabled = Self.detectWhispyKeyboardEnabled(
            activeInputModeDescriptions: activeDescriptions,
            appleKeyboards: appleKeyboards
        )
        // Never instantiate a detached UIInputViewController() in the host app:
        // on iOS 18+ it can crash (FB14483000) and falsely reports hasFullAccess == true.
        // Only WhispyKeyboard's real KeyboardViewController reports true Full Access via snapshot.
        isKeyboardFullAccessGranted = Self.resolveKeyboardFullAccess(
            snapshotFullAccessGranted: snapshot.keyboardFullAccessGranted
        )
    }

    var modelsDirectory: URL {
        KeyboardSharedState.modelsDirectory()
    }

    init() {
        restoreUserPreferences()
        refreshAppleIntelligenceAvailability()
        registerAudioSessionObservers()
        registerDarwinObservers()
        registerIntentHandler()
        refreshKeyboardInstallationStatus()
    }

    deinit {
        cancelActiveDownloadTask()
        activeSmartFormatTask?.cancel()
        endDownloadBackgroundTask()
        WhispyIntentBridge.registerInProcessHandler(nil)
        stopAudioLevelPolling()
        stopHeartbeat()
        for token in darwinTokens {
            token.invalidate()
        }
        for observer in audioSessionObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        if !isStoppingRecording, let app {
            whispy_app_free(app)
            self.app = nil
            if let ptr = modelsDirCString { free(ptr); modelsDirCString = nil }
            if let ptr = configDomainCString { free(ptr); configDomainCString = nil }
            if let ptr = vadModelPathCString { free(ptr); vadModelPathCString = nil }
        }
    }

    // MARK: - Core Lifecycle

    func createApp() {
        guard app == nil else {
            publishSharedState(notifyTranscript: false)
            return
        }

        let modelsDir = modelsDirectory.path
        try? FileManager.default.createDirectory(atPath: modelsDir, withIntermediateDirectories: true)

        #if targetEnvironment(simulator)
        setenv("GGML_METAL_DISABLE", "1", 1)
        #endif

        var config = whispy_runtime_config_s()
        config.userdata = Unmanaged.passUnretained(self).toOpaque()
        config.on_status_change = { userdata, newStatus in
            guard let userdata else { return }
            let appState = Unmanaged<AppState>.fromOpaque(userdata).takeUnretainedValue()
            DispatchQueue.main.async {
                let mapped = Status(cValue: newStatus)
                if appState.smartFormattingSessionID != 0 && (mapped == .ready || mapped == .idle) {
                    return
                }
                appState.status = mapped
                appState.publishSharedState(notifyTranscript: false)
            }
        }
        config.on_transcript = nil
        config.on_transcript_update = { userdata, update in
            guard let userdata else { return }
            let stable = AppState.copyWhispyString(update.stable_text)
            let unstable = AppState.copyWhispyString(update.unstable_text)
            let sessionID = update.session_id
            let revision = update.revision
            let phase = AppState.mapTranscriptPhase(update.phase)
            let appState = Unmanaged<AppState>.fromOpaque(userdata).takeUnretainedValue()
            DispatchQueue.main.async {
                appState.handleTranscriptUpdate(
                    sessionID: sessionID,
                    revision: revision,
                    phase: phase,
                    stable: stable,
                    unstable: unstable
                )
            }
        }
        config.on_error = { userdata, error in
            guard let userdata else { return }
            let errorMsg = AppState.copyOptionalWhispyString(error)
            let appState = Unmanaged<AppState>.fromOpaque(userdata).takeUnretainedValue()
            DispatchQueue.main.async {
                appState.errorMessage = errorMsg
                appState.status = .error
                appState.publishSharedState(notifyTranscript: false)
            }
        }
        config.on_warning = { userdata, warning in
            guard let userdata else { return }
            let warningMsg = AppState.copyOptionalWhispyString(warning)
            let appState = Unmanaged<AppState>.fromOpaque(userdata).takeUnretainedValue()
            DispatchQueue.main.async {
                appState.presentWarning(warningMsg)
            }
        }

        let vadModelPath = Bundle.main.path(forResource: "silero-v6.2.0", ofType: "bin")
        let configDomain = Bundle.main.bundleIdentifier ?? "com.whispy.ios"

        modelsDirCString = strdup(modelsDir)
        configDomainCString = strdup(configDomain)
        vadModelPathCString = vadModelPath.flatMap { strdup($0) }

        config.models_dir = UnsafePointer(modelsDirCString)
        config.config_path = UnsafePointer(configDomainCString)
        config.vad_model_path = UnsafePointer(vadModelPathCString)
        config.whisper_mode = whisperMode

        app = whispy_app_new(&config)
        if app == nil {
            errorMessage = "Failed to initialize Whispy core"
            status = .error
            publishSharedState(notifyTranscript: false)
            return
        }

        refreshAvailableModels()
        loadTranscriptLogFromStore()
        persistSettings()
        loadDefaultModel()
        syncHeartbeatState()
        publishSharedState(notifyTranscript: false)
    }

    func destroyApp() {
        cancelDownload()
        cancelActiveSmartFormatting()
        lastRawStreamingTranscript = ""
        stopAudioLevelPolling()
        stopHeartbeat()
        deactivateAudioSession()
        if let app {
            whispy_app_free(app)
            self.app = nil
        }
        if let ptr = modelsDirCString { free(ptr); modelsDirCString = nil }
        if let ptr = configDomainCString { free(ptr); configDomainCString = nil }
        if let ptr = vadModelPathCString { free(ptr); vadModelPathCString = nil }
        isRecording = false
        isModelLoaded = false
        isLoadingModel = false
        modelLoadSerializer.reset()
        pendingModelLoadGate.clear()
        isWarmForKeyboard = false
        lastKeyboardPingAt = nil
        publishSharedState(notifyTranscript: false)
    }

    // MARK: - URL Scheme & Scene Lifecycle

    func handleIncomingURL(_ url: URL) {
        guard url.scheme == "whispy" else { return }
        createApp()

        switch url.host {
        case "record":
            launchedFromKeyboard = true
            if isRecording {
                stopRecording()
            } else {
                startRecording(triggeredByKeyboard: true)
            }
        case "start":
            launchedFromKeyboard = true
            if !isRecording {
                startRecording(triggeredByKeyboard: true)
            }
        case "stop":
            pendingModelLoadGate.clear()
            if isRecording {
                stopRecording()
            }
        case "cancel":
            pendingModelLoadGate.clear()
            if isRecording {
                cancelRecording()
            }
        case "settings":
            shouldPresentSettings = true
        default:
            break
        }
    }

    func handleSceneBackgrounded() {
        if isRecording {
            // Keep heartbeat fresh while background recording is active.
            syncHeartbeatState()
            publishSharedState(notifyTranscript: false)
        } else {
            stopHeartbeat()
        }
    }

    func handleSceneActive() {
        refreshKeyboardInstallationStatus()
        refreshAppleIntelligenceAvailability()
        syncHeartbeatState()
        publishSharedState(notifyTranscript: false)
    }

    func refreshAppleIntelligenceAvailability() {
        appleIntelligenceAvailability = smartFormatter.currentAvailability()
    }

    func beginTranscriptSessionForTesting(_ sessionID: UInt64) {
        cancelActiveSmartFormatting()
        activeSessionID = sessionID
        latestSessionRevision = 0
        activeTranscriptPhase = .recognizing
        lastRawStreamingTranscript = ""
        stableTranscript = ""
        unstableTranscript = ""
        lastTranscript = ""
    }

    private func cancelActiveSmartFormatting() {
        activeSmartFormatTask?.cancel()
        activeSmartFormatTask = nil
        smartFormattingSessionID = 0
    }

    func handleTranscriptUpdate(
        sessionID: UInt64,
        revision: UInt64,
        phase: TranscriptPhase,
        stable: String,
        unstable: String
    ) {
        guard sessionID == activeSessionID,
              revision > latestSessionRevision else { return }
        latestSessionRevision = revision
        activeTranscriptPhase = phase
        stableTranscript = stable
        unstableTranscript = unstable
        let combined = stable + unstable
        lastTranscript = combined

        let isFinal = phase == .final
        if !isFinal {
            if !combined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lastRawStreamingTranscript = combined
            }
            publishSharedState(
                sessionIDOverride: sessionID,
                revisionOverride: revision,
                phaseOverride: phase,
                lastTranscriptOverride: combined,
                notifyTranscript: true
            )
            pushLiveActivityTranscriptUpdate()
            return
        }

        let finalElapsed = currentElapsedWholeSeconds
        let finalTranscript = combined.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawCandidate = lastRawStreamingTranscript.isEmpty ? finalTranscript : lastRawStreamingTranscript
        lastRawStreamingTranscript = ""

        liveActivityTranscriptCoalesceWorkItem?.cancel()
        liveActivityTranscriptCoalesceWorkItem = nil

        // Deactivate AVAudioSession BEFORE ending the Live Activity or starting async
        // formatting so we never leave an active audio session open.
        deactivateAudioSession()

        let formatter = smartFormatter
        let shouldRunSmartFormat = smartFormattingEnabled
            && formatter.currentAvailability().isAvailable
            && !finalTranscript.isEmpty
            && AppleIntelligenceFormatter.shouldFormat(
                raw: rawCandidate,
                cleaned: finalTranscript,
                mode: tone
            )

        guard shouldRunSmartFormat else {
            // Tier 0 bypass or unavailable: 0 ms synchronous finalize.
            // Publish to App Group BEFORE resetting activeSessionID so the
            // keyboard receives the exact sessionID + FINAL phase.
            publishSharedState(
                sessionIDOverride: sessionID,
                revisionOverride: revision,
                phaseOverride: .final,
                lastTranscriptOverride: combined,
                notifyTranscript: true
            )
            finalizeTranscriptSession(
                finalTranscript: finalTranscript,
                finalElapsed: finalElapsed
            )
            return
        }

        // Immediately surface deterministic Clean text to the app, keyboard (as `.cleaning`
        // so LiveInsertionTracker stays attached to `sessionID`), and Live Activity while
        // on-device Apple Intelligence polishes asynchronously (hard timeout 1.5s).
        let capturedTone = tone
        let capturedTriggeredByIntent = triggeredByActionIntent
        let capturedKeyboardConsumed = keyboardConsumedActiveSession

        activeTranscriptPhase = .cleaning
        status = .formatting
        smartFormattingSessionID = sessionID

        publishSharedState(
            sessionIDOverride: sessionID,
            revisionOverride: revision,
            phaseOverride: .cleaning,
            lastTranscriptOverride: finalTranscript,
            notifyTranscript: true
        )
        pushLiveActivityLifecycleUpdate(finalElapsedSeconds: finalElapsed)

        activeSmartFormatTask?.cancel()
        activeSmartFormatTask = Task { [weak self] in
            let polished = await formatter.format(
                raw: rawCandidate,
                cleaned: finalTranscript,
                mode: capturedTone
            )
            await MainActor.run {
                guard let self,
                      !Task.isCancelled,
                      self.smartFormattingSessionID == sessionID else { return }
                self.activeSmartFormatTask = nil
                self.smartFormattingSessionID = 0

                let finalRevision = revision + 1
                self.latestSessionRevision = finalRevision
                self.activeTranscriptPhase = .final
                self.stableTranscript = polished
                self.unstableTranscript = ""
                self.lastTranscript = polished
                self.status = .ready

                let shouldCopyToClipboard = (capturedTriggeredByIntent || self.triggeredByActionIntent)
                    && !(capturedKeyboardConsumed || self.keyboardConsumedActiveSession)

                self.publishSharedState(
                    sessionIDOverride: sessionID,
                    revisionOverride: finalRevision,
                    phaseOverride: .final,
                    lastTranscriptOverride: polished,
                    notifyTranscript: true
                )
                self.finalizeTranscriptSession(
                    finalTranscript: polished,
                    finalElapsed: finalElapsed,
                    copyToClipboardOverride: shouldCopyToClipboard
                )
                self.smartFormatCompletionHook?(polished)
            }
        }
    }

    private func finalizeTranscriptSession(
        finalTranscript: String,
        finalElapsed: Int,
        copyToClipboardOverride: Bool? = nil
    ) {
        if !finalTranscript.isEmpty {
            // Zig core owns sqlite persistence; Swift updates in-memory log.
            appendTranscriptLogEntry(finalTranscript, persistToStore: false)
            let shouldCopy = copyToClipboardOverride
                ?? (triggeredByActionIntent && !keyboardConsumedActiveSession)
            if shouldCopy {
                copyToClipboard(finalTranscript)
            }
        }
        triggeredByActionIntent = false
        keyboardConsumedActiveSession = false
        activeSessionID = 0
        endLiveActivity(
            stable: finalTranscript,
            unstable: "",
            finalElapsedSeconds: finalElapsed,
            immediately: finalTranscript.isEmpty
        )
    }

    func dismissKeyboardBanner() {
        launchedFromKeyboard = false
    }

    // MARK: - Recording (Modern C ABI)

    @discardableResult
    func startRecording(triggeredByKeyboard: Bool = false, triggeredByIntent: Bool = false) -> Bool {
        guard let app else {
            if triggeredByIntent { deactivateAudioSession() }
            return false
        }
        if isLoadingModel {
            // Cold launch from whispy://record, whispy://start, or Darwin cmdStart
            // while the default model is loading asynchronously: queue keyboard start.
            // For AppIntents (AudioRecordingIntent), never leave an active audio session
            // without a Live Activity; return unavailable cleanly instead.
            if triggeredByIntent {
                deactivateAudioSession()
                presentWarning("Preparing speech model — try again in a moment.")
                return false
            }
            if triggeredByKeyboard {
                launchedFromKeyboard = true
                pendingModelLoadGate.enqueueKeyboardStart()
                publishSharedState(notifyTranscript: false)
            }
            return false
        }
        guard !isRecording, !isStoppingRecording, status != .transcribing, status != .formatting else {
            return false
        }
        guard isModelLoaded else {
            if triggeredByIntent { deactivateAudioSession() }
            presentWarning("Download a speech model in Settings before dictating.")
            return false
        }

        if triggeredByKeyboard {
            launchedFromKeyboard = true
        }
        triggeredByActionIntent = triggeredByIntent
        keyboardConsumedActiveSession = triggeredByKeyboard

        // Start the Live Activity BEFORE activating AVAudioSession so an
        // AudioRecordingIntent never ends up with an active AVAudioSession and no Live Activity.
        let startTime = Date()
        let liveActivityStarted = startLiveActivity(startedAt: startTime)
        if triggeredByIntent && !liveActivityStarted {
            triggeredByActionIntent = false
            deactivateAudioSession()
            presentWarning("Enable Live Activities for Whispy in Settings to start dictation from the Action Button.")
            return false
        }

        guard configureAndActivateAudioSession(duckOthers: true) else {
            triggeredByActionIntent = false
            if liveActivityStarted {
                endLiveActivity(stable: "", unstable: "", immediately: true)
            }
            deactivateAudioSession()
            return false
        }

        let languageCString = strdup("en")
        defer { free(languageCString) }

        var options = whispy_recording_options_s()
        options.language = UnsafePointer(languageCString)
        options.postprocess_mode = tone.postprocessMode
        options.tone = tone.cValue
        options.whisper_mode = Self.effectiveWhisperMode(
            userWhisperMode: whisperMode,
            isBluetoothInputActive: isBluetoothInputActive
        )
        options.context = nil

        let sessionID = whispy_recording_start(app, &options)
        if sessionID != 0 {
            cancelActiveSmartFormatting()
            lastRawStreamingTranscript = ""
            activeSessionID = sessionID
            latestSessionRevision = 0
            activeTranscriptPhase = .recognizing
            isRecording = true
            recordingStartedAt = startTime
            elapsedSeconds = 0
            isWarmForKeyboard = true
            if triggeredByKeyboard {
                lastKeyboardPingAt = nowProvider()
            }
            stableTranscript = ""
            unstableTranscript = ""
            lastTranscript = ""
            errorMessage = nil
            startAudioLevelPolling()
            syncHeartbeatState()
            publishSharedState(
                sessionIDOverride: sessionID,
                revisionOverride: 0,
                phaseOverride: .recognizing,
                notifyTranscript: true
            )
            return true
        } else {
            triggeredByActionIntent = false
            deactivateAudioSession()
            if liveActivityStarted {
                endLiveActivity(stable: "", unstable: "", immediately: true)
            }
            presentWarning("Could not start microphone capture on this device.")
            publishSharedState(notifyTranscript: false)
            return false
        }
    }

    func stopRecording(completion: (() -> Void)? = nil) {
        pendingModelLoadGate.clear()
        if isStoppingRecording {
            if let completion {
                postStopCallbacks.append(completion)
            }
            return
        }
        guard let app, isRecording else {
            if isAudioSessionActive {
                deactivateAudioSession()
            }
            completion?()
            return
        }

        isStoppingRecording = true
        if let completion {
            postStopCallbacks.append(completion)
        }
        liveActivityTranscriptCoalesceWorkItem?.cancel()
        liveActivityTranscriptCoalesceWorkItem = nil
        let finalElapsed = currentElapsedWholeSeconds
        stopAudioLevelPolling()
        isRecording = false
        syncHeartbeatState()
        status = .transcribing
        let sessionID = activeSessionID
        pushLiveActivityLifecycleUpdate(finalElapsedSeconds: finalElapsed)
        publishSharedState(notifyTranscript: false)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let success = whispy_recording_stop(app, sessionID)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isStoppingRecording = false
                if !self.isRecording {
                    // Always deactivate AVAudioSession cleanly when stopping so we never
                    // pin AirPods in HFP mode or violate AudioRecordingIntent policy.
                    self.deactivateAudioSession()
                }
                if !success {
                    self.activeSessionID = 0
                    self.triggeredByActionIntent = false
                    self.errorMessage = "Failed to transcribe recording"
                    self.status = .error
                    self.endLiveActivity(
                        stable: self.stableTranscript,
                        unstable: self.unstableTranscript,
                        finalElapsedSeconds: finalElapsed,
                        immediately: true
                    )
                    self.publishSharedState(notifyTranscript: false)
                }
                let callbacks = self.postStopCallbacks
                self.postStopCallbacks.removeAll()
                for callback in callbacks {
                    callback()
                }
            }
        }
    }

    func cancelRecording() {
        pendingModelLoadGate.clear()
        liveActivityTranscriptCoalesceWorkItem?.cancel()
        liveActivityTranscriptCoalesceWorkItem = nil
        let wasSmartFormatting = smartFormattingSessionID != 0
        cancelActiveSmartFormatting()
        lastRawStreamingTranscript = ""
        guard let app, isRecording else {
            if wasSmartFormatting {
                activeSessionID = 0
                triggeredByActionIntent = false
                keyboardConsumedActiveSession = false
                status = .idle
                publishSharedState(
                    sessionIDOverride: 0,
                    revisionOverride: 0,
                    phaseOverride: .final,
                    notifyTranscript: true
                )
            }
            if isAudioSessionActive {
                deactivateAudioSession()
            }
            endLiveActivity(stable: "", unstable: "", finalElapsedSeconds: nil, immediately: true)
            return
        }
        let sessionID = activeSessionID
        stopAudioLevelPolling()
        isRecording = false
        recordingStartedAt = nil
        elapsedSeconds = 0
        triggeredByActionIntent = false
        keyboardConsumedActiveSession = false
        activeSessionID = 0
        latestSessionRevision = 0
        stableTranscript = ""
        unstableTranscript = ""
        lastTranscript = ""
        status = .idle
        whispy_recording_cancel(app, sessionID)
        deactivateAudioSession()
        endLiveActivity(stable: "", unstable: "", finalElapsedSeconds: nil, immediately: true)
        publishSharedState(
            sessionIDOverride: 0,
            revisionOverride: 0,
            phaseOverride: .final,
            notifyTranscript: true
        )
    }

    // MARK: - Audio Session (100% Public AVAudioSession API)

    static func isBluetoothInputPortType(_ portType: AVAudioSession.Port) -> Bool {
        switch portType {
        case .bluetoothHFP, .bluetoothLE, .bluetoothA2DP:
            return true
        default:
            return false
        }
    }

    static func hasBluetoothInput(portTypes: [AVAudioSession.Port]) -> Bool {
        portTypes.contains(where: isBluetoothInputPortType)
    }

    static func effectiveWhisperMode(userWhisperMode: Bool, isBluetoothInputActive: Bool) -> Bool {
        userWhisperMode || isBluetoothInputActive
    }

    var isBluetoothInputActive: Bool {
        let portTypes = AVAudioSession.sharedInstance().currentRoute.inputs.map(\.portType)
        return Self.hasBluetoothInput(portTypes: portTypes)
    }

    static func audioSessionOptions(forActiveRecording: Bool) -> AVAudioSession.CategoryOptions {
        var options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers]
        if forActiveRecording {
            options.insert(.duckOthers)
        }
        return options
    }

    @discardableResult
    private func configureAndActivateAudioSession(duckOthers: Bool) -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playAndRecord,
                mode: Self.audioSessionMode,
                options: Self.audioSessionOptions(forActiveRecording: duckOthers)
            )
            try session.setActive(true, options: [])
            isDuckingOthers = duckOthers
            isAudioSessionActive = true
            isWarmForKeyboard = true
            return true
        } catch {
            presentWarning("Audio session error: \(error.localizedDescription)")
            return false
        }
    }

    func deactivateAudioSession() {
        isWarmForKeyboard = false
        isDuckingOthers = false
        isAudioSessionActive = false
        syncHeartbeatState()
        audioSessionDeactivationCount += 1
        audioSessionDeactivateHook?()
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: [.notifyOthersOnDeactivation])
        publishSharedState(notifyTranscript: false)
    }

    private func registerAudioSessionObservers() {
        let center = NotificationCenter.default
        let interruption = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            self?.handleAudioInterruption(notification)
        }
        let routeChange = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            self?.handleAudioRouteChange(notification)
        }
        audioSessionObservers = [interruption, routeChange]
    }

    private func handleAudioInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }

        switch type {
        case .began:
            if isRecording {
                presentWarning("Audio interrupted by system; finalizing transcript.")
                stopRecording()
            }
        case .ended:
            if let rawOptions = info[AVAudioSessionInterruptionOptionKey] as? UInt,
               AVAudioSession.InterruptionOptions(rawValue: rawOptions).contains(.shouldResume),
               isRecording {
                _ = configureAndActivateAudioSession(duckOthers: true)
                publishSharedState(notifyTranscript: false)
            }
        @unknown default:
            break
        }
    }

    private func handleAudioRouteChange(_ notification: Notification) {
        guard let info = notification.userInfo,
              let rawReason = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason) else { return }

        if reason == .oldDeviceUnavailable && isRecording {
            presentWarning("Audio device disconnected; finalizing transcript.")
            stopRecording()
        }
    }

    // MARK: - Darwin Notification IPC (Host Side)

    private func registerDarwinObservers() {
        darwinTokens = [
            DarwinNotifier.observe(.cmdPing) { [weak self] in
                self?.handleKeyboardPing()
            },
            DarwinNotifier.observe(.cmdStart) { [weak self] in
                self?.startRecording(triggeredByKeyboard: true)
            },
            DarwinNotifier.observe(.cmdStop) { [weak self] in
                self?.stopRecording()
            },
            DarwinNotifier.observe(.cmdCancel) { [weak self] in
                self?.cancelRecording()
            },
            DarwinNotifier.observe(.keyboardConsumed) { [weak self] in
                guard let self, self.activeSessionID != 0 else { return }
                self.keyboardConsumedActiveSession = true
            },
        ]
    }

    func isWithinWarmKeyboardWindow(at now: TimeInterval) -> Bool {
        guard isWarmForKeyboard, let lastPing = lastKeyboardPingAt else { return false }
        let elapsed = now - lastPing
        return elapsed >= 0 && elapsed <= Self.warmKeyboardHeartbeatWindowSeconds
    }

    func shouldRunHeartbeat(at now: TimeInterval) -> Bool {
        isRecording || isWithinWarmKeyboardWindow(at: now)
    }

    func handleKeyboardPing(at now: TimeInterval? = nil) {
        let timestamp = now ?? nowProvider()
        lastKeyboardPingAt = timestamp
        refreshKeyboardInstallationStatus()
        syncHeartbeatState(at: timestamp)
        publishSharedState(notifyTranscript: false)
        DarwinNotifier.post(.hostPong)
    }

    func syncHeartbeatState(at now: TimeInterval? = nil) {
        let timestamp = now ?? nowProvider()
        if shouldRunHeartbeat(at: timestamp) {
            startHeartbeat()
        } else {
            stopHeartbeat()
        }
    }

    func setHeartbeatTestState(
        isRecording: Bool,
        isWarmForKeyboard: Bool,
        lastKeyboardPingAt: TimeInterval? = nil,
        now: TimeInterval? = nil
    ) {
        self.isRecording = isRecording
        self.isWarmForKeyboard = isWarmForKeyboard
        self.lastKeyboardPingAt = lastKeyboardPingAt
        syncHeartbeatState(at: now)
    }

    private func startHeartbeat() {
        guard heartbeatTimer == nil else { return }
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.shouldRunHeartbeat(at: self.nowProvider()) {
                self.publishSharedState(notifyTranscript: false)
            } else {
                self.stopHeartbeat()
            }
        }
    }

    private func stopHeartbeat() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
    }

    private func publishSharedState(
        sessionIDOverride: UInt64? = nil,
        revisionOverride: UInt64? = nil,
        phaseOverride: TranscriptPhase? = nil,
        lastTranscriptOverride: String? = nil,
        notifyTranscript: Bool
    ) {
        let existing = KeyboardSharedState.readSnapshot()
        let mergedLastSeen = max(keyboardLastSeenUnixMs, existing.keyboardLastSeenUnixMs)
        let mergedFullAccess: Bool = if existing.keyboardLastSeenUnixMs >= keyboardLastSeenUnixMs && existing.keyboardLastSeenUnixMs > 0 {
            existing.keyboardFullAccessGranted
        } else {
            isKeyboardFullAccessGranted || existing.keyboardFullAccessGranted
        }
        if mergedLastSeen != keyboardLastSeenUnixMs {
            keyboardLastSeenUnixMs = mergedLastSeen
        }

        let resolvedLastTranscript: String = {
            if let override = lastTranscriptOverride, !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return override
            }
            if !lastTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return lastTranscript
            }
            if let logText = transcriptLog.first?.text, !logText.isEmpty {
                return logText
            }
            return existing.lastTranscript
        }()

        let now = SharedLiveSnapshot.nowUnixMs()
        let heartbeat: Int64 = (isRecording || isWarmForKeyboard || UIApplication.shared.applicationState == .active)
            ? now
            : 0
        let snapshot = SharedLiveSnapshot(
            sessionID: sessionIDOverride ?? activeSessionID,
            revision: revisionOverride ?? latestSessionRevision,
            stableText: stableTranscript,
            unstableText: unstableTranscript,
            phase: phaseOverride ?? activeTranscriptPhase,
            isRecording: isRecording,
            statusRaw: status.rawValue,
            audioLevel: audioLevel,
            warning: warningMessage,
            hostHeartbeatUnixMs: heartbeat,
            selectedModelID: isModelLoaded ? selectedModelID : nil,
            isModelLoaded: isModelLoaded,
            keyboardFullAccessGranted: mergedFullAccess,
            keyboardLastSeenUnixMs: mergedLastSeen,
            lastTranscript: resolvedLastTranscript,
            updatedAtUnixMs: now
        )
        KeyboardSharedState.writeSnapshot(snapshot)
        DarwinNotifier.post(.stateChanged)
        if notifyTranscript {
            DarwinNotifier.post(.transcriptChanged)
        }
    }

    // MARK: - Audio Level & Warnings

    private func startAudioLevelPolling() {
        audioLevelTimer?.invalidate()
        audioLevelTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self, let app = self.app else { return }
            let level = whispy_get_audio_level(app)
            self.audioLevel = level
            if let started = self.recordingStartedAt {
                self.elapsedSeconds = max(0, Date().timeIntervalSince(started))
            }
            let now = CFAbsoluteTimeGetCurrent()
            if now - self.lastSharedAudioLevelPush >= 0.1 {
                self.lastSharedAudioLevelPush = now
                self.publishSharedState(notifyTranscript: false)
            }
            _ = self.liveActivityController.update(
                stableText: self.stableTranscript,
                unstableText: self.unstableTranscript,
                isRecording: self.isRecording,
                isFinalizing: self.status == .transcribing || self.status == .formatting,
                audioLevel: level,
                finalElapsedSeconds: nil,
                trigger: .audioLevel,
                now: now
            )
        }
    }

    // MARK: - Action Button AppIntent & Live Activity

    private func registerIntentHandler() {
        WhispyIntentBridge.registerAsyncInProcessHandler { [weak self] action in
            guard let self else { return .unavailable("App unavailable") }
            return await self.handleIntentAction(action)
        }
    }

    @MainActor
    func handleIntentAction(_ action: WhispyIntentAction) async -> WhispyIntentOutcome {
        switch action {
        case .stopDictation:
            pendingModelLoadGate.clear()
            if isRecording || isStoppingRecording {
                await withCheckedContinuation { continuation in
                    self.stopRecording {
                        continuation.resume()
                    }
                }
            } else if isAudioSessionActive {
                deactivateAudioSession()
            }
            return .stopped

        case .cancelDictation:
            pendingModelLoadGate.clear()
            cancelRecording()
            return .cancelled

        case .copyLastTranscript:
            let localCandidate = (!lastTranscript.isEmpty ? lastTranscript : latestTranscriptText)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let text = localCandidate.isEmpty
                ? KeyboardSharedState.readSnapshot().bestTranscriptText
                : localCandidate
            guard !text.isEmpty else {
                return .unavailable("No transcript available")
            }
            copyToClipboard(text)
            return .copied(text)

        case .toggleDictation:
            createApp()
            if isRecording || isStoppingRecording {
                await withCheckedContinuation { continuation in
                    self.stopRecording {
                        continuation.resume()
                    }
                }
                return .stopped
            } else if isModelLoaded {
                let started = startRecording(triggeredByKeyboard: false, triggeredByIntent: true)
                return started ? .started : .unavailable(warningMessage ?? "Unable to start dictation")
            } else if isLoadingModel {
                if isAudioSessionActive {
                    deactivateAudioSession()
                }
                presentWarning("Preparing speech model — try again in a moment.")
                return .unavailable("Speech model is still loading")
            } else {
                if isAudioSessionActive {
                    deactivateAudioSession()
                }
                presentWarning("Download a speech model in Whispy to dictate.")
                return .unavailable("No speech model loaded")
            }
        }
    }

    private var currentElapsedWholeSeconds: Int {
        if let started = recordingStartedAt {
            return max(0, Int(Date().timeIntervalSince(started).rounded(.down)))
        }
        return max(0, Int(elapsedSeconds.rounded(.down)))
    }

    @discardableResult
    private func startLiveActivity(startedAt: Date) -> Bool {
        if let override = liveActivityStartOverride {
            return override()
        }
        liveActivityTranscriptCoalesceWorkItem?.cancel()
        liveActivityTranscriptCoalesceWorkItem = nil
        return liveActivityController.start(
            modelShortName: activeModelDisplayName,
            languageCode: "EN",
            startedAt: startedAt
        )
    }

    private func pushLiveActivityTranscriptUpdate() {
        let result = liveActivityController.update(
            stableText: stableTranscript,
            unstableText: unstableTranscript,
            isRecording: isRecording,
            isFinalizing: status == .transcribing || status == .formatting,
            audioLevel: audioLevel,
            finalElapsedSeconds: nil,
            trigger: .transcript
        )
        if case let .throttled(retryAfter) = result {
            liveActivityTranscriptCoalesceWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.isRecording else { return }
                self.liveActivityTranscriptCoalesceWorkItem = nil
                self.pushLiveActivityTranscriptUpdate()
            }
            liveActivityTranscriptCoalesceWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.02, retryAfter + 0.01), execute: work)
        } else {
            liveActivityTranscriptCoalesceWorkItem?.cancel()
            liveActivityTranscriptCoalesceWorkItem = nil
        }
    }

    private func pushLiveActivityLifecycleUpdate(finalElapsedSeconds: Int? = nil) {
        _ = liveActivityController.update(
            stableText: stableTranscript,
            unstableText: unstableTranscript,
            isRecording: isRecording,
            isFinalizing: status == .transcribing || status == .formatting,
            audioLevel: audioLevel,
            finalElapsedSeconds: finalElapsedSeconds,
            trigger: .lifecycle
        )
    }

    private func endLiveActivity(
        stable: String,
        unstable: String,
        finalElapsedSeconds: Int? = nil,
        immediately: Bool
    ) {
        liveActivityController.end(
            stableText: stable,
            unstableText: unstable,
            finalElapsedSeconds: finalElapsedSeconds,
            immediately: immediately
        )
    }

    private func stopAudioLevelPolling() {
        audioLevelTimer?.invalidate()
        audioLevelTimer = nil
        audioLevel = 0
    }

    func presentWarning(_ message: String?) {
        warningClearWorkItem?.cancel()
        warningMessage = message
        publishSharedState(notifyTranscript: false)
        guard message != nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.warningMessage = nil
            self.warningClearWorkItem = nil
            self.publishSharedState(notifyTranscript: false)
        }
        warningClearWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.5, execute: work)
    }

    func dismissWarning() {
        warningClearWorkItem?.cancel()
        warningClearWorkItem = nil
        warningMessage = nil
        publishSharedState(notifyTranscript: false)
    }

    func dismissError() {
        errorMessage = nil
        if status == .error {
            status = .idle
        }
        publishSharedState(notifyTranscript: false)
    }

    func retryModelSetup() {
        guard !isDownloading, !isLoadingModel else { return }
        let target = resolveModel(id: selectedModelID) ?? recommendedStarterModel
        guard let target else {
            shouldPresentSettings = true
            return
        }
        selectedModelID = target.id
        errorMessage = nil
        if isValidModelOnDisk(target) {
            loadModel()
        } else {
            downloadModel(target)
        }
    }

    #if DEBUG
    func applyLiveRecorderPreviewState(startSystemLiveActivity: Bool = true) {
        let start = Date().addingTimeInterval(-7)
        isModelLoaded = true
        isLoadingModel = false
        selectedModelID = "tinyasr-en"
        isRecording = true
        status = .recording
        recordingStartedAt = start
        elapsedSeconds = 7
        stableTranscript = "Okay, quick note for Thursday: move the design review to ten, "
        unstableTranscript = "and ask"
        lastTranscript = stableTranscript + unstableTranscript
        audioLevel = 0.085
        errorMessage = nil
        warningMessage = nil
        if startSystemLiveActivity {
            _ = startLiveActivity(startedAt: start)
            pushLiveActivityLifecycleUpdate()
        }
    }

    func applyMainIdlePreviewState() {
        isModelLoaded = true
        isLoadingModel = false
        selectedModelID = "tinyasr-en"
        isRecording = false
        status = .ready
        recordingStartedAt = Date()
        elapsedSeconds = 0
        stableTranscript = ""
        unstableTranscript = ""
        let sample = "Testing Whispy on iPhone. Everything stays on-device and finishes in a heartbeat."
        lastTranscript = sample
        if transcriptLog.isEmpty {
            transcriptLog = [
                TranscriptLogEntry(text: sample, createdAt: Date()),
                TranscriptLogEntry(
                    text: "Move the design review to Thursday at ten and send the updated slides.",
                    createdAt: Date().addingTimeInterval(-1800)
                ),
            ]
        }
        audioLevel = 0
        errorMessage = nil
        warningMessage = nil
    }
    #endif

    // MARK: - Settings Persistence

    private func restoreUserPreferences() {
        let defaults = UserDefaults.standard
        if let rawTone = defaults.string(forKey: "tone") {
            tone = Tone(storedRawValue: rawTone)
        }
        if defaults.object(forKey: "whisperMode") != nil {
            whisperMode = defaults.bool(forKey: "whisperMode")
        }
        if defaults.object(forKey: "smartFormattingEnabled") != nil {
            smartFormattingEnabled = defaults.bool(forKey: "smartFormattingEnabled")
        }
    }

    private func persistSettings() {
        guard let app else { return }

        let applyCleanup = tone != .raw
        var settings = whispy_settings_s()
        settings.tone = tone.cValue
        settings.remove_filler_words = applyCleanup
        settings.auto_punctuate = applyCleanup
        settings.use_llm_formatting = false
        settings.custom_prompt = nil
        settings.whisper_mode = whisperMode

        _ = whispy_settings_write(app, &settings)
    }

    // MARK: - Models (English-First & Low-RAM Mobile Defaults)

    private func refreshAvailableModels() {
        availableModels = Self.loadAvailableModels(app)
        if let selected = resolveModel(id: selectedModelID) {
            selectedModelID = selected.id
            return
        }
        if let preferred = preferredMobileDefaultModel(from: availableModels) {
            selectedModelID = preferred.id
        } else if let first = availableModels.first {
            selectedModelID = first.id
        }
    }

    /// Prefers TinyASR (lowest RAM + built-in streaming/EOU) when registered by
    /// the Zig core, otherwise picks compact English Whisper models suitable for iOS.
    private func preferredMobileDefaultModel(from models: [SpeechModelDescriptor]) -> SpeechModelDescriptor? {
        let preferredOrder = [
            "tinyasr-en",
            "whisper-base.en",
            "whisper-tiny.en",
            "whisper-base",
            "whisper-tiny",
            "whisper-small.en",
            "whisper-small",
        ]
        for id in preferredOrder {
            if let match = models.first(where: { $0.id == id && $0.availableOnThisDevice }) {
                return match
            }
        }
        return models.first(where: \.availableOnThisDevice) ?? models.first
    }

    private static func loadAvailableModels(_ app: whispy_app_t?) -> [SpeechModelDescriptor] {
        let count = Int(whispy_model_count(app))
        guard count > 0 else { return [] }

        var models: [SpeechModelDescriptor] = []
        models.reserveCapacity(count)

        for index in 0..<count {
            var descriptor = whispy_model_descriptor_s()
            guard whispy_model_descriptor_at(app, index, &descriptor) else { continue }
            guard let model = SpeechModelDescriptor(rawDescriptor: descriptor) else { continue }
            models.append(model)
        }
        return models
    }

    func resolveModel(id: String) -> SpeechModelDescriptor? {
        availableModels.first { $0.id == id }
    }

    var recommendedStarterModel: SpeechModelDescriptor? {
        preferredMobileDefaultModel(from: availableModels)
    }

    func downloadRecommendedModel() {
        guard let model = recommendedStarterModel else { return }
        selectedModelID = model.id
        downloadModel(model)
    }

    private func loadDefaultModel() {
        if let key = UserDefaults.standard.string(forKey: "defaultModel") {
            let resolvedID = resolveLegacyStoredModelID(key)
            if let model = resolveModel(id: resolvedID), modelExists(model) {
                selectedModelID = model.id
                loadModel()
                return
            }
        }
        // Auto-load any already-downloaded low-RAM English model on first launch.
        if let installed = availableModels.first(where: { modelExists($0) }) {
            selectedModelID = installed.id
            loadModel()
        }
    }

    func isValidModelOnDisk(_ model: SpeechModelDescriptor) -> Bool {
        ModelDownloadHelper.isValidModelOnDisk(
            localFilename: model.localFilename,
            isTinyASR: model.runtime == .tinyasr,
            in: modelsDirectory
        )
    }

    func modelExists(_ model: SpeechModelDescriptor) -> Bool {
        guard isValidModelOnDisk(model) else { return false }
        guard let app else { return true }
        return model.id.withCString { whispy_model_exists_id(app, $0) }
    }

    func loadModel() {
        guard app != nil || modelLoadExecutorOverride != nil else { return }
        if isRecording {
            cancelRecording()
        }
        if isStoppingRecording {
            postStopCallbacks.append { [weak self] in
                self?.loadModel()
            }
            return
        }
        let requestedID = selectedModelID
        let resolvedModel = resolveModel(id: requestedID)
        if modelLoadExecutorOverride == nil {
            guard let model = resolvedModel else { return }
            guard isValidModelOnDisk(model) else {
                if !modelLoadSerializer.isLoading {
                    isLoadingModel = false
                    isModelLoaded = false
                    errorMessage = "\(model.cleanDisplayName) is incomplete or invalid on disk. Tap Retry Download to reinstall."
                    status = .error
                    publishSharedState(notifyTranscript: false)
                }
                return
            }
        }

        // Strictly serialize whispy_model_load_id calls so two loads never race
        // App.unloadModel()/transcriber in src/App.zig. Any concurrent request is
        // coalesced into modelLoadSerializer.pendingModelID and runs immediately after.
        guard modelLoadSerializer.beginLoad(modelID: requestedID) else {
            return
        }

        let modelIDToLoad = requestedID
        let displayName = resolvedModel?.cleanDisplayName ?? requestedID
        let appHandle = app
        let customExecutor = modelLoadExecutorOverride

        errorMessage = nil
        isLoadingModel = true
        status = .transcribing
        publishSharedState(notifyTranscript: false)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let success: Bool
            if let customExecutor {
                success = customExecutor(modelIDToLoad)
            } else if let appHandle {
                success = modelIDToLoad.withCString { whispy_model_load_id(appHandle, $0) }
            } else {
                success = false
            }
            DispatchQueue.main.async {
                guard let self else { return }
                let nextPendingID = self.modelLoadSerializer.finishLoad()
                if let nextPendingID {
                    self.isLoadingModel = false
                    self.selectedModelID = nextPendingID
                    self.loadModel()
                    return
                }
                self.isLoadingModel = false
                if success {
                    self.isModelLoaded = true
                    self.status = .idle
                    self.errorMessage = nil
                    UserDefaults.standard.set(modelIDToLoad, forKey: "defaultModel")
                } else {
                    self.errorMessage = "Failed to load \(displayName). Try downloading the model again."
                    self.isModelLoaded = false
                    self.status = .error
                }
                let shouldStartRecording = self.pendingModelLoadGate.completeModelLoad(succeeded: success)
                self.publishSharedState(notifyTranscript: false)
                if shouldStartRecording {
                    _ = self.startRecording(
                        triggeredByKeyboard: self.launchedFromKeyboard,
                        triggeredByIntent: self.triggeredByActionIntent
                    )
                }
            }
        }
    }

    func unloadModel() {
        guard let app else { return }
        pendingModelLoadGate.clear()
        if isRecording {
            cancelRecording()
        }
        if isStoppingRecording {
            postStopCallbacks.append { [weak self] in
                self?.unloadModel()
            }
            return
        }
        whispy_model_unload(app)
        isModelLoaded = false
        publishSharedState(notifyTranscript: false)
    }

    func deleteModel(_ model: SpeechModelDescriptor) {
        if selectedModelID == model.id && (isModelLoaded || isRecording || isStoppingRecording) {
            if isRecording {
                cancelRecording()
            }
            if isStoppingRecording {
                postStopCallbacks.append { [weak self] in
                    self?.deleteModel(model)
                }
                return
            }
            unloadModel()
        }
        let filenames = ModelDownloadHelper.ownedFilenames(
            localFilename: model.localFilename,
            isTinyASR: model.runtime == .tinyasr
        )
        for filename in filenames {
            let path = modelsDirectory.appendingPathComponent(filename)
            try? FileManager.default.removeItem(at: path)
        }
        objectWillChange.send()
        publishSharedState(notifyTranscript: false)
    }

    func downloadModel(_ model: SpeechModelDescriptor) {
        guard !isDownloading else { return }
        guard let url = model.downloadURL else {
            errorMessage = "No download URL available for \(model.cleanDisplayName)."
            status = .error
            publishSharedState(notifyTranscript: false)
            return
        }

        errorMessage = nil
        if status == .error {
            status = .idle
        }
        isDownloading = true
        downloadingModelID = model.id
        downloadProgress = 0
        publishSharedState(notifyTranscript: false)

        let destinationDir = modelsDirectory
        let items = ModelDownloadHelper.downloadItems(
            primaryURL: url,
            localFilename: model.localFilename,
            sizeBytes: model.sizeBytes,
            isTinyASR: model.runtime == .tinyasr
        )

        beginDownloadBackgroundTask()

        let task = Task { [weak self] in
            do {
                try await ModelDownloadHelper.downloadItems(
                    items,
                    to: destinationDir,
                    onProgress: { [weak self] progress in
                        DispatchQueue.main.async {
                            guard let self, self.isDownloading else { return }
                            self.downloadProgress = progress
                        }
                    },
                    onOptionalWarning: { warning in
                        NSLog("[Whispy] %@", warning)
                    }
                )
                await MainActor.run {
                    guard let self else { return }
                    self.setActiveDownloadTask(nil)
                    self.isDownloading = false
                    self.downloadingModelID = nil
                    self.downloadProgress = 1.0
                    self.endDownloadBackgroundTask()
                    self.selectedModelID = model.id
                    self.errorMessage = nil
                    self.loadModel()
                }
            } catch {
                await MainActor.run {
                    guard let self else { return }
                    self.setActiveDownloadTask(nil)
                    self.isDownloading = false
                    self.downloadingModelID = nil
                    self.endDownloadBackgroundTask()

                    if ModelDownloadHelper.isCancellationError(error) {
                        self.downloadProgress = 0
                        if self.status == .error {
                            self.status = .idle
                        }
                    } else {
                        self.downloadProgress = 0
                        self.errorMessage = "Download failed: \(error.localizedDescription)"
                        self.status = .error
                    }
                    self.publishSharedState(notifyTranscript: false)
                }
            }
        }
        setActiveDownloadTask(task)
    }

    func cancelDownload() {
        cancelActiveDownloadTask()
        isDownloading = false
        downloadingModelID = nil
        downloadProgress = 0
        endDownloadBackgroundTask()
        publishSharedState(notifyTranscript: false)
    }

    private func setActiveDownloadTask(_ task: Task<Void, Never>?) {
        downloadTaskLock.lock()
        activeDownloadTask = task
        downloadTaskLock.unlock()
    }

    private func cancelActiveDownloadTask() {
        downloadTaskLock.lock()
        let task = activeDownloadTask
        activeDownloadTask = nil
        downloadTaskLock.unlock()
        task?.cancel()
    }

    private func beginDownloadBackgroundTask() {
        endDownloadBackgroundTask()
        let taskGuard = DownloadBackgroundTaskGuard()
        downloadTaskLock.lock()
        downloadBackgroundTaskGuard = taskGuard
        downloadTaskLock.unlock()

        // UIKit requires endBackgroundTask(_:) to be called SYNCHRONOUSLY before
        // the expiration handler returns; deferring asynchronously causes watchdog 0x8badf00d.
        let taskID = UIApplication.shared.beginBackgroundTask(withName: "WhispyModelDownload") { [weak self] in
            taskGuard.endSynchronously()
            self?.cancelActiveDownloadTask()
        }
        taskGuard.store(taskID)
    }

    private func endDownloadBackgroundTask() {
        downloadTaskLock.lock()
        let taskGuard = downloadBackgroundTaskGuard
        downloadBackgroundTaskGuard = nil
        downloadTaskLock.unlock()
        taskGuard?.endSynchronously()
    }

    // MARK: - Transcript Log & Clipboard

    func copyToClipboard(_ text: String? = nil) {
        UIPasteboard.general.string = text ?? latestTranscriptText
    }

    func clearTranscript() {
        cancelActiveSmartFormatting()
        lastRawStreamingTranscript = ""
        if let app {
            _ = whispy_log_clear(app)
        }
        stableTranscript = ""
        unstableTranscript = ""
        lastTranscript = ""
        transcriptLog.removeAll()
        status = .idle
        publishSharedState(notifyTranscript: false)
    }

    private func appendTranscriptLogEntry(_ transcript: String, persistToStore: Bool) {
        let normalized = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }

        if persistToStore, let app {
            normalized.withCString { ptr in
                let value = whispy_string_s(ptr: ptr, len: normalized.utf8.count)
                _ = whispy_log_transcript(app, value)
            }
        }

        transcriptLog.insert(TranscriptLogEntry(text: normalized, createdAt: Date()), at: 0)
        if transcriptLog.count > transcriptLogLimit {
            transcriptLog.removeLast(transcriptLog.count - transcriptLogLimit)
        }
    }

    private func loadTranscriptLogFromStore() {
        guard let app else { return }

        let jsonString = whispy_log_recent_json(app, transcriptLogLimit)
        defer { whispy_string_free(jsonString) }

        guard let ptr = jsonString.ptr, jsonString.len > 0 else {
            transcriptLog = []
            return
        }

        let data = Data(bytes: ptr, count: jsonString.len)
        guard let entries = try? JSONDecoder().decode([TranscriptLogStoreEntry].self, from: data) else {
            transcriptLog = []
            return
        }

        transcriptLog = entries.map { entry in
            TranscriptLogEntry(
                text: entry.formattedText ?? entry.text,
                createdAt: Date(timeIntervalSince1970: Double(entry.createdAtUnixMs) / 1000.0)
            )
        }
    }

    // MARK: - C String Helpers

    private static func copyWhispyString(_ value: whispy_string_s) -> String {
        guard let ptr = value.ptr, value.len > 0 else { return "" }
        return String(decoding: UnsafeRawBufferPointer(start: ptr, count: value.len), as: UTF8.self)
    }

    private static func copyOptionalWhispyString(_ value: whispy_string_s) -> String? {
        guard let ptr = value.ptr, value.len > 0 else { return nil }
        return String(decoding: UnsafeRawBufferPointer(start: ptr, count: value.len), as: UTF8.self)
    }

    private static func mapTranscriptPhase(_ phase: whispy_transcript_phase_e) -> TranscriptPhase {
        switch phase {
        case WHISPY_TRANSCRIPT_CLEANING: return .cleaning
        case WHISPY_TRANSCRIPT_FINAL: return .final
        default: return .recognizing
        }
    }
}

// MARK: - Models & Supporting Types

/// Tracks whether a keyboard-triggered recording arrived while the default
/// speech model was still loading asynchronously on cold start.
struct PendingModelLoadRecordingGate: Equatable {
    private(set) var hasPendingKeyboardStart: Bool = false

    mutating func enqueueKeyboardStart() {
        hasPendingKeyboardStart = true
    }

    mutating func clear() {
        hasPendingKeyboardStart = false
    }

    mutating func completeModelLoad(succeeded: Bool) -> Bool {
        let shouldStart = succeeded && hasPendingKeyboardStart
        hasPendingKeyboardStart = false
        return shouldStart
    }
}

/// Strictly serializes `whispy_model_load_id` invocations so concurrent calls
/// coalesce into at most one pending model ID instead of racing native state.
struct ModelLoadSerializer: Equatable {
    private(set) var activeModelID: String?
    private(set) var pendingModelID: String?

    var isLoading: Bool {
        activeModelID != nil
    }

    mutating func beginLoad(modelID: String) -> Bool {
        if let activeModelID {
            pendingModelID = (modelID == activeModelID) ? nil : modelID
            return false
        }
        activeModelID = modelID
        pendingModelID = nil
        return true
    }

    mutating func finishLoad() -> String? {
        activeModelID = nil
        let next = pendingModelID
        pendingModelID = nil
        return next
    }

    mutating func reset() {
        activeModelID = nil
        pendingModelID = nil
    }
}

/// Ensures a `UIBackgroundTaskIdentifier` is ended synchronously at most once,
/// preventing both watchdog `0x8badf00d` timeouts and double-end races.
final class DownloadBackgroundTaskGuard {
    private let lock = NSLock()
    private var taskID: UIBackgroundTaskIdentifier = .invalid
    private var hasEnded: Bool = false

    func store(
        _ id: UIBackgroundTaskIdentifier,
        endHandler: (UIBackgroundTaskIdentifier) -> Void = { UIApplication.shared.endBackgroundTask($0) }
    ) {
        lock.lock()
        if hasEnded {
            lock.unlock()
            if id != .invalid {
                endHandler(id)
            }
            return
        }
        taskID = id
        lock.unlock()
    }

    @discardableResult
    func endSynchronously(
        using endHandler: (UIBackgroundTaskIdentifier) -> Void = { UIApplication.shared.endBackgroundTask($0) }
    ) -> Bool {
        lock.lock()
        guard !hasEnded else {
            lock.unlock()
            return false
        }
        hasEnded = true
        let idToEnd = taskID
        taskID = .invalid
        lock.unlock()

        guard idToEnd != .invalid else { return false }
        endHandler(idToEnd)
        return true
    }
}

struct TranscriptLogEntry: Identifiable {
    let id = UUID()
    let text: String
    let createdAt: Date
}

private struct TranscriptLogStoreEntry: Decodable {
    let createdAtUnixMs: Int64
    let text: String
    let formattedText: String?

    enum CodingKeys: String, CodingKey {
        case createdAtUnixMs = "created_at_unix_ms"
        case text
        case formattedText = "formatted_text"
    }
}

private let defaultMobileSpeechModelID = "tinyasr-en"

func resolveLegacyStoredModelID(_ storedValue: String) -> String {
    switch storedValue {
    case "tiny": return "whisper-tiny"
    case "base": return "whisper-base"
    case "small": return "whisper-small"
    case "medium": return "whisper-medium"
    case "large": return "whisper-large-v3"
    case "large_turbo": return "whisper-large-v3-turbo"
    default: return storedValue
    }
}

struct SpeechModelDescriptor: Identifiable, Equatable {
    let id: String
    let displayName: String
    let family: String
    let runtime: ModelRuntime
    let localFilename: String
    let downloadURL: URL?
    let sizeBytes: UInt64
    let capabilities: UInt64
    let availableOnThisDevice: Bool

    init?(rawDescriptor: whispy_model_descriptor_s) {
        guard let idPtr = rawDescriptor.id,
              let displayNamePtr = rawDescriptor.display_name,
              let familyPtr = rawDescriptor.family,
              let localFilenamePtr = rawDescriptor.local_filename else {
            return nil
        }

        id = String(cString: idPtr)
        displayName = String(cString: displayNamePtr)
        family = String(cString: familyPtr)
        runtime = ModelRuntime(cValue: rawDescriptor.runtime, family: family, id: id)
        localFilename = String(cString: localFilenamePtr)
        if let downloadURLPtr = rawDescriptor.download_url {
            downloadURL = URL(string: String(cString: downloadURLPtr))
        } else {
            downloadURL = nil
        }
        sizeBytes = rawDescriptor.size_bytes
        capabilities = rawDescriptor.capabilities
        availableOnThisDevice = rawDescriptor.available_on_this_device
    }

    var isEnglishOnly: Bool {
        id.hasSuffix(".en") || id.hasSuffix("-en")
    }

    var isMobileRecommended: Bool {
        runtime == .tinyasr || id == "whisper-tiny.en" || id == "whisper-base.en"
    }

    var cleanDisplayName: String {
        displayName
            .components(separatedBy: " (")
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? displayName
    }

    var shortLabel: String {
        if runtime == .tinyasr { return "TinyASR" }
        return cleanDisplayName
            .replacingOccurrences(of: "Whisper ", with: "")
    }

    var subtitleText: String {
        if runtime == .tinyasr {
            return "\(formattedSize) · Fast streaming"
        }
        let descriptor: String
        switch id {
        case "whisper-tiny.en": descriptor = "English · Fast"
        case "whisper-base.en": descriptor = "English · Balanced"
        case "whisper-small.en": descriptor = "English · High accuracy"
        case "whisper-medium.en": descriptor = "English · Studio accuracy"
        case "whisper-tiny": descriptor = "Multilingual · Fast"
        case "whisper-base": descriptor = "Multilingual · Balanced"
        case "whisper-small": descriptor = "Multilingual · High accuracy"
        case "whisper-medium": descriptor = "Multilingual · Studio accuracy"
        case "whisper-large-v3-turbo": descriptor = "Multilingual · Fast & accurate"
        case "whisper-large-v3": descriptor = "Multilingual · Highest accuracy"
        default: descriptor = isEnglishOnly ? "English" : "Multilingual"
        }
        return "\(formattedSize) · \(descriptor)"
    }

    var detailsText: String {
        subtitleText
    }

    var formattedSize: String {
        let gigabyte = 1_000_000_000.0
        let megabyte = 1_000_000.0
        let size = Double(sizeBytes)
        if size >= gigabyte {
            return String(format: "%.1f GB", size / gigabyte)
        }
        return String(format: "%.0f MB", size / megabyte)
    }

    var specLineText: String {
        if runtime == .tinyasr {
            return "\(formattedSize) · OFFLINE · STREAMING"
        }
        let lang = isEnglishOnly ? "ENGLISH" : "MULTILINGUAL"
        return "\(formattedSize) · OFFLINE · \(lang)"
    }

    var speedPips: Int {
        switch id {
        case "tinyasr-en", "whisper-tiny.en", "whisper-tiny": return 5
        case "whisper-base.en", "whisper-base": return 4
        case "whisper-small.en", "whisper-small", "whisper-large-v3-turbo": return 3
        case "whisper-medium.en", "whisper-medium": return 2
        default: return 1
        }
    }

    var accuracyPips: Int {
        switch id {
        case "whisper-large-v3": return 5
        case "whisper-large-v3-turbo", "whisper-medium.en", "whisper-medium": return 5
        case "whisper-small.en", "whisper-small": return 4
        case "tinyasr-en", "whisper-base.en", "whisper-base": return 4
        default: return 3
        }
    }

    var memoryPips: Int {
        switch id {
        case "tinyasr-en", "whisper-tiny.en", "whisper-tiny": return 5
        case "whisper-base.en", "whisper-base": return 4
        case "whisper-small.en", "whisper-small": return 3
        case "whisper-large-v3-turbo", "whisper-medium.en", "whisper-medium": return 2
        default: return 1
        }
    }
}

enum LiveActivityUpdateTrigger: Equatable {
    case transcript
    case audioLevel
    case lifecycle
}

enum LiveActivityUpdateResult: Equatable {
    case pushed(WhispyActivityAttributes.ContentState)
    case deduplicated
    case throttled(retryAfter: TimeInterval)
    case ignored
}

/// Manages the iOS Lock Screen & Dynamic Island Live Activity lifecycle using 100% public `ActivityKit`.
/// All asynchronous `update`/`end` operations are strictly serialized on a FIFO task chain so
/// updates can never reorder behind an `end` call.
///
/// Transcript updates are strictly decoupled from idle audio-level ticks:
/// - Transcript text changes push immediately (with a `0.40 s` throttle against prior transcript pushes only).
/// - Audio-level-only updates are suppressed briefly while words are actively streaming (`< 0.45 s` since last word push)
///   and otherwise push when `abs(delta) >= 0.015` (normal speech PCM RMS scale) and `>= 0.50 s` elapsed.
/// - While `isRecording == true`, a gentle `0.85 s` heartbeat advances `wavePhase` even during quiet pauses
///   so the Breath wave never looks frozen.
/// - Semantic duplicates are deduplicated so identical states are never pushed outside the recording heartbeat.
/// - Every pushed state monotonically advances `wavePhase` so the Breath wave progresses smoothly.
final class LiveActivityController {
    static let transcriptThrottleInterval: TimeInterval = 0.40
    static let audioThrottleInterval: TimeInterval = 0.50
    static let audioSuppressAfterTranscriptInterval: TimeInterval = 0.45
    static let audioLevelDeltaThreshold: Float = 0.015
    static let recordingHeartbeatInterval: TimeInterval = 0.85
    static let wavePhaseIncrement: Double = 0.85
    static let finalizedDisplaySeconds: TimeInterval = 4.0

    private struct SemanticState: Equatable {
        let committedTail: String
        let partialTail: String
        let hasLeadingTrim: Bool
        let wordCount: Int
        let isRecording: Bool
        let isFinalizing: Bool
        let finalElapsedSeconds: Int?
        let quantizedAudioLevel: Int

        init(_ state: WhispyActivityAttributes.ContentState) {
            committedTail = state.committedTail
            partialTail = state.partialTail
            hasLeadingTrim = state.hasLeadingTrim
            wordCount = state.wordCount
            isRecording = state.isRecording
            isFinalizing = state.isFinalizing
            finalElapsedSeconds = state.finalElapsedSeconds
            quantizedAudioLevel = Int((state.audioLevel * 100.0).rounded())
        }
    }

    #if canImport(ActivityKit)
    @available(iOS 16.1, *)
    private var currentActivity: Activity<WhispyActivityAttributes>?
    private var pendingTask: Task<Void, Never>?

    private func enqueue(_ operation: @escaping @Sendable () async -> Void) {
        let previous = pendingTask
        pendingTask = Task {
            await previous?.value
            await operation()
        }
    }
    #endif

    private var lastPushedSemantic: SemanticState?
    private var lastPushedTextPair: (String, String)?
    private var lastPushedAudioLevel: Float = 0
    private var lastTranscriptPushTime: TimeInterval?
    private var lastAudioPushTime: TimeInterval?
    private var currentWavePhase: Double = 0

    /// Optional test seams for deterministic unit tests without ActivityKit system entitlements.
    var pushSink: ((WhispyActivityAttributes.ContentState) -> Void)?
    var endSink: ((WhispyActivityAttributes.ContentState, TimeInterval?) -> Void)?

    private var hasActiveTarget: Bool {
        if pushSink != nil || endSink != nil {
            return true
        }
        #if canImport(ActivityKit)
        if #available(iOS 16.1, *) {
            return currentActivity != nil
        }
        #endif
        return false
    }

    func resetSchedulingState(
        initialState: WhispyActivityAttributes.ContentState? = nil,
        now: TimeInterval? = nil
    ) {
        currentWavePhase = initialState?.wavePhase ?? 0
        lastTranscriptPushTime = nil
        lastAudioPushTime = now
        if let initialState {
            lastPushedSemantic = SemanticState(initialState)
            lastPushedTextPair = (initialState.committedTail, initialState.partialTail)
            lastPushedAudioLevel = initialState.audioLevel
        } else {
            lastPushedSemantic = nil
            lastPushedTextPair = nil
            lastPushedAudioLevel = 0
        }
    }

    @discardableResult
    func start(modelShortName: String, languageCode: String, startedAt: Date) -> Bool {
        #if canImport(ActivityKit)
        guard #available(iOS 16.1, *) else { return false }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return false }

        if let existing = currentActivity {
            let endedState = WhispyActivityAttributes.ContentState(isRecording: false)
            enqueue {
                await existing.end(ActivityContent(state: endedState, staleDate: nil), dismissalPolicy: .immediate)
            }
            currentActivity = nil
        }

        let attributes = WhispyActivityAttributes(
            modelShortName: modelShortName,
            languageCode: languageCode,
            startedAt: startedAt
        )
        let initialState = WhispyActivityAttributes.ContentState(
            committedTail: "",
            partialTail: "",
            hasLeadingTrim: false,
            wordCount: 0,
            isRecording: true,
            isFinalizing: false,
            audioLevel: 0,
            wavePhase: 0,
            finalElapsedSeconds: nil
        )

        do {
            let content = ActivityContent(state: initialState, staleDate: nil)
            currentActivity = try Activity.request(
                attributes: attributes,
                content: content,
                pushType: nil
            )
            if currentActivity != nil {
                resetSchedulingState(initialState: initialState, now: CFAbsoluteTimeGetCurrent())
                return true
            }
            return false
        } catch {
            currentActivity = nil
            return false
        }
        #else
        return false
        #endif
    }

    @discardableResult
    func update(
        stableText: String,
        unstableText: String,
        isRecording: Bool,
        isFinalizing: Bool,
        audioLevel: Float,
        finalElapsedSeconds: Int? = nil,
        trigger: LiveActivityUpdateTrigger = .lifecycle,
        now: TimeInterval = CFAbsoluteTimeGetCurrent()
    ) -> LiveActivityUpdateResult {
        guard hasActiveTarget else { return .ignored }

        let candidate = WhispyActivityAttributes.ContentState.from(
            stableText: stableText,
            unstableText: unstableText,
            isRecording: isRecording,
            isFinalizing: isFinalizing,
            audioLevel: audioLevel,
            wavePhase: currentWavePhase,
            finalElapsedSeconds: finalElapsedSeconds
        )
        let lastPushTime: TimeInterval? = switch (lastTranscriptPushTime, lastAudioPushTime) {
        case let (t?, a?): max(t, a)
        case let (t?, nil): t
        case let (nil, a?): a
        case (nil, nil): nil
        }

        let isRecordingHeartbeatDue: Bool = {
            guard trigger == .audioLevel,
                  isRecording,
                  let lastPushTime else {
                return false
            }
            return (now - lastPushTime) >= (Self.recordingHeartbeatInterval - 1e-6)
        }()

        let candidateSemantic = SemanticState(candidate)
        if candidateSemantic == lastPushedSemantic && !isRecordingHeartbeatDue {
            return .deduplicated
        }

        let textPair = (candidate.committedTail, candidate.partialTail)
        let textChanged = lastPushedTextPair.map { $0 != textPair } ?? true

        switch trigger {
        case .transcript:
            guard textChanged else { return .deduplicated }
            if let lastTranscriptPushTime {
                let elapsed = now - lastTranscriptPushTime
                if elapsed < Self.transcriptThrottleInterval {
                    return .throttled(retryAfter: Self.transcriptThrottleInterval - elapsed)
                }
            }

        case .audioLevel:
            guard isRecording else { return .ignored }
            if let lastTranscriptPushTime,
               now - lastTranscriptPushTime < Self.audioSuppressAfterTranscriptInterval {
                return .ignored
            }
            if !isRecordingHeartbeatDue {
                let delta = abs(audioLevel - lastPushedAudioLevel)
                guard delta >= Self.audioLevelDeltaThreshold else { return .ignored }
                if let lastAudioPushTime {
                    let elapsed = now - lastAudioPushTime
                    if elapsed < Self.audioThrottleInterval {
                        return .throttled(retryAfter: Self.audioThrottleInterval - elapsed)
                    }
                }
            }

        case .lifecycle:
            break
        }

        currentWavePhase += Self.wavePhaseIncrement
        var stateToPush = candidate
        stateToPush.wavePhase = currentWavePhase

        lastPushedSemantic = candidateSemantic
        lastPushedTextPair = textPair
        lastPushedAudioLevel = audioLevel
        if textChanged || trigger == .transcript {
            lastTranscriptPushTime = now
        } else {
            lastAudioPushTime = now
        }

        if let pushSink {
            pushSink(stateToPush)
        }

        #if canImport(ActivityKit)
        if #available(iOS 16.1, *), let activity = currentActivity {
            enqueue {
                await activity.update(ActivityContent(state: stateToPush, staleDate: nil))
            }
        }
        #endif

        return .pushed(stateToPush)
    }

    func end(
        stableText: String,
        unstableText: String,
        finalElapsedSeconds: Int? = nil,
        immediately: Bool
    ) {
        guard hasActiveTarget else { return }

        currentWavePhase += Self.wavePhaseIncrement
        let finalState = WhispyActivityAttributes.ContentState.from(
            stableText: stableText,
            unstableText: unstableText,
            isRecording: false,
            isFinalizing: false,
            audioLevel: 0,
            wavePhase: currentWavePhase,
            finalElapsedSeconds: finalElapsedSeconds
        )

        let dismissalDelay: TimeInterval? = immediately ? nil : Self.finalizedDisplaySeconds
        if let endSink {
            endSink(finalState, dismissalDelay)
        }

        #if canImport(ActivityKit)
        if #available(iOS 16.1, *), let activity = currentActivity {
            currentActivity = nil
            let policy: ActivityUIDismissalPolicy = immediately
                ? .immediate
                : .after(Date().addingTimeInterval(Self.finalizedDisplaySeconds))
            enqueue {
                await activity.end(ActivityContent(state: finalState, staleDate: nil), dismissalPolicy: policy)
            }
        }
        #endif

        resetSchedulingState()
    }
}

enum ModelRuntime: String {
    case whisperCpp = "whisper.cpp"
    case coreml = "Core ML"
    case onnx = "ONNX"
    case server = "Server"
    case tinyasr = "TinyASR"

    init(cValue: whispy_model_runtime_e, family: String = "", id: String = "") {
        if family.lowercased().contains("tinyasr") || id.lowercased().hasPrefix("tinyasr") || cValue.rawValue == 4 {
            self = .tinyasr
            return
        }
        switch cValue {
        case WHISPY_MODEL_RUNTIME_COREML: self = .coreml
        case WHISPY_MODEL_RUNTIME_ONNX: self = .onnx
        case WHISPY_MODEL_RUNTIME_SERVER: self = .server
        default: self = .whisperCpp
        }
    }
}

enum Status: Int {
    case idle = 0
    case recording = 1
    case transcribing = 2
    case formatting = 3
    case ready = 4
    case error = 5

    init(cValue: whispy_status_e) {
        self = Status(rawValue: Int(cValue.rawValue)) ?? .idle
    }
}

enum Tone: String, CaseIterable, Identifiable {
    case standard = "Standard"
    case raw = "Raw"

    var id: String { rawValue }

    init(storedRawValue: String) {
        switch storedRawValue {
        case Self.raw.rawValue:
            self = .raw
        default:
            // Maps "Standard", "Clean", and legacy "Code" cleanly to Clean on iOS.
            self = .standard
        }
    }

    var displayName: String {
        switch self {
        case .standard: return "Clean"
        case .raw: return "Raw"
        }
    }

    var cValue: whispy_tone_e {
        WHISPY_TONE_NEUTRAL
    }

    var postprocessMode: whispy_postprocess_mode_e {
        switch self {
        case .standard: return WHISPY_POSTPROCESS_CONSERVATIVE
        case .raw: return WHISPY_POSTPROCESS_LITERAL
        }
    }

    var icon: String {
        switch self {
        case .standard: return "wand.and.sparkles"
        case .raw: return "text.quote"
        }
    }

    var description: String {
        switch self {
        case .standard: return "Removes filler words & cleans punctuation"
        case .raw: return "Exact verbatim transcript, no edits"
        }
    }
}
