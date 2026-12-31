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
        case .voiceAndMic: return "01 · VOICE & MIC"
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

/// Pure, unit-tested progression controller for Whispy's 4-step iOS onboarding flow.
public struct OnboardingProgression: Equatable, Sendable {
    public private(set) var currentStep: OnboardingStep
    public private(set) var isCompleted: Bool = false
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

    let onComplete: () -> Void
    #if DEBUG
    private let previewOverride: OnboardingPreviewOverride?
    #endif

    @State private var progression: OnboardingProgression
    @State private var micPermissionStatus: AVAudioApplication.recordPermission = AVAudioApplication.shared.recordPermission
    @State private var isRequestingMic: Bool = false
    @State private var keyboardReadyBeatActive: Bool = false
    @State private var keyboardAutoAdvanceWorkItem: DispatchWorkItem?
    @State private var sandboxText: String = ""
    @FocusState private var isSandboxFocused: Bool

    private static let autoAdvanceBeatSeconds: TimeInterval = 0.60

    init(
        initialStep: OnboardingStep = .voiceAndMic,
        onComplete: @escaping () -> Void
    ) {
        self.onComplete = onComplete
        self._progression = State(initialValue: OnboardingProgression(initialStep: initialStep))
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

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            topProgressChrome

            if let progress = effectiveDownloadProgress {
                backgroundDownloadStrip(progress: progress, badge: effectiveDownloadBadge)
                    .padding(.horizontal, 24)
                    .padding(.top, 10)
            } else if appState.isLoadingModel && currentStep != .voiceAndMic {
                backgroundLoadingStrip
                    .padding(.horizontal, 24)
                    .padding(.top, 10)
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
            if currentStep == .testKeyboard {
                focusSandboxIfLive()
            }
        }
        .onDisappear {
            keyboardAutoAdvanceWorkItem?.cancel()
            keyboardAutoAdvanceWorkItem = nil
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            micPermissionStatus = AVAudioApplication.shared.recordPermission
            appState.refreshKeyboardInstallationStatus()
            checkKeyboardSetupAutoAdvance()
        }
        .onChange(of: appState.isKeyboardEnabled) { _, _ in
            checkKeyboardSetupAutoAdvance()
        }
        .onChange(of: appState.isKeyboardFullAccessGranted) { _, _ in
            checkKeyboardSetupAutoAdvance()
        }
        .onChange(of: progression.currentStep) { _, newStep in
            if newStep == .testKeyboard {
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

    // MARK: - Step 01 · VOICE & MIC

    private var stepOneVoiceAndMic: some View {
        let starter = appState.recommendedStarterModel
        let modelName = starter?.cleanDisplayName ?? "TinyASR English"
        let specLine = starter?.specLineText ?? "38 MB · OFFLINE · STREAMING"
        let speed = starter?.speedPips ?? 5
        let accuracy = starter?.accuracyPips ?? 4
        let memory = starter?.memoryPips ?? 5
        let modelReadyOrActive = appState.isModelLoaded
            || appState.isLoadingModel
            || appState.isDownloading
            || (starter.map { appState.modelExists($0) } ?? false)
        let micGranted = micPermissionStatus == .granted
        let micDenied = micPermissionStatus == .denied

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
                        HStack {
                            Text("YOUR FIRST VOICE")
                                .monoSilkscreen(size: 9.5, weight: .medium, color: WhispyTheme.inkMuted)
                            Spacer()
                            Text(modelReadyOrActive ? "READY" : "RECOMMENDED")
                                .monoSilkscreen(
                                    size: 9.5,
                                    weight: .semibold,
                                    color: modelReadyOrActive ? WhispyTheme.ink : WhispyTheme.inkMuted
                                )
                        }

                        Text(modelName)
                            .font(.system(size: 21, weight: .semibold))
                            .foregroundStyle(WhispyTheme.ink)
                            .padding(.top, 10)

                        Text(specLine)
                            .monoSilkscreen(size: 10, weight: .medium, color: WhispyTheme.inkMuted)
                            .padding(.top, 4)

                        Rectangle()
                            .fill(WhispyTheme.line)
                            .frame(height: 1)
                            .padding(.vertical, 16)

                        HStack(alignment: .top, spacing: 0) {
                            SpecMeterView(label: "SPEED", filledCount: speed)
                            Spacer(minLength: 10)
                            SpecMeterView(label: "ACCURACY", filledCount: accuracy)
                            Spacer(minLength: 10)
                            SpecMeterView(label: "MEMORY", filledCount: memory)
                        }

                        Rectangle()
                            .fill(WhispyTheme.line)
                            .frame(height: 1)
                            .padding(.vertical, 16)

                        HStack(spacing: 8) {
                            SignalLED(
                                color: micGranted ? WhispyTheme.ready : (micDenied ? WhispyTheme.danger : WhispyTheme.caution),
                                size: 6.5
                            )
                            Text("MICROPHONE")
                                .monoSilkscreen(size: 9.5, weight: .semibold, color: WhispyTheme.ink)
                            Spacer()
                            Text(micGranted ? "GRANTED" : (micDenied ? "DENIED" : "REQUIRED"))
                                .monoSilkscreen(
                                    size: 9.5,
                                    weight: .semibold,
                                    color: micGranted ? WhispyTheme.inkMuted : (micDenied ? WhispyTheme.danger : WhispyTheme.inkMuted)
                                )
                        }

                        if micDenied {
                            Text("Enable Microphone access in iOS Settings to dictate.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(WhispyTheme.danger)
                                .padding(.top, 8)
                        }

                        Button {
                            handleStepOnePrimaryAction(
                                starter: starter,
                                modelReadyOrActive: modelReadyOrActive,
                                micGranted: micGranted,
                                micDenied: micDenied
                            )
                        } label: {
                            HStack(spacing: 9) {
                                if isRequestingMic {
                                    ProgressView()
                                        .tint(WhispyTheme.surface)
                                } else {
                                    SignalLED(color: micGranted ? WhispyTheme.ready : WhispyTheme.accent, size: 7)
                                }
                                Text(stepOneButtonTitle(modelReadyOrActive: modelReadyOrActive, micGranted: micGranted, micDenied: micDenied))
                                    .font(.system(size: 15, weight: .semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.88)
                            }
                            .foregroundStyle(WhispyTheme.surface)
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .background(Rectangle().fill(WhispyTheme.ink))
                        }
                        .buttonStyle(.plain)
                        .disabled(isRequestingMic)
                        .padding(.top, 18)

                        HStack {
                            Button {
                                appState.shouldPresentSettings = true
                            } label: {
                                Text("Choose another voice →")
                                    .font(.system(size: 13.5, weight: .medium))
                                    .foregroundStyle(WhispyTheme.ink)
                            }
                            .buttonStyle(.plain)

                            if micDenied {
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
                        .frame(maxWidth: .infinity, alignment: micDenied ? .leading : .center)
                        .padding(.top, 14)
                    }
                    .padding(20)
                    .background(
                        Rectangle()
                            .fill(WhispyTheme.surface)
                            .overlay(
                                Rectangle()
                                    .strokeBorder(WhispyTheme.ink, lineWidth: 2)
                            )
                    )
                    .padding(.top, 26)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
            }

            quietOnDeviceFooter
        }
    }

    private func stepOneButtonTitle(
        modelReadyOrActive: Bool,
        micGranted: Bool,
        micDenied: Bool
    ) -> String {
        if micDenied {
            return "Open Settings for Mic ↗"
        }
        if micGranted && modelReadyOrActive {
            return "Continue →"
        }
        if modelReadyOrActive {
            return "Allow Mic & Continue"
        }
        return "Download & Allow Mic"
    }

    private func handleStepOnePrimaryAction(
        starter: SpeechModelDescriptor?,
        modelReadyOrActive: Bool,
        micGranted: Bool,
        micDenied: Bool
    ) {
        // Kick off starter model download in parallel immediately if not already installed/downloading.
        if !modelReadyOrActive, let starter {
            appState.selectedModelID = starter.id
            appState.downloadModel(starter)
        } else if !appState.isModelLoaded, !appState.isLoadingModel, !appState.isDownloading,
                  let starter, appState.modelExists(starter) {
            appState.selectedModelID = starter.id
            appState.loadModel()
        }

        if micDenied {
            openAppSettings()
            return
        }

        if micGranted {
            advanceStep()
            return
        }

        isRequestingMic = true
        Task {
            let granted = await AVAudioApplication.requestRecordPermission()
            await MainActor.run {
                isRequestingMic = false
                micPermissionStatus = AVAudioApplication.shared.recordPermission
                if granted {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    advanceStep()
                }
            }
        }
    }

    // MARK: - Step 02 · WHISPY KEYBOARD

    private var stepTwoKeyboardSetup: some View {
        let kbOn = effectiveKeyboardEnabled
        let fullAccessOn = effectiveFullAccessGranted
        let bothReady = kbOn && fullAccessOn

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

                    Text("Turn on two switches in iOS Settings so Whispy Keyboard appears under the globe key.")
                        .font(.system(size: 15, weight: .regular))
                        .lineSpacing(3)
                        .foregroundStyle(WhispyTheme.inkMuted)
                        .padding(.top, 10)

                    // Stark 2-row hardware schematic card
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text("IOS SETTINGS → WHISPY → KEYBOARDS")
                                .monoSilkscreen(size: 9.5, weight: .medium, color: WhispyTheme.inkMuted)
                            Spacer()
                            Text(bothReady ? "2 / 2" : (kbOn ? "1 / 2" : "0 / 2"))
                                .monoSilkscreen(size: 9.5, weight: .semibold, color: WhispyTheme.ink)
                                .monospacedDigit()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(WhispyTheme.surfaceMuted)

                        Rectangle()
                            .fill(WhispyTheme.line)
                            .frame(height: 1)

                        schematicToggleRow(
                            index: "01",
                            title: "Keyboards → Whispy",
                            isEnabled: kbOn
                        )

                        Rectangle()
                            .fill(WhispyTheme.line)
                            .frame(height: 1)
                            .padding(.horizontal, 16)

                        schematicToggleRow(
                            index: "02",
                            title: "Allow Full Access",
                            isEnabled: fullAccessOn
                        )

                        if bothReady || keyboardReadyBeatActive {
                            Rectangle()
                                .fill(WhispyTheme.line)
                                .frame(height: 1)

                            HStack(spacing: 8) {
                                SignalLED(color: WhispyTheme.ready, size: 7)
                                Text("READY · CONTINUING TO SANDBOX")
                                    .monoSilkscreen(size: 9.5, weight: .semibold, color: WhispyTheme.ink)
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
                    .padding(.top, 22)

                    // Calm privacy truth block defusing Apple's standard Full Access prompt
                    HStack(alignment: .top, spacing: 10) {
                        SignalLED(color: WhispyTheme.ready, size: 6)
                            .padding(.top, 5)
                        Text("iOS shows a standard warning for all keyboards. Whispy has zero network access — Full Access only lets the keyboard reach Whispy's on-device engine.")
                            .font(.system(size: 13, weight: .regular))
                            .lineSpacing(3)
                            .foregroundStyle(WhispyTheme.inkMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(WhispyTheme.surfaceMuted)
                    .overlay(
                        Rectangle()
                            .strokeBorder(WhispyTheme.line, lineWidth: 1)
                    )
                    .padding(.top, 14)

                    // Primary & Secondary CTAs
                    Button {
                        if bothReady {
                            advanceStep()
                        } else {
                            openAppSettings()
                        }
                    } label: {
                        HStack(spacing: 9) {
                            SignalLED(color: bothReady ? WhispyTheme.ready : WhispyTheme.accent, size: 7)
                            Text(bothReady ? "Continue →" : "Open Whispy Settings ↗")
                                .font(.system(size: 15, weight: .semibold))
                        }
                        .foregroundStyle(WhispyTheme.surface)
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background(Rectangle().fill(WhispyTheme.ink))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 22)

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
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
            }

            quietOnDeviceFooter
        }
    }

    private func schematicToggleRow(
        index: String,
        title: String,
        isEnabled: Bool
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

            HStack(spacing: 7) {
                SignalLED(color: isEnabled ? WhispyTheme.ready : WhispyTheme.lineStrong.opacity(0.6), size: 6)
                Text(isEnabled ? "ON" : "OFF")
                    .monoSilkscreen(size: 9.5, weight: .semibold, color: isEnabled ? WhispyTheme.ink : WhispyTheme.inkMuted)

                // Miniature stark hardware toggle schematic
                ZStack(alignment: isEnabled ? .trailing : .leading) {
                    Capsule()
                        .fill(isEnabled ? WhispyTheme.ink : WhispyTheme.surfaceMuted)
                        .frame(width: 34, height: 18)
                        .overlay(
                            Capsule()
                                .strokeBorder(isEnabled ? WhispyTheme.ink : WhispyTheme.lineStrong, lineWidth: 1)
                        )
                    Circle()
                        .fill(isEnabled ? WhispyTheme.ready : WhispyTheme.surface)
                        .overlay(
                            Circle()
                                .strokeBorder(isEnabled ? Color.clear : WhispyTheme.lineStrong, lineWidth: 0.5)
                        )
                        .frame(width: 12, height: 12)
                        .padding(3)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 16)
    }

    // MARK: - Step 03 · TEST YOUR KEYBOARD

    private var stepThreeTestKeyboard: some View {
        let switchedToKeyboard = effectiveKeyboardSwitched
        let dictatedSentence = progression.hasDictatedSentence(in: sandboxText)
        let isRecording = effectiveSandboxRecording

        return VStack(alignment: .leading, spacing: 0) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(OnboardingStep.testKeyboard.silkscreenTitle)
                        .monoSilkscreen(size: 10, weight: .semibold, color: WhispyTheme.inkMuted)
                        .padding(.top, 18)

                    Text("Try your keyboard\nright here.")
                        .font(WhispyFont.hero(34))
                        .lineSpacing(1)
                        .foregroundStyle(WhispyTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 10)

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
                        HStack(spacing: 9) {
                            SignalLED(color: dictatedSentence ? WhispyTheme.ready : WhispyTheme.accent, size: 7)
                            Text(dictatedSentence ? "Continue →" : "Continue")
                                .font(.system(size: 15, weight: .semibold))
                        }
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
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
            }

            quietOnDeviceFooter
        }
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
                        onComplete()
                    } label: {
                        HStack(spacing: 9) {
                            SignalLED(color: WhispyTheme.accent, size: 7)
                            Text("Start Dictating")
                                .font(.system(size: 15.5, weight: .semibold))
                        }
                        .foregroundStyle(WhispyTheme.surface)
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background(Rectangle().fill(WhispyTheme.ink))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 24)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
            }

            quietOnDeviceFooter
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

    private var quietOnDeviceFooter: some View {
        HStack(spacing: 8) {
            SignalLED(color: WhispyTheme.ready, size: 6)
            Text("ON-DEVICE · NOTHING LEAVES THIS PHONE")
                .monoSilkscreen(size: 9.5, weight: .medium, color: WhispyTheme.inkMuted)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.bottom, 16)
        .padding(.top, 6)
    }

    private func advanceStep() {
        keyboardAutoAdvanceWorkItem?.cancel()
        keyboardReadyBeatActive = false
        withAnimation(.easeInOut(duration: 0.18)) {
            progression.advance()
        }
        if progression.isCompleted {
            onComplete()
        }
    }

    private func skipStep() {
        keyboardAutoAdvanceWorkItem?.cancel()
        keyboardReadyBeatActive = false
        withAnimation(.easeInOut(duration: 0.18)) {
            progression.skipCurrentStep()
        }
        if progression.isCompleted {
            onComplete()
        }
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
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            isSandboxFocused = true
        }
    }

    private func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}
