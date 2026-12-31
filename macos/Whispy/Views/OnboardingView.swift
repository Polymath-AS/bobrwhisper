import AppKit
import SwiftUI

// MARK: - 3-Step Onboarding Model (Pure & Unit-Testable)

enum OnboardingStep: Int, CaseIterable, Identifiable {
    case permissions = 1
    case sandbox = 2
    case ready = 3

    var id: Int { rawValue }

    var indexLabel: String {
        String(format: "%02d / %02d", rawValue, Self.allCases.count)
    }

    var silkscreenTitle: String {
        switch self {
        case .permissions: return "PERMISSIONS"
        case .sandbox: return "TRY IT RIGHT NOW"
        case .ready: return "READY"
        }
    }

    var next: OnboardingStep? {
        OnboardingStep(rawValue: rawValue + 1)
    }

    var previous: OnboardingStep? {
        OnboardingStep(rawValue: rawValue - 1)
    }
}

enum OnboardingFlowLogic {
    static let autoAdvanceBeatSeconds: TimeInterval = 0.60

    static let featuredHotkeyCombos: [String] = [
        "right_option",
        "fn",
        "option+space",
    ]

    /// True when Step 01 permissions are fully satisfied and ready to hold
    /// the 600 ms Sage Ready beat before auto-advancing to Step 02.
    static func shouldAutoAdvanceFromPermissions(
        micGranted: Bool,
        accessibilityGranted: Bool
    ) -> Bool {
        micGranted && accessibilityGranted
    }

    /// Formats the idle sandbox mono status prompt (e.g. `"HOLD ⌥ SPACE TO SPEAK"`).
    static func holdPromptLabel(for combo: String) -> String {
        let joined = HotkeyKeycaps.tokens(for: combo)
            .map { $0.uppercased() }
            .joined(separator: " ")
        return "HOLD \(joined) TO SPEAK"
    }

    /// Formats the top-bar background model download pill (`"TINYASR · 64%"`).
    static func modelDownloadPillLabel(shortName: String, progress: Double) -> String {
        let pct = max(0, min(100, Int((progress * 100.0).rounded())))
        return "\(shortName.uppercased()) · \(pct)%"
    }

    /// Mirrors a finalized transcript into the onboarding sandbox when direct
    /// AX insertion did not already populate the field (e.g. Accessibility skipped
    /// or Whispy itself was frontmost).
    static func mergedSandboxText(existing: String, finalTranscript: String) -> String {
        let cleaned = finalTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return existing }
        let trimmedExisting = existing.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedExisting.isEmpty {
            return cleaned
        }
        if trimmedExisting.hasSuffix(cleaned) {
            return existing
        }
        return trimmedExisting + " " + cleaned
    }
}

// MARK: - 3-Step Polymath × Whispy Onboarding View

struct OnboardingView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var permissions: PermissionsCoordinator
    @EnvironmentObject var launchAtLogin: LaunchAtLoginController

    @AppStorage("autoPaste") private var autoPaste: Bool = true
    @AppStorage("hotkeyCombo") private var hotkeyCombo: String = "option+space"

    @State private var currentStep: OnboardingStep
    @State private var sandboxText: String
    @State private var hasLandedInSandbox: Bool
    @State private var isHoldingAutoAdvanceBeat: Bool = false
    @State private var didAutoAdvanceOnce: Bool = false
    @State private var autoAdvanceWorkItem: DispatchWorkItem?
    @State private var lastMirroredTranscript: String = ""
    @FocusState private var isSandboxFocused: Bool

    init(
        initialStep: OnboardingStep = .permissions,
        initialSandboxText: String = "",
        initialLanded: Bool = false
    ) {
        _currentStep = State(initialValue: initialStep)
        _sandboxText = State(initialValue: initialSandboxText)
        _hasLandedInSandbox = State(initialValue: initialLanded)
    }

    var body: some View {
        VStack(spacing: 0) {
            header

            stepProgressStrip

            WhispyDivider()

            ScrollView {
                Group {
                    switch currentStep {
                    case .permissions:
                        permissionsStep
                    case .sandbox:
                        sandboxStep
                    case .ready:
                        readyStep
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 24)
                .frame(maxWidth: 600, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .background(WhispyPalette.surface)

            WhispyDivider()

            footer
        }
        .background(WhispyPalette.surface)
        .onAppear {
            permissions.refresh()
            launchAtLogin.refresh()
            appState.ensureStarterModelDownloadingIfNeeded()
            evaluatePermissionAutoAdvance()
        }
        .onDisappear {
            autoAdvanceWorkItem?.cancel()
            autoAdvanceWorkItem = nil
        }
        .onChange(of: permissions.microphone) { _, _ in
            evaluatePermissionAutoAdvance()
        }
        .onChange(of: permissions.accessibility) { _, _ in
            evaluatePermissionAutoAdvance()
        }
        .onChange(of: currentStep) { _, newStep in
            if newStep == .sandbox {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    isSandboxFocused = true
                }
            }
        }
        .onChange(of: appState.status) { _, newStatus in
            guard currentStep == .sandbox, newStatus == .ready else { return }
            let transcript = appState.lastTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !transcript.isEmpty, transcript != lastMirroredTranscript else { return }
            lastMirroredTranscript = transcript
            sandboxText = OnboardingFlowLogic.mergedSandboxText(
                existing: sandboxText,
                finalTranscript: transcript
            )
            hasLandedInSandbox = true
        }
    }

    // MARK: - Header & 01 / 03 Silkscreen Progress Bar

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            // Clearance for hiddenTitleBar traffic lights
            Color.clear.frame(width: 78, height: 1)

            WhispyAppIconMark(size: 34)

            VStack(alignment: .leading, spacing: 2) {
                WhispyWordmark(size: 17)
                Text("A Polymath product")
                    .font(WhispyFont.ui(11))
                    .foregroundStyle(WhispyPalette.inkMuted)
            }

            Spacer(minLength: 10)

            if appState.isDownloading {
                modelDownloadPill
            } else if appState.isLoadingModel {
                statusPill(led: .caution, label: "LOADING MODEL")
            } else if let loaded = appState.loadedSpeechModel {
                statusPill(led: .ready, label: "\(loaded.cleanDisplayName.uppercased()) · READY")
            }

            HStack(spacing: 6) {
                Text(currentStep.indexLabel)
                    .silkscreen(size: 10, weight: .semibold)
                    .monospacedDigit()
                    .foregroundStyle(WhispyPalette.ink)

                Text("·")
                    .silkscreen(size: 10, weight: .regular)
                    .foregroundStyle(WhispyPalette.inkMuted)

                Text(currentStep.silkscreenTitle)
                    .silkscreen(size: 10, weight: .medium)
                    .foregroundStyle(WhispyPalette.inkMuted)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(WhispyPalette.surfaceMuted)
            .overlay(
                RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp)
                    .strokeBorder(WhispyPalette.line, lineWidth: WhispyMetric.hairline)
            )
            .clipShape(RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp))
        }
        .padding(.trailing, 20)
        .padding(.vertical, 12)
        .background(WhispyPalette.surface)
    }

    private var stepProgressStrip: some View {
        HStack(spacing: 4) {
            ForEach(OnboardingStep.allCases) { step in
                Rectangle()
                    .fill(stepColor(for: step))
                    .frame(height: 2)
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
        .background(WhispyPalette.surface)
    }

    private func stepColor(for step: OnboardingStep) -> Color {
        if step.rawValue < currentStep.rawValue {
            return WhispyPalette.ready
        }
        if step == currentStep {
            return WhispyPalette.ink
        }
        return WhispyPalette.line
    }

    private var modelDownloadPill: some View {
        let label = OnboardingFlowLogic.modelDownloadPillLabel(
            shortName: appState.downloadingModelShortLabel,
            progress: appState.downloadProgress
        )
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                SignalLED(state: .live, size: 5)
                Text(label)
                    .silkscreen(size: 9.5, weight: .semibold)
                    .monospacedDigit()
                    .foregroundStyle(WhispyPalette.ink)
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle().fill(WhispyPalette.line)
                    Rectangle()
                        .fill(WhispyPalette.accent)
                        .frame(width: geo.size.width * max(0.04, min(1.0, appState.downloadProgress)))
                }
            }
            .frame(width: 96, height: 2)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(WhispyPalette.surfaceMuted)
        .overlay(
            RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp)
                .strokeBorder(WhispyPalette.line, lineWidth: WhispyMetric.hairline)
        )
        .clipShape(RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp))
    }

    private func statusPill(led: SignalLED.State, label: String) -> some View {
        HStack(spacing: 6) {
            SignalLED(state: led, size: 5.5)
            Text(label)
                .silkscreen(size: 9.5, weight: .medium)
                .foregroundStyle(WhispyPalette.inkMuted)
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(WhispyPalette.surfaceMuted)
        .overlay(
            RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp)
                .strokeBorder(WhispyPalette.line, lineWidth: WhispyMetric.hairline)
        )
        .clipShape(RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp))
    }

    // MARK: - Step 01: Permissions

    private var permissionsStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Set up local voice.")
                    .font(WhispyFont.transcript(24, weight: .regular))
                    .foregroundStyle(WhispyPalette.ink)

                Text("Everything Whispy hears stays on this Mac. Status updates automatically the moment you allow access.")
                    .font(WhispyFont.ui(12.5))
                    .foregroundStyle(WhispyPalette.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 12) {
                permissionCard(
                    index: "01",
                    title: "Microphone",
                    subtitle: "Listen only while you hold your shortcut. Audio never leaves this Mac.",
                    state: permissions.microphone,
                    requirementLabel: "REQUIRED",
                    mandatory: true,
                    actionTitle: micActionLabel,
                    action: micPrimaryAction
                )

                permissionCard(
                    index: "02",
                    title: "Accessibility",
                    subtitle: "Notice your shortcut and paste into any app.",
                    state: permissions.accessibility,
                    requirementLabel: "RECOMMENDED",
                    mandatory: false,
                    actionTitle: "Open Accessibility Settings",
                    action: { permissions.openAccessibilitySettings() }
                )

                if permissions.needsInputMonitoringRecovery {
                    permissionCard(
                        index: "03",
                        title: "Input Monitoring",
                        subtitle: "macOS also needs Input Monitoring so your global shortcut works in every app.",
                        state: permissions.inputMonitoring,
                        requirementLabel: "RECOVERY",
                        mandatory: false,
                        actionTitle: "Open Input Monitoring",
                        action: { permissions.openInputMonitoringSettings() }
                    )
                }
            }

            if isHoldingAutoAdvanceBeat {
                HStack(spacing: 7) {
                    SignalLED(state: .ready, size: 6)
                    Text("ALL PERMISSIONS GRANTED · CONTINUING TO LIVE TEST…")
                        .silkscreen(size: 9.5, weight: .semibold)
                        .foregroundStyle(WhispyPalette.ready)
                }
                .padding(.top, 2)
            } else {
                Text("POLLS AUTOMATICALLY EVERY 0.35 S · NO REFRESH NEEDED")
                    .silkscreen(size: 9.5, weight: .regular)
                    .foregroundStyle(WhispyPalette.inkMuted.opacity(0.8))
                    .padding(.top, 2)
            }
        }
    }

    private var micActionLabel: String {
        switch permissions.microphone {
        case .granted: return "Allowed"
        case .notDetermined: return "Allow Microphone"
        case .denied: return "Open Microphone Settings"
        }
    }

    private func micPrimaryAction() {
        switch permissions.microphone {
        case .notDetermined:
            permissions.requestMicrophone { _ in }
        case .denied:
            permissions.openMicrophoneSettings()
        case .granted:
            break
        }
    }

    @ViewBuilder
    private func permissionCard(
        index: String,
        title: String,
        subtitle: String,
        state: PermissionState,
        requirementLabel: String,
        mandatory: Bool,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        let isGranted = state == .granted

        HStack(alignment: .center, spacing: 14) {
            Text(index)
                .font(WhispyFont.mono(11, weight: .semibold))
                .foregroundStyle(WhispyPalette.inkMuted)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 10) {
                    Text(title)
                        .font(WhispyFont.ui(13.5, weight: .semibold))
                        .foregroundStyle(WhispyPalette.ink)

                    HStack(spacing: 5) {
                        SignalLED(
                            state: isGranted ? .ready : (mandatory ? .live : .caution),
                            size: 6
                        )
                        Text(isGranted ? "ALLOWED" : requirementLabel)
                            .silkscreen(size: 9.5, weight: .medium)
                            .foregroundStyle(
                                isGranted
                                    ? WhispyPalette.ready
                                    : (mandatory ? WhispyPalette.accent : WhispyPalette.inkMuted)
                            )
                    }
                }

                Text(subtitle)
                    .font(WhispyFont.ui(12))
                    .foregroundStyle(WhispyPalette.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 12)

            if !isGranted {
                Button(actionTitle, action: action)
                    .buttonStyle(InstrumentButtonStyle(mandatory ? .accent : .secondary, compact: true))
            }
        }
        .padding(16)
        .background(WhispyPalette.surfaceMuted)
        .overlay(
            RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp)
                .strokeBorder(
                    isGranted
                        ? WhispyPalette.ready
                        : (mandatory ? WhispyPalette.ink : WhispyPalette.lineStrong),
                    lineWidth: (!isGranted && mandatory) ? WhispyMetric.frame : WhispyMetric.hairline
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp))
    }

    // MARK: - Step 02: Try It Right Now (Live Sandbox)

    private var sandboxStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Try it right now.")
                    .font(WhispyFont.transcript(24, weight: .regular))
                    .foregroundStyle(WhispyPalette.ink)

                Text("Pick your trigger key, then hold it down and speak naturally. Double-tap to lock hands-free, or press Esc to cancel.")
                    .font(WhispyFont.ui(12.5))
                    .foregroundStyle(WhispyPalette.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Hotkey preset selector (physical KeycapView choices)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("HOTKEY PRESET")
                        .silkscreen(size: 10, weight: .semibold)
                        .foregroundStyle(WhispyPalette.inkMuted)

                    Spacer()

                    Menu {
                        ForEach(HotkeyKeycaps.allCombos, id: \.self) { combo in
                            Button {
                                hotkeyCombo = combo
                            } label: {
                                HStack {
                                    Text(HotkeyKeycaps.displayLabel(for: combo))
                                    if hotkeyCombo == combo {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        Text("MORE SHORTCUTS ▾")
                            .silkscreen(size: 9.5, weight: .medium)
                            .foregroundStyle(WhispyPalette.inkMuted)
                    }
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .fixedSize()
                }

                HStack(spacing: 8) {
                    ForEach(OnboardingFlowLogic.featuredHotkeyCombos, id: \.self) { combo in
                        hotkeyPresetButton(combo)
                    }
                }
            }

            // Single 2px ink-framed New York serif live sandbox
            VStack(spacing: 0) {
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $sandboxText)
                        .font(WhispyFont.transcript(16.5))
                        .foregroundStyle(WhispyPalette.ink)
                        .scrollContentBackground(.hidden)
                        .focused($isSandboxFocused)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 12)

                    if sandboxText.isEmpty {
                        Group {
                            if appState.isRecording, (!appState.stableTranscript.isEmpty || !appState.unstableTranscript.isEmpty) {
                                (Text(appState.stableTranscript)
                                    .foregroundColor(WhispyPalette.ink)
                                + Text(appState.unstableTranscript)
                                    .foregroundColor(WhispyPalette.ink.opacity(0.45)))
                                .font(WhispyFont.transcript(16.5))
                                .lineSpacing(4)
                            } else {
                                Text("Hold your shortcut and say anything — e.g. 'Move the design review to 3, actually make that 4.'")
                                    .font(WhispyFont.transcript(15.5))
                                    .lineSpacing(4)
                                    .foregroundStyle(WhispyPalette.inkMuted.opacity(0.75))
                            }
                        }
                        .padding(.horizontal, 17)
                        .padding(.vertical, 14)
                        .allowsHitTesting(false)
                    }
                }
                .frame(height: 124)
                .background(WhispyPalette.surface)

                WhispyDivider()

                // Live Breath Wave + Mono Status Bar
                HStack(spacing: 12) {
                    HStack(spacing: 6) {
                        SignalLED(state: sandboxLEDState, size: 6)

                        Text(sandboxStatusText)
                            .silkscreen(size: 9.5, weight: .semibold)
                            .monospacedDigit()
                            .foregroundStyle(sandboxStatusColor)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    LiveBreathWaveView(
                        audioLevel: appState.audioLevel,
                        isLive: appState.isRecording,
                        isSettling: appState.status == .transcribing || appState.status == .formatting,
                        strokeColor: WhispyPalette.ink,
                        dotColor: WhispyPalette.accent,
                        lineWidth: 1.5
                    )
                    .frame(width: 112, height: 18)

                    Button {
                        if appState.isRecording {
                            appState.stopRecording()
                        } else {
                            appState.startRecording()
                        }
                    } label: {
                        Text(appState.isRecording ? "Stop" : "Record")
                    }
                    .buttonStyle(InstrumentButtonStyle(appState.isRecording ? .accent : .secondary, compact: true))
                    .disabled(appState.status == .transcribing || appState.status == .formatting || appState.isLoadingModel)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(WhispyPalette.surfaceMuted)
            }
            .overlay(
                RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp)
                    .strokeBorder(
                        appState.isRecording ? WhispyPalette.accent : WhispyPalette.ink,
                        lineWidth: WhispyMetric.frame
                    )
            )
            .clipShape(RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp))

            if appState.isDownloading {
                let pct = Int((appState.downloadProgress * 100).rounded())
                HStack(spacing: 6) {
                    SignalLED(state: .caution, size: 6)
                    Text("MODEL DOWNLOADING (\(pct)%) — READY IN A MOMENT")
                        .silkscreen(size: 9.5, weight: .medium)
                        .monospacedDigit()
                        .foregroundStyle(WhispyPalette.inkMuted)
                }
            } else if !permissions.accessibilityGranted {
                Text("ACCESSIBILITY SKIPPED · TRANSCRIPTS MIRROR HERE AUTOMATICALLY AND COPY TO YOUR CLIPBOARD.")
                    .silkscreen(size: 9.5, weight: .regular)
                    .foregroundStyle(WhispyPalette.inkMuted)
            }
        }
    }

    private func hotkeyPresetButton(_ combo: String) -> some View {
        let isSelected = hotkeyCombo == combo
        return Button {
            hotkeyCombo = combo
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    ForEach(HotkeyKeycaps.tokens(for: combo), id: \.self) { token in
                        KeycapView(label: token, fontSize: 10.5)
                    }
                    Spacer(minLength: 4)
                    if isSelected {
                        SignalLED(state: .live, size: 5.5)
                    }
                }

                Text(presetCaption(for: combo))
                    .silkscreen(size: 9, weight: isSelected ? .semibold : .regular)
                    .foregroundStyle(isSelected ? WhispyPalette.ink : WhispyPalette.inkMuted)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? WhispyPalette.surface : WhispyPalette.surfaceMuted)
            .overlay(
                RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp)
                    .strokeBorder(
                        isSelected ? WhispyPalette.ink : WhispyPalette.line,
                        lineWidth: isSelected ? WhispyMetric.frame : WhispyMetric.hairline
                    )
            )
            .clipShape(RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func presetCaption(for combo: String) -> String {
        switch combo {
        case "right_option": return "SINGLE KEY"
        case "fn": return "GLOBE / FN"
        case "option+space": return "CLASSIC CHORD"
        default: return "CUSTOM"
        }
    }

    private var sandboxLEDState: SignalLED.State {
        if appState.isRecording { return .live }
        if appState.status == .transcribing || appState.status == .formatting { return .caution }
        if hasLandedInSandbox { return .ready }
        return .muted
    }

    private var sandboxStatusColor: Color {
        if appState.isRecording { return WhispyPalette.accent }
        if hasLandedInSandbox { return WhispyPalette.ready }
        return WhispyPalette.inkMuted
    }

    private var sandboxStatusText: String {
        if appState.isRecording {
            let elapsed = String(format: "%02d:%02d", appState.recordingElapsedSeconds / 60, appState.recordingElapsedSeconds % 60)
            return appState.isRecordingLocked ? "LOCKED \(elapsed)" : "LISTENING \(elapsed)"
        }
        if appState.status == .transcribing || appState.status == .formatting {
            return "SETTLING"
        }
        if hasLandedInSandbox {
            let words = sandboxText.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
            return "LANDED · \(words) W"
        }
        return OnboardingFlowLogic.holdPromptLabel(for: hotkeyCombo)
    }

    // MARK: - Step 03: Ready (Hardware Spec Summary)

    private var readyStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 16) {
                BreathGlyphView(
                    strokeColor: WhispyPalette.ink,
                    dotColor: WhispyPalette.accent,
                    lineWidth: 2,
                    dotDiameter: 5
                )
                .frame(width: 64, height: 26)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Whispy is ready.")
                        .font(WhispyFont.transcript(24, weight: .regular))
                        .foregroundStyle(WhispyPalette.ink)

                    Text("It lives quietly in your menu bar. Press your shortcut in any app whenever you want to speak.")
                        .font(WhispyFont.ui(12.5))
                        .foregroundStyle(WhispyPalette.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            WhispySection("HARDWARE SPEC") {
                specRow(title: "Active model") {
                    HStack(spacing: 6) {
                        SignalLED(state: appState.isModelLoaded ? .ready : .caution, size: 6)
                        Text(activeModelSummary)
                            .font(WhispyFont.mono(11.5, weight: .medium))
                            .foregroundStyle(WhispyPalette.ink)
                    }
                }

                WhispyDivider().padding(.horizontal, 16)

                specRow(title: "Dictation shortcut") {
                    HStack(spacing: 4) {
                        ForEach(HotkeyKeycaps.tokens(for: hotkeyCombo), id: \.self) { token in
                            KeycapView(label: token, fontSize: 10.5)
                        }
                    }
                }

                WhispyDivider().padding(.horizontal, 16)

                specRow(title: "Paste last dictation") {
                    HStack(spacing: 4) {
                        KeycapView(label: "⌥", fontSize: 10.5)
                        KeycapView(label: "⇧", fontSize: 10.5)
                        KeycapView(label: "V", fontSize: 10.5)
                    }
                }

                WhispyDivider().padding(.horizontal, 16)

                Toggle(
                    isOn: Binding(
                        get: { launchAtLogin.isEnabled },
                        set: { newValue in
                            launchAtLogin.setEnabled(newValue) { warning in
                                appState.presentWarning(warning)
                            }
                        }
                    )
                ) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Launch at login")
                            .font(WhispyFont.ui(12.5, weight: .regular))
                            .foregroundStyle(WhispyPalette.ink)
                        Text("Start Whispy automatically when you sign in")
                            .font(WhispyFont.ui(11))
                            .foregroundStyle(WhispyPalette.inkMuted)
                    }
                }
                .toggleStyle(InstrumentToggleStyle())
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
        }
    }

    private var activeModelSummary: String {
        if let loaded = appState.loadedSpeechModel {
            return loaded.cleanDisplayName
        }
        if appState.isDownloading {
            let pct = Int((appState.downloadProgress * 100).rounded())
            return "Downloading (\(pct)%)"
        }
        return appState.resolveModel(id: appState.selectedModelID)?.cleanDisplayName ?? "TinyASR English"
    }

    private func specRow<Trailing: View>(
        title: String,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack {
            Text(title)
                .font(WhispyFont.ui(12.5))
                .foregroundStyle(WhispyPalette.ink)
            Spacer()
            trailing()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 10) {
            PolymathMakerMark()

            Spacer()

            switch currentStep {
            case .permissions:
                if permissions.micGranted && !permissions.accessibilityGranted {
                    Button("Skip Accessibility") {
                        autoPaste = false
                        advanceTo(.sandbox)
                    }
                    .buttonStyle(InstrumentButtonStyle(.secondary, compact: true))
                }

                Button("Quit") {
                    NSApplication.shared.terminate(nil)
                }
                .buttonStyle(InstrumentButtonStyle(.secondary, compact: true))

                Button("Continue") {
                    advanceTo(.sandbox)
                }
                .buttonStyle(InstrumentButtonStyle(.accent, compact: true))
                .keyboardShortcut(.defaultAction)
                .disabled(!permissions.micGranted)

            case .sandbox:
                Button("Back") {
                    advanceTo(.permissions)
                }
                .buttonStyle(InstrumentButtonStyle(.secondary, compact: true))

                if !hasLandedInSandbox {
                    Button("Skip") {
                        advanceTo(.ready)
                    }
                    .buttonStyle(InstrumentButtonStyle(.secondary, compact: true))
                }

                Button("Continue") {
                    advanceTo(.ready)
                }
                .buttonStyle(InstrumentButtonStyle(hasLandedInSandbox ? .accent : .ink, compact: true))
                .keyboardShortcut(.defaultAction)

            case .ready:
                Button("Try again") {
                    sandboxText = ""
                    hasLandedInSandbox = false
                    lastMirroredTranscript = ""
                    advanceTo(.sandbox)
                }
                .buttonStyle(InstrumentButtonStyle(.secondary, compact: true))

                Button("Open Logbook") {
                    permissions.finishOnboarding()
                }
                .buttonStyle(InstrumentButtonStyle(.accent, compact: true))
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(WhispyPalette.surface)
    }

    // MARK: - Step Transitions & 600 ms Sage Ready Auto-Advance

    private func advanceTo(_ step: OnboardingStep) {
        autoAdvanceWorkItem?.cancel()
        autoAdvanceWorkItem = nil
        isHoldingAutoAdvanceBeat = false
        withAnimation(.easeOut(duration: 0.16)) {
            currentStep = step
        }
    }

    private func evaluatePermissionAutoAdvance() {
        guard currentStep == .permissions, !didAutoAdvanceOnce else { return }
        guard OnboardingFlowLogic.shouldAutoAdvanceFromPermissions(
            micGranted: permissions.micGranted,
            accessibilityGranted: permissions.accessibilityGranted
        ) else {
            autoAdvanceWorkItem?.cancel()
            autoAdvanceWorkItem = nil
            isHoldingAutoAdvanceBeat = false
            return
        }

        guard autoAdvanceWorkItem == nil else { return }
        isHoldingAutoAdvanceBeat = true
        let work = DispatchWorkItem {
            didAutoAdvanceOnce = true
            isHoldingAutoAdvanceBeat = false
            autoAdvanceWorkItem = nil
            withAnimation(.easeOut(duration: 0.16)) {
                currentStep = .sandbox
            }
        }
        autoAdvanceWorkItem = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + OnboardingFlowLogic.autoAdvanceBeatSeconds,
            execute: work
        )
    }
}

#Preview {
    OnboardingView()
        .environmentObject(AppState())
        .environmentObject(PermissionsCoordinator(observeSystem: false))
        .environmentObject(LaunchAtLoginController(observeActivation: false))
}
