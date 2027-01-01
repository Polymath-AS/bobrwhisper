import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject var appState: AppState
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding: Bool = false
    @State private var copiedEntryID: UUID?
    @State private var copiedLatest: Bool = false
    @State private var showingHistory: Bool = false
    @State private var hasAppliedLaunchArguments: Bool = false
    @State private var thumbGesture = RecorderThumbGesture()
    @GestureState private var isThumbDragActive: Bool = false
    #if DEBUG
    @State private var debugShowcaseSurface: DebugShowcaseSurface?
    @State private var debugOnboardingPreview: OnboardingPreviewOverride?
    @State private var debugLockHoldingPreview: Bool = false
    #endif

    private var showOnboardingState: Bool {
        !hasCompletedOnboarding
    }

    var body: some View {
        ZStack {
            WhispyTheme.surface
                .ignoresSafeArea()

            #if DEBUG
            if let surface = debugShowcaseSurface {
                DebugShowcaseHostView(surface: surface)
            } else if let onboardingPreview = debugOnboardingPreview {
                OnboardingFlowView(previewOverride: onboardingPreview) {
                    debugOnboardingPreview = nil
                    hasCompletedOnboarding = true
                }
            } else if showOnboardingState {
                OnboardingFlowView {
                    OnboardingStepStorage.clear()
                    hasCompletedOnboarding = true
                }
            } else {
                recorderScreen
            }
            #else
            if showOnboardingState {
                OnboardingFlowView {
                    OnboardingStepStorage.clear()
                    hasCompletedOnboarding = true
                }
            } else {
                recorderScreen
            }
            #endif
        }
        .sheet(isPresented: $appState.shouldPresentSettings) {
            SettingsView()
                .environmentObject(appState)
        }
        .sheet(isPresented: $showingHistory) {
            TranscriptHistorySheet(
                copiedEntryID: $copiedEntryID,
                onCopy: { text, id in copyWithFeedback(text, entryID: id) }
            )
            .environmentObject(appState)
        }
        .onAppear {
            appState.createApp()
            if !hasAppliedLaunchArguments {
                hasAppliedLaunchArguments = true
                let args = ProcessInfo.processInfo.arguments
                if args.contains("-open-settings") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                        appState.shouldPresentSettings = true
                    }
                }
                #if DEBUG
                if args.contains("-preview-main-ready") {
                    hasCompletedOnboarding = true
                    DispatchQueue.main.async {
                        appState.applyMainIdlePreviewState()
                    }
                } else if args.contains("-preview-holding-lock") {
                    hasCompletedOnboarding = true
                    debugLockHoldingPreview = true
                    DispatchQueue.main.async {
                        appState.applyLiveRecorderPreviewState(startSystemLiveActivity: false)
                        _ = thumbGesture.touchDown(at: 0, isCurrentlyRecording: false)
                        _ = thumbGesture.dragChanged(translationX: -28, at: 0.4)
                    }
                } else if args.contains("-preview-recorder-live") {
                    hasCompletedOnboarding = true
                    DispatchQueue.main.async {
                        appState.applyLiveRecorderPreviewState(startSystemLiveActivity: true)
                    }
                } else if args.contains("-preview-keyboard-live") {
                    debugShowcaseSurface = .keyboardLive
                } else if args.contains("-preview-live-activity-showcase") {
                    debugShowcaseSurface = .liveActivityShowcase
                } else if args.contains("-preview-live-activity-lockscreen") {
                    debugShowcaseSurface = .lockScreenLiveActivity
                } else if args.contains("-preview-dynamic-island-expanded") {
                    debugShowcaseSurface = .dynamicIslandExpanded
                } else if args.contains("-preview-dynamic-island-compact") {
                    debugShowcaseSurface = .dynamicIslandCompact
                } else if args.contains("-preview-onboarding-1-downloading") {
                    debugOnboardingPreview = OnboardingPreviewOverride(
                        step: .voiceAndMic,
                        isModelReady: false,
                        isMicGranted: true,
                        downloadProgress: 0.42,
                        downloadModelBadge: "TINYASR"
                    )
                } else if args.contains("-preview-onboarding-1-ready") {
                    debugOnboardingPreview = OnboardingPreviewOverride(
                        step: .voiceAndMic,
                        isModelReady: true,
                        isMicGranted: true
                    )
                } else if args.contains("-preview-onboarding-1-failed") {
                    debugOnboardingPreview = OnboardingPreviewOverride(
                        step: .voiceAndMic,
                        isModelReady: false,
                        modelErrorMessage: "Download failed: The Internet connection appears to be offline.",
                        isMicGranted: true
                    )
                } else if args.contains("-preview-onboarding-1") {
                    debugOnboardingPreview = OnboardingPreviewOverride(
                        step: .voiceAndMic,
                        isModelReady: false,
                        isMicGranted: false
                    )
                } else if args.contains("-preview-onboarding-2") {
                    debugOnboardingPreview = OnboardingPreviewOverride(
                        step: .keyboardSetup,
                        isModelReady: true,
                        isKeyboardEnabled: true,
                        isKeyboardFullAccessGranted: false
                    )
                } else if args.contains("-preview-onboarding-3-gated") {
                    debugOnboardingPreview = OnboardingPreviewOverride(
                        step: .testKeyboard,
                        isModelReady: false,
                        downloadProgress: 0.42,
                        downloadModelBadge: "TINYASR"
                    )
                } else if args.contains("-preview-onboarding-3") {
                    debugOnboardingPreview = OnboardingPreviewOverride(
                        step: .testKeyboard,
                        isModelReady: true,
                        downloadProgress: nil,
                        keyboardSwitchedInSandbox: true,
                        sandboxText: "Meeting moved to Thursday at ten — send the slides before lunch.",
                        isRecordingSandbox: false,
                        sandboxAudioLevel: 0.0
                    )
                } else if args.contains("-preview-onboarding-4") {
                    debugOnboardingPreview = OnboardingPreviewOverride(step: .instantTrigger, isModelReady: true)
                }
                #endif
            }
        }
    }

    // MARK: - Panel A: Setup / Spec-Sheet Screen

    private var setupScreen: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Top bar: whispy. + sliders settings button
            HStack {
                WhispyWordmark(size: 22)
                Spacer()
                Button {
                    appState.shouldPresentSettings = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 18, weight: .regular))
                        .foregroundStyle(WhispyTheme.ink)
                        .frame(width: 36, height: 36, alignment: .trailing)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Settings")
            }
            .padding(.horizontal, 24)
            .padding(.top, 14)
            .padding(.bottom, 22)

            GeometryReader { geo in
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        if let error = appState.errorMessage, !error.isEmpty {
                            errorStrip(error)
                                .padding(.bottom, 16)
                        }
                        if let warning = appState.warningMessage {
                            warningStrip(warning)
                                .padding(.bottom, 16)
                        }

                        Text("Speak.\nIt stays here.")
                            .font(WhispyFont.hero(40))
                            .lineSpacing(1)
                            .foregroundStyle(WhispyTheme.ink)
                            .fixedSize(horizontal: false, vertical: true)

                        Text("Private dictation that runs entirely on your iPhone, in Whispy and in every app.")
                            .font(.system(size: 15, weight: .regular))
                            .lineSpacing(3)
                            .foregroundStyle(WhispyTheme.inkMuted)
                            .padding(.top, 14)

                        Spacer(minLength: 28)

                        specSheetSetupCard
                            .padding(.bottom, 24)
                    }
                    .padding(.horizontal, 24)
                    .frame(minHeight: geo.size.height, alignment: .topLeading)
                }
            }
        }
    }

    private var specSheetSetupCard: some View {
        let starter = appState.recommendedStarterModel
        let modelName = starter?.cleanDisplayName ?? "TinyASR English"
        let sizeLabel = starter?.formattedSize ?? "38 MB"
        let modelReady = appState.isModelLoaded || (starter.map { appState.modelExists($0) } ?? false)
        let downloadingName = appState.downloadingModelID
            .flatMap { appState.resolveModel(id: $0)?.cleanDisplayName }
            ?? modelName

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(modelName)
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(WhispyTheme.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 8)
                Text(modelReady ? "READY" : "RECOMMENDED")
                    .monoSilkscreen(
                        size: 9.5,
                        weight: .semibold,
                        color: modelReady ? WhispyTheme.ready : WhispyTheme.inkMuted
                    )
            }

            Text(sizeLabel)
                .monoSilkscreen(size: 10, weight: .medium, color: WhispyTheme.inkMuted)
                .padding(.top, 4)

            if appState.isDownloading {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("DOWNLOADING \(downloadingName.uppercased())")
                            .monoSilkscreen(size: 9.5, weight: .medium, color: WhispyTheme.ink)
                            .lineLimit(1)
                        Spacer()
                        Text("\(Int(appState.downloadProgress * 100))%")
                            .font(WhispyFont.mono(11, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(WhispyTheme.accent)
                    }

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Rectangle()
                                .fill(WhispyTheme.line)
                                .frame(height: 4)
                            Rectangle()
                                .fill(WhispyTheme.accent)
                                .frame(width: max(4, geo.size.width * appState.downloadProgress), height: 4)
                        }
                    }
                    .frame(height: 4)

                    Button {
                        appState.cancelDownload()
                    } label: {
                        Text("Cancel download")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(WhispyTheme.inkMuted)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 4)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 18)
            } else {
                Button {
                    if starter != nil {
                        appState.downloadRecommendedModel()
                    } else {
                        appState.shouldPresentSettings = true
                    }
                } label: {
                    Text("Download \(modelName)")
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.9)
                        .foregroundStyle(WhispyTheme.surface)
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background(
                            Rectangle()
                                .fill(WhispyTheme.ink)
                        )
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
                        .padding(.bottom, 2)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Rectangle()
                .fill(WhispyTheme.surface)
                .overlay(
                    Rectangle()
                        .strokeBorder(WhispyTheme.ink, lineWidth: 2)
                )
        )
    }

    // MARK: - Panel B: Live Recorder & Transcripts Screen

    private var recorderScreen: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Top bar: whispy. on left; live Ember timer when recording, or history/settings when idle
            HStack(spacing: 14) {
                WhispyWordmark(size: 22)

                Spacer()

                if appState.isRecording {
                    HStack(spacing: 6) {
                        SignalLED(color: WhispyTheme.accent, size: 7)
                        Text(appState.formattedElapsedDuration)
                            .font(WhispyFont.mono(13, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(WhispyTheme.ink)
                    }
                } else {
                    if !appState.transcriptLog.isEmpty {
                        Button {
                            showingHistory = true
                        } label: {
                            HStack(spacing: 5) {
                                Text("\(appState.transcriptLog.count)")
                                    .font(WhispyFont.mono(11, weight: .medium))
                                Image(systemName: "clock")
                                    .font(.system(size: 15, weight: .regular))
                            }
                            .foregroundStyle(WhispyTheme.inkMuted)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .overlay(
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .strokeBorder(WhispyTheme.line, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Recent transcripts")
                    }

                    Button {
                        appState.shouldPresentSettings = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 18, weight: .regular))
                            .foregroundStyle(WhispyTheme.ink)
                            .frame(width: 32, height: 32, alignment: .trailing)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Settings")
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 14)
            .padding(.bottom, 12)

            if appState.launchedFromKeyboard && (appState.isRecording || appState.isWarmForKeyboard) {
                keyboardStatusStrip
                    .padding(.horizontal, 24)
                    .padding(.bottom, 10)
            }

            if let error = appState.errorMessage, !error.isEmpty {
                errorStrip(error)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 10)
            }

            if let warning = appState.warningMessage {
                warningStrip(warning)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 10)
            }

            if appState.isLoadingModel {
                loadingModelStrip
                    .padding(.horizontal, 24)
                    .padding(.top, 20)
                Spacer()
            } else if !appState.isModelLoaded {
                ScrollView(showsIndicators: false) {
                    specSheetSetupCard
                        .padding(.horizontal, 24)
                        .padding(.top, 12)
                }
            } else {
                // Live serif transcript viewport
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack(alignment: .center) {
                            Text(metadataHeaderText)
                                .monoSilkscreen(size: 10, weight: .medium, color: WhispyTheme.inkMuted)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                            Spacer(minLength: 8)
                            if !appState.isRecording && !displayedTranscriptText.isEmpty {
                                HStack(spacing: 8) {
                                    Button {
                                        copyWithFeedback(displayedTranscriptText, entryID: nil)
                                    } label: {
                                        Text(copiedLatest ? "COPIED" : "COPY")
                                            .monoSilkscreen(
                                                size: 10,
                                                weight: .semibold,
                                                color: copiedLatest ? WhispyTheme.ready : WhispyTheme.ink
                                            )
                                            .frame(minHeight: 32)
                                            .padding(.horizontal, 4)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)

                                    ShareLink(item: displayedTranscriptText) {
                                        Image(systemName: "square.and.arrow.up")
                                            .font(.system(size: 14, weight: .medium))
                                            .foregroundStyle(WhispyTheme.inkMuted)
                                            .frame(width: 32, height: 32)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Share")
                                }
                            }
                        }

                        liveSerifTranscriptBody
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 14)
                    .padding(.bottom, 20)
                }

                // Bottom Instrument Zone: Breath Curve + 96 pt Ember Record/Stop Key + Mono Readout
                recorderThumbZone
            }
        }
        .onChange(of: appState.isRecording) { _, isRecording in
            #if DEBUG
            if debugLockHoldingPreview && isRecording {
                return
            }
            #endif
            thumbGesture.syncRecordingState(isRecording: isRecording)
        }
        .onChange(of: isThumbDragActive) { _, isActive in
            #if DEBUG
            if debugLockHoldingPreview {
                return
            }
            #endif
            if !isActive && thumbGesture.isHolding {
                handleThumbTouchUp()
            }
        }
    }

    private var metadataHeaderText: String {
        let stamp = WhispyDateFormatter.metadataTimestamp(
            for: appState.recordingStartedAt ?? Date()
        )
        if appState.launchedFromKeyboard && appState.isRecording {
            return "\(stamp) · KEYBOARD"
        }
        return stamp
    }

    private var displayedTranscriptText: String {
        if !appState.lastTranscript.isEmpty {
            return appState.lastTranscript
        }
        return appState.transcriptLog.first?.text ?? ""
    }

    @ViewBuilder
    private var liveSerifTranscriptBody: some View {
        let stable = appState.stableTranscript
        let unstable = appState.unstableTranscript
        let hasLive = !stable.isEmpty || !unstable.isEmpty

        if hasLive {
            HStack(alignment: .lastTextBaseline, spacing: 0) {
                (Text(stable).foregroundColor(WhispyTheme.ink)
                    + Text(unstable).foregroundColor(WhispyTheme.ink.opacity(0.45))
                    + Text(appState.isRecording ? "│" : "").foregroundColor(WhispyTheme.accent))
                    .font(WhispyFont.transcript(28))
                    .lineSpacing(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        } else if appState.isRecording {
            (Text("Listening… ").foregroundColor(WhispyTheme.inkMuted)
                + Text("│").foregroundColor(WhispyTheme.accent))
                .font(WhispyFont.transcript(28))
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if appState.status == .transcribing || appState.status == .formatting {
            Text("Finishing up…")
                .font(WhispyFont.transcript(28))
                .foregroundStyle(WhispyTheme.inkMuted)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if let latest = appState.transcriptLog.first {
            Text(latest.text)
                .font(WhispyFont.transcript(28))
                .lineSpacing(6)
                .foregroundStyle(WhispyTheme.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        } else {
            Text("Hold below to speak.\nYour words appear here.")
                .font(WhispyFont.transcript(28))
                .lineSpacing(6)
                .foregroundStyle(WhispyTheme.inkMuted.opacity(0.75))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var recorderThumbZone: some View {
        VStack(spacing: 18) {
            // Continuous live Breath wave
            LiveBreathWaveView(
                audioLevel: appState.audioLevel,
                isLive: appState.isRecording,
                strokeColor: WhispyTheme.ink,
                dotColor: WhispyTheme.accent,
                lineWidth: 1.8,
                dotSize: 5.5
            )
            .frame(height: 36)
            .padding(.horizontal, 28)

            // Centered 96 pt Ember record/stop button with balanced side controls
            HStack(alignment: .center) {
                Group {
                    if appState.isRecording && thumbGesture.isHolding {
                        slideToLockTarget
                    } else if appState.isRecording {
                        Button {
                            _ = thumbGesture.cancel()
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            appState.cancelRecording()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(WhispyTheme.ink)
                                .frame(width: 44, height: 44)
                                .background(WhispyTheme.surfaceMuted)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .strokeBorder(WhispyTheme.lineStrong, lineWidth: 1)
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Cancel recording")
                    } else {
                        toneSelectorMenu
                    }
                }
                .frame(width: 104, alignment: .leading)

                Spacer(minLength: 8)

                recordThumbButton

                Spacer(minLength: 8)

                Color.clear
                    .frame(width: 104, height: 1)
            }
            .padding(.horizontal, 24)
            .animation(.easeOut(duration: 0.14), value: thumbGesture.phase)

            // Mono instrument readout
            VStack(spacing: 4) {
                Text(primaryReadoutLine)
                    .monoSilkscreen(
                        size: 10.5,
                        weight: .medium,
                        color: appState.status == .error ? WhispyTheme.danger : WhispyTheme.ink
                    )
                    .monospacedDigit()
                if !secondaryReadoutLine.isEmpty {
                    Text(secondaryReadoutLine)
                        .monoSilkscreen(size: 9.5, weight: .medium, color: WhispyTheme.inkMuted)
                }
            }
        }
        .padding(.top, 10)
        .padding(.bottom, 22)
        .frame(maxWidth: .infinity)
        .background(WhispyTheme.surface)
    }

    private var slideToLockTarget: some View {
        let progress = thumbGesture.lockProgress
        let isEngaged = progress >= 0.45

        return HStack(spacing: 6) {
            Image(systemName: progress >= 0.7 ? "lock.fill" : "lock")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(isEngaged ? WhispyTheme.accent : WhispyTheme.ink)

            Image(systemName: "arrow.left")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(isEngaged ? WhispyTheme.accent : WhispyTheme.inkMuted)
                .offset(x: -CGFloat(progress) * 3)
        }
        .frame(height: 44)
        .padding(.horizontal, 12)
        .background(WhispyTheme.surfaceMuted)
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(
                    isEngaged ? WhispyTheme.accent : WhispyTheme.lineStrong,
                    lineWidth: isEngaged ? 1.5 : 1
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        .scaleEffect(1.0 + CGFloat(progress) * 0.06)
        .accessibilityLabel("Slide left to lock hands-free recording")
    }

    private var recordThumbButton: some View {
        let isBusy = appState.status == .transcribing || appState.status == .formatting
        let isRec = appState.isRecording
        let isHolding = isRec && thumbGesture.isHolding
        let isLocked = isRec && !isHolding
        let thumbDragOffset = isHolding ? CGFloat(max(-26, thumbGesture.dragOffsetX * 0.45)) : 0

        return ZStack {
            Circle()
                .fill(WhispyTheme.accent)
                .frame(width: 96, height: 96)

            if isBusy {
                ProgressView()
                    .tint(WhispyTheme.onAccent)
            } else if isLocked {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(WhispyTheme.onAccent)
                    .frame(width: 24, height: 24)
            } else {
                Image(systemName: "mic.fill")
                    .font(.system(size: 32, weight: .medium))
                    .foregroundStyle(WhispyTheme.onAccent)
            }
        }
        .scaleEffect(isHolding ? 0.95 : 1.0)
        .offset(x: thumbDragOffset)
        .contentShape(Circle())
        .opacity(isBusy ? 0.65 : 1.0)
        .animation(.interactiveSpring(response: 0.22, dampingFraction: 0.8), value: isHolding)
        .gesture(
            DragGesture(minimumDistance: 0)
                .updating($isThumbDragActive) { _, state, _ in
                    state = true
                }
                .onChanged { value in
                    guard !isBusy else { return }
                    let now = ProcessInfo.processInfo.systemUptime
                    if !thumbGesture.isPressActive {
                        let action = thumbGesture.touchDown(
                            at: now,
                            isCurrentlyRecording: appState.isRecording
                        )
                        applyThumbGestureAction(action)
                    } else {
                        let action = thumbGesture.dragChanged(
                            translationX: Double(value.translation.width),
                            at: now
                        )
                        applyThumbGestureAction(action)
                    }
                }
                .onEnded { value in
                    guard !isBusy else { return }
                    let now = ProcessInfo.processInfo.systemUptime
                    if thumbGesture.isHolding {
                        let dragAction = thumbGesture.dragChanged(
                            translationX: Double(value.translation.width),
                            at: now
                        )
                        applyThumbGestureAction(dragAction)
                    }
                    handleThumbTouchUp(at: now)
                }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isRec ? "Stop dictation" : "Hold to speak or slide left to lock")
        .accessibilityAddTraits(.isButton)
    }

    private func handleThumbTouchUp(at timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let action = thumbGesture.touchUp(
            at: timestamp,
            isCurrentlyRecording: appState.isRecording
        )
        applyThumbGestureAction(action)
    }

    private func applyThumbGestureAction(_ action: RecorderThumbGesture.Action) {
        switch action {
        case .none:
            break
        case .startRecording:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            if !appState.startRecording() {
                thumbGesture.syncRecordingState(isRecording: appState.isRecording)
            }
        case .lockRecording:
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        case .stopRecording:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            appState.stopRecording()
        case .cancelRecording:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            appState.cancelRecording()
        }
    }

    private var toneSelectorMenu: some View {
        Menu {
            Section("Text Formatting") {
                ForEach(Tone.allCases) { option in
                    Button {
                        appState.tone = option
                    } label: {
                        Text(option.displayName)
                        Text(option.description)
                        if appState.tone == option {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text("FORMAT")
                    .monoSilkscreen(size: 8, weight: .medium, color: WhispyTheme.inkMuted)
                HStack(spacing: 4) {
                    Image(systemName: appState.tone.icon)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(WhispyTheme.ink)
                    Text(appState.tone.displayName)
                        .monoSilkscreen(size: 10, weight: .semibold, color: WhispyTheme.ink)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(WhispyTheme.inkMuted)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(WhispyTheme.surfaceMuted)
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(WhispyTheme.lineStrong, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        }
        .accessibilityLabel("Text formatting: \(appState.tone.displayName)")
        .accessibilityHint(appState.tone.description)
    }

    private var primaryReadoutLine: String {
        RecorderReadoutFormatter.primaryLine(
            isRecording: appState.isRecording,
            status: appState.status,
            formattedElapsedDuration: appState.formattedElapsedDuration,
            liveWordCount: appState.liveWordCount,
            modelLabel: appState.activeModelMonoLabel
        )
    }

    private var secondaryReadoutLine: String {
        RecorderReadoutFormatter.secondaryLine(
            isRecording: appState.isRecording,
            isHoldingThumb: thumbGesture.isHolding,
            status: appState.status
        )
    }

    // MARK: - Strips

    private var keyboardStatusStrip: some View {
        HStack(spacing: 10) {
            SignalLED(
                color: appState.isRecording ? WhispyTheme.accent : WhispyTheme.ready,
                size: 7
            )

            Text(
                appState.isRecording
                    ? "Listening for Whispy Keyboard — switch back to your app"
                    : "Whispy Keyboard is ready — switch back to your app"
            )
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(WhispyTheme.ink)
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                appState.dismissKeyboardBanner()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(WhispyTheme.inkMuted)
                    .padding(4)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss keyboard banner")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(WhispyTheme.surfaceMuted)
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(appState.isRecording ? WhispyTheme.accent : WhispyTheme.lineStrong, lineWidth: 1)
        )
    }

    private func errorStrip(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Text("ERROR")
                    .monoSilkscreen(size: 9.5, weight: .semibold, color: WhispyTheme.danger)
                Spacer()
                Button {
                    appState.dismissError()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(WhispyTheme.inkMuted)
                        .padding(4)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss error")
            }

            Text(message)
                .font(.system(size: 13, weight: .medium))
                .lineSpacing(2)
                .foregroundStyle(WhispyTheme.danger)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            if !appState.isDownloading && !appState.isLoadingModel {
                Button {
                    appState.retryModelSetup()
                } label: {
                    Text("Retry")
                        .monoSilkscreen(size: 10, weight: .semibold, color: WhispyTheme.surface)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Rectangle().fill(WhispyTheme.danger))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(WhispyTheme.surfaceMuted)
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(WhispyTheme.danger, lineWidth: 1.5)
        )
    }

    private func warningStrip(_ message: String) -> some View {
        HStack(spacing: 10) {
            SignalLED(color: WhispyTheme.danger, size: 7)

            Text(message)
                .font(.system(size: 12.5, weight: .regular))
                .foregroundStyle(WhispyTheme.ink)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                appState.dismissWarning()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(WhispyTheme.inkMuted)
                    .padding(4)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(WhispyTheme.surfaceMuted)
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(WhispyTheme.danger, lineWidth: 1)
        )
    }

    private var loadingModelStrip: some View {
        HStack(spacing: 12) {
            ProgressView()
                .tint(WhispyTheme.ink)
            VStack(alignment: .leading, spacing: 3) {
                Text("LOADING \(appState.activeModelMonoLabel)")
                    .monoSilkscreen(size: 10, weight: .semibold, color: WhispyTheme.ink)
                Text("Preparing on-device speech recognition")
                    .font(.system(size: 13))
                    .foregroundStyle(WhispyTheme.inkMuted)
            }
            Spacer()
        }
        .padding(16)
        .background(WhispyTheme.surfaceMuted)
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(WhispyTheme.line, lineWidth: 1)
        )
    }

    private func copyWithFeedback(_ text: String, entryID: UUID?) {
        appState.copyToClipboard(text)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()

        withAnimation(.easeInOut(duration: 0.14)) {
            if let entryID {
                copiedEntryID = entryID
            } else {
                copiedLatest = true
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation(.easeInOut(duration: 0.14)) {
                if let entryID {
                    if copiedEntryID == entryID {
                        copiedEntryID = nil
                    }
                } else {
                    copiedLatest = false
                }
            }
        }
    }
}

// MARK: - Recorder Instrument Readout Formatter

enum RecorderReadoutFormatter {
    static func primaryLine(
        isRecording: Bool,
        status: Status,
        formattedElapsedDuration: String,
        liveWordCount: Int,
        modelLabel: String
    ) -> String {
        if isRecording {
            let wordLabel = liveWordCount == 1 ? "WORD" : "WORDS"
            return "\(formattedElapsedDuration) · \(liveWordCount) \(wordLabel) · \(modelLabel)"
        }
        switch status {
        case .transcribing:
            return "TRANSCRIBING · \(modelLabel)"
        case .formatting:
            return "POLISHING · \(modelLabel)"
        case .error:
            return "ERROR · \(modelLabel)"
        case .idle, .ready, .recording:
            return modelLabel
        }
    }

    static func secondaryLine(
        isRecording: Bool,
        isHoldingThumb: Bool,
        status: Status
    ) -> String {
        if isRecording {
            return isHoldingThumb
                ? "RELEASE TO STOP · SLIDE LEFT TO LOCK"
                : "LOCKED · TAP TO STOP"
        }
        switch status {
        case .transcribing, .formatting:
            return "FINALIZING..."
        case .error:
            return ""
        case .idle, .ready, .recording:
            return "HOLD TO TALK · SLIDE LEFT TO LOCK"
        }
    }
}

// MARK: - Locale-Aware Date & Time Formatting

enum WhispyDateFormatter {
    /// Formats the main metadata header timestamp using the user's region, language,
    /// and 12h/24h preference (e.g. `THU, DEC 31 · 9:26 PM` in `en_US`,
    /// `TOR. 31. DES. · 21:26` in `nb_NO`, `DO., 31. DEZ. · 21:26` in `de_DE`).
    static func metadataTimestamp(
        for date: Date,
        locale: Locale = .autoupdatingCurrent,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.locale = locale
        dateFormatter.timeZone = timeZone
        dateFormatter.setLocalizedDateFormatFromTemplate("EEEdMMM")

        let timeFormatter = DateFormatter()
        timeFormatter.locale = locale
        timeFormatter.timeZone = timeZone
        timeFormatter.dateStyle = .none
        timeFormatter.timeStyle = .short

        return "\(dateFormatter.string(from: date)) · \(timeFormatter.string(from: date))"
    }

    /// Formats a logbook row time using the user's locale and 12h/24h setting.
    static func historyTime(
        for date: Date,
        locale: Locale = .autoupdatingCurrent,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}

// MARK: - Press-and-Hold + Slide Left to Lock Gesture State Machine

struct RecorderThumbGesture: Equatable {
    enum Phase: Equatable {
        case idle
        case holding
        case locked
    }

    enum Action: Equatable {
        case none
        case startRecording
        case lockRecording
        case stopRecording
        case cancelRecording
    }

    static let defaultLockSlideDistance: Double = 48.0
    static let defaultQuickTapMaxDuration: TimeInterval = 0.25

    let lockSlideDistance: Double
    let quickTapMaxDuration: TimeInterval

    private(set) var phase: Phase = .idle
    private(set) var dragOffsetX: Double = 0
    private var pressStartedAt: TimeInterval?
    private var startedOnCurrentPress: Bool = false

    init(
        lockSlideDistance: Double = Self.defaultLockSlideDistance,
        quickTapMaxDuration: TimeInterval = Self.defaultQuickTapMaxDuration
    ) {
        self.lockSlideDistance = lockSlideDistance
        self.quickTapMaxDuration = quickTapMaxDuration
    }

    var isPressActive: Bool {
        pressStartedAt != nil
    }

    var isHolding: Bool {
        phase == .holding
    }

    var isLocked: Bool {
        phase == .locked
    }

    /// 0.0 ... 1.0 progress toward locking while sliding left in `.holding`.
    var lockProgress: Double {
        guard phase == .holding, lockSlideDistance > 0 else { return 0 }
        return min(max(-dragOffsetX / lockSlideDistance, 0), 1)
    }

    mutating func touchDown(at timestamp: TimeInterval, isCurrentlyRecording: Bool) -> Action {
        guard pressStartedAt == nil else { return .none }
        pressStartedAt = timestamp
        dragOffsetX = 0

        if !isCurrentlyRecording {
            phase = .holding
            startedOnCurrentPress = true
            return .startRecording
        } else {
            phase = .locked
            startedOnCurrentPress = false
            return .none
        }
    }

    mutating func dragChanged(translationX: Double, at timestamp: TimeInterval) -> Action {
        guard pressStartedAt != nil, phase == .holding else { return .none }
        dragOffsetX = min(0, translationX)
        if translationX <= -lockSlideDistance {
            phase = .locked
            dragOffsetX = 0
            return .lockRecording
        }
        return .none
    }

    mutating func touchUp(at timestamp: TimeInterval, isCurrentlyRecording: Bool) -> Action {
        guard let started = pressStartedAt else { return .none }
        let wasStartedOnThisPress = startedOnCurrentPress
        pressStartedAt = nil
        startedOnCurrentPress = false
        dragOffsetX = 0

        guard isCurrentlyRecording else {
            phase = .idle
            return .none
        }

        if !wasStartedOnThisPress {
            phase = .idle
            return .stopRecording
        }

        switch phase {
        case .locked:
            return .none
        case .holding:
            let heldDuration = max(0, timestamp - started)
            if heldDuration < quickTapMaxDuration {
                phase = .locked
                return .lockRecording
            } else {
                phase = .idle
                return .stopRecording
            }
        case .idle:
            return .none
        }
    }

    mutating func cancel() -> Action {
        pressStartedAt = nil
        startedOnCurrentPress = false
        dragOffsetX = 0
        let wasActive = phase != .idle
        phase = .idle
        return wasActive ? .cancelRecording : .none
    }

    mutating func syncRecordingState(isRecording: Bool) {
        if !isRecording {
            phase = .idle
            pressStartedAt = nil
            startedOnCurrentPress = false
            dragOffsetX = 0
        } else if phase == .idle {
            phase = .locked
        }
    }
}

// MARK: - Recent Transcripts Sheet

private struct TranscriptHistorySheet: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @Binding var copiedEntryID: UUID?
    let onCopy: (String, UUID) -> Void

    var body: some View {
        ZStack {
            WhispyTheme.surface
                .ignoresSafeArea()

            VStack(spacing: 0) {
                HStack {
                    Text("LOGBOOK")
                        .monoSilkscreen(size: 11, weight: .semibold, color: WhispyTheme.ink)
                    Spacer()
                    if !appState.transcriptLog.isEmpty {
                        Button("Clear") {
                            appState.clearTranscript()
                        }
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(WhispyTheme.danger)
                        .buttonStyle(.plain)
                        .padding(.trailing, 14)
                    }
                    Button("Done") {
                        dismiss()
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(WhispyTheme.ink)
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)

                Rectangle()
                    .fill(WhispyTheme.line)
                    .frame(height: 1)

                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(appState.transcriptLog) { entry in
                            let isCopied = copiedEntryID == entry.id
                            VStack(alignment: .leading, spacing: 10) {
                                Text(entry.text)
                                    .font(WhispyFont.transcript(19))
                                    .lineSpacing(4)
                                    .foregroundStyle(WhispyTheme.ink)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)

                                HStack(spacing: 10) {
                                    Text(WhispyDateFormatter.historyTime(for: entry.createdAt))
                                        .font(WhispyFont.mono(11, weight: .regular))
                                        .foregroundStyle(WhispyTheme.inkMuted)

                                    Text("\(LiveTickerFormatter.countWords(in: entry.text)) WORDS")
                                        .monoSilkscreen(size: 9.5, weight: .medium, color: WhispyTheme.inkMuted)

                                    Spacer()

                                    Button {
                                        onCopy(entry.text, entry.id)
                                    } label: {
                                        Text(isCopied ? "COPIED" : "COPY")
                                            .monoSilkscreen(
                                                size: 10,
                                                weight: .semibold,
                                                color: isCopied ? WhispyTheme.ready : WhispyTheme.ink
                                            )
                                            .frame(minHeight: 32)
                                            .padding(.horizontal, 4)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)

                                    ShareLink(item: entry.text) {
                                        Image(systemName: "square.and.arrow.up")
                                            .font(.system(size: 14, weight: .medium))
                                            .foregroundStyle(WhispyTheme.inkMuted)
                                            .frame(width: 32, height: 32)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Share")
                                }
                            }
                            .padding(.horizontal, 20)
                            .padding(.vertical, 16)

                            Rectangle()
                                .fill(WhispyTheme.line)
                                .frame(height: 1)
                                .padding(.leading, 20)
                        }
                    }
                }
            }
        }
    }
}

#if DEBUG
private enum DebugShowcaseSurface {
    case keyboardLive
    case lockScreenLiveActivity
    case dynamicIslandExpanded
    case dynamicIslandCompact
    case liveActivityShowcase
}

private struct DebugShowcaseHostView: View {
    let surface: DebugShowcaseSurface
    @StateObject private var keyboardViewModel: KeyboardViewModel = {
        let vm = KeyboardViewModel()
        vm.isHostWarm = true
        vm.hasFullAccess = true
        vm.needsInputModeSwitchKey = true
        vm.recordingStartedAt = Date().addingTimeInterval(-7)
        vm.snapshot = SharedLiveSnapshot(
            sessionID: 42,
            revision: 7,
            stableText: "Okay, quick note for Thursday: move the design review to ten, ",
            unstableText: "and ask",
            phase: .recognizing,
            isRecording: true,
            statusRaw: KeyboardStatus.recording.rawValue,
            audioLevel: 0.085,
            warning: nil,
            hostHeartbeatUnixMs: SharedLiveSnapshot.nowUnixMs(),
            selectedModelID: "tinyasr-en",
            isModelLoaded: true
        )
        return vm
    }()

    private let previewStartedAt = Date().addingTimeInterval(-7)
    private let previewCommitted = "Thursday: move the design review to ten, "
    private let previewPartial = "and ask"
    private let previewAudioLevel: Float = 0.095
    private let previewWavePhase: Double = 1.7

    var body: some View {
        switch surface {
        case .keyboardLive:
            VStack(spacing: 0) {
                HStack {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 14, weight: .semibold))
                        Text("Notes")
                            .font(.system(size: 16, weight: .regular))
                    }
                    .foregroundStyle(WhispyTheme.inkMuted)
                    Spacer()
                    Text("Done")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(WhispyTheme.ink)
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 16)

                VStack(alignment: .leading, spacing: 8) {
                    Text("Thursday")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(WhispyTheme.ink)

                    Text("31 December 2026 at 16:42")
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(WhispyTheme.inkMuted)
                        .padding(.bottom, 8)

                    (Text("Running late. Okay, quick note for Thursday: move the design review to ten, ")
                        .foregroundColor(WhispyTheme.ink)
                        + Text("and ask").foregroundColor(WhispyTheme.ink.opacity(0.45))
                        + Text("│").foregroundColor(WhispyTheme.accent))
                        .font(.system(size: 18, weight: .regular))
                        .lineSpacing(5)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)

                Spacer()

                KeyboardView(viewModel: keyboardViewModel)
            }
            .background(WhispyTheme.surface.ignoresSafeArea())

        case .lockScreenLiveActivity:
            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0.08, green: 0.08, blue: 0.08),
                        Color(red: 0.14, green: 0.12, blue: 0.10),
                        Color(red: 0.05, green: 0.05, blue: 0.05),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .ignoresSafeArea()

                VStack(spacing: 0) {
                    VStack(spacing: 4) {
                        Text("Wednesday 31 December")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.88))
                        Text("9:41")
                            .font(.system(size: 86, weight: .bold))
                            .foregroundStyle(Color.white)
                            .tracking(-2)
                    }
                    .padding(.top, 38)

                    Spacer()

                    LockScreenLiveActivityCardView(
                        startedAt: previewStartedAt,
                        committed: previewCommitted,
                        partial: previewPartial,
                        isRecording: true,
                        isFinalizing: false,
                        audioLevel: previewAudioLevel,
                        wavePhase: previewWavePhase
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                    )
                    .padding(.horizontal, 16)
                    .padding(.bottom, 132)
                }
            }

        case .dynamicIslandExpanded:
            ZStack(alignment: .top) {
                WhispyTheme.surface
                    .ignoresSafeArea()

                VStack(alignment: .leading, spacing: 10) {
                    Text("Thursday")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(WhispyTheme.ink.opacity(0.28))
                    Text("Running late. Move the design review to ten and ask the team to bring the new icon sketches.")
                        .font(.system(size: 18))
                        .lineSpacing(5)
                        .foregroundStyle(WhispyTheme.ink.opacity(0.22))
                    Spacer()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.top, 232)

                expandedDynamicIslandPreviewCard
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
            }

        case .dynamicIslandCompact:
            ZStack(alignment: .top) {
                WhispyTheme.surface
                    .ignoresSafeArea()

                VStack(spacing: 28) {
                    compactDynamicIslandPreviewPill
                        .padding(.top, 2)

                    VStack(alignment: .leading, spacing: 10) {
                        Text("COMPACT · DYNAMIC ISLAND")
                            .monoSilkscreen(size: 10, weight: .medium, color: WhispyTheme.inkMuted)
                        Text("Audio-reactive Breath + Ember LED leading; auto-ticking mono timer trailing.")
                            .font(.system(size: 14))
                            .foregroundStyle(WhispyTheme.inkMuted)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24)

                    Spacer()
                }
            }

        case .liveActivityShowcase:
            ZStack(alignment: .top) {
                WhispyTheme.surface
                    .ignoresSafeArea()

                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 20) {
                        // 1. Compact Dynamic Island Pill
                        VStack(spacing: 8) {
                            compactDynamicIslandPreviewPill
                            Text("COMPACT DYNAMIC ISLAND · TAP TO OPEN")
                                .monoSilkscreen(size: 9.5, weight: .medium, color: WhispyTheme.inkMuted)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 4)

                        // 2. Expanded Dynamic Island (Full-width bottom-region ticker + Cancel & Stop)
                        VStack(alignment: .leading, spacing: 8) {
                            Text("EXPANDED DYNAMIC ISLAND · LIVE RECORDING")
                                .monoSilkscreen(size: 9.5, weight: .medium, color: WhispyTheme.inkMuted)
                                .padding(.horizontal, 4)
                            expandedDynamicIslandPreviewCard
                        }

                        // 3. Lock Screen Card (Recording with live Breath + Cancel & Stop)
                        VStack(alignment: .leading, spacing: 8) {
                            Text("LOCK SCREEN · LIVE RECORDING")
                                .monoSilkscreen(size: 9.5, weight: .medium, color: WhispyTheme.inkMuted)
                                .padding(.horizontal, 4)
                            LockScreenLiveActivityCardView(
                                startedAt: previewStartedAt,
                                committed: previewCommitted,
                                partial: previewPartial,
                                isRecording: true,
                                isFinalizing: false,
                                audioLevel: previewAudioLevel,
                                wavePhase: previewWavePhase
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 22, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                            )
                        }

                        // 4. Lock Screen Card (Finalized with frozen timer + interactive Copy button)
                        VStack(alignment: .leading, spacing: 8) {
                            Text("LOCK SCREEN · FINALIZED (4S COPY WINDOW)")
                                .monoSilkscreen(size: 9.5, weight: .medium, color: WhispyTheme.inkMuted)
                                .padding(.horizontal, 4)
                            LockScreenLiveActivityCardView(
                                startedAt: previewStartedAt,
                                committed: "Move the design review to ten and ask the team.",
                                partial: "",
                                isRecording: false,
                                isFinalizing: false,
                                audioLevel: 0,
                                wavePhase: 2.55,
                                finalElapsedSeconds: 9
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 22, style: .continuous)
                                    .strokeBorder(WhispyTheme.ready.opacity(0.32), lineWidth: 1)
                            )
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 28)
                }
            }
        }
    }

    private var compactDynamicIslandPreviewPill: some View {
        HStack(spacing: 0) {
            DynamicIslandCompactLeadingView(
                committed: previewCommitted,
                partial: previewPartial,
                audioLevel: previewAudioLevel,
                isRecording: true,
                isFinalizing: false,
                wavePhase: previewWavePhase
            )
            .padding(.leading, 14)
            Spacer(minLength: 74)
            DynamicIslandCompactTrailingView(
                startedAt: previewStartedAt,
                committed: previewCommitted,
                partial: previewPartial,
                isRecording: true,
                isFinalizing: false
            )
            .padding(.trailing, 14)
        }
        .frame(height: 37)
        .frame(width: 308)
        .background(WhispyTheme.liveBlack)
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .strokeBorder(WhispyTheme.liveEmber.opacity(0.35), lineWidth: 0.75)
        )
    }

    private var expandedDynamicIslandPreviewCard: some View {
        VStack(spacing: 10) {
            HStack {
                DynamicIslandExpandedLeadingView(
                    audioLevel: previewAudioLevel,
                    isRecording: true,
                    wavePhase: previewWavePhase
                )
                Spacer()
                DynamicIslandExpandedTrailingView(
                    startedAt: previewStartedAt,
                    isRecording: true
                )
            }

            DynamicIslandExpandedBottomView(
                modelShortName: "TinyASR",
                committed: previewCommitted,
                partial: previewPartial,
                isRecording: true,
                isFinalizing: false,
                audioLevel: previewAudioLevel,
                wavePhase: previewWavePhase
            )
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .background(WhispyTheme.liveBlack)
        .clipShape(RoundedRectangle(cornerRadius: 36, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 36, style: .continuous)
                .strokeBorder(WhispyTheme.liveEmber.opacity(0.35), lineWidth: 1)
        )
    }
}
#endif

#Preview {
    ContentView()
        .environmentObject(AppState())
}
