import SwiftUI

final class KeyboardViewModel: ObservableObject {
    @Published var snapshot: SharedLiveSnapshot = KeyboardSharedState.readSnapshot()
    @Published var isHostWarm: Bool = false
    @Published var detachedInsertText: String?
    @Published var needsInputModeSwitchKey: Bool = true
    @Published var hasFullAccess: Bool = true
    @Published var recordingStartedAt: Date?

    var onStartWarm: (() -> Void)?
    var onStop: (() -> Void)?
    var onCancel: (() -> Void)?
    var onInsertDetached: ((String) -> Void)?
    var onDismissDetached: (() -> Void)?
    var onInsertSpace: (() -> Void)?
    var onInsertReturn: (() -> Void)?
    var onDeleteBackward: (() -> Void)?
    var onNextKeyboard: (() -> Void)?

    func applySnapshot(_ newSnapshot: SharedLiveSnapshot, forceWarm: Bool = false) {
        let wasRecording = snapshot.isRecording
        snapshot = newSnapshot
        if newSnapshot.isRecording && !wasRecording {
            recordingStartedAt = Date()
        } else if !newSnapshot.isRecording {
            recordingStartedAt = nil
        }

        if forceWarm || newSnapshot.isRecording || newSnapshot.isHostWarm() {
            isHostWarm = true
        } else {
            isHostWarm = false
        }
    }

    var activeModelBadge: String {
        guard snapshot.isModelLoaded, let id = snapshot.selectedModelID else {
            return "NO VOICE"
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
            return "Set up a voice in Whispy"
        }
        switch snapshot.status {
        case .recording: return "Listening…"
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
        .onDisappear {
            stopDeleteRepeat()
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
                    if viewModel.snapshot.isRecording {
                        Rectangle()
                            .fill(WhispyTheme.accent)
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
        let isRecording = viewModel.snapshot.isRecording

        ZStack(alignment: .topTrailing) {
            Group {
                if isRecording {
                    Button {
                        viewModel.onStop?()
                    } label: {
                        keycapInterior(isRecording: true)
                    }
                    .buttonStyle(PolymathKeyPressStyle())
                } else if !viewModel.snapshot.canRecord {
                    Link(destination: Self.openAppURL) {
                        keycapInterior(isRecording: false)
                    }
                } else if viewModel.isHostWarm {
                    Button {
                        viewModel.onStartWarm?()
                    } label: {
                        keycapInterior(isRecording: false)
                    }
                    .buttonStyle(PolymathKeyPressStyle())
                } else {
                    Link(destination: Self.recordURL) {
                        keycapInterior(isRecording: false)
                    }
                }
            }

            if isRecording {
                Button {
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

    private func keycapInterior(isRecording: Bool) -> some View {
        VStack(spacing: 14) {
            LiveBreathWaveView(
                audioLevel: viewModel.snapshot.audioLevel,
                isLive: isRecording,
                strokeColor: WhispyTheme.ink,
                dotColor: WhispyTheme.accent,
                lineWidth: 1.7,
                dotSize: 5.0
            )
            .frame(width: 176, height: 32)

            HStack(spacing: 6) {
                Text(viewModel.statusLabel)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(WhispyTheme.ink)

                if isRecording, let started = viewModel.recordingStartedAt {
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
                            isRecording ? WhispyTheme.accent : WhispyTheme.lineStrong,
                            lineWidth: isRecording ? 1.5 : 1.0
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
        switch viewModel.snapshot.status {
        case .recording: return WhispyTheme.accent
        case .transcribing, .formatting: return WhispyTheme.caution
        case .error: return WhispyTheme.danger
        case .idle, .ready: return viewModel.isHostWarm ? WhispyTheme.ready : WhispyTheme.lineStrong
        }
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
