import SwiftUI

final class KeyboardViewModel: ObservableObject {
    @Published var snapshot: SharedLiveSnapshot = KeyboardSharedState.readSnapshot()
    @Published var isHostWarm: Bool = false
    @Published var detachedInsertText: String?
    @Published var needsInputModeSwitchKey: Bool = true
    @Published var hasFullAccess: Bool = true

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
        snapshot = newSnapshot
        if forceWarm || newSnapshot.isRecording || newSnapshot.isHostWarm() {
            isHostWarm = true
        } else {
            isHostWarm = false
        }
    }

    var activeModelBadge: String {
        guard snapshot.isModelLoaded, let id = snapshot.selectedModelID else {
            return "No Model"
        }
        if id.hasPrefix("tinyasr") { return "TinyASR" }
        return id
            .replacingOccurrences(of: "whisper-", with: "Whisper ")
            .replacingOccurrences(of: ".en", with: " EN")
            .capitalized
    }

    var statusLabel: String {
        if !hasFullAccess {
            return "Enable Allow Full Access in Keyboard Settings"
        }
        if !snapshot.canRecord {
            return "Open Whispy to load a speech model"
        }
        switch snapshot.status {
        case .recording: return "Listening…"
        case .transcribing: return "Transcribing…"
        case .formatting: return "Formatting…"
        case .error: return snapshot.warning ?? "Error — open Whispy"
        case .idle, .ready:
            return isHostWarm ? "Instant dictation ready" : "Tap mic to wake & dictate"
        }
    }
}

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
        VStack(spacing: 8) {
            topStatusBar
            transcriptPreviewStrip
            centerActionRow
            bottomUtilityRow
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .frame(height: 232)
        .background(Color(.systemGroupedBackground))
        .onDisappear {
            stopDeleteRepeat()
        }
    }

    // MARK: - Top Status Bar

    private var topStatusBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 7, height: 7)
                Text("Whispy")
                    .font(.caption.weight(.semibold))
            }

            Text(viewModel.activeModelBadge)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(Capsule())

            Spacer(minLength: 4)

            if let pending = viewModel.detachedInsertText, !pending.isEmpty {
                Button {
                    viewModel.onInsertDetached?(pending)
                } label: {
                    Label("Insert", systemImage: "text.insert")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.accentColor)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            } else if !viewModel.snapshot.canRecord {
                Link(destination: Self.openAppURL) {
                    Label("Open App", systemImage: "arrow.up.forward.app")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.accentColor.opacity(0.12))
                        .clipShape(Capsule())
                }
            } else {
                Text(viewModel.isHostWarm ? "Live" : "Standby")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(viewModel.isHostWarm ? .green : .secondary)
            }
        }
    }

    // MARK: - Live Stable + Unstable Preview Strip

    private var transcriptPreviewStrip: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let warning = viewModel.snapshot.warning, !warning.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    Text(warning)
                        .font(.caption2)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
            }

            if !viewModel.snapshot.fullText.isEmpty {
                ScrollView(.vertical, showsIndicators: false) {
                    (Text(viewModel.snapshot.stableText)
                        .foregroundColor(.primary)
                        + Text(viewModel.snapshot.unstableText)
                        .foregroundColor(.secondary.opacity(0.75)))
                        .font(.subheadline)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 44)
            } else {
                Text(viewModel.statusLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: 44)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Center Action Row (Visualizer + Mic Pill + Cancel)

    private var centerActionRow: some View {
        HStack(spacing: 12) {
            if viewModel.snapshot.isRecording {
                Button {
                    viewModel.onCancel?()
                } label: {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 40, height: 40)
                        .background(Color(.secondarySystemGroupedBackground))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cancel dictation")
            }

            micActionControl

            if viewModel.snapshot.isRecording {
                KeyboardLevelBars(level: viewModel.snapshot.audioLevel)
                    .frame(width: 44, height: 28)
            }
        }
        .frame(height: 48)
    }

    @ViewBuilder
    private var micActionControl: some View {
        if viewModel.snapshot.isRecording {
            Button {
                viewModel.onStop?()
            } label: {
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.white)
                        .frame(width: 14, height: 14)
                    Text("Stop")
                        .font(.headline)
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 26)
                .frame(height: 44)
                .background(Color.red)
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        } else if !viewModel.snapshot.canRecord {
            Link(destination: Self.openAppURL) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle")
                        .font(.headline)
                    Text("Load Model in Whispy")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 20)
                .frame(height: 44)
                .background(Color.accentColor)
                .clipShape(Capsule())
            }
        } else if viewModel.isHostWarm {
            // Host background audio session is warm -> zero-app-switch Darwin command.
            Button {
                viewModel.onStartWarm?()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "mic.fill")
                        .font(.headline)
                    Text("Dictate")
                        .font(.headline)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 28)
                .frame(height: 44)
                .background(Color.accentColor)
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        } else {
            // Cold host -> 100% public SwiftUI Link bootstrap via whispy://record.
            Link(destination: Self.recordURL) {
                HStack(spacing: 8) {
                    Image(systemName: "mic.fill")
                        .font(.headline)
                    Text("Dictate")
                        .font(.headline)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 28)
                .frame(height: 44)
                .background(Color.accentColor)
                .clipShape(Capsule())
            }
        }
    }

    // MARK: - Bottom Utility Key Row

    private var bottomUtilityRow: some View {
        HStack(spacing: 6) {
            if viewModel.needsInputModeSwitchKey {
                Button {
                    viewModel.onNextKeyboard?()
                } label: {
                    Image(systemName: "globe")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 38)
                        .background(Color(.tertiarySystemFill))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Next Keyboard")
            }

            Button {
                viewModel.onInsertSpace?()
            } label: {
                Text("space")
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 38)
                    .background(Color(.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)

            Button {
                viewModel.onInsertReturn?()
            } label: {
                Image(systemName: "return")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.primary)
                    .frame(width: 56, height: 38)
                    .background(Color(.tertiarySystemFill))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Return")

            Image(systemName: "delete.left")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: 48, height: 38)
                .background(Color(.tertiarySystemFill))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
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
        }
    }

    private var statusDotColor: Color {
        switch viewModel.snapshot.status {
        case .recording: return .red
        case .transcribing, .formatting: return .blue
        case .error: return .orange
        case .idle, .ready: return viewModel.isHostWarm ? .green : .gray
        }
    }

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

private struct KeyboardLevelBars: View {
    let level: Float
    private let scales: [CGFloat] = [0.4, 0.7, 1.0, 0.85, 0.65, 0.9, 0.45]

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<scales.count, id: \.self) { index in
                let normalized = CGFloat(min(max(level / 0.12, 0.1), 1.0))
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.red)
                    .frame(width: 3, height: max(4, normalized * 24 * scales[index]))
                    .animation(.easeOut(duration: 0.08), value: level)
            }
        }
    }
}
