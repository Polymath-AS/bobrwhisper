import SwiftUI

final class KeyboardViewModel: ObservableObject {
    @Published var snapshot: SharedLiveSnapshot = KeyboardSharedState.readSnapshot()
    @Published var isHostWarm: Bool = false
    @Published var detachedInsertText: String?
    @Published var needsInputModeSwitchKey: Bool = true
    @Published var hasFullAccess: Bool = true
    @Published var recordingStartedAt: Date?
    @Published var gestureState: KeyboardDictationGesture.State = .idle
    @Published var canUndoLastDictation: Bool = false

    private var dictationGesture = KeyboardDictationGesture()

    var onStartWarm: (() -> Void)?
    var onStop: (() -> Void)?
    var onCancel: (() -> Void)?
    var onEnterCancelZone: (() -> Void)?
    var onUndoLastDictation: (() -> Void)?
    var onInsertDetached: ((String) -> Void)?
    var onDismissDetached: (() -> Void)?
    var onInsertSpace: (() -> Void)?
    var onInsertReturn: (() -> Void)?
    var onDeleteBackward: (() -> Void)?
    var onNextKeyboard: (() -> Void)?

    var isDictationActive: Bool {
        snapshot.isRecording || gestureState != .idle
    }

    func applySnapshot(_ newSnapshot: SharedLiveSnapshot, forceWarm: Bool = false) {
        let wasRecording = snapshot.isRecording
        snapshot = newSnapshot
        dictationGesture.syncHostRecording(isRecording: newSnapshot.isRecording, wasRecording: wasRecording)
        gestureState = dictationGesture.state

        if newSnapshot.isRecording && !wasRecording {
            recordingStartedAt = Date()
        } else if !newSnapshot.isRecording && gestureState == .idle {
            recordingStartedAt = nil
        }

        if forceWarm || newSnapshot.isRecording || newSnapshot.isHostWarm() {
            isHostWarm = true
        } else {
            isHostWarm = false
        }
    }

    func handleKeycapTouchDown(at timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if gestureState == .idle {
            guard snapshot.canRecord,
                  snapshot.status != .transcribing,
                  snapshot.status != .formatting else {
                return
            }
        }
        let effect = dictationGesture.touchDown(at: timestamp)
        gestureState = dictationGesture.state
        dispatchGestureEffect(effect)
    }

    func handleKeycapHoldTimer(at timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let effect = dictationGesture.holdTimerFired(at: timestamp)
        gestureState = dictationGesture.state
        dispatchGestureEffect(effect)
    }

    func handleKeycapDragChanged(
        translation: CGSize,
        at timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        let effect = dictationGesture.dragChanged(
            translationX: Double(translation.width),
            translationY: Double(translation.height),
            at: timestamp
        )
        gestureState = dictationGesture.state
        dispatchGestureEffect(effect)
    }

    func handleKeycapTouchUp(at timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let effect = dictationGesture.touchUp(at: timestamp)
        gestureState = dictationGesture.state
        dispatchGestureEffect(effect)
    }

    func resetGesture() {
        dictationGesture.reset()
        gestureState = dictationGesture.state
        if !snapshot.isRecording {
            recordingStartedAt = nil
        }
    }

    private func dispatchGestureEffect(_ effect: KeyboardDictationGesture.Effect) {
        switch effect {
        case .none, .exitCancelZone:
            break
        case .startRecording:
            if recordingStartedAt == nil {
                recordingStartedAt = Date()
            }
            onStartWarm?()
        case .stopRecording:
            onStop?()
        case .cancelRecording:
            recordingStartedAt = nil
            onCancel?()
        case .enterCancelZone:
            onEnterCancelZone?()
        }
    }

    var activeModelBadge: String {
        guard snapshot.isModelLoaded, let id = snapshot.selectedModelID else {
            return "NO MODEL"
        }
        if id.hasPrefix("tinyasr") { return "TINYASR" }
        return id
            .replacingOccurrences(of: "whisper-", with: "WHISPER ")
            .replacingOccurrences(of: ".en", with: " EN")
            .uppercased()
    }

    var statusLabel: String {
        if !hasFullAccess {
            return "Allow Full Access in Settings"
        }
        if !snapshot.canRecord {
            return "Set up a model in Whispy"
        }
        switch gestureState {
        case .cancelling:
            return "Release to cancel"
        case .locked:
            return "Listening… · Tap to stop"
        case .holding:
            return "Release to stop"
        case .pressing:
            return "Listening…"
        case .idle:
            break
        }
        switch snapshot.status {
        case .recording: return "Listening… · Tap to stop"
        case .transcribing: return "Finishing up…"
        case .formatting: return "Polishing…"
        case .error: return snapshot.warning ?? "Error — open Whispy"
        case .idle, .ready:
            return isHostWarm ? "Hold to speak" : "Tap to speak"
        }
    }
}

/// Panel D: Polymath × Whispy Keyboard — one wide physical keycap with continuous
/// Breath curve, top right-to-left ticker strip, and sharp ink utility row.
struct KeyboardView: View {
    @ObservedObject var viewModel: KeyboardViewModel
    @State private var deleteHoldWorkItem: DispatchWorkItem?
    @State private var deleteRepeatTimer: Timer?
    @State private var isDeletePressed: Bool = false
    @State private var didRepeatDelete: Bool = false
    @State private var isKeycapTouchDown: Bool = false
    @State private var holdThresholdWorkItem: DispatchWorkItem?
    @GestureState private var isKeycapDragActive: Bool = false

    private static let recordURL = URL(string: "whispy://record")!
    private static let openAppURL = URL(string: "whispy://")!
    private static let deleteHoldDelaySeconds: TimeInterval = 0.35
    private static let deleteRepeatIntervalSeconds: TimeInterval = 0.08

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(WhispyTheme.line)
                .frame(height: 1)

            topTickerStrip

            Rectangle()
                .fill(WhispyTheme.line)
                .frame(height: 1)

            VStack(spacing: 10) {
                physicalDictationKeycap
                bottomUtilityRow
            }
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 8)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 236)
        .background(WhispyTheme.surface)
        .onChange(of: isKeycapDragActive) { _, isActive in
            if !isActive && isKeycapTouchDown {
                finishKeycapTouch()
            }
        }
        .onDisappear {
            stopDeleteRepeat()
            cancelHoldThresholdTimer()
            if isKeycapTouchDown {
                isKeycapTouchDown = false
                viewModel.resetGesture()
            }
        }
    }

    // MARK: - Top Live Ticker Strip

    private var topTickerStrip: some View {
        let ticker = LiveTickerFormatter.format(
            stableText: viewModel.snapshot.stableText,
            unstableText: viewModel.snapshot.unstableText,
            maxCharacters: 26
        )

        return HStack(spacing: 8) {
            HStack(spacing: 6) {
                SignalLED(color: statusLEDColor, size: 6)
                Text("\(viewModel.activeModelBadge) · LOCAL")
                    .monoSilkscreen(size: 9.5, weight: .medium, color: WhispyTheme.inkMuted)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            if let pending = viewModel.detachedInsertText, !pending.isEmpty {
                Button {
                    viewModel.onInsertDetached?(pending)
                } label: {
                    Text("INSERT ↵")
                        .monoSilkscreen(size: 9.5, weight: .semibold, color: WhispyTheme.surface)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .fill(WhispyTheme.ink)
                        )
                }
                .buttonStyle(.plain)
            } else if !ticker.isEmpty {
                HStack(spacing: 1) {
                    if ticker.hasLeadingTrim {
                        Text("… ")
                            .font(.system(size: 13, weight: .regular, design: .serif))
                            .foregroundStyle(WhispyTheme.inkMuted)
                    }
                    (Text(ticker.committed).foregroundColor(WhispyTheme.ink)
                        + Text(ticker.partial).foregroundColor(WhispyTheme.ink.opacity(0.45)))
                        .font(.system(size: 13.5, weight: .regular, design: .serif))
                        .lineLimit(1)
                    if viewModel.isDictationActive {
                        Rectangle()
                            .fill(viewModel.gestureState == .cancelling ? WhispyTheme.danger : WhispyTheme.accent)
                            .frame(width: 1.6, height: 14)
                            .padding(.leading, 1)
                    }
                }
            } else if let warning = viewModel.snapshot.warning, !warning.isEmpty {
                Text(warning)
                    .font(.system(size: 11.5))
                    .foregroundStyle(WhispyTheme.danger)
                    .lineLimit(1)
            }

            Text("EN")
                .monoSilkscreen(size: 9.5, weight: .medium, color: WhispyTheme.inkMuted)
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .background(WhispyTheme.surfaceMuted)
    }

    // MARK: - Wide Physical Dictation Keycap

    @ViewBuilder
    private var physicalDictationKeycap: some View {
        let isActive = viewModel.isDictationActive
        let isCancelling = viewModel.gestureState == .cancelling
        let useInteractiveKeycap = isActive || (viewModel.snapshot.canRecord && viewModel.isHostWarm)

        ZStack(alignment: .topTrailing) {
            Group {
                if useInteractiveKeycap {
                    keycapInterior(isRecording: isActive, isCancelling: isCancelling)
                        .opacity(isKeycapTouchDown && !isCancelling ? 0.92 : 1.0)
                        .contentShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .gesture(
                            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                                .updating($isKeycapDragActive) { _, state, _ in
                                    state = true
                                }
                                .onChanged { value in
                                    if !isKeycapTouchDown {
                                        beginKeycapTouch()
                                    } else {
                                        viewModel.handleKeycapDragChanged(translation: value.translation)
                                    }
                                }
                                .onEnded { value in
                                    if isKeycapTouchDown {
                                        viewModel.handleKeycapDragChanged(translation: value.translation)
                                        finishKeycapTouch()
                                    }
                                }
                        )
                        .accessibilityAddTraits(.isButton)
                        .accessibilityLabel(viewModel.statusLabel)
                } else if !viewModel.snapshot.canRecord {
                    Link(destination: Self.openAppURL) {
                        keycapInterior(isRecording: false, isCancelling: false)
                    }
                } else {
                    Link(destination: Self.recordURL) {
                        keycapInterior(isRecording: false, isCancelling: false)
                    }
                }
            }

            if isActive && !isCancelling {
                Button {
                    cancelHoldThresholdTimer()
                    isKeycapTouchDown = false
                    viewModel.resetGesture()
                    viewModel.onCancel?()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(WhispyTheme.inkMuted)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(6)
                .accessibilityLabel("Cancel dictation")
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 128)
    }

    private func keycapInterior(isRecording: Bool, isCancelling: Bool) -> some View {
        let borderColor: Color = if isCancelling {
            WhispyTheme.danger
        } else if isRecording {
            WhispyTheme.accent
        } else {
            WhispyTheme.lineStrong
        }

        let labelColor: Color = isCancelling ? WhispyTheme.danger : WhispyTheme.ink

        return VStack(spacing: 14) {
            LiveBreathWaveView(
                audioLevel: viewModel.snapshot.audioLevel,
                isLive: isRecording,
                strokeColor: isCancelling ? WhispyTheme.danger : WhispyTheme.ink,
                dotColor: isCancelling ? WhispyTheme.danger : WhispyTheme.accent,
                lineWidth: 1.7,
                dotSize: 5.0
            )
            .frame(width: 176, height: 32)

            HStack(spacing: 6) {
                if isCancelling {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(WhispyTheme.danger)
                }

                Text(viewModel.statusLabel)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(labelColor)

                if isRecording && !isCancelling, let started = viewModel.recordingStartedAt {
                    Text(timerInterval: started...Date.distantFuture, countsDown: false)
                        .font(WhispyFont.mono(12, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(WhispyTheme.inkMuted)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(WhispyTheme.surfaceMuted)
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(
                            borderColor,
                            lineWidth: (isRecording || isCancelling) ? 1.5 : 1.0
                        )
                )
        )
    }

    // MARK: - Bottom Utility Row

    private var bottomUtilityRow: some View {
        HStack(spacing: 6) {
            if viewModel.needsInputModeSwitchKey {
                Button {
                    viewModel.onNextKeyboard?()
                } label: {
                    Image(systemName: "globe")
                        .font(.system(size: 16, weight: .regular))
                        .foregroundStyle(WhispyTheme.ink)
                        .frame(width: 46, height: 42)
                        .background(keycapSurface(fill: WhispyTheme.surfaceMuted, border: WhispyTheme.lineStrong))
                }
                .buttonStyle(PolymathKeyPressStyle())
                .accessibilityLabel("Next Keyboard")
            }

            Button {
                viewModel.onInsertSpace?()
            } label: {
                Text("space")
                    .font(.system(size: 14.5, weight: .regular))
                    .foregroundStyle(WhispyTheme.ink)
                    .frame(maxWidth: .infinity)
                    .frame(height: 42)
                    .background(keycapSurface(fill: WhispyTheme.surface, border: WhispyTheme.lineStrong))
            }
            .buttonStyle(PolymathKeyPressStyle())

            if viewModel.canUndoLastDictation && !viewModel.isDictationActive {
                Button {
                    viewModel.onUndoLastDictation?()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(WhispyTheme.ink)
                        .frame(width: 42, height: 42)
                        .background(keycapSurface(fill: WhispyTheme.surfaceMuted, border: WhispyTheme.lineStrong))
                }
                .buttonStyle(PolymathKeyPressStyle())
                .accessibilityLabel("Undo last dictation")
            }

            Image(systemName: "delete.left")
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(WhispyTheme.ink)
                .frame(width: 46, height: 42)
                .background(
                    keycapSurface(
                        fill: isDeletePressed ? WhispyTheme.line : WhispyTheme.surfaceMuted,
                        border: WhispyTheme.lineStrong
                    )
                )
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in
                            guard !isDeletePressed else { return }
                            beginDeletePress()
                        }
                        .onEnded { _ in
                            endDeletePress()
                        }
                )
                .accessibilityLabel("Delete")

            // Stark Ink Return key matching Panel D
            Button {
                viewModel.onInsertReturn?()
            } label: {
                Image(systemName: "return")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(WhispyTheme.surface)
                    .frame(width: 56, height: 42)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(WhispyTheme.ink)
                    )
            }
            .buttonStyle(PolymathKeyPressStyle())
            .accessibilityLabel("Return")
        }
        .animation(.easeOut(duration: 0.14), value: viewModel.canUndoLastDictation)
    }

    private func keycapSurface(fill: Color, border: Color) -> some View {
        RoundedRectangle(cornerRadius: 4, style: .continuous)
            .fill(fill)
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(border, lineWidth: 1)
            )
    }

    private var statusLEDColor: Color {
        if viewModel.gestureState == .cancelling {
            return WhispyTheme.danger
        }
        if viewModel.isDictationActive {
            return WhispyTheme.accent
        }
        switch viewModel.snapshot.status {
        case .recording: return WhispyTheme.accent
        case .transcribing, .formatting: return WhispyTheme.caution
        case .error: return WhispyTheme.danger
        case .idle, .ready: return viewModel.isHostWarm ? WhispyTheme.ready : WhispyTheme.lineStrong
        }
    }

    // MARK: - Keycap Hybrid Hold / Tap / Drag-to-Cancel Handling

    private func beginKeycapTouch() {
        isKeycapTouchDown = true
        cancelHoldThresholdTimer()
        viewModel.handleKeycapTouchDown()

        if viewModel.gestureState == .pressing {
            let workItem = DispatchWorkItem {
                guard isKeycapTouchDown else { return }
                viewModel.handleKeycapHoldTimer()
            }
            holdThresholdWorkItem = workItem
            DispatchQueue.main.asyncAfter(
                deadline: .now() + KeyboardDictationGesture.defaultHoldThresholdSeconds + 0.005,
                execute: workItem
            )
        }
    }

    private func finishKeycapTouch() {
        isKeycapTouchDown = false
        cancelHoldThresholdTimer()
        viewModel.handleKeycapTouchUp()
    }

    private func cancelHoldThresholdTimer() {
        holdThresholdWorkItem?.cancel()
        holdThresholdWorkItem = nil
    }

    // MARK: - Delete Repeat Handling

    private func beginDeletePress() {
        isDeletePressed = true
        didRepeatDelete = false
        stopDeleteRepeat()

        let workItem = DispatchWorkItem {
            guard isDeletePressed else { return }
            didRepeatDelete = true
            viewModel.onDeleteBackward?()
            deleteRepeatTimer = Timer.scheduledTimer(
                withTimeInterval: Self.deleteRepeatIntervalSeconds,
                repeats: true
            ) { _ in
                viewModel.onDeleteBackward?()
            }
        }
        deleteHoldWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.deleteHoldDelaySeconds,
            execute: workItem
        )
    }

    private func endDeletePress() {
        let shouldFireSingleTap = isDeletePressed && !didRepeatDelete
        isDeletePressed = false
        didRepeatDelete = false
        stopDeleteRepeat()
        if shouldFireSingleTap {
            viewModel.onDeleteBackward?()
        }
    }

    private func stopDeleteRepeat() {
        deleteHoldWorkItem?.cancel()
        deleteHoldWorkItem = nil
        deleteRepeatTimer?.invalidate()
        deleteRepeatTimer = nil
    }
}

private struct PolymathKeyPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.78 : 1.0)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}
