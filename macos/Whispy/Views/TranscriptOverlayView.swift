import AppKit
import Combine
import SwiftUI

// MARK: - The Capsule (Notch Overlay)

struct NotchOverlayView: View {
    @ObservedObject var appState: AppState
    var onStopRecording: () -> Void
    var onDismiss: () -> Void

    private var isSettling: Bool {
        appState.status == .transcribing || appState.status == .formatting
    }

    private var isPasted: Bool {
        appState.status == .ready && !appState.lastTranscript.isEmpty
    }

    private var hasLiveTranscript: Bool {
        appState.isRecording && !appState.lastTranscript.isEmpty
    }

    private var hasWarning: Bool {
        appState.warningMessage != nil
    }

    private var capsuleWidth: CGFloat {
        if isPasted || hasLiveTranscript || hasWarning {
            return 336
        }
        return 252
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let warning = appState.warningMessage {
                warningBanner(warning)
            }

            if isPasted {
                pastedContent
            } else {
                activeCapsuleContent
            }
        }
        .frame(width: capsuleWidth, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(WhispyPalette.capsuleBlack)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(WhispyPalette.capsuleBorder, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onTapGesture {
            if hasWarning {
                appState.dismissWarning()
                return
            }
            if appState.isRecording {
                onStopRecording()
            } else if appState.status == .ready || appState.status == .error {
                onDismiss()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.easeOut(duration: 0.16), value: appState.status)
        .animation(.easeOut(duration: 0.16), value: hasLiveTranscript)
        .animation(.easeOut(duration: 0.16), value: hasWarning)
    }

    // MARK: - Warning Strip

    private func warningBanner(_ message: String) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(WhispyPalette.caution)
                .frame(width: 6, height: 6)

            Text(message)
                .font(WhispyFont.ui(11, weight: .medium))
                .foregroundStyle(WhispyPalette.bone)
                .lineLimit(2)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(WhispyPalette.caution.opacity(0.14))
    }

    // MARK: - Live & Settling States (Continuous Breath Curve — Never Bars)

    private var activeCapsuleContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(activeDotColor)
                    .frame(width: 6, height: 6)

                Text(activeStateLabel)
                    .silkscreen(size: 9.5, weight: .semibold)
                    .foregroundStyle(WhispyPalette.bone.opacity(isSettling ? 0.6 : 0.9))

                Spacer(minLength: 0)

                Text(formatDuration(appState.recordingElapsedSeconds))
                    .font(WhispyFont.mono(10.5, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(WhispyPalette.bone.opacity(0.65))
            }

            LiveBreathWaveView(
                audioLevel: appState.audioLevel,
                isLive: appState.isRecording,
                isSettling: isSettling,
                strokeColor: WhispyPalette.bone,
                dotColor: WhispyPalette.emberDark,
                lineWidth: 1.6
            )
            .frame(height: 22)

            if hasLiveTranscript {
                Rectangle()
                    .fill(WhispyPalette.capsuleBorder)
                    .frame(height: 1)

                (Text(appState.stableTranscript)
                    .foregroundColor(WhispyPalette.bone)
                + Text(appState.unstableTranscript)
                    .foregroundColor(WhispyPalette.bone.opacity(0.45))
                + Text("|")
                    .foregroundColor(WhispyPalette.emberDark))
                .font(WhispyFont.transcript(13))
                .lineSpacing(3)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: - Pasted Confirmation State

    private var pastedContent: some View {
        let words = appState.lastTranscript.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
        let autoPasteEnabled = (UserDefaults.standard.object(forKey: "autoPaste") as? Bool) ?? true

        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Circle()
                    .fill(WhispyPalette.ready)
                    .frame(width: 6, height: 6)

                Text(autoPasteEnabled ? "PASTED" : "COPIED")
                    .silkscreen(size: 9.5, weight: .semibold)
                    .foregroundStyle(WhispyPalette.ready)

                Spacer(minLength: 0)

                Text("\(words) W")
                    .silkscreen(size: 9.5, weight: .regular)
                    .monospacedDigit()
                    .foregroundStyle(WhispyPalette.bone.opacity(0.55))
            }

            Text(appState.lastTranscript)
                .font(WhispyFont.transcript(13.5))
                .lineSpacing(3)
                .foregroundStyle(WhispyPalette.bone)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack {
                if autoPasteEnabled, let target = appState.lastTargetAppName {
                    Text("↵ Pasted · \(target)")
                } else if autoPasteEnabled {
                    Text("↵ Pasted")
                } else {
                    Text("Copied to clipboard")
                }

                Spacer(minLength: 0)

                if appState.lastCommitUsedFinalPaste {
                    Text("⌘Z to undo")
                }
            }
            .font(WhispyFont.mono(9.5, weight: .regular))
            .foregroundStyle(WhispyPalette.bone.opacity(0.55))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var activeDotColor: Color {
        switch appState.status {
        case .recording: return WhispyPalette.emberDark
        case .transcribing, .formatting: return WhispyPalette.bone.opacity(0.5)
        case .error: return WhispyPalette.danger
        default: return WhispyPalette.ready
        }
    }

    private var activeStateLabel: String {
        switch appState.status {
        case .recording: return appState.isRecordingLocked ? "LOCKED" : "LIVE"
        case .transcribing, .formatting: return "SETTLING"
        case .error: return "ERROR"
        default: return "READY"
        }
    }

    private func formatDuration(_ totalSeconds: Int) -> String {
        String(format: "%02d:%02d", totalSeconds / 60, totalSeconds % 60)
    }
}

// MARK: - Overlay Panel Controller

class OverlayPanelController {
    private var panel: NSPanel?
    private var hostingView: NSHostingView<NotchOverlayView>?
    private unowned let appState: AppState
    private var dismissWorkItem: DispatchWorkItem?
    private var layoutObserver: AnyCancellable?
    private var shouldBeVisible = false

    init(appState: AppState) {
        self.appState = appState
    }

    func show() {
        shouldBeVisible = true
        dismissWorkItem?.cancel()
        dismissWorkItem = nil

        if panel == nil {
            createPanel()
        }

        updatePanelFrame()
        panel?.alphaValue = 0
        panel?.orderFront(nil)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            self.panel?.animator().alphaValue = 1
        }
    }

    func hide() {
        shouldBeVisible = false
        dismissWorkItem?.cancel()
        dismissWorkItem = nil

        guard let panel = panel else { return }

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.2
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }) { [weak self] in
            guard let self = self, !self.shouldBeVisible else { return }
            panel.orderOut(nil)
        }
    }

    func scheduleAutoDismiss() {
        dismissWorkItem?.cancel()

        let wordCount = max(1, appState.lastTranscript.split(separator: " ").count)
        let delayMs = min(4500, max(1600, wordCount * 350))

        let work = DispatchWorkItem { [weak self] in
            self?.hide()
        }
        dismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
    }

    // MARK: - Private

    private func createPanel() {
        let view = NotchOverlayView(
            appState: appState,
            onStopRecording: { [weak self] in
                self?.appState.stopRecording()
            },
            onDismiss: { [weak self] in
                self?.hide()
            }
        )

        let hosting = NSHostingView(rootView: view)
        self.hostingView = hosting

        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: CGSize(width: Self.panelWidth, height: Self.panelHeight)),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = hosting
        panel.isMovableByWindowBackground = false

        self.panel = panel
        positionPanel()

        layoutObserver = Publishers.CombineLatest3(
            appState.$lastTranscript.map(\.isEmpty).removeDuplicates(),
            appState.$warningMessage.map { $0 != nil }.removeDuplicates(),
            appState.$status.removeDuplicates()
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            self?.updatePanelFrame()
        }
    }

    private static let panelWidth: CGFloat = 352
    private static let panelHeight: CGFloat = 160

    private func updatePanelFrame() {
        guard let panel = panel, let screen = NSScreen.main else { return }

        let topY = screen.visibleFrame.maxY
        let x = screen.frame.midX - Self.panelWidth / 2
        let y = topY - Self.panelHeight - 4

        panel.setFrame(NSRect(x: x, y: y, width: Self.panelWidth, height: Self.panelHeight), display: true)
    }

    private func positionPanel() {
        guard let panel = panel, let screen = NSScreen.main else { return }

        let panelSize = panel.frame.size
        let topY = screen.visibleFrame.maxY
        let x = screen.frame.midX - panelSize.width / 2
        let y = topY - panelSize.height - 4

        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }
}
