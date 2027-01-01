import AVFoundation
import SwiftUI
import UIKit

// MARK: - Pure Onboarding Step State Machine

public enum OnboardingStep: Int, CaseIterable, Equatable, Sendable {
    case voiceAndMic = 0
    case keyboardSetup = 1
    case testKeyboard = 2
    case instantTrigger = 3

    public static let totalSteps: Int = allCases.count

    public var stepNumber: Int { rawValue + 1 }

    public var counterLabel: String {
        String(format: "%02d / %02d", stepNumber, Self.totalSteps)
    }

    public var silkscreenTitle: String {
        switch self {
        case .voiceAndMic: return "01 · MODEL & MIC"
        case .keyboardSetup: return "02 · WHISPY KEYBOARD"
        case .testKeyboard: return "03 · TEST YOUR KEYBOARD"
        case .instantTrigger: return "04 · INSTANT TRIGGER"
        }
    }

    public var next: OnboardingStep? {
        OnboardingStep(rawValue: rawValue + 1)
    }

    public var previous: OnboardingStep? {
        OnboardingStep(rawValue: rawValue - 1)
    }
}

/// Persists the active onboarding step across iOS TCC/Settings `SIGKILL` restarts.
public enum OnboardingStepStorage {
    public static let key = "whispy.onboardingStepRaw"

    public static func loadStep(from defaults: UserDefaults = .standard) -> OnboardingStep {
        guard defaults.object(forKey: key) != nil else {
            return .voiceAndMic
        }
        return OnboardingStep(rawValue: defaults.integer(forKey: key)) ?? .voiceAndMic
    }

    public static func saveStep(_ step: OnboardingStep, to defaults: UserDefaults = .standard) {
        defaults.set(step.rawValue, forKey: key)
    }

    public static func clear(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key)
    }
}

/// Pure model readiness state used by onboarding Step 1 and Step 3 gates.
public enum OnboardingModelReadiness: Equatable, Sendable {
    case notDownloaded
    case downloading(progress: Double)
    case loading
    case failed(message: String)
    case ready

    public var isLoadedAndReady: Bool {
        self == .ready
    }

    public var isBusy: Bool {
        switch self {
        case .downloading, .loading:
            return true
        default:
            return false
        }
    }

    public var statusBadgeText: String {
        switch self {
        case .ready:
            return "READY"
        case .downloading(let progress):
            let pct = Int((min(max(progress, 0), 1) * 100).rounded())
            return "DOWNLOADING \(pct)%"
        case .loading:
            return "LOADING..."
        case .failed:
            return "FAILED"
        case .notDownloaded:
            return "NOT DOWNLOADED"
        }
    }
}

/// Pure, unit-tested progression controller for Whispy's 4-step iOS onboarding flow.
public struct OnboardingProgression: Equatable, Sendable {
    public private(set) var currentStep: OnboardingStep
    public private(set) var isCompleted: Bool = false
    public private(set) var stepOneAutoAdvanceTriggered: Bool = false
    public private(set) var keyboardSetupAutoAdvanceTriggered: Bool = false
    public private(set) var sandboxEnteredAtUnixMs: Int64 = 0

    public init(initialStep: OnboardingStep = .voiceAndMic) {
        self.currentStep = initialStep
    }

    public mutating func advance(nowUnixMs: Int64 = SharedLiveSnapshot.nowUnixMs()) {
        if let nextStep = currentStep.next {
            currentStep = nextStep
            if nextStep == .testKeyboard {
                sandboxEnteredAtUnixMs = nowUnixMs
            }
        } else {
            isCompleted = true
        }
    }

    public mutating func goBack() {
        if let prevStep = currentStep.previous {
            currentStep = prevStep
        }
    }

    public mutating func skipCurrentStep(nowUnixMs: Int64 = SharedLiveSnapshot.nowUnixMs()) {
        advance(nowUnixMs: nowUnixMs)
    }

    public mutating func complete() {
        isCompleted = true
    }

    /// Resolves the true onboarding model state (never treating raw/unloaded or failed
    /// downloads as ready to enter the live demo).
    public static func resolveModelReadiness(
        isModelLoaded: Bool,
        isDownloading: Bool,
        downloadProgress: Double,
        isLoadingModel: Bool,
        errorMessage: String?,
        isValidOnDisk: Bool
    ) -> OnboardingModelReadiness {
        if isModelLoaded {
            return .ready
        }
        if isDownloading {
            return .downloading(progress: min(max(downloadProgress, 0), 1))
        }
        if isLoadingModel {
            return .loading
        }
        if let errorMessage, !errorMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .failed(message: errorMessage)
        }
        if isValidOnDisk {
            return .ready
        }
        return .notDownloaded
    }

    /// Evaluates whether Step 01 (`voiceAndMic`) can auto-advance to Step 02 (`keyboardSetup`).
    /// Requires mic granted AND model fully loaded (`isModelLoaded == true`), and only fires
    /// after the user engaged Step 01's CTA (`awaitingModelAfterCTA == true`).
    public mutating func evaluateStepOneAutoAdvance(
        isMicGranted: Bool,
        isModelLoaded: Bool,
        awaitingModelAfterCTA: Bool
    ) -> Bool {
        guard currentStep == .voiceAndMic,
              awaitingModelAfterCTA,
              isMicGranted,
              isModelLoaded,
              !stepOneAutoAdvanceTriggered else {
            return false
        }
        stepOneAutoAdvanceTriggered = true
        return true
    }

    public static func stepOnePrimaryButtonTitle(
        readiness: OnboardingModelReadiness,
        isModelLoaded: Bool,
        micGranted: Bool,
        micDenied: Bool
    ) -> String {
        switch readiness {
        case .downloading(let progress):
            let pct = Int((min(max(progress, 0), 1) * 100).rounded())
            return "Downloading… \(pct)%"
        case .loading:
            return "Loading model…"
        case .failed:
            return "Retry Download"
        case .notDownloaded:
            if micGranted || micDenied {
                return "Download TinyASR"
            }
            return "Allow Mic & Download"
        case .ready:
            if !isModelLoaded {
                return "Load TinyASR"
            }
            if micDenied {
                return "Open Settings for Mic ↗"
            }
            if micGranted {
                return "Continue →"
            }
            return "Allow Mic & Continue"
        }
    }

    /// Hard readiness gate for Step 03 (`testKeyboard`) live dictation sandbox:
    /// the live demo MUST NEVER activate until a speech model is actually loaded.
    public static func canEnterLiveSandbox(isModelLoaded: Bool) -> Bool {
        isModelLoaded
    }

    /// On iOS, `hasFullAccess` is only observable once the real `WhispyKeyboard`
    /// extension opens on Step 03. Once the keyboard is enabled in Settings,
    /// allow continuing cleanly from Step 02 to Step 03.
    public static func canContinueFromKeyboardSetup(isKeyboardEnabled: Bool) -> Bool {
        isKeyboardEnabled
    }

    public static func stepTwoPrimaryButtonTitle(isKeyboardEnabled: Bool) -> String {
        isKeyboardEnabled ? "Continue →" : "Open Whispy Settings ↗"
    }

    public static func stepTwoFullAccessStatusText(
        isKeyboardEnabled: Bool,
        isFullAccessGranted: Bool
    ) -> String {
        if isFullAccessGranted {
            return "GRANTED"
        }
        return isKeyboardEnabled ? "VERIFY ON NEXT STEP" : "NOT GRANTED"
    }

    /// Evaluates whether Step 02 (`keyboardSetup`) should enter its 600 ms
    /// Sage Ready beat and auto-advance to Step 03 (`testKeyboard`).
    public mutating func evaluateKeyboardAutoAdvance(
        isKeyboardEnabled: Bool,
        isFullAccessGranted: Bool
    ) -> Bool {
        guard currentStep == .keyboardSetup,
              isKeyboardEnabled,
              isFullAccessGranted,
              !keyboardSetupAutoAdvanceTriggered else {
            return false
        }
        keyboardSetupAutoAdvanceTriggered = true
        return true
    }

    /// Returns true once Whispy Keyboard has been observed in Step 03 (either
    /// right after entering the sandbox or within the recent active window).
    public func hasObservedWhispyKeyboard(
        keyboardLastSeenUnixMs: Int64,
        nowUnixMs: Int64 = SharedLiveSnapshot.nowUnixMs()
    ) -> Bool {
        guard keyboardLastSeenUnixMs > 0 else { return false }
        if sandboxEnteredAtUnixMs > 0 && keyboardLastSeenUnixMs >= sandboxEnteredAtUnixMs {
            return true
        }
        let delta = nowUnixMs - keyboardLastSeenUnixMs
        return delta >= -5_000 && delta <= 60_000
    }

    public func hasDictatedSentence(in sandboxText: String) -> Bool {
        !sandboxText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

#if DEBUG
struct OnboardingPreviewOverride {
    let step: OnboardingStep
    var isModelReady: Bool? = nil
    var isModelLoading: Bool = false
    var modelErrorMessage: String? = nil
    var isMicGranted: Bool? = nil
    var downloadProgress: Double? = nil
    var downloadModelBadge: String = "TINYASR"
    var isKeyboardEnabled: Bool? = nil
    var isKeyboardFullAccessGranted: Bool? = nil
    var keyboardSwitchedInSandbox: Bool? = nil
    var sandboxText: String = ""
    var isRecordingSandbox: Bool = false
    var sandboxAudioLevel: Float = 0.0
}
#endif

// MARK: - 4-Step Polymath × Whispy Onboarding Flow

struct OnboardingFlowView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(OnboardingStepStorage.key) private var persistedStepRaw: Int = OnboardingStep.voiceAndMic.rawValue

    let onComplete: () -> Void
    #if DEBUG
    private let previewOverride: OnboardingPreviewOverride?
    #endif

    @State private var progression: OnboardingProgression
    @State private var micPermissionStatus: AVAudioApplication.recordPermission = AVAudioApplication.shared.recordPermission
    @State private var isRequestingMic: Bool = false
    @State private var awaitingStepOneModelReady: Bool = false
    @State private var stepOneReadyBeatActive: Bool = false
    @State private var stepOneAutoAdvanceWorkItem: DispatchWorkItem?
    @State private var keyboardReadyBeatActive: Bool = false
    @State private var keyboardAutoAdvanceWorkItem: DispatchWorkItem?
    @State private var sandboxText: String = ""
    @FocusState private var isSandboxFocused: Bool

    private static let autoAdvanceBeatSeconds: TimeInterval = 0.60

    init(
        initialStep: OnboardingStep? = nil,
        onComplete: @escaping () -> Void
    ) {
        let resolvedStep = initialStep ?? OnboardingStepStorage.loadStep()
        self.onComplete = onComplete
        self._progression = State(initialValue: OnboardingProgression(initialStep: resolvedStep))
        #if DEBUG
        self.previewOverride = nil
        #endif
    }

    #if DEBUG
    init(
        previewOverride: OnboardingPreviewOverride,
        onComplete: @escaping () -> Void
    ) {
        self.onComplete = onComplete
        self.previewOverride = previewOverride
        self._progression = State(initialValue: OnboardingProgression(initialStep: previewOverride.step))
        self._sandboxText = State(initialValue: previewOverride.sandboxText)
    }
    #endif

    private var currentStep: OnboardingStep {
        progression.currentStep
    }

    private var effectiveKeyboardEnabled: Bool {
        #if DEBUG
        if let override = previewOverride?.isKeyboardEnabled { return override }
        #endif
        return appState.isKeyboardEnabled
    }

    private var effectiveFullAccessGranted: Bool {
        #if DEBUG
        if let override = previewOverride?.isKeyboardFullAccessGranted { return override }
        #endif
        return appState.isKeyboardFullAccessGranted
    }

    private var effectiveDownloadProgress: Double? {
        #if DEBUG
        if let override = previewOverride?.downloadProgress { return override }
        #endif
        return appState.isDownloading ? appState.downloadProgress : nil
    }

    private var effectiveDownloadBadge: String {
        #if DEBUG
        if let override = previewOverride, override.downloadProgress != nil {
            return override.downloadModelBadge
        }
        #endif
        if let id = appState.downloadingModelID,
           let model = appState.resolveModel(id: id) {
            return model.runtime == .tinyasr ? "TINYASR" : model.shortLabel.uppercased()
        }
        return "TINYASR"
    }

    private var effectiveKeyboardSwitched: Bool {
        #if DEBUG
        if let override = previewOverride?.keyboardSwitchedInSandbox { return override }
        #endif
        return progression.hasObservedWhispyKeyboard(keyboardLastSeenUnixMs: appState.keyboardLastSeenUnixMs)
    }

    private var effectiveSandboxRecording: Bool {
        #if DEBUG
        if let override = previewOverride, override.isRecordingSandbox { return true }
        #endif
        return appState.isRecording
    }

    private var effectiveSandboxAudioLevel: Float {
        #if DEBUG
        if let override = previewOverride, override.isRecordingSandbox { return override.sandboxAudioLevel }
        #endif
        return appState.audioLevel
    }

    private var effectiveModelLoaded: Bool {
        #if DEBUG
        if let override = previewOverride?.isModelReady { return override }
        #endif
        return appState.isModelLoaded
    }

    private var effectiveModelLoading: Bool {
        #if DEBUG
        if let override = previewOverride { return override.isModelLoading }
        #endif
        return appState.isLoadingModel
    }

    private var effectiveErrorMessage: String? {
        #if DEBUG
        if let override = previewOverride { return override.modelErrorMessage }
        #endif
        return appState.errorMessage
    }

    private func effectiveModelReadiness(starter: SpeechModelDescriptor?) -> OnboardingModelReadiness {
        #if DEBUG
        if let override = previewOverride {
            return OnboardingProgression.resolveModelReadiness(
                isModelLoaded: override.isModelReady ?? false,
                isDownloading: override.downloadProgress != nil,
                downloadProgress: override.downloadProgress ?? 0,
                isLoadingModel: override.isModelLoading,
                errorMessage: override.modelErrorMessage,
                isValidOnDisk: override.isModelReady ?? false
            )
        }
        #endif
        let validOnDisk = starter.map { appState.modelExists($0) } ?? false
        return OnboardingProgression.resolveModelReadiness(
            isModelLoaded: appState.isModelLoaded,
            isDownloading: appState.isDownloading,
            downloadProgress: appState.downloadProgress,
            isLoadingModel: appState.isLoadingModel,
            errorMessage: appState.errorMessage,
            isValidOnDisk: validOnDisk
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            topProgressChrome

            if currentStep != .voiceAndMic && currentStep != .testKeyboard {
                if let progress = effectiveDownloadProgress {
                    backgroundDownloadStrip(progress: progress, badge: effectiveDownloadBadge)
                        .padding(.horizontal, 24)
                        .padding(.top, 10)
                } else if effectiveModelLoading {
                    backgroundLoadingStrip
                        .padding(.horizontal, 24)
                        .padding(.top, 10)
                } else if let error = effectiveErrorMessage, !error.isEmpty {
                    onboardingErrorStrip(error)
                        .padding(.horizontal, 24)
                        .padding(.top, 10)
                }
            }

            Group {
                switch currentStep {
                case .voiceAndMic:
                    stepOneVoiceAndMic
                case .keyboardSetup:
                    stepTwoKeyboardSetup
                case .testKeyboard:
                    stepThreeTestKeyboard
                case .instantTrigger:
                    stepFourInstantTrigger
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(WhispyTheme.surface.ignoresSafeArea())
        .onAppear {
            micPermissionStatus = AVAudioApplication.shared.recordPermission
            appState.refreshKeyboardInstallationStatus()
            if currentStep == .testKeyboard && OnboardingProgression.canEnterLiveSandbox(isModelLoaded: effectiveModelLoaded) {
                focusSandboxIfLive()
            }
        }
        .onDisappear {
            stepOneAutoAdvanceWorkItem?.cancel()
            stepOneAutoAdvanceWorkItem = nil
            keyboardAutoAdvanceWorkItem?.cancel()
            keyboardAutoAdvanceWorkItem = nil
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            micPermissionStatus = AVAudioApplication.shared.recordPermission
            // App.swift handles appState.handleSceneActive() -> refreshKeyboardInstallationStatus()
            // on .active transitions so we don't trigger a duplicate refresh here.
            checkStepOneAutoAdvance()
            checkKeyboardSetupAutoAdvance()
        }
        .onChange(of: appState.isModelLoaded) { _, loaded in
            checkStepOneAutoAdvance()
            if currentStep == .testKeyboard {
                if loaded {
                    focusSandboxIfLive()
                } else {
                    isSandboxFocused = false
                }
            }
        }
        .onChange(of: appState.isKeyboardEnabled) { _, _ in
            checkKeyboardSetupAutoAdvance()
        }
        .onChange(of: appState.isKeyboardFullAccessGranted) { _, _ in
            checkKeyboardSetupAutoAdvance()
        }
        .onChange(of: progression.currentStep) { _, newStep in
            persistCurrentStepIfLive(newStep)
            if newStep == .testKeyboard && OnboardingProgression.canEnterLiveSandbox(isModelLoaded: effectiveModelLoaded) {
                focusSandboxIfLive()
            } else {
                isSandboxFocused = false
            }
            if newStep == .keyboardSetup {
                appState.refreshKeyboardInstallationStatus()
                checkKeyboardSetupAutoAdvance()
            }
        }
    }

    // MARK: - Top Silkscreen Progress Chrome

    private var topProgressChrome: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                if currentStep.previous != nil {
                    Button {
                        keyboardAutoAdvanceWorkItem?.cancel()
                        keyboardReadyBeatActive = false
                        withAnimation(.easeInOut(duration: 0.18)) {
                            progression.goBack()
                        }
                        persistCurrentStepIfLive(progression.currentStep)
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(WhispyTheme.ink)
                            .frame(width: 28, height: 28, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Previous step")
                }

                WhispyWordmark(size: 20)

                Spacer()

                Text(currentStep.counterLabel)
                    .monoSilkscreen(size: 10.5, weight: .semibold, color: WhispyTheme.ink)
                    .monospacedDigit()
            }

            HStack(spacing: 4) {
                ForEach(OnboardingStep.allCases, id: \.rawValue) { step in
                    Rectangle()
                        .fill(step.rawValue <= currentStep.rawValue ? WhispyTheme.ink : WhispyTheme.line)
                        .frame(height: 2)
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 14)
        .padding(.bottom, 6)
    }

    private func backgroundDownloadStrip(progress: Double, badge: String) -> some View {
        let clamped = min(max(progress, 0), 1)
        let percent = Int((clamped * 100).rounded())

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                SignalLED(color: WhispyTheme.accent, size: 6)
                Text("\(badge) · \(percent)%")
                    .monoSilkscreen(size: 9.5, weight: .semibold, color: WhispyTheme.ink)
                    .monospacedDigit()
                Spacer()
                Text("DOWNLOADING ON-DEVICE")
                    .monoSilkscreen(size: 9, weight: .medium, color: WhispyTheme.inkMuted)
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle()
                        .fill(WhispyTheme.line)
                        .frame(height: 2)
                    Rectangle()
                        .fill(WhispyTheme.accent)
                        .frame(width: max(4, geo.size.width * clamped), height: 2)
                }
            }
            .frame(height: 2)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(WhispyTheme.surfaceMuted)
        .overlay(
            Rectangle()
                .strokeBorder(WhispyTheme.line, lineWidth: 1)
        )
    }

    private var backgroundLoadingStrip: some View {
        HStack(spacing: 8) {
            SignalLED(color: WhispyTheme.caution, size: 6)
            Text("PREPARING \(appState.activeModelMonoLabel)")
                .monoSilkscreen(size: 9.5, weight: .semibold, color: WhispyTheme.ink)
            Spacer()
            ProgressView()
                .scaleEffect(0.75)
                .tint(WhispyTheme.ink)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(WhispyTheme.surfaceMuted)
        .overlay(
            Rectangle()
                .strokeBorder(WhispyTheme.line, lineWidth: 1)
        )
    }

    private func onboardingErrorStrip(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("ERROR")
                    .monoSilkscreen(size: 9.5, weight: .semibold, color: WhispyTheme.danger)
                Spacer()
                Button {
                    appState.dismissError()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(WhispyTheme.inkMuted)
                        .padding(2)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss error")
            }

            Text(message)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(WhispyTheme.danger)
                .fixedSize(horizontal: false, vertical: true)

            if !appState.isDownloading && !appState.isLoadingModel {
                Button {
                    appState.retryModelSetup()
                } label: {
                    Text("Retry Download")
                        .monoSilkscreen(size: 9.5, weight: .semibold, color: WhispyTheme.surface)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Rectangle().fill(WhispyTheme.danger))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(WhispyTheme.surfaceMuted)
        .overlay(
            Rectangle()
                .strokeBorder(WhispyTheme.danger, lineWidth: 1.5)
        )
    }

    // MARK: - Step 01 · MODEL & MIC

    private var effectiveMicGranted: Bool {
        #if DEBUG
        if let override = previewOverride?.isMicGranted { return override }
        #endif
        return micPermissionStatus == .granted
    }

    private var stepOneVoiceAndMic: some View {
        let starter = appState.recommendedStarterModel
        let targetModel = appState.resolveModel(id: appState.selectedModelID) ?? starter
        let modelName = targetModel?.cleanDisplayName ?? "TinyASR English"
        let sizeLabel = targetModel?.formattedSize ?? "38 MB"
        let readiness = effectiveModelReadiness(starter: targetModel)
        let modelLoaded = effectiveModelLoaded
        let micGranted = effectiveMicGranted
        let micDenied = !micGranted && micPermissionStatus == .denied
        let buttonTitle = OnboardingProgression.stepOnePrimaryButtonTitle(
            readiness: readiness,
            isModelLoaded: modelLoaded,
            micGranted: micGranted,
            micDenied: micDenied
        )

        return VStack(alignment: .leading, spacing: 0) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(OnboardingStep.voiceAndMic.silkscreenTitle)
                        .monoSilkscreen(size: 10, weight: .semibold, color: WhispyTheme.inkMuted)
                        .padding(.top, 18)

                    Text("Speak.\nIt stays here.")
                        .font(WhispyFont.hero(40))
                        .lineSpacing(1)
                        .foregroundStyle(WhispyTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 10)

                    Text("Private dictation that runs entirely on your iPhone, in Whispy and in every app.")
                        .font(.system(size: 15, weight: .regular))
                        .lineSpacing(3)
                        .foregroundStyle(WhispyTheme.inkMuted)
                        .padding(.top, 12)

                    // 2 px ink-framed Polymath spec-sheet card
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(modelName)
                                .font(.system(size: 21, weight: .semibold))
                                .foregroundStyle(WhispyTheme.ink)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                            Spacer(minLength: 8)
                            Text(readiness.statusBadgeText)
                                .monoSilkscreen(
                                    size: 9.5,
                                    weight: .semibold,
                                    color: modelStatusColor(for: readiness)
                                )
                                .monospacedDigit()
                        }

                        Text(sizeLabel)
                            .monoSilkscreen(size: 10, weight: .medium, color: WhispyTheme.inkMuted)
                            .padding(.top, 4)

                        if case .downloading(let progress) = readiness {
                            modelDownloadProgressBar(progress: progress)
                                .padding(.top, 14)
                        } else if case .loading = readiness {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .scaleEffect(0.8)
                                    .tint(WhispyTheme.ink)
                                Text("Loading speech engine into memory…")
                                    .font(.system(size: 13, weight: .regular))
                                    .foregroundStyle(WhispyTheme.inkMuted)
                            }
                            .padding(.top, 14)
                        } else if case .failed(let message) = readiness {
                            inlineErrorBox(message)
                                .padding(.top, 14)
                        }

                        Rectangle()
                            .fill(WhispyTheme.line)
                            .frame(height: 1)
                            .padding(.vertical, 16)

                        Group {
                            if micDenied {
                                Button {
                                    openAppSettings()
                                } label: {
                                    stepOneMicrophoneRow(micGranted: micGranted)
                                }
                                .buttonStyle(.plain)
                            } else {
                                stepOneMicrophoneRow(micGranted: micGranted)
                            }
                        }

                        if micDenied {
                            Button {
                                openAppSettings()
                            } label: {
                                Text("Enable Microphone access in iOS Settings to dictate. Open Settings ↗")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(WhispyTheme.danger)
                                    .multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                            .padding(.top, 8)
                        }

                        if stepOneReadyBeatActive {
                            Text("TINYASR READY · CONTINUING TO KEYBOARD SETUP")
                                .monoSilkscreen(size: 9.5, weight: .semibold, color: WhispyTheme.ready)
                                .padding(.top, 12)
                        }

                        Button {
                            handleStepOnePrimaryAction(
                                starter: starter,
                                readiness: readiness,
                                modelLoaded: modelLoaded,
                                micGranted: micGranted,
                                micDenied: micDenied
                            )
                        } label: {
                            HStack(spacing: 8) {
                                if isRequestingMic || readiness.isBusy {
                                    ProgressView()
                                        .tint(readiness.isBusy ? WhispyTheme.ink : WhispyTheme.surface)
                                }
                                Text(buttonTitle)
                                    .font(.system(size: 15, weight: .semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.88)
                            }
                            .foregroundStyle(readiness.isBusy ? WhispyTheme.ink : WhispyTheme.surface)
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .background(
                                Rectangle()
                                    .fill(readiness.isBusy ? WhispyTheme.surfaceMuted : stepOneButtonFill(for: readiness))
                                    .overlay(
                                        Rectangle()
                                            .strokeBorder(
                                                readiness.isBusy ? WhispyTheme.lineStrong : Color.clear,
                                                lineWidth: 1
                                            )
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(isRequestingMic || readiness.isBusy)
                        .padding(.top, 18)

                        HStack {
                            if case .downloading = readiness {
                                Button {
                                    awaitingStepOneModelReady = false
                                    appState.cancelDownload()
                                } label: {
                                    Text("Cancel download")
                                        .font(.system(size: 13.5, weight: .medium))
                                        .foregroundStyle(WhispyTheme.inkMuted)
                                }
                                .buttonStyle(.plain)
                            } else {
                                Button {
                                    appState.shouldPresentSettings = true
                                } label: {
                                    Text("Choose another model →")
                                        .font(.system(size: 13.5, weight: .medium))
                                        .foregroundStyle(WhispyTheme.ink)
                                }
                                .buttonStyle(.plain)
                            }

                            if micDenied && modelLoaded {
                                Spacer()
                                Button {
                                    advanceStep()
                                } label: {
                                    Text("Continue anyway")
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(WhispyTheme.inkMuted)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: (micDenied && modelLoaded) ? .leading : .center)
                        .padding(.top, 14)
                    }
                    .padding(20)
                    .background(
                        Rectangle()
                            .fill(WhispyTheme.surface)
                            .overlay(
                                Rectangle()
                                    .strokeBorder(
                                        stepOneCardBorderColor(for: readiness),
                                        lineWidth: 2
                                    )
                            )
                    )
                    .padding(.top, 26)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
            }
        }
    }

    private func stepOneMicrophoneRow(micGranted: Bool) -> some View {
        HStack(spacing: 8) {
            Text("MICROPHONE")
                .monoSilkscreen(size: 9.5, weight: .semibold, color: WhispyTheme.ink)
            Spacer()
            Text(micGranted ? "GRANTED" : "NOT GRANTED")
                .monoSilkscreen(
                    size: 9.5,
                    weight: .semibold,
                    color: micGranted ? WhispyTheme.ready : WhispyTheme.danger
                )
        }
        .contentShape(Rectangle())
    }

    private func modelStatusColor(for readiness: OnboardingModelReadiness) -> Color {
        switch readiness {
        case .ready:
            return WhispyTheme.ready
        case .downloading:
            return WhispyTheme.accent
        case .loading:
            return WhispyTheme.caution
        case .failed, .notDownloaded:
            return WhispyTheme.danger
        }
    }

    private func stepOneCardBorderColor(for readiness: OnboardingModelReadiness) -> Color {
        if case .failed = readiness {
            return WhispyTheme.danger
        }
        return WhispyTheme.ink
    }

    private func stepOneButtonFill(for readiness: OnboardingModelReadiness) -> Color {
        if case .failed = readiness {
            return WhispyTheme.danger
        }
        return WhispyTheme.ink
    }

    private func modelDownloadProgressBar(progress: Double) -> some View {
        let clamped = min(max(progress, 0), 1)
        return VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle()
                        .fill(WhispyTheme.line)
                        .frame(height: 4)
                    Rectangle()
                        .fill(WhispyTheme.accent)
                        .frame(width: max(4, geo.size.width * clamped), height: 4)
                }
            }
            .frame(height: 4)

            Text("Keep Whispy open while TinyASR downloads and decompresses on-device.")
                .font(.system(size: 12.5, weight: .regular))
                .foregroundStyle(WhispyTheme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func inlineErrorBox(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(message)
                .font(.system(size: 13, weight: .medium))
                .lineSpacing(2)
                .foregroundStyle(WhispyTheme.danger)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                appState.dismissError()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(WhispyTheme.inkMuted)
                    .padding(2)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss error")
        }
        .padding(12)
        .background(WhispyTheme.surfaceMuted)
        .overlay(
            Rectangle()
                .strokeBorder(WhispyTheme.danger, lineWidth: 1.5)
        )
    }

    private func handleStepOnePrimaryAction(
        starter: SpeechModelDescriptor?,
        readiness: OnboardingModelReadiness,
        modelLoaded: Bool,
        micGranted: Bool,
        micDenied: Bool
    ) {
        // 1. If model isn't loaded yet, start download or load and STAY on Step 1 until ready.
        if !modelLoaded {
            awaitingStepOneModelReady = true
            let targetModel = appState.resolveModel(id: appState.selectedModelID) ?? starter
            if let targetModel {
                appState.selectedModelID = targetModel.id
                if appState.isValidModelOnDisk(targetModel) {
                    appState.loadModel()
                } else {
                    appState.downloadModel(targetModel)
                }
            } else {
                appState.shouldPresentSettings = true
                return
            }

            // If microphone hasn't been requested yet, request it right away in parallel with download.
            if !micGranted && !micDenied {
                requestMicrophonePermission(advanceIfModelReady: true)
            }
            return
        }

        // 2. Model IS loaded: handle microphone permission or continue cleanly to Step 2.
        if micDenied {
            openAppSettings()
            return
        }

        if micGranted {
            advanceStep()
            return
        }

        awaitingStepOneModelReady = true
        requestMicrophonePermission(advanceIfModelReady: true)
    }

    private func requestMicrophonePermission(advanceIfModelReady: Bool) {
        isRequestingMic = true
        Task {
            let granted = await AVAudioApplication.requestRecordPermission()
            await MainActor.run {
                isRequestingMic = false
                micPermissionStatus = AVAudioApplication.shared.recordPermission
                if granted {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    if advanceIfModelReady {
                        checkStepOneAutoAdvance()
                    }
                }
            }
        }
    }

    // MARK: - Step 02 · WHISPY KEYBOARD

    private var stepTwoKeyboardSetup: some View {
        let kbOn = effectiveKeyboardEnabled
        let fullAccessOn = effectiveFullAccessGranted
        let bothReady = kbOn && fullAccessOn
        let canContinue = OnboardingProgression.canContinueFromKeyboardSetup(isKeyboardEnabled: kbOn)
        let fullAccessStatusText = OnboardingProgression.stepTwoFullAccessStatusText(
            isKeyboardEnabled: kbOn,
            isFullAccessGranted: fullAccessOn
        )
        let fullAccessStatusColor: Color = fullAccessOn
            ? WhispyTheme.ready
            : (kbOn ? WhispyTheme.inkMuted : WhispyTheme.danger)

        return VStack(alignment: .leading, spacing: 0) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(OnboardingStep.keyboardSetup.silkscreenTitle)
                        .monoSilkscreen(size: 10, weight: .semibold, color: WhispyTheme.inkMuted)
                        .padding(.top, 18)

                    Text("Dictate inside\nevery app.")
                        .font(WhispyFont.hero(36))
                        .lineSpacing(1)
                        .foregroundStyle(WhispyTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 10)

                    Text("Enable Whispy Keyboard and Allow Full Access in iOS Settings so dictation appears under the globe key.")
                        .font(.system(size: 15, weight: .regular))
                        .lineSpacing(3)
                        .foregroundStyle(WhispyTheme.inkMuted)
                        .padding(.top, 10)

                    // Read-only keyboard status checklist card
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text("IOS SETTINGS → WHISPY → KEYBOARDS")
                                .monoSilkscreen(size: 9.5, weight: .medium, color: WhispyTheme.inkMuted)
                            Spacer()
                            Text(bothReady ? "2 / 2" : (kbOn ? "1 / 2" : "0 / 2"))
                                .monoSilkscreen(
                                    size: 9.5,
                                    weight: .semibold,
                                    color: bothReady ? WhispyTheme.ready : WhispyTheme.ink
                                )
                                .monospacedDigit()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(WhispyTheme.surfaceMuted)

                        Rectangle()
                            .fill(WhispyTheme.line)
                            .frame(height: 1)

                        keyboardStatusRow(
                            index: "01",
                            title: "Whispy Keyboard",
                            statusText: kbOn ? "ENABLED" : "NOT ADDED",
                            isReady: kbOn
                        )

                        Rectangle()
                            .fill(WhispyTheme.line)
                            .frame(height: 1)
                            .padding(.horizontal, 16)

                        keyboardStatusRow(
                            index: "02",
                            title: "Allow Full Access",
                            statusText: fullAccessStatusText,
                            isReady: fullAccessOn,
                            statusColor: fullAccessStatusColor
                        )

                        Rectangle()
                            .fill(WhispyTheme.line)
                            .frame(height: 1)

                        Text("Don't see Keyboards under Whispy? Open Settings → General → Keyboard → Keyboards → Add New Keyboard… → Whispy, then tap Whispy → Allow Full Access.")
                            .font(.system(size: 12.5, weight: .regular))
                            .lineSpacing(3)
                            .foregroundStyle(WhispyTheme.inkMuted)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .background(WhispyTheme.surfaceMuted)

                        if bothReady || keyboardReadyBeatActive {
                            Rectangle()
                                .fill(WhispyTheme.line)
                                .frame(height: 1)

                            HStack(spacing: 8) {
                                Text("READY · CONTINUING TO SANDBOX")
                                    .monoSilkscreen(size: 9.5, weight: .semibold, color: WhispyTheme.ready)
                                Spacer()
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 11)
                            .background(WhispyTheme.surfaceMuted)
                        }
                    }
                    .background(WhispyTheme.surface)
                    .overlay(
                        Rectangle()
                            .strokeBorder(bothReady ? WhispyTheme.ready : WhispyTheme.ink, lineWidth: 2)
                    )
                    .padding(.top, 20)

                    // Calm privacy truth block defusing Apple's standard Full Access prompt
                    Text("iOS shows a standard warning for all keyboards. Whispy has zero network access — Full Access only lets the keyboard reach Whispy's on-device engine.")
                        .font(.system(size: 13, weight: .regular))
                        .lineSpacing(3)
                        .foregroundStyle(WhispyTheme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(WhispyTheme.surfaceMuted)
                        .overlay(
                            Rectangle()
                                .strokeBorder(WhispyTheme.line, lineWidth: 1)
                        )
                        .padding(.top, 12)

                    // Primary & Secondary CTAs
                    Button {
                        if canContinue {
                            advanceStep()
                        } else {
                            openAppSettings()
                        }
                    } label: {
                        Text(OnboardingProgression.stepTwoPrimaryButtonTitle(isKeyboardEnabled: kbOn))
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(WhispyTheme.surface)
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .background(Rectangle().fill(WhispyTheme.ink))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 18)

                    if kbOn && !fullAccessOn {
                        Button {
                            openAppSettings()
                        } label: {
                            Text("Open Whispy Settings ↗")
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(WhispyTheme.inkMuted)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 4)
                    } else if !kbOn {
                        Button {
                            skipStep()
                        } label: {
                            Text("Skip for now")
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(WhispyTheme.inkMuted)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 4)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
            }
        }
    }

    private func keyboardStatusRow(
        index: String,
        title: String,
        statusText: String,
        isReady: Bool,
        statusColor: Color? = nil
    ) -> some View {
        HStack(spacing: 12) {
            Text(index)
                .font(WhispyFont.mono(11, weight: .semibold))
                .foregroundStyle(WhispyTheme.inkMuted)

            Text(title)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(WhispyTheme.ink)
                .lineLimit(1)

            Spacer(minLength: 8)

            Text(statusText)
                .monoSilkscreen(
                    size: 9.5,
                    weight: .semibold,
                    color: statusColor ?? (isReady ? WhispyTheme.ready : WhispyTheme.danger)
                )
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 15)
    }

    // MARK: - Step 03 · TEST YOUR KEYBOARD

    private var stepThreeTestKeyboard: some View {
        let starter = appState.recommendedStarterModel
        let modelLoaded = effectiveModelLoaded
        let canEnterSandbox = OnboardingProgression.canEnterLiveSandbox(isModelLoaded: modelLoaded)
        let readiness = effectiveModelReadiness(starter: starter)
        let switchedToKeyboard = effectiveKeyboardSwitched
        let dictatedSentence = progression.hasDictatedSentence(in: sandboxText)
        let isRecording = effectiveSandboxRecording

        return VStack(alignment: .leading, spacing: 0) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(OnboardingStep.testKeyboard.silkscreenTitle)
                        .monoSilkscreen(size: 10, weight: .semibold, color: WhispyTheme.inkMuted)
                        .padding(.top, 18)

                    Text(canEnterSandbox ? "Try your keyboard\nright here." : "Download TinyASR\nbefore testing.")
                        .font(WhispyFont.hero(34))
                        .lineSpacing(1)
                        .foregroundStyle(WhispyTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 10)

                    if !canEnterSandbox {
                        stepThreeModelGateCard(starter: starter, readiness: readiness)
                            .padding(.top, 20)
                    } else {
                        // 2-stage mono checklist
                        VStack(spacing: 0) {
                            sandboxChecklistRow(
                                label: "01 SWITCH WITH",
                                showGlobeIcon: true,
                                completed: switchedToKeyboard,
                                statusText: switchedToKeyboard ? "READY" : "WAITING"
                            )
                            Rectangle()
                                .fill(WhispyTheme.line)
                                .frame(height: 1)
                                .padding(.horizontal, 14)
                            sandboxChecklistRow(
                                label: "02 DICTATE A SENTENCE",
                                showGlobeIcon: false,
                                completed: dictatedSentence,
                                statusText: dictatedSentence ? "LANDED" : "WAITING"
                            )
                        }
                        .background(WhispyTheme.surfaceMuted)
                        .overlay(
                            Rectangle()
                                .strokeBorder(WhispyTheme.line, lineWidth: 1)
                        )
                        .padding(.top, 18)

                        // Auto-focused 2 px ink-framed New York serif sandbox TextField
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text("LIVE SANDBOX")
                                    .monoSilkscreen(size: 9.5, weight: .medium, color: WhispyTheme.inkMuted)
                                Spacer()
                                if !sandboxText.isEmpty {
                                    Button {
                                        sandboxText = ""
                                    } label: {
                                        Text("CLEAR")
                                            .monoSilkscreen(size: 9.5, weight: .semibold, color: WhispyTheme.inkMuted)
                                    }
                                    .buttonStyle(.plain)
                                } else {
                                    Text(isRecording ? "LISTENING" : "SERIF INPUT")
                                        .monoSilkscreen(
                                            size: 9.5,
                                            weight: .semibold,
                                            color: isRecording ? WhispyTheme.accent : WhispyTheme.inkMuted
                                        )
                                }
                            }

                            TextField(
                                "Switch with 🌐 below, then hold to speak…",
                                text: $sandboxText,
                                axis: .vertical
                            )
                            .font(WhispyFont.transcript(22))
                            .lineSpacing(5)
                            .foregroundStyle(WhispyTheme.ink)
                            .focused($isSandboxFocused)
                            .lineLimit(3...6)
                            .frame(minHeight: 92, alignment: .topLeading)
                            .submitLabel(.done)

                            Rectangle()
                                .fill(WhispyTheme.line)
                                .frame(height: 1)

                            HStack(spacing: 12) {
                                LiveBreathWaveView(
                                    audioLevel: effectiveSandboxAudioLevel,
                                    isLive: isRecording,
                                    strokeColor: WhispyTheme.ink,
                                    dotColor: dictatedSentence ? WhispyTheme.ready : WhispyTheme.accent,
                                    lineWidth: 1.6,
                                    dotSize: 4.5
                                )
                                .frame(width: 112, height: 22)

                                Spacer(minLength: 6)

                                Text(
                                    isRecording
                                        ? "LISTENING…"
                                        : (dictatedSentence ? "KEYBOARD VERIFIED" : "HOLD TO SPEAK")
                                )
                                .monoSilkscreen(
                                    size: 9.5,
                                    weight: .semibold,
                                    color: isRecording ? WhispyTheme.accent : WhispyTheme.inkMuted
                                )
                            }
                        }
                        .padding(16)
                        .background(WhispyTheme.surface)
                        .overlay(
                            Rectangle()
                                .strokeBorder(
                                    isRecording ? WhispyTheme.accent : WhispyTheme.ink,
                                    lineWidth: 2
                                )
                        )
                        .padding(.top, 14)

                        // Continue / Skip actions
                        Button {
                            isSandboxFocused = false
                            advanceStep()
                        } label: {
                            Text(dictatedSentence ? "Continue →" : "Continue")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(dictatedSentence ? WhispyTheme.surface : WhispyTheme.ink)
                                .frame(maxWidth: .infinity)
                                .frame(height: 48)
                                .background(
                                    Rectangle()
                                        .fill(dictatedSentence ? WhispyTheme.ink : WhispyTheme.surfaceMuted)
                                        .overlay(
                                            Rectangle()
                                                .strokeBorder(dictatedSentence ? WhispyTheme.ink : WhispyTheme.lineStrong, lineWidth: 1)
                                        )
                                )
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 18)

                        if !dictatedSentence {
                            Button {
                                isSandboxFocused = false
                                skipStep()
                            } label: {
                                Text("Skip sandbox")
                                    .font(.system(size: 13.5, weight: .medium))
                                    .foregroundStyle(WhispyTheme.inkMuted)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
            }
        }
    }

    private func stepThreeModelGateCard(
        starter: SpeechModelDescriptor?,
        readiness: OnboardingModelReadiness
    ) -> some View {
        let targetModel = appState.resolveModel(id: appState.selectedModelID) ?? starter
        let modelName = targetModel?.cleanDisplayName ?? "TinyASR English"
        let sizeLabel = targetModel?.formattedSize ?? "38 MB"

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(modelName)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(WhispyTheme.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 8)
                Text(readiness.statusBadgeText)
                    .monoSilkscreen(
                        size: 9.5,
                        weight: .semibold,
                        color: modelStatusColor(for: readiness)
                    )
                    .monospacedDigit()
            }

            Text(sizeLabel)
                .monoSilkscreen(size: 10, weight: .medium, color: WhispyTheme.inkMuted)
                .padding(.top, 4)

            Text("The live keyboard demo opens automatically as soon as your on-device speech model finishes downloading and loading.")
                .font(.system(size: 14, weight: .regular))
                .lineSpacing(3)
                .foregroundStyle(WhispyTheme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 12)

            if case .downloading(let progress) = readiness {
                modelDownloadProgressBar(progress: progress)
                    .padding(.top, 16)

                Button {
                    appState.cancelDownload()
                } label: {
                    Text("Cancel download")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(WhispyTheme.inkMuted)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 14)
                }
                .buttonStyle(.plain)
            } else if case .loading = readiness {
                HStack(spacing: 10) {
                    ProgressView()
                        .tint(WhispyTheme.ink)
                    Text("Loading speech model into memory…")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(WhispyTheme.ink)
                }
                .padding(.top, 18)
            } else {
                if case .failed(let message) = readiness {
                    inlineErrorBox(message)
                        .padding(.top, 14)
                }

                Button {
                    let target = appState.resolveModel(id: appState.selectedModelID) ?? starter
                    if let target {
                        appState.selectedModelID = target.id
                        if appState.isValidModelOnDisk(target) {
                            appState.loadModel()
                        } else {
                            appState.downloadModel(target)
                        }
                    } else {
                        appState.shouldPresentSettings = true
                    }
                } label: {
                    Text(stepThreeGateButtonTitle(for: readiness, starter: starter))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(WhispyTheme.surface)
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background(Rectangle().fill(stepOneButtonFill(for: readiness)))
                }
                .buttonStyle(.plain)
                .padding(.top, 18)

                Button {
                    appState.shouldPresentSettings = true
                } label: {
                    Text("Choose another model →")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(WhispyTheme.ink)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 14)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(20)
        .background(
            Rectangle()
                .fill(WhispyTheme.surface)
                .overlay(
                    Rectangle()
                        .strokeBorder(stepOneCardBorderColor(for: readiness), lineWidth: 2)
                )
        )
    }

    private func stepThreeGateButtonTitle(
        for readiness: OnboardingModelReadiness,
        starter: SpeechModelDescriptor?
    ) -> String {
        if case .failed = readiness {
            return "Retry Download"
        }
        if let target = appState.resolveModel(id: appState.selectedModelID) ?? starter,
           appState.isValidModelOnDisk(target) {
            return "Load \(target.shortLabel)"
        }
        return "Download TinyASR"
    }

    private func sandboxChecklistRow(
        label: String,
        showGlobeIcon: Bool = false,
        completed: Bool,
        statusText: String
    ) -> some View {
        HStack(spacing: 10) {
            SignalLED(
                color: completed ? WhispyTheme.ready : WhispyTheme.lineStrong.opacity(0.65),
                size: 6.5
            )
            HStack(spacing: 5) {
                Text(label)
                    .monoSilkscreen(size: 9.5, weight: .semibold, color: WhispyTheme.ink)
                if showGlobeIcon {
                    Image(systemName: "globe")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(WhispyTheme.ink)
                }
            }
            Spacer()
            Text(statusText)
                .monoSilkscreen(
                    size: 9.5,
                    weight: .semibold,
                    color: completed ? WhispyTheme.ink : WhispyTheme.inkMuted
                )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    // MARK: - Step 04 · INSTANT TRIGGER

    private var stepFourInstantTrigger: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(OnboardingStep.instantTrigger.silkscreenTitle)
                        .monoSilkscreen(size: 10, weight: .semibold, color: WhispyTheme.inkMuted)
                        .padding(.top, 18)

                    Text("One press from\nanywhere.")
                        .font(WhispyFont.hero(36))
                        .lineSpacing(1)
                        .foregroundStyle(WhispyTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 10)

                    Text("Optional: bind Whispy to hardware controls so dictation starts even when the keyboard is closed.")
                        .font(.system(size: 15, weight: .regular))
                        .lineSpacing(3)
                        .foregroundStyle(WhispyTheme.inkMuted)
                        .padding(.top, 10)

                    // Compact 1-card Polymath spec sheet
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text("HARDWARE SHORTCUTS")
                                .monoSilkscreen(size: 9.5, weight: .medium, color: WhispyTheme.inkMuted)
                            Spacer()
                            Text("OPTIONAL")
                                .monoSilkscreen(size: 9.5, weight: .medium, color: WhispyTheme.inkMuted)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(WhispyTheme.surfaceMuted)

                        Rectangle()
                            .fill(WhispyTheme.line)
                            .frame(height: 1)

                        triggerSpecRow(
                            index: "01",
                            title: "Action Button",
                            badge: "IPHONE 15 PRO+",
                            path: "Settings → Action Button → Shortcut → Toggle Whispy Dictation"
                        )

                        Rectangle()
                            .fill(WhispyTheme.line)
                            .frame(height: 1)
                            .padding(.horizontal, 16)

                        triggerSpecRow(
                            index: "02",
                            title: "Back Tap",
                            badge: "ALL IPHONES",
                            path: "Settings → Accessibility → Touch → Back Tap → Toggle Whispy Dictation"
                        )

                        Rectangle()
                            .fill(WhispyTheme.line)
                            .frame(height: 1)

                        HStack(alignment: .top, spacing: 10) {
                            SignalLED(color: WhispyTheme.accent, size: 6.5)
                                .padding(.top, 4)
                            Text("Works from any screen via Dynamic Island and Lock Screen Live Activity.")
                                .font(.system(size: 13, weight: .regular))
                                .lineSpacing(2)
                                .foregroundStyle(WhispyTheme.inkMuted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .background(WhispyTheme.surfaceMuted)
                    }
                    .background(WhispyTheme.surface)
                    .overlay(
                        Rectangle()
                            .strokeBorder(WhispyTheme.ink, lineWidth: 2)
                    )
                    .padding(.top, 22)

                    Button {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        progression.complete()
                        completeOnboarding()
                    } label: {
                        Text("Start Dictating")
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundStyle(WhispyTheme.surface)
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .background(Rectangle().fill(WhispyTheme.ink))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 24)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
            }
        }
    }

    private func triggerSpecRow(
        index: String,
        title: String,
        badge: String,
        path: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(index)
                    .font(WhispyFont.mono(11, weight: .semibold))
                    .foregroundStyle(WhispyTheme.inkMuted)
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(WhispyTheme.ink)
                Spacer()
                Text(badge)
                    .monoSilkscreen(size: 9, weight: .medium, color: WhispyTheme.inkMuted)
            }

            Text(path)
                .font(WhispyFont.mono(11, weight: .regular))
                .lineSpacing(3)
                .foregroundStyle(WhispyTheme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 15)
    }

    // MARK: - Helpers

    private func persistCurrentStepIfLive(_ step: OnboardingStep) {
        #if DEBUG
        if previewOverride != nil { return }
        #endif
        persistedStepRaw = step.rawValue
    }

    private func completeOnboarding() {
        #if DEBUG
        let isPreview = previewOverride != nil
        #else
        let isPreview = false
        #endif
        if !isPreview {
            persistedStepRaw = OnboardingStep.voiceAndMic.rawValue
            OnboardingStepStorage.clear()
        }
        onComplete()
    }

    private func advanceStep() {
        stepOneAutoAdvanceWorkItem?.cancel()
        stepOneReadyBeatActive = false
        awaitingStepOneModelReady = false
        keyboardAutoAdvanceWorkItem?.cancel()
        keyboardReadyBeatActive = false
        withAnimation(.easeInOut(duration: 0.18)) {
            progression.advance()
        }
        if progression.isCompleted {
            completeOnboarding()
        } else {
            persistCurrentStepIfLive(progression.currentStep)
        }
    }

    private func skipStep() {
        stepOneAutoAdvanceWorkItem?.cancel()
        stepOneReadyBeatActive = false
        awaitingStepOneModelReady = false
        keyboardAutoAdvanceWorkItem?.cancel()
        keyboardReadyBeatActive = false
        withAnimation(.easeInOut(duration: 0.18)) {
            progression.skipCurrentStep()
        }
        if progression.isCompleted {
            completeOnboarding()
        } else {
            persistCurrentStepIfLive(progression.currentStep)
        }
    }

    private func checkStepOneAutoAdvance() {
        #if DEBUG
        if previewOverride != nil { return }
        #endif
        guard progression.evaluateStepOneAutoAdvance(
            isMicGranted: effectiveMicGranted,
            isModelLoaded: effectiveModelLoaded,
            awaitingModelAfterCTA: awaitingStepOneModelReady
        ) else {
            return
        }

        stepOneReadyBeatActive = true
        UIImpactFeedbackGenerator(style: .light).impactOccurred()

        let workItem = DispatchWorkItem {
            stepOneReadyBeatActive = false
            awaitingStepOneModelReady = false
            withAnimation(.easeInOut(duration: 0.18)) {
                progression.advance()
            }
            persistCurrentStepIfLive(progression.currentStep)
        }
        stepOneAutoAdvanceWorkItem?.cancel()
        stepOneAutoAdvanceWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.autoAdvanceBeatSeconds,
            execute: workItem
        )
    }

    private func checkKeyboardSetupAutoAdvance() {
        #if DEBUG
        if previewOverride != nil { return }
        #endif
        guard progression.evaluateKeyboardAutoAdvance(
            isKeyboardEnabled: effectiveKeyboardEnabled,
            isFullAccessGranted: effectiveFullAccessGranted
        ) else {
            return
        }

        keyboardReadyBeatActive = true
        UIImpactFeedbackGenerator(style: .light).impactOccurred()

        let workItem = DispatchWorkItem {
            keyboardReadyBeatActive = false
            withAnimation(.easeInOut(duration: 0.18)) {
                progression.advance()
            }
            persistCurrentStepIfLive(progression.currentStep)
        }
        keyboardAutoAdvanceWorkItem?.cancel()
        keyboardAutoAdvanceWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.autoAdvanceBeatSeconds,
            execute: workItem
        )
    }

    private func focusSandboxIfLive() {
        #if DEBUG
        if previewOverride != nil { return }
        #endif
        guard currentStep == .testKeyboard else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            guard currentStep == .testKeyboard else { return }
            isSandboxFocused = true
        }
    }

    private func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}
