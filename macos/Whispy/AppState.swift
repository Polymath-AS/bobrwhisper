import AppKit
import ApplicationServices
import Foundation
import Combine
import WhispyKit

class AppState: ObservableObject {
    struct InputDevice: Identifiable, Hashable {
        let id: String
        let name: String
        let kind: String
    }

    static let useLLMFormattingKey = "useLLMFormatting"
    static let dictationModeKey = "dictationMode"
    static let whisperModeKey = "whisperMode"
    static let cleanupModelIDKey = "cleanupModelID"
    static let smartAppStyleKey = "smartAppStyle"
    static let recordingAudioBehaviorKey = "recordingAudioBehavior"
    static let soundCuesEnabledKey = "soundCuesEnabled"

    @Published private(set) var status: Status = .idle
    @Published private(set) var isRecording: Bool = false
    @Published private(set) var isRecordingLocked: Bool = false
    /// Committed transcript prefix that will not be revised.
    @Published private(set) var stableTranscript: String = ""
    /// Live hypothesis suffix still being decoded or cleaned.
    @Published private(set) var unstableTranscript: String = ""
    @Published private(set) var lastTranscript: String = ""
    @Published private(set) var lastTargetAppName: String?
    /// True only when the most recent finalized commit used single-shot `.finalPaste`
    /// (so `⌘Z to undo` is accurate).
    @Published private(set) var lastCommitUsedFinalPaste: Bool = false
    @Published private(set) var lastCommitStrategy: FocusedFieldSession.Strategy = .overlayOnly
    /// Effective dictation mode for the active recording session (reflects Smart app style).
    @Published private(set) var activeRecordingMode: DictationMode?
    @Published private(set) var recordingElapsedSeconds: Int = 0
    @Published private(set) var errorMessage: String?
    /// Non-fatal advisory text (stuck mic, Bluetooth mic, etc.). Cleared
    /// automatically a few seconds after it is set so the UI doesn't have to
    /// own dismissal logic. Lives separately from `errorMessage` so it does
    /// not flip status to `.error`.
    @Published private(set) var warningMessage: String?
    private var warningClearWorkItem: DispatchWorkItem?
    @Published private(set) var isDownloading: Bool = false
    @Published private(set) var downloadingModelID: String?
    @Published var downloadProgress: Double = 0
    @Published private(set) var isDownloadingCleanupModel: Bool = false
    @Published private(set) var downloadingCleanupModelID: String?
    @Published var cleanupModelDownloadProgress: Double = 0
    @Published private(set) var installedCleanupModelIDs: Set<String> = []
    @Published private(set) var selectedCleanupModelID: String =
        UserDefaults.standard.string(forKey: AppState.cleanupModelIDKey) ?? CleanupModelDescriptor.defaultID
    @Published private(set) var transcriptLog: [TranscriptLogEntry] = []

    @Published private(set) var availableModels: [SpeechModelDescriptor] = []
    @Published var selectedModelID: String = defaultSpeechModelID
    @Published var dictationMode: DictationMode = DictationMode.fromStoredValue(
        UserDefaults.standard.string(forKey: AppState.dictationModeKey)
    ) {
        didSet {
            UserDefaults.standard.set(dictationMode.rawValue, forKey: AppState.dictationModeKey)
            persistSettings()
        }
    }
    @Published var tone: Tone = .neutral {
        didSet {
            persistSettings()
        }
    }
    @Published var whisperMode: Bool = UserDefaults.standard.bool(forKey: AppState.whisperModeKey) {
        didSet {
            UserDefaults.standard.set(whisperMode, forKey: AppState.whisperModeKey)
            persistSettings()
        }
    }
    static func initialSmartAppStyle(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: smartAppStyleKey) != nil {
            return defaults.bool(forKey: smartAppStyleKey)
        }
        return true
    }

    @Published var smartAppStyle: Bool = AppState.initialSmartAppStyle() {
        didSet {
            UserDefaults.standard.set(smartAppStyle, forKey: AppState.smartAppStyleKey)
        }
    }

    @Published var recordingAudioBehavior: RecordingAudioBehavior = RecordingAudioBehavior.fromStoredValue(
        UserDefaults.standard.string(forKey: AppState.recordingAudioBehaviorKey)
    ) {
        didSet {
            UserDefaults.standard.set(recordingAudioBehavior.rawValue, forKey: AppState.recordingAudioBehaviorKey)
        }
    }

    @Published var soundCuesEnabled: Bool = UserDefaults.standard.bool(forKey: AppState.soundCuesEnabledKey) {
        didSet {
            UserDefaults.standard.set(soundCuesEnabled, forKey: AppState.soundCuesEnabledKey)
        }
    }

    static func initialUseLLMFormatting(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: useLLMFormattingKey) != nil {
            return defaults.bool(forKey: useLLMFormattingKey)
        }
        return true
    }

    /// Enabled by default whenever at least one local cleanup GGUF is installed,
    /// unless the user has explicitly turned it off in Settings.
    @Published var useLLMFormatting: Bool = AppState.initialUseLLMFormatting() {
        didSet {
            UserDefaults.standard.set(useLLMFormatting, forKey: AppState.useLLMFormattingKey)
            persistSettings()
        }
    }
    @Published private(set) var isModelLoaded: Bool = false
    @Published private(set) var isLoadingModel: Bool = false
    @Published private(set) var audioLevel: Float = 0
    @Published private(set) var inputDevices: [InputDevice] = []
    @Published var selectedInputDeviceID: String = UserDefaults.standard.string(forKey: "inputDeviceID") ?? "" {
        didSet {
            UserDefaults.standard.set(selectedInputDeviceID, forKey: "inputDeviceID")
            applySelectedInputDevice()
        }
    }

    var overlayController: OverlayPanelController?
    var onRecordingEnded: (() -> Void)?
    let audioController = RecordingAudioController()
    let soundCuePlayer = TactileSoundCuePlayer()

    private var app: whispy_app_t?
    private var audioLevelTimer: Timer?
    private var recordingStartDate: Date?
    private var modelsDirCString: UnsafeMutablePointer<CChar>?
    private var configDomainCString: UnsafeMutablePointer<CChar>?
    private var vadModelPathCString: UnsafeMutablePointer<CChar>?
    private var llmModelPathCString: UnsafeMutablePointer<CChar>?
    private var downloadSession: URLSession?
    private var downloadTask: URLSessionDownloadTask?
    private var cleanupDownloadSession: URLSession?
    private var cleanupDownloadTask: URLSessionDownloadTask?
    private let transcriptLogLimit: Int = 200
    private var activeSessionID: UInt64 = 0
    private var latestSessionRevision: UInt64 = 0
    private var focusedFieldSession: FocusedFieldSession?

    var hasInstalledCleanupModel: Bool {
        !installedCleanupModelIDs.isEmpty
    }

    var activeCleanupModel: CleanupModelDescriptor? {
        if let selected = CleanupModelDescriptor.model(id: selectedCleanupModelID),
           cleanupModelExists(selected) {
            return selected
        }
        return CleanupModelDescriptor.preferredInstalledModel(installedIDs: installedCleanupModelIDs)
    }

    var isLLMFormattingEffective: Bool {
        useLLMFormatting && hasInstalledCleanupModel && dictationMode != .literal
    }

    var statusIcon: String {
        switch status {
        case .idle: return "waveform"
        case .recording: return "waveform.circle.fill"
        case .transcribing: return "text.bubble"
        case .formatting: return "sparkles"
        case .ready: return "checkmark.circle"
        case .error: return "exclamationmark.triangle"
        }
    }

    var statusText: String {
        if isLoadingModel {
            return "Loading model…"
        }
        switch status {
        case .idle: return "Ready"
        case .recording: return "Recording…"
        case .transcribing: return "Transcribing…"
        case .formatting: return "Formatting…"
        case .ready: return "Ready"
        case .error: return errorMessage ?? "Error"
        }
    }

    var latestTranscriptText: String {
        transcriptLog.first?.text ?? lastTranscript
    }

    var loadedSpeechModel: SpeechModelDescriptor? {
        guard isModelLoaded else { return nil }
        return resolveModel(id: selectedModelID)
    }

    init() {}

    private func refreshAvailableModels() {
        availableModels = Self.loadAvailableModels(app)
        if let selectedModel = resolveModel(id: selectedModelID) {
            selectedModelID = selectedModel.id
            return
        }
        if let defaultModel = resolveModel(id: defaultSpeechModelID) {
            selectedModelID = defaultModel.id
        } else if let firstModel = availableModels.first {
            selectedModelID = firstModel.id
        }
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

    /// Preferred starter speech model for background download during onboarding:
    /// TinyASR English first (~38 MB, instant streaming), else first downloadable model.
    var recommendedStarterModel: SpeechModelDescriptor? {
        if let tiny = availableModels.first(where: { $0.id == "tinyasr-en" && $0.downloadURL != nil }) {
            return tiny
        }
        if let tinyRuntime = availableModels.first(where: { $0.runtime == .tinyasr && $0.downloadURL != nil }) {
            return tinyRuntime
        }
        if let small = availableModels.first(where: { $0.id == "whisper-small" && $0.downloadURL != nil }) {
            return small
        }
        return availableModels.first(where: { $0.downloadURL != nil })
    }

    /// Kicks off a non-blocking background download of the recommended starter
    /// speech model if no speech model is loaded or installed yet.
    func ensureStarterModelDownloadingIfNeeded() {
        guard !isModelLoaded, !isLoadingModel, !isDownloading else { return }
        if availableModels.contains(where: { modelExists($0) }) {
            loadDefaultModel()
            return
        }
        guard let starter = recommendedStarterModel else { return }
        selectedModelID = starter.id
        downloadModel(starter)
    }

    /// Short uppercase label for the currently downloading speech model (e.g. `"TINYASR"`).
    var downloadingModelShortLabel: String {
        guard let id = downloadingModelID else { return "MODEL" }
        if id.contains("tinyasr") { return "TINYASR" }
        if let model = resolveModel(id: id) {
            return model.cleanDisplayName.uppercased()
        }
        return "MODEL"
    }

    func createApp() {
        let modelsDir = modelsDirectory.path

        // Ensure models directory exists
        try? FileManager.default.createDirectory(
            atPath: modelsDir,
            withIntermediateDirectories: true
        )
        refreshCleanupModelInstallations()

        // Build runtime config with callbacks
        var config = whispy_runtime_config_s()
        config.userdata = Unmanaged.passUnretained(self).toOpaque()
        config.on_status_change = { userdata, newStatus in
            guard let userdata = userdata else { return }
            let appState = Unmanaged<AppState>.fromOpaque(userdata).takeUnretainedValue()
            DispatchQueue.main.async {
                appState.status = Status(cValue: newStatus)
            }
        }
        config.on_transcript = nil
        config.on_transcript_update = { userdata, update in
            guard let userdata = userdata else { return }
            func copiedString(_ value: whispy_string_s) -> String {
                guard let ptr = value.ptr, value.len > 0 else { return "" }
                return String(decoding: UnsafeRawBufferPointer(start: ptr, count: value.len), as: UTF8.self)
            }
            let stable = copiedString(update.stable_text)
            let unstable = copiedString(update.unstable_text)
            let transcript = stable + unstable
            let sessionID = update.session_id
            let revision = update.revision
            let isFinal = update.phase == WHISPY_TRANSCRIPT_FINAL
            let appState = Unmanaged<AppState>.fromOpaque(userdata).takeUnretainedValue()
            DispatchQueue.main.async {
                guard sessionID == appState.activeSessionID,
                      revision > appState.latestSessionRevision else { return }
                appState.latestSessionRevision = revision
                appState.stableTranscript = isFinal ? transcript : stable
                appState.unstableTranscript = isFinal ? "" : unstable
                appState.lastTranscript = transcript
                let appliedStrategy = appState.focusedFieldSession?.apply(text: transcript, isFinal: isFinal) ?? .overlayOnly
                if isFinal {
                    appState.lastCommitStrategy = appliedStrategy
                    appState.lastCommitUsedFinalPaste = (appliedStrategy == .finalPaste)
                    appState.activeRecordingMode = nil
                    let finalTranscript = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !finalTranscript.isEmpty {
                        // Zig owns persistence of raw and final text. Swift only
                        // updates its in-memory projection.
                        appState.appendTranscriptLogEntry(finalTranscript, persistToStore: false)
                    }
                    appState.focusedFieldSession = nil
                    appState.activeSessionID = 0
                    appState.overlayController?.scheduleAutoDismiss()
                }
            }
        }
        config.on_error = { userdata, error in
            guard let userdata = userdata else { return }
            // Copy string synchronously before Zig frees it
            // Use the length from the struct, not strlen (Zig strings aren't null-terminated)
            let errorMsg: String?
            if let ptr = error.ptr, error.len > 0 {
                let data = Data(bytes: ptr, count: error.len)
                errorMsg = String(data: data, encoding: .utf8)
            } else {
                errorMsg = nil
            }
            let appState = Unmanaged<AppState>.fromOpaque(userdata).takeUnretainedValue()
            DispatchQueue.main.async {
                appState.errorMessage = errorMsg
                appState.status = .error
            }
        }

        config.on_warning = { userdata, warning in
            guard let userdata = userdata else { return }
            let warningMsg: String?
            if let ptr = warning.ptr, warning.len > 0 {
                let data = Data(bytes: ptr, count: warning.len)
                warningMsg = String(data: data, encoding: .utf8)
            } else {
                warningMsg = nil
            }
            let appState = Unmanaged<AppState>.fromOpaque(userdata).takeUnretainedValue()
            DispatchQueue.main.async {
                appState.presentWarning(warningMsg)
            }
        }

        let vadModelPath = Bundle.main.path(forResource: "silero-v6.2.0", ofType: "bin")

        let configDomain = Bundle.main.bundleIdentifier ?? "com.whispy.app"

        modelsDirCString = strdup(modelsDir)
        configDomainCString = strdup(configDomain)
        vadModelPathCString = vadModelPath.flatMap { strdup($0) }
        if let activeCleanupModel = activeCleanupModel {
            selectedCleanupModelID = activeCleanupModel.id
            llmModelPathCString = strdup(cleanupModelPath(activeCleanupModel).path)
        }

        config.models_dir = UnsafePointer(modelsDirCString)
        config.config_path = UnsafePointer(configDomainCString)
        config.vad_model_path = UnsafePointer(vadModelPathCString)
        config.llm_model_path = UnsafePointer(llmModelPathCString)
        config.whisper_mode = whisperMode

        app = whispy_app_new(&config)

        if app == nil {
            errorMessage = "Failed to create Whispy app"
            status = .error
            return
        }

        refreshAvailableModels()
        refreshInputDevices()
        applySelectedInputDevice()
        loadTranscriptLogFromStore()
        persistSettings()
        loadDefaultModel()
    }

    func refreshInputDevices() {
        guard let app else { return }
        let count = Int(whispy_audio_device_count(app))
        var devices: [InputDevice] = []
        devices.reserveCapacity(count)
        for index in 0..<count {
            var raw = whispy_audio_device_descriptor_s()
            guard whispy_audio_device_at(app, index, &raw) else { continue }
            defer { whispy_audio_device_descriptor_free(&raw) }
            guard let id = string(from: raw.id), let name = string(from: raw.name) else { continue }
            devices.append(InputDevice(id: id, name: name, kind: string(from: raw.kind) ?? "unknown"))
        }
        inputDevices = devices
        if !selectedInputDeviceID.isEmpty && !devices.contains(where: { $0.id == selectedInputDeviceID }) {
            selectedInputDeviceID = ""
        }
    }

    private func applySelectedInputDevice() {
        guard let app else { return }
        selectedInputDeviceID.withCString { id in
            _ = whispy_set_input_device(app, id)
        }
    }

    private func string(from value: whispy_string_s) -> String? {
        guard let ptr = value.ptr, value.len > 0 else { return nil }
        return String(decoding: UnsafeRawBufferPointer(start: ptr, count: value.len), as: UTF8.self)
    }

    private func loadDefaultModel() {
        if let key = UserDefaults.standard.string(forKey: "defaultModel") {
            let resolvedModelID = resolveLegacyStoredModelID(key)
            if let model = resolveModel(id: resolvedModelID), modelExists(model) {
                selectedModelID = model.id
                loadModel()
                return
            }
        }
        // Fallback: auto-load the first installed speech model (preferring TinyASR when present).
        if let installed = availableModels.first(where: { $0.runtime == .tinyasr && modelExists($0) })
            ?? availableModels.first(where: { modelExists($0) }) {
            selectedModelID = installed.id
            loadModel()
        }
    }

    func destroyApp() {
        audioController.endRecording(synchronous: true)
        soundCuePlayer.shutdownNow()
        if let app = app {
            whispy_app_free(app)
            self.app = nil
        }
        if let ptr = modelsDirCString { free(ptr); modelsDirCString = nil }
        if let ptr = configDomainCString { free(ptr); configDomainCString = nil }
        if let ptr = vadModelPathCString { free(ptr); vadModelPathCString = nil }
        if let ptr = llmModelPathCString { free(ptr); llmModelPathCString = nil }
    }

    /// Display a non-fatal advisory and auto-clear it after a short delay so
    /// the UI doesn't have to track dismissal. Re-firing while a warning is
    /// already on screen restarts the timer with the new text.
    func presentWarning(_ message: String?) {
        warningClearWorkItem?.cancel()
        warningMessage = message
        guard message != nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.warningMessage = nil
            self.warningClearWorkItem = nil
        }
        warningClearWorkItem = work
        // 4.5 s sits between "long enough to read" and "out of the way before
        // the next utterance lands". Matches the auto-dismiss feel of a
        // short-lived toast.
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.5, execute: work)
    }

    /// Manually dismiss the warning (used when the user taps the toast).
    func dismissWarning() {
        warningClearWorkItem?.cancel()
        warningClearWorkItem = nil
        warningMessage = nil
    }

    private func persistSettings() {
        guard let app = app else { return }

        let params = dictationMode.recordingParameters(
            tone: tone,
            useLLMFormatting: useLLMFormatting,
            hasInstalledCleanupModel: hasInstalledCleanupModel,
            whisperMode: whisperMode
        )

        var settings = whispy_settings_s()
        settings.tone = params.tone
        settings.remove_filler_words = params.removeFillerWords
        settings.auto_punctuate = params.autoPunctuate
        settings.use_llm_formatting = params.useLLMFormatting
        settings.whisper_mode = params.whisperMode

        if !whispy_settings_write(app, &settings) {
            errorMessage = "Failed to save settings"
        }
    }

    func startRecording(locked: Bool = false) {
        guard let app = app else { return }
        guard !isRecording, status != .transcribing, status != .formatting else { return }

        let autoPasteEnabled = (UserDefaults.standard.object(forKey: "autoPaste") as? Bool) ?? true
        let fieldSession = FocusedFieldSession.capture(insertionEnabled: autoPasteEnabled)
        let context = fieldSession.context
        let frontApp = NSWorkspace.shared.frontmostApplication
        let resolvedBundleID = !context.bundleID.isEmpty
            ? context.bundleID
            : (frontApp?.bundleIdentifier ?? "")

        let strings = [
            strdup("en"),
            strdup(resolvedBundleID),
            strdup(context.windowTitle),
            strdup(context.textBeforeCursor),
            strdup(context.textAfterCursor),
            strdup(context.selectedText),
        ]
        defer { strings.forEach { free($0) } }

        var recordingContext = whispy_recording_context_s()
        recordingContext.bundle_id = UnsafePointer(strings[1])
        recordingContext.window_title = UnsafePointer(strings[2])
        recordingContext.text_before_cursor = UnsafePointer(strings[3])
        recordingContext.text_after_cursor = UnsafePointer(strings[4])
        recordingContext.selected_text = UnsafePointer(strings[5])
        recordingContext.is_secure = context.isSecure

        let effectiveMode = AppStyleResolver.effectiveMode(
            userDefault: dictationMode,
            bundleID: resolvedBundleID,
            smartAppStyleEnabled: smartAppStyle
        )
        let params = effectiveMode.recordingParameters(
            tone: tone,
            useLLMFormatting: useLLMFormatting,
            hasInstalledCleanupModel: hasInstalledCleanupModel,
            whisperMode: whisperMode
        )

        var options = whispy_recording_options_s()
        options.language = UnsafePointer(strings[0])
        options.postprocess_mode = params.postprocessMode
        options.tone = params.tone
        options.whisper_mode = params.whisperMode

        let sessionID = withUnsafePointer(to: &recordingContext) { contextPointer -> UInt64 in
            options.context = contextPointer
            return whispy_recording_start(app, &options)
        }
        if sessionID != 0 {
            activeSessionID = sessionID
            latestSessionRevision = 0
            focusedFieldSession = fieldSession
            if frontApp?.bundleIdentifier != Bundle.main.bundleIdentifier {
                lastTargetAppName = frontApp?.localizedName
            } else {
                lastTargetAppName = nil
            }
            recordingStartDate = Date()
            recordingElapsedSeconds = 0
            isRecording = true
            isRecordingLocked = locked
            activeRecordingMode = effectiveMode
            lastCommitUsedFinalPaste = false
            lastCommitStrategy = .overlayOnly
            stableTranscript = ""
            unstableTranscript = ""
            lastTranscript = ""
            overlayController?.show()
            startAudioLevelPolling()
            audioController.beginRecording(behavior: recordingAudioBehavior)
            if soundCuesEnabled {
                soundCuePlayer.play(.start)
            }
        } else {
            fieldSession.detach()
        }
    }

    func stopRecording() {
        guard let app = app, isRecording else { return }

        stopAudioLevelPolling()
        isRecording = false
        isRecordingLocked = false
        status = .transcribing
        audioController.endRecording()
        if soundCuesEnabled {
            soundCuePlayer.play(.stop)
        }
        onRecordingEnded?()
        let sessionID = activeSessionID

        // Stop/transcribe off the main thread so the recording UI can update immediately.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let success = whispy_recording_stop(app, sessionID)
            guard !success else { return }

            DispatchQueue.main.async {
                self?.focusedFieldSession?.detach()
                self?.focusedFieldSession = nil
                self?.activeSessionID = 0
                self?.activeRecordingMode = nil
                self?.errorMessage = "Failed to transcribe recording"
                self?.status = .error
            }
        }
    }

    /// Cancels the active recording without transcribing or pasting.
    /// Pass `silent: true` for accidental-tap discards (no cancel sound cue).
    func cancelRecording(silent: Bool = false) {
        guard let app = app, isRecording else { return }

        stopAudioLevelPolling()
        isRecording = false
        isRecordingLocked = false
        activeRecordingMode = nil
        status = .idle
        stableTranscript = ""
        unstableTranscript = ""
        lastTranscript = ""
        lastCommitUsedFinalPaste = false
        lastCommitStrategy = .overlayOnly

        let sessionID = activeSessionID
        activeSessionID = 0
        focusedFieldSession?.detach(reason: silent ? "accidental-tap cancel" : "cancelled by user")
        focusedFieldSession = nil
        overlayController?.hide()

        audioController.endRecording()
        if !silent && soundCuesEnabled {
            soundCuePlayer.play(.cancel)
        }
        onRecordingEnded?()

        DispatchQueue.global(qos: .userInitiated).async {
            whispy_recording_cancel(app, sessionID)
        }
    }

    /// Re-pastes the most recent dictation via the global `⌥⇧V` shortcut.
    func pasteLastDictation() {
        let text = latestTranscriptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            presentWarning("No previous dictation to paste.")
            return
        }
        if AXIsProcessTrusted() {
            BulletproofPaste.pastePreservingClipboard(text)
        } else {
            copyTranscript(text)
            presentWarning("Copied last dictation — grant Accessibility to auto-paste.")
        }
    }

    private func startAudioLevelPolling() {
        audioLevelTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self = self, let app = self.app else { return }
            self.audioLevel = whispy_get_audio_level(app)
            if let start = self.recordingStartDate {
                let elapsed = max(0, Int(Date().timeIntervalSince(start)))
                if elapsed != self.recordingElapsedSeconds {
                    self.recordingElapsedSeconds = elapsed
                }
            }
        }
    }

    private func stopAudioLevelPolling() {
        audioLevelTimer?.invalidate()
        audioLevelTimer = nil
        audioLevel = 0
    }

    func modelExists(_ model: SpeechModelDescriptor) -> Bool {
        guard let app = app else {
            let modelPath = modelsDirectory.appendingPathComponent(model.localFilename)
            return FileManager.default.fileExists(atPath: modelPath.path)
        }
        return model.id.withCString { modelIDPtr in
            whispy_model_exists_id(app, modelIDPtr)
        }
    }

    func getModelPath(_ model: SpeechModelDescriptor) -> String? {
        guard let app = app else { return nil }
        let pathStr = model.id.withCString { modelIDPtr in
            whispy_model_path_id(app, modelIDPtr)
        }
        guard let ptr = pathStr.ptr else { return nil }
        let path = String(cString: ptr)
        whispy_string_free(pathStr)
        return path
    }

    func loadModel() {
        guard let app = app else { return }
        guard let model = resolveModel(id: selectedModelID) else { return }
        isLoadingModel = true
        status = .transcribing  // Show loading state

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let success = model.id.withCString { modelIDPtr in
                whispy_model_load_id(app, modelIDPtr)
            }

            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isLoadingModel = false
                if !success {
                    self.errorMessage = "Failed to load model"
                    self.status = .error
                    self.isModelLoaded = false
                } else {
                    self.status = .idle
                    self.isModelLoaded = true
                    UserDefaults.standard.set(model.id, forKey: "defaultModel")
                }
            }
        }
    }

    func unloadModel() {
        guard let app = app else { return }
        whispy_model_unload(app)
        isModelLoaded = false
    }

    var modelsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".whispy/models")
    }

    func cleanupModelPath(_ model: CleanupModelDescriptor) -> URL {
        modelsDirectory.appendingPathComponent(model.localFilename)
    }

    func cleanupModelExists(_ model: CleanupModelDescriptor) -> Bool {
        installedCleanupModelIDs.contains(model.id) ||
            FileManager.default.fileExists(atPath: cleanupModelPath(model).path)
    }

    func refreshCleanupModelInstallations() {
        let installed = Set(
            CleanupModelDescriptor.all.filter {
                FileManager.default.fileExists(atPath: cleanupModelPath($0).path)
            }.map(\.id)
        )
        installedCleanupModelIDs = installed

        if !installed.contains(selectedCleanupModelID),
           let preferred = CleanupModelDescriptor.preferredInstalledModel(installedIDs: installed) {
            selectedCleanupModelID = preferred.id
        }
    }

    @discardableResult
    func selectCleanupModel(_ model: CleanupModelDescriptor) -> Bool {
        guard cleanupModelExists(model), !isRecording, let app else { return false }
        let path = cleanupModelPath(model).path
        let selected = path.withCString { whispy_llm_model_set_path(app, $0) }
        guard selected else {
            presentWarning("Could not switch cleanup models while transcription is active.")
            return false
        }
        selectedCleanupModelID = model.id
        UserDefaults.standard.set(model.id, forKey: Self.cleanupModelIDKey)
        persistSettings()
        return true
    }

    func deleteCleanupModel(_ model: CleanupModelDescriptor) {
        guard !isRecording else {
            presentWarning("Stop recording before removing a model.")
            return
        }
        let path = cleanupModelPath(model)
        do {
            if FileManager.default.fileExists(atPath: path.path) {
                try FileManager.default.removeItem(at: path)
            }
            refreshCleanupModelInstallations()
            if let next = activeCleanupModel, let app {
                let nextPath = cleanupModelPath(next).path
                _ = nextPath.withCString { whispy_llm_model_set_path(app, $0) }
            }
            persistSettings()
        } catch {
            presentWarning("Could not remove \(model.displayName): \(error.localizedDescription)")
        }
    }

    func downloadCleanupModel(_ model: CleanupModelDescriptor) {
        guard !isDownloadingCleanupModel else { return }

        isDownloadingCleanupModel = true
        downloadingCleanupModelID = model.id
        cleanupModelDownloadProgress = 0
        let destinationURL = cleanupModelPath(model)
        try? FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)

        cleanupDownloadSession = URLSession(
            configuration: .default,
            delegate: DownloadDelegate(appState: self, kind: .cleanup),
            delegateQueue: nil
        )
        cleanupDownloadTask = cleanupDownloadSession?.downloadTask(with: model.downloadURL) { [weak self] tempURL, response, error in
            guard let self else { return }
            let result = self.saveDownloadedModel(
                temporaryURL: tempURL,
                response: response,
                error: error,
                destinationURL: destinationURL
            )
            DispatchQueue.main.async {
                self.cleanupDownloadTask = nil
                self.cleanupDownloadSession?.finishTasksAndInvalidate()
                self.cleanupDownloadSession = nil
                self.isDownloadingCleanupModel = false
                self.downloadingCleanupModelID = nil

                switch result {
                case .success:
                    self.cleanupModelDownloadProgress = 1
                    self.installedCleanupModelIDs.insert(model.id)
                    _ = self.selectCleanupModel(model)
                case .failure(let error as URLError) where error.code == .cancelled:
                    self.cleanupModelDownloadProgress = 0
                case .failure(let error):
                    self.errorMessage = "Cleanup model download failed: \(error.localizedDescription)"
                    self.status = .error
                }
            }
        }
        cleanupDownloadTask?.resume()
    }

    func cancelCleanupModelDownload() {
        cleanupDownloadTask?.cancel()
        cleanupDownloadTask = nil
        cleanupDownloadSession?.invalidateAndCancel()
        cleanupDownloadSession = nil
        isDownloadingCleanupModel = false
        downloadingCleanupModelID = nil
        cleanupModelDownloadProgress = 0
    }

    func deleteSpeechModel(_ model: SpeechModelDescriptor) {
        guard !isRecording else {
            presentWarning("Stop recording before removing a model.")
            return
        }
        guard !(selectedModelID == model.id && isModelLoaded) else {
            presentWarning("Switch to another speech model before removing \(model.cleanDisplayName).")
            return
        }
        let path = modelsDirectory.appendingPathComponent(model.localFilename)
        do {
            if FileManager.default.fileExists(atPath: path.path) {
                try FileManager.default.removeItem(at: path)
            }
            objectWillChange.send()
        } catch {
            presentWarning("Could not remove \(model.cleanDisplayName): \(error.localizedDescription)")
        }
    }

    func downloadModel(_ model: SpeechModelDescriptor) {
        guard !isDownloading else { return }
        guard let url = model.downloadURL else { return }

        isDownloading = true
        downloadingModelID = model.id
        downloadProgress = 0

        let destinationURL = modelsDirectory.appendingPathComponent(model.localFilename)

        try? FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)

        // Store session to prevent deallocation
        downloadSession = URLSession(
            configuration: .default,
            delegate: DownloadDelegate(appState: self, kind: .speech),
            delegateQueue: nil
        )
        downloadTask = downloadSession?.downloadTask(with: url) { [weak self] tempURL, response, error in
            guard let self else { return }
            let result = self.saveDownloadedModel(
                temporaryURL: tempURL,
                response: response,
                error: error,
                destinationURL: destinationURL
            )
            DispatchQueue.main.async {
                self.downloadTask = nil
                self.downloadSession?.finishTasksAndInvalidate()
                self.downloadSession = nil
                self.isDownloading = false
                self.downloadingModelID = nil

                switch result {
                case .success:
                    self.downloadProgress = 1
                    self.selectedModelID = model.id
                    self.loadModel()
                case .failure(let error as URLError) where error.code == .cancelled:
                    self.downloadProgress = 0
                case .failure(let error):
                    self.errorMessage = "Download failed: \(error.localizedDescription)"
                    self.status = .error
                }
            }
        }
        downloadTask?.resume()
    }

    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        downloadSession?.invalidateAndCancel()
        downloadSession = nil
        isDownloading = false
        downloadingModelID = nil
        downloadProgress = 0
    }

    private func saveDownloadedModel(
        temporaryURL: URL?,
        response: URLResponse?,
        error: Error?,
        destinationURL: URL
    ) -> Result<Void, Error> {
        if let error { return .failure(error) }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            return .failure(ModelDownloadError.httpStatus(http.statusCode))
        }
        guard let temporaryURL else { return .failure(ModelDownloadError.emptyResponse) }

        do {
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: temporaryURL)
            } else {
                try FileManager.default.moveItem(at: temporaryURL, to: destinationURL)
            }
            return .success(())
        } catch {
            return .failure(error)
        }
    }

    func copyToClipboard() {
        copyTranscript(latestTranscriptText)
    }

    func copyTranscript(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    func clearTranscriptLog() {
        if let app = app {
            _ = whispy_log_clear(app)
        }
        transcriptLog.removeAll()
    }

    func removeTranscriptEntry(id: UUID) {
        transcriptLog.removeAll { $0.id == id }
    }

    var installedModelsDiskUsageLabel: String? {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: modelsDirectory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        let modelExtensions: Set<String> = ["bin", "gguf", "tzf", "onnx", "tpar"]
        var totalBytes: UInt64 = 0
        for file in files where modelExtensions.contains(file.pathExtension.lowercased()) {
            if let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 {
                totalBytes += UInt64(size)
            }
        }
        guard totalBytes > 0 else { return nil }
        let gb = Double(totalBytes) / (1024.0 * 1024.0 * 1024.0)
        if gb >= 0.95 {
            return String(format: "%.1f GB USED", gb)
        }
        let mb = Double(totalBytes) / (1024.0 * 1024.0)
        return String(format: "%.0f MB USED", max(1, mb))
    }

    private func appendTranscriptLogEntry(_ transcript: String, persistToStore: Bool) {
        let normalizedTranscript = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedTranscript.isEmpty else {
            return
        }

        if persistToStore, let app = app {
            normalizedTranscript.withCString { textPtr in
                let text = whispy_string_s(ptr: textPtr, len: normalizedTranscript.utf8.count)
                _ = whispy_log_transcript(app, text)
            }
        }

        transcriptLog.insert(TranscriptLogEntry(text: normalizedTranscript, createdAt: Date()), at: 0)
        if transcriptLog.count > transcriptLogLimit {
            transcriptLog.removeLast(transcriptLog.count - transcriptLogLimit)
        }
    }

    private func loadTranscriptLogFromStore() {
        guard let app = app else { return }

        let jsonString = whispy_log_recent_json(app, transcriptLogLimit)
        defer { whispy_string_free(jsonString) }

        guard let ptr = jsonString.ptr, jsonString.len > 0 else {
            transcriptLog = []
            return
        }

        let data = Data(bytes: ptr, count: jsonString.len)
        let decoder = JSONDecoder()
        guard let entries = try? decoder.decode([TranscriptLogStoreEntry].self, from: data) else {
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
}

struct TranscriptLogEntry: Identifiable, Equatable {
    let id: UUID
    let text: String
    let createdAt: Date

    init(id: UUID = UUID(), text: String, createdAt: Date) {
        self.id = id
        self.text = text
        self.createdAt = createdAt
    }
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

struct RecordingParameters: Equatable {
    let postprocessMode: whispy_postprocess_mode_e
    let tone: whispy_tone_e
    let removeFillerWords: Bool
    let autoPunctuate: Bool
    let useLLMFormatting: Bool
    let whisperMode: Bool
}

// MARK: - Per-App Smart Style Resolution

enum AppStyleResolver {
    static let codeBundleIDs: Set<String> = [
        "com.apple.dt.Xcode",
        "com.microsoft.VSCode",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "dev.zed.Zed",
        "com.mitchellh.ghostty",
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "net.kovidgoyal.kitty",
        "org.alacritty",
    ]

    static func isCodeApplication(bundleID: String) -> Bool {
        let normalized = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return false }
        return codeBundleIDs.contains(normalized)
    }

    /// Automatically selects `Code` style for supported editors & terminals when
    /// Smart app style is enabled, preserving the user's default everywhere else.
    static func effectiveMode(
        userDefault: DictationMode,
        bundleID: String,
        smartAppStyleEnabled: Bool
    ) -> DictationMode {
        guard smartAppStyleEnabled else { return userDefault }
        return isCodeApplication(bundleID: bundleID) ? .code : userDefault
    }
}

enum DictationMode: String, CaseIterable, Identifiable {
    case standard = "standard"
    case code = "code"
    case literal = "literal"

    var id: String { rawValue }

    static func fromStoredValue(_ storedValue: String?) -> DictationMode {
        switch storedValue {
        case "standard", "general":
            return .standard
        case "code", "prompting":
            return .code
        case "literal", "raw":
            return .literal
        default:
            return .standard
        }
    }

    var displayName: String {
        switch self {
        case .standard: return "Standard"
        case .code: return "Code"
        case .literal: return "Raw"
        }
    }

    var shortName: String {
        displayName
    }

    var icon: String {
        switch self {
        case .standard: return "text.alignleft"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .literal: return "text.quote"
        }
    }

    var subtitle: String {
        switch self {
        case .standard: return "Natural punctuation and formatting"
        case .code: return "Preserves identifiers, paths, and CLI flags"
        case .literal: return "Exact transcript without cleanup"
        }
    }

    func recordingParameters(
        tone: Tone,
        useLLMFormatting: Bool,
        hasInstalledCleanupModel: Bool,
        whisperMode: Bool
    ) -> RecordingParameters {
        let llmAllowed = useLLMFormatting && hasInstalledCleanupModel && self != .literal
        switch self {
        case .literal:
            return RecordingParameters(
                postprocessMode: WHISPY_POSTPROCESS_LITERAL,
                tone: WHISPY_TONE_NEUTRAL,
                removeFillerWords: false,
                autoPunctuate: false,
                useLLMFormatting: false,
                whisperMode: whisperMode
            )
        case .standard:
            let mode: whispy_postprocess_mode_e
            if !useLLMFormatting {
                mode = WHISPY_POSTPROCESS_LITERAL
            } else if llmAllowed && tone != .neutral {
                mode = WHISPY_POSTPROCESS_POLISH
            } else {
                mode = WHISPY_POSTPROCESS_CONSERVATIVE
            }
            return RecordingParameters(
                postprocessMode: mode,
                tone: tone.cValue,
                removeFillerWords: useLLMFormatting,
                autoPunctuate: true,
                useLLMFormatting: llmAllowed,
                whisperMode: whisperMode
            )
        case .code:
            let mode: whispy_postprocess_mode_e
            if !useLLMFormatting {
                mode = WHISPY_POSTPROCESS_LITERAL
            } else if llmAllowed {
                mode = WHISPY_POSTPROCESS_POLISH
            } else {
                mode = WHISPY_POSTPROCESS_CONSERVATIVE
            }
            return RecordingParameters(
                postprocessMode: mode,
                tone: WHISPY_TONE_CODE,
                removeFillerWords: useLLMFormatting,
                autoPunctuate: true,
                useLLMFormatting: llmAllowed,
                whisperMode: whisperMode
            )
        }
    }
}

private let defaultSpeechModelID = "whisper-small"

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
    static let streamPartialCapabilityBit: UInt64 = 1 << 2

    let id: String
    let displayName: String
    let family: String
    let runtime: ModelRuntime
    let localFilename: String
    let downloadURL: URL?
    let sizeBytes: UInt64
    let capabilities: UInt64
    let availableOnThisDevice: Bool

    init(
        id: String,
        displayName: String,
        family: String,
        runtime: ModelRuntime,
        localFilename: String,
        downloadURL: URL?,
        sizeBytes: UInt64,
        capabilities: UInt64,
        availableOnThisDevice: Bool
    ) {
        self.id = id
        self.displayName = displayName
        self.family = family
        self.runtime = runtime
        self.localFilename = localFilename
        self.downloadURL = downloadURL
        self.sizeBytes = sizeBytes
        self.capabilities = capabilities
        self.availableOnThisDevice = availableOnThisDevice
    }

    init?(rawDescriptor: whispy_model_descriptor_s) {
        guard let idPtr = rawDescriptor.id,
              let displayNamePtr = rawDescriptor.display_name,
              let familyPtr = rawDescriptor.family,
              let localFilenamePtr = rawDescriptor.local_filename else {
            return nil
        }

        let familyString = String(cString: familyPtr)
        id = String(cString: idPtr)
        displayName = String(cString: displayNamePtr)
        family = familyString
        runtime = ModelRuntime(cValue: rawDescriptor.runtime, family: familyString)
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

    var isWhisperFamily: Bool {
        family.lowercased() == "whisper"
    }

    var isEnglishOnly: Bool {
        id.hasSuffix(".en")
    }

    var supportsStreaming: Bool {
        (capabilities & Self.streamPartialCapabilityBit) != 0
    }

    var cleanDisplayName: String {
        switch id {
        case "tinyasr-en":
            return "TinyASR English"
        case "whisper-tiny", "whisper-tiny.en":
            return "Whisper Tiny"
        case "whisper-base", "whisper-base.en":
            return "Whisper Base"
        case "whisper-small", "whisper-small.en":
            return "Whisper Small"
        case "whisper-medium", "whisper-medium.en":
            return "Whisper Medium"
        case "whisper-large-v3":
            return "Whisper Large v3"
        case "whisper-large-v3-turbo":
            return "Whisper Large v3 Turbo"
        default:
            if let parenIndex = displayName.firstIndex(of: "(") {
                return displayName[..<parenIndex].trimmingCharacters(in: .whitespaces)
            }
            return displayName
        }
    }

    var displaySizeLabel: String {
        switch id {
        case "tinyasr-en":
            return "38 MB"
        case "whisper-tiny", "whisper-tiny.en":
            return "75 MB"
        case "whisper-base", "whisper-base.en":
            return "142 MB"
        case "whisper-small", "whisper-small.en":
            return "466 MB"
        case "whisper-medium", "whisper-medium.en":
            return "1.5 GB"
        case "whisper-large-v3":
            return "3.1 GB"
        case "whisper-large-v3-turbo":
            return "1.5 GB"
        default:
            return formattedSize
        }
    }

    var summaryDescription: String {
        switch id {
        case "tinyasr-en":
            return "Fast streaming, low memory"
        case "whisper-tiny", "whisper-tiny.en":
            return "Fastest, basic accuracy"
        case "whisper-base", "whisper-base.en":
            return "Fast, everyday accuracy"
        case "whisper-small", "whisper-small.en":
            return "Balanced speed and accuracy"
        case "whisper-medium", "whisper-medium.en":
            return "High accuracy"
        case "whisper-large-v3":
            return "Maximum accuracy"
        case "whisper-large-v3-turbo":
            return "Highest accuracy"
        default:
            return supportsStreaming ? "Streaming recognition" : "Offline recognition"
        }
    }

    var subtitleText: String {
        "\(displaySizeLabel) · \(summaryDescription)"
    }

    var specSubtitle: String {
        let tag: String
        switch id {
        case "tinyasr-en":
            tag = "STREAMING"
        case "whisper-large-v3", "whisper-large-v3-turbo":
            tag = "MULTILINGUAL"
        default:
            tag = isEnglishOnly ? "ENGLISH" : "MULTILINGUAL"
        }
        return "\(displaySizeLabel.uppercased()) · \(tag)"
    }

    var speedRating: Int {
        switch id {
        case "tinyasr-en": return 5
        case "whisper-tiny", "whisper-tiny.en": return 5
        case "whisper-base", "whisper-base.en": return 4
        case "whisper-small", "whisper-small.en": return 4
        case "whisper-large-v3-turbo": return 3
        case "whisper-medium", "whisper-medium.en": return 2
        case "whisper-large-v3": return 1
        default: return 3
        }
    }

    var accuracyRating: Int {
        switch id {
        case "tinyasr-en": return 3
        case "whisper-tiny", "whisper-tiny.en": return 2
        case "whisper-base", "whisper-base.en": return 3
        case "whisper-small", "whisper-small.en": return 4
        case "whisper-medium", "whisper-medium.en": return 4
        case "whisper-large-v3-turbo": return 5
        case "whisper-large-v3": return 5
        default: return 3
        }
    }

    var formattedSize: String {
        Self.formatBytes(Double(sizeBytes))
    }

    private static func formatBytes(_ size: Double) -> String {
        let gigabyte = 1024.0 * 1024.0 * 1024.0
        let megabyte = 1024.0 * 1024.0
        if size >= 1000.0 * megabyte {
            return String(format: "%.1f GB", size / gigabyte)
        }
        return String(format: "%.0f MB", max(1, size / megabyte))
    }
}

struct CleanupModelDescriptor: Identifiable, Equatable {
    let id: String
    let displayName: String
    let localFilename: String
    let downloadURL: URL
    let sizeLabel: String
    let detail: String
    let isRecommended: Bool
    let isLegacy: Bool

    var subtitleText: String {
        "\(sizeLabel) · \(detail)"
    }

    var specSubtitle: String {
        switch id {
        case "qwen3.5-0.8b": return "\(sizeLabel.uppercased()) · RECOMMENDED"
        case "gemma3-1b": return sizeLabel.uppercased()
        case "qwen3.5-2b": return "\(sizeLabel.uppercased()) · HIGHER QUALITY"
        default: return "\(sizeLabel.uppercased()) · INSTALLED"
        }
    }

    var speedRating: Int {
        switch id {
        case "qwen3.5-0.8b": return 5
        case "gemma3-1b": return 4
        case "qwen3.5-2b": return 3
        case "qwen2.5-0.5b": return 5
        case "llama3.2-1b": return 4
        default: return 3
        }
    }

    var accuracyRating: Int {
        switch id {
        case "qwen3.5-0.8b": return 4
        case "gemma3-1b": return 4
        case "qwen3.5-2b": return 5
        case "qwen2.5-0.5b": return 3
        case "llama3.2-1b": return 3
        default: return 3
        }
    }

    static let defaultID = "qwen3.5-0.8b"

    static let all: [CleanupModelDescriptor] = [
        .init(
            id: "qwen3.5-0.8b",
            displayName: "Qwen 3.5 0.8B",
            localFilename: "Qwen3.5-0.8B-Q4_K_M.gguf",
            downloadURL: URL(string: "https://huggingface.co/unsloth/Qwen3.5-0.8B-GGUF/resolve/main/Qwen3.5-0.8B-Q4_K_M.gguf")!,
            sizeLabel: "508 MB",
            detail: "Recommended, fast",
            isRecommended: true,
            isLegacy: false
        ),
        .init(
            id: "gemma3-1b",
            displayName: "Gemma 3 1B IT",
            localFilename: "gemma-3-1b-it-Q4_K_M.gguf",
            downloadURL: URL(string: "https://huggingface.co/ggml-org/gemma-3-1b-it-GGUF/resolve/main/gemma-3-1b-it-Q4_K_M.gguf")!,
            sizeLabel: "769 MB",
            detail: "Fast",
            isRecommended: false,
            isLegacy: false
        ),
        .init(
            id: "qwen3.5-2b",
            displayName: "Qwen 3.5 2B",
            localFilename: "Qwen3.5-2B-Q4_K_M.gguf",
            downloadURL: URL(string: "https://huggingface.co/unsloth/Qwen3.5-2B-GGUF/resolve/main/Qwen3.5-2B-Q4_K_M.gguf")!,
            sizeLabel: "1.2 GB",
            detail: "Higher quality",
            isRecommended: false,
            isLegacy: false
        ),
        .init(
            id: "qwen2.5-0.5b",
            displayName: "Qwen 2.5 0.5B",
            localFilename: "qwen2.5-0.5b-instruct-q4_k_m.gguf",
            downloadURL: URL(string: "https://huggingface.co/Qwen/Qwen2.5-0.5B-Instruct-GGUF/resolve/main/qwen2.5-0.5b-instruct-q4_k_m.gguf")!,
            sizeLabel: "469 MB",
            detail: "Older model",
            isRecommended: false,
            isLegacy: true
        ),
        .init(
            id: "llama3.2-1b",
            displayName: "Llama 3.2 1B",
            localFilename: "llama-3.2-1b-q4_k_m.gguf",
            downloadURL: URL(string: "https://huggingface.co/bartowski/Llama-3.2-1B-Instruct-GGUF/resolve/main/Llama-3.2-1B-Instruct-Q4_K_M.gguf")!,
            sizeLabel: "770 MB",
            detail: "Older model",
            isRecommended: false,
            isLegacy: true
        ),
    ]

    static var primaryCatalog: [CleanupModelDescriptor] {
        all.filter { !$0.isLegacy }
    }

    static var legacyCatalog: [CleanupModelDescriptor] {
        all.filter(\.isLegacy)
    }

    static func model(id: String) -> CleanupModelDescriptor? {
        all.first { $0.id == id }
    }

    /// Pick the highest-priority installed cleanup model in catalog order.
    static func preferredInstalledModel(installedIDs: Set<String>) -> CleanupModelDescriptor? {
        all.first { installedIDs.contains($0.id) }
    }
}

enum ModelRuntime: String {
    case whisperCpp = "whisper.cpp"
    case tinyasr = "TinyASR"
    case coreml = "Core ML"
    case onnx = "ONNX"
    case server = "Server"

    init(cValue: whispy_model_runtime_e, family: String = "") {
        let lowerFamily = family.lowercased()
        if lowerFamily.contains("tinyasr") || lowerFamily.contains("zipformer") || cValue.rawValue == 4 {
            self = .tinyasr
            return
        }
        switch cValue {
        case WHISPY_MODEL_RUNTIME_COREML:
            self = .coreml
        case WHISPY_MODEL_RUNTIME_ONNX:
            self = .onnx
        case WHISPY_MODEL_RUNTIME_SERVER:
            self = .server
        default:
            self = .whisperCpp
        }
    }
}

private enum ModelDownloadKind {
    case speech
    case cleanup
}

private enum ModelDownloadError: LocalizedError {
    case emptyResponse
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .emptyResponse: return "No file was received."
        case .httpStatus(let code): return "The server returned HTTP \(code)."
        }
    }
}

private class DownloadDelegate: NSObject, URLSessionDownloadDelegate, URLSessionDataDelegate {
    weak var appState: AppState?
    private let kind: ModelDownloadKind
    private var expectedBytes: Int64 = 0

    init(appState: AppState, kind: ModelDownloadKind) {
        self.appState = appState
        self.kind = kind
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        // Handle case where server doesn't send Content-Length
        let expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedBytes
        let progress: Double
        if expected > 0 {
            progress = Double(totalBytesWritten) / Double(expected)
        } else {
            // Indeterminate - use bytes written as rough indicator (capped)
            progress = min(0.99, Double(totalBytesWritten) / Double(100_000_000))
        }
        DispatchQueue.main.async {
            switch self.kind {
            case .speech:
                self.appState?.downloadProgress = progress
            case .cleanup:
                self.appState?.cleanupModelDownloadProgress = progress
            }
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        expectedBytes = response.expectedContentLength
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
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
    case neutral = "Neutral"
    case formal = "Formal"
    case casual = "Casual"
    case code = "Code"

    var id: String { rawValue }

    var cValue: whispy_tone_e {
        switch self {
        case .neutral: return WHISPY_TONE_NEUTRAL
        case .formal: return WHISPY_TONE_FORMAL
        case .casual: return WHISPY_TONE_CASUAL
        case .code: return WHISPY_TONE_CODE
        }
    }
}
