import AppKit
import Combine
import SwiftUI

// Notch Overlay View

struct NotchOverlayView: View {
    @ObservedObject var appState: AppState
    var onStopRecording: () -> Void
    var onDismiss: () -> Void

    @State private var elapsedSeconds: Int = 0
    @State private var audioDetected = false
    @State private var showTranscript = false

    private let durationTimer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var isExpanded: Bool {
        !appState.lastTranscript.isEmpty && appState.status != .ready
    }

    private var hasWarning: Bool {
        appState.warningMessage != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            warningBanner
            compactBar
            separator
            transcriptText
        }
        .frame(width: isExpanded ? 340 : (hasWarning ? 280 : 210), alignment: .leading)
        .background(pillBackground)
        .overlay(pillBorder)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .onTapGesture {
            if hasWarning {
                appState.dismissWarning()
                return
            }
            if appState.isRecording {
                onStopRecording()
            } else if appState.status == .ready {
                onDismiss()
            }
        }
        .onReceive(durationTimer) { _ in
            if appState.isRecording {
                elapsedSeconds += 1
            }
        }
        .onChange(of: appState.isRecording) { recording in
            if recording { elapsedSeconds = 0; audioDetected = false }
        }
        .onChange(of: isExpanded) { expanded in
            if expanded {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    withAnimation(.timingCurve(0.65, 0, 0.35, 1, duration: 0.35)) {
                        showTranscript = true
                        audioDetected = true
                    }
                }
            } else {
                withAnimation(.timingCurve(0.65, 0, 0.35, 1, duration: 0.25)) {
                    showTranscript = false
                }
            }
        }
        .onChange(of: appState.status) { status in
            if status == .ready {
                withAnimation(.timingCurve(0.65, 0, 0.35, 1, duration: 0.22)) {
                    showTranscript = false
                    audioDetected = false
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.timingCurve(0.65, 0, 0.35, 1, duration: 0.35), value: isExpanded)
        .animation(.timingCurve(0.65, 0, 0.35, 1, duration: 0.35), value: showTranscript)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: hasWarning)
    }

    // MARK: - Warning Banner

    @ViewBuilder
    private var warningBanner: some View {
        if let message = appState.warningMessage {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.yellow)

                Text(message)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.yellow.opacity(0.18))
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    // MARK: - Compact Bar

    private var compactBar: some View {
        HStack(spacing: 8) {
            statusDot

            ZStack(alignment: .leading) {
                Text(statusLabel)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
                    .opacity(audioDetected ? 0 : 1)
                    .blur(radius: audioDetected ? 4 : 0)

                if appState.status == .recording {
                    AudioVisualizerBars(audioLevel: appState.audioLevel)
                        .opacity(audioDetected ? 0.8 : 0)
                        .blur(radius: audioDetected ? 0 : 4)
                }
            }

            Spacer(minLength: 0)

            modeBadge

            if appState.status == .recording {
                Text(formatDuration(elapsedSeconds))
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.7))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var modeBadge: some View {
        Text(appState.dictationMode.shortBadge)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.white.opacity(0.78))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.white.opacity(0.12))
            .clipShape(Capsule())
    }

    private var statusDot: some View {
        let recording = appState.status == .recording
        return Circle()
            .fill(dotColor)
            .frame(width: 8, height: 8)
            .shadow(color: recording ? .red.opacity(0.9) : .clear, radius: recording ? 4 : 0)
    }

    private var dotColor: Color {
        switch appState.status {
        case .recording: return .red
        case .transcribing, .formatting: return .cyan
        case .ready: return .green
        case .error: return .orange
        case .idle: return .gray
        }
    }

    private var statusLabel: String {
        switch appState.status {
        case .idle: return "Ready"
        case .recording: return "Listening"
        case .transcribing: return "Transcribing…"
        case .formatting: return "Formatting…"
        case .ready: return "Transcript saved"
        case .error: return "Error"
        }
    }

    // MARK: - Expanded Content

    private var separator: some View {
        RoundedRectangle(cornerRadius: 1.5)
            .fill(.white.opacity(0.1))
            .frame(width: isExpanded ? nil : 0, height: isExpanded ? 1 : 0)
            .padding(.horizontal, isExpanded ? 10 : 0)
    }

    private var transcriptText: some View {
        AnimatedTranscriptView(
            stableText: appState.stableTranscript,
            unstableText: appState.unstableTranscript
        )
        .padding(.horizontal, 14)
        .padding(.bottom, showTranscript ? 6 : 0)
        .frame(maxWidth: .infinity, maxHeight: showTranscript ? .none : 0, alignment: .top)
        .clipped()
        .opacity(showTranscript ? 1 : 0)
    }

    // MARK: - Pill Shape

    private var cornerRadius: CGFloat {
        isExpanded ? 18 : 22
    }

    private var pillBackground: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(.black.opacity(0.9))
    }

    private var pillBorder: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .strokeBorder(.white.opacity(0.08), lineWidth: 0.5)
    }

    private func formatDuration(_ totalSeconds: Int) -> String {
        String(format: "%d:%02d", totalSeconds / 60, totalSeconds % 60)
    }
}

// MARK: - Animated Transcript View

struct AnimatedTranscriptView: View {
    let stableText: String
    let unstableText: String
    @State private var words: [Word] = []
    @State private var contentHeight: CGFloat = 0

    private let maxDisplayHeight: CGFloat = 72
    private let overflowThreshold: CGFloat = 80
    private var clampedHeight: CGFloat { min(contentHeight + 10, maxDisplayHeight) }
    private var isOverflowing: Bool { contentHeight + 10 > overflowThreshold }

    private var combinedKey: String {
        "\(stableText)\u{001F}\(unstableText)"
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                FlowLayout(spacing: 4) {
                    ForEach(words) { word in
                        WordView(word: word)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 10)
                .background(GeometryReader { geo in
                    Color.clear.preference(key: HeightKey.self, value: geo.size.height)
                })
                Color.clear.frame(height: 1).id("bottom")
            }
            .frame(maxWidth: .infinity, maxHeight: clampedHeight, alignment: .topLeading)
            .mask(
                LinearGradient(
                    colors: [isOverflowing ? .clear : .black, .black],
                    startPoint: .top,
                    endPoint: .center
                )
                .animation(.easeInOut(duration: 0.3), value: isOverflowing)
            )
            .onPreferenceChange(HeightKey.self) { newHeight in
                contentHeight = newHeight
            }
            .onChange(of: combinedKey) { _ in
                updateWords(stable: stableText, unstable: unstableText)
                withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onAppear {
                updateWords(stable: stableText, unstable: unstableText)
            }
        }
    }

    private func updateWords(stable: String, unstable: String) {
        let stableTokens = stable.split(separator: " ", omittingEmptySubsequences: true).map { (String($0), false) }
        let unstableTokens = unstable.split(separator: " ", omittingEmptySubsequences: true).map { (String($0), true) }
        let incoming = stableTokens + unstableTokens
        let old = words
        words = incoming.enumerated().map { i, item in
            let (text, isUnstable) = item
            if i < old.count, old[i].text == text {
                return Word(id: old[i].id, text: text, isNew: false, isUnstable: isUnstable)
            }
            return Word(id: UUID(), text: text, isNew: i >= old.count, isUnstable: isUnstable)
        }
    }

    private struct WordView: View {
        let word: Word
        @State private var appeared = false

        private var targetOpacity: Double {
            word.isUnstable ? 0.65 : 1.0
        }

        var body: some View {
            Text(word.text)
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(appeared ? targetOpacity : 0))
                .blur(radius: appeared ? 0 : (word.isNew ? 3 : 0))
                .offset(y: appeared ? 0 : (word.isNew ? 2 : 0))
                .animation(.easeInOut(duration: 0.18), value: word.isUnstable)
                .onAppear {
                    guard !appeared else { return }
                    withAnimation(word.isNew
                        ? .timingCurve(0.25, 0.1, 0.25, 1.0, duration: 0.45)
                        : .easeIn(duration: 0.2)
                    ) { appeared = true }
                }
        }
    }

    private struct Word: Identifiable {
        let id: UUID
        let text: String
        let isNew: Bool
        let isUnstable: Bool
    }

    private struct HeightKey: PreferenceKey {
        static var defaultValue: CGFloat = 0
        static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
    }
}

private struct FlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        layout(in: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (i, offset) in layout(in: bounds.width, subviews: subviews).offsets.enumerated() {
            subviews[i].place(at: CGPoint(x: bounds.minX + offset.x, y: bounds.minY + offset.y), proposal: .unspecified)
        }
    }

    private func layout(in maxWidth: CGFloat, subviews: Subviews) -> (size: CGSize, offsets: [CGPoint]) {
        var offsets: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for sub in subviews {
            let s = sub.sizeThatFits(.unspecified)
            if x + s.width > maxWidth, x > 0 {
                y += rowHeight + spacing
                x = 0; rowHeight = 0
            }
            offsets.append(CGPoint(x: x, y: y))
            x += s.width + spacing
            rowHeight = max(rowHeight, s.height)
        }
        return (CGSize(width: maxWidth, height: y + rowHeight), offsets)
    }
}

// MARK: - Audio Visualizer Bars

struct AudioVisualizerBars: View {
    let audioLevel: Float
    private let barCount = 5
    private let centerScales: [CGFloat] = [0.45, 0.75, 1.0, 0.75, 0.45]
    private let phaseOffsets: [Double] = [0.05, 0.18, 0.09, 0.25, 0.13]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<barCount, id: \.self) { index in
                AudioBar(level: audioLevel, scale: centerScales[index], phaseOffset: phaseOffsets[index])
            }
        }
        .frame(height: 14)
    }
}

private struct AudioBar: View {
    let level: Float
    let scale: CGFloat
    let phaseOffset: Double

    private var height: CGFloat {
        let normalised = CGFloat(min(level / 0.1, 1.0))
        return max(2, normalised * 14 * scale)
    }

    var body: some View {
        RoundedRectangle(cornerRadius: 1.5)
            .fill(.white.opacity(1.0))
            .frame(width: 2, height: height)
            .animation(.interpolatingSpring(stiffness: 280, damping: 16).delay(phaseOffset * 0.3), value: level)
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
            ctx.duration = 0.25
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
            ctx.duration = 0.3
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
        let delayMs = min(5000, max(1500, wordCount * 400))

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
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = hosting
        panel.isMovableByWindowBackground = false

        self.panel = panel
        positionPanel()

        // Only re-frame when structural overlay state changes (not 30 Hz audioLevel ticks).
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

    private static let panelWidth: CGFloat = 340
    private static let panelHeight: CGFloat = 148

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
