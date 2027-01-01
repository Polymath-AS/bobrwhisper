import AppIntents
import SwiftUI

// MARK: - Live Activity Presentation Helpers

public enum LiveActivityPresentation {
    public static func breathAmplitude(for audioLevel: Float, isRecording: Bool) -> CGFloat {
        guard isRecording else { return 0.35 }
        return CGFloat(min(max(audioLevel / 0.10, 0.45), 1.25))
    }

    public static func formatElapsed(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        return String(format: "%d:%02d", clamped / 60, clamped % 60)
    }

    public static func statusColor(isRecording: Bool, isFinalizing: Bool) -> Color {
        if isRecording {
            return WhispyTheme.liveEmber
        }
        if isFinalizing {
            return WhispyTheme.liveMuted
        }
        return WhispyTheme.ready
    }
}

// MARK: - Shared Lock Screen & Dynamic Island Presentation Views

public struct LockScreenLiveActivityCardView: View {
    public let startedAt: Date
    public let committed: String
    public let partial: String
    public let isRecording: Bool
    public let isFinalizing: Bool
    public let audioLevel: Float
    public let wavePhase: Double
    public let finalElapsedSeconds: Int?

    public init(
        startedAt: Date,
        committed: String,
        partial: String,
        isRecording: Bool,
        isFinalizing: Bool,
        audioLevel: Float,
        wavePhase: Double = 0,
        finalElapsedSeconds: Int? = nil
    ) {
        self.startedAt = startedAt
        self.committed = committed
        self.partial = partial
        self.isRecording = isRecording
        self.isFinalizing = isFinalizing
        self.audioLevel = audioLevel
        self.wavePhase = wavePhase
        self.finalElapsedSeconds = finalElapsedSeconds
    }

    private var hasText: Bool {
        !committed.isEmpty || !partial.isEmpty
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                WhispyIconMark(size: 20, cornerRadius: 5, steps: BreathGeometry.liveActivitySteps)

                WhispyWordmark(
                    size: 14,
                    inkColor: WhispyTheme.liveBone,
                    accentColor: WhispyTheme.liveEmber
                )

                Spacer(minLength: 8)

                HStack(spacing: 5) {
                    SignalLED(
                        color: LiveActivityPresentation.statusColor(
                            isRecording: isRecording,
                            isFinalizing: isFinalizing
                        ),
                        size: 6
                    )
                    LiveElapsedTimerText(
                        startedAt: startedAt,
                        isRecording: isRecording,
                        isFinalizing: isFinalizing,
                        finalElapsedSeconds: finalElapsedSeconds,
                        color: WhispyTheme.liveBone
                    )
                }
            }

            LiveWordTickerView(
                committed: committed,
                partial: partial,
                isRecording: isRecording,
                isFinalizing: isFinalizing,
                fontSize: 21
            )

            HStack(spacing: 12) {
                if isRecording {
                    BreathGlyphView(
                        strokeColor: WhispyTheme.liveBone,
                        dotColor: WhispyTheme.liveEmber,
                        lineWidth: 1.6,
                        dotSize: 4.5,
                        amplitudeScale: LiveActivityPresentation.breathAmplitude(
                            for: audioLevel,
                            isRecording: true
                        ),
                        phase: CGFloat(wavePhase),
                        steps: BreathGeometry.liveActivitySteps
                    )
                    .frame(maxWidth: .infinity)
                    .frame(height: 18)

                    HStack(spacing: 8) {
                        LiveActivityCancelButton(size: 32)
                        LiveActivityStopButton(size: 32)
                    }
                } else if isFinalizing {
                    Text("FINALIZING TRANSCRIPT…")
                        .monoSilkscreen(size: 9.5, weight: .medium, color: WhispyTheme.liveMuted)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                } else {
                    Text(hasText ? "TRANSCRIPT READY · ON-DEVICE" : "DONE")
                        .monoSilkscreen(size: 9.5, weight: .medium, color: WhispyTheme.liveMuted)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    if hasText {
                        LiveActivityCopyButton()
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(WhispyTheme.liveBlack)
    }
}

public struct DynamicIslandExpandedLeadingView: View {
    public let audioLevel: Float
    public let isRecording: Bool
    public let wavePhase: Double

    public init(
        audioLevel: Float = 0,
        isRecording: Bool = true,
        wavePhase: Double = 0
    ) {
        self.audioLevel = audioLevel
        self.isRecording = isRecording
        self.wavePhase = wavePhase
    }

    public var body: some View {
        HStack(spacing: 6) {
            BreathGlyphView(
                strokeColor: WhispyTheme.liveBone,
                dotColor: isRecording ? WhispyTheme.liveEmber : WhispyTheme.ready,
                lineWidth: 1.6,
                dotSize: 3.5,
                amplitudeScale: LiveActivityPresentation.breathAmplitude(
                    for: audioLevel,
                    isRecording: isRecording
                ),
                phase: CGFloat(wavePhase),
                steps: BreathGeometry.liveActivitySteps
            )
            .frame(width: 24, height: 13)

            WhispyWordmark(
                size: 14,
                inkColor: WhispyTheme.liveBone,
                accentColor: WhispyTheme.liveEmber
            )
        }
        .padding(.leading, 4)
    }
}

public struct DynamicIslandExpandedTrailingView: View {
    public let startedAt: Date
    public let isRecording: Bool
    public let isFinalizing: Bool
    public let finalElapsedSeconds: Int?

    public init(
        startedAt: Date,
        isRecording: Bool = true,
        isFinalizing: Bool = false,
        finalElapsedSeconds: Int? = nil
    ) {
        self.startedAt = startedAt
        self.isRecording = isRecording
        self.isFinalizing = isFinalizing
        self.finalElapsedSeconds = finalElapsedSeconds
    }

    public var body: some View {
        HStack(spacing: 5) {
            SignalLED(
                color: LiveActivityPresentation.statusColor(
                    isRecording: isRecording,
                    isFinalizing: isFinalizing
                ),
                size: 6
            )
            LiveElapsedTimerText(
                startedAt: startedAt,
                isRecording: isRecording,
                isFinalizing: isFinalizing,
                finalElapsedSeconds: finalElapsedSeconds,
                color: WhispyTheme.liveBone
            )
        }
        .padding(.trailing, 4)
    }
}

public struct DynamicIslandExpandedBottomView: View {
    public let modelShortName: String
    public let committed: String
    public let partial: String
    public let isRecording: Bool
    public let isFinalizing: Bool
    public let audioLevel: Float
    public let wavePhase: Double

    public init(
        modelShortName: String,
        committed: String = "",
        partial: String = "",
        isRecording: Bool = true,
        isFinalizing: Bool = false,
        audioLevel: Float = 0,
        wavePhase: Double = 0
    ) {
        self.modelShortName = modelShortName
        self.committed = committed
        self.partial = partial
        self.isRecording = isRecording
        self.isFinalizing = isFinalizing
        self.audioLevel = audioLevel
        self.wavePhase = wavePhase
    }

    private var hasText: Bool {
        !committed.isEmpty || !partial.isEmpty
    }

    private var footerLabel: String {
        if isRecording {
            return "\(modelShortName.uppercased()) · ON-DEVICE"
        }
        if isFinalizing {
            return "FINALIZING…"
        }
        return hasText ? "READY · TAP COPY" : "DONE"
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            LiveWordTickerView(
                committed: committed,
                partial: partial,
                isRecording: isRecording,
                isFinalizing: isFinalizing,
                fontSize: 19
            )

            HStack(spacing: 10) {
                Text(footerLabel)
                    .monoSilkscreen(size: 9.5, weight: .medium, color: WhispyTheme.liveMuted)
                    .lineLimit(1)

                Spacer(minLength: 8)

                if isRecording {
                    HStack(spacing: 8) {
                        LiveActivityCancelButton(size: 30)
                        LiveActivityStopButton(size: 30)
                    }
                } else if !isFinalizing && hasText {
                    LiveActivityCopyButton()
                }
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
    }
}

public struct DynamicIslandCompactLeadingView: View {
    public static let compactFixedWidth: CGFloat = DynamicIslandCompactTrailingView.compactFixedWidth

    public let committed: String
    public let partial: String
    public let audioLevel: Float
    public let isRecording: Bool
    public let isFinalizing: Bool
    public let wavePhase: Double

    public init(
        committed: String = "",
        partial: String = "",
        audioLevel: Float = 0,
        isRecording: Bool = true,
        isFinalizing: Bool = false,
        wavePhase: Double = 0
    ) {
        self.committed = committed
        self.partial = partial
        self.audioLevel = audioLevel
        self.isRecording = isRecording
        self.isFinalizing = isFinalizing
        self.wavePhase = wavePhase
    }

    public var body: some View {
        let split = LiveTickerFormatter.compactSplit(
            stableText: committed,
            unstableText: partial
        )
        if !split.leading.isEmpty {
            Color.clear
                .frame(width: Self.compactFixedWidth, height: 18)
                .overlay(alignment: .trailing) {
                    (Text(split.leading.committed).foregroundColor(WhispyTheme.liveBone)
                        + Text(split.leading.partial).foregroundColor(WhispyTheme.liveBone.opacity(0.72)))
                        .font(.system(size: 12.5, weight: .medium, design: .serif))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .contentTransition(.identity)
                }
                .clipped()
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .black, location: 0.38),
                            .init(color: .black, location: 1.0),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
        } else {
            SignalLED(
                color: isRecording ? WhispyTheme.liveEmber : WhispyTheme.ready,
                size: 6
            )
        }
    }
}

public struct DynamicIslandCompactTrailingView: View {
    public static let compactMaxCharacters: Int = 22
    public static let compactMinWidth: CGFloat = 48
    public static let compactMaxWidth: CGFloat = 92
    public static let compactFixedWidth: CGFloat = compactMaxWidth

    public let startedAt: Date
    public let committed: String
    public let partial: String
    public let isRecording: Bool
    public let isFinalizing: Bool
    public let finalElapsedSeconds: Int?

    public init(
        startedAt: Date,
        committed: String = "",
        partial: String = "",
        isRecording: Bool = true,
        isFinalizing: Bool = false,
        finalElapsedSeconds: Int? = nil
    ) {
        self.startedAt = startedAt
        self.committed = committed
        self.partial = partial
        self.isRecording = isRecording
        self.isFinalizing = isFinalizing
        self.finalElapsedSeconds = finalElapsedSeconds
    }

    private var compactSplit: LiveTickerFormatter.CompactSplit {
        LiveTickerFormatter.compactSplit(
            stableText: committed,
            unstableText: partial
        )
    }

    public var body: some View {
        let split = compactSplit
        let window = split.trailing
        if !window.isEmpty {
            let leadingFadeColor: Color = split.leading.isEmpty ? .clear : .black.opacity(0.65)
            let leadingFadeEnd: CGFloat = split.leading.isEmpty ? 0.06 : 0.18
            Color.clear
                .frame(width: Self.compactFixedWidth, height: 18)
                .overlay(alignment: .trailing) {
                    HStack(spacing: 1.5) {
                        (Text(window.committed).foregroundColor(WhispyTheme.liveBone)
                            + Text(window.partial).foregroundColor(WhispyTheme.liveBone.opacity(0.72)))
                            .font(.system(size: 12.5, weight: .medium, design: .serif))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .contentTransition(.identity)

                        if isRecording || isFinalizing {
                            Rectangle()
                                .fill(WhispyTheme.liveEmber)
                                .frame(width: 1.4, height: 11.5)
                                .padding(.leading, 0.5)
                        }
                    }
                }
                .clipped()
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: leadingFadeColor, location: 0.0),
                            .init(color: .black, location: leadingFadeEnd),
                            .init(color: .black, location: 1.0),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
        } else {
            LiveElapsedTimerText(
                startedAt: startedAt,
                isRecording: isRecording,
                isFinalizing: isFinalizing,
                finalElapsedSeconds: finalElapsedSeconds,
                color: isRecording ? WhispyTheme.liveEmber : WhispyTheme.ready
            )
        }
    }
}

public struct DynamicIslandMinimalGlyphView: View {
    public let audioLevel: Float
    public let isRecording: Bool
    public let wavePhase: Double

    public init(
        audioLevel: Float = 0,
        isRecording: Bool = true,
        wavePhase: Double = 0
    ) {
        self.audioLevel = audioLevel
        self.isRecording = isRecording
        self.wavePhase = wavePhase
    }

    public var body: some View {
        BreathGlyphView(
            strokeColor: WhispyTheme.liveBone,
            dotColor: isRecording ? WhispyTheme.liveEmber : WhispyTheme.ready,
            lineWidth: 1.4,
            dotSize: 3.0,
            amplitudeScale: LiveActivityPresentation.breathAmplitude(
                for: audioLevel,
                isRecording: isRecording
            ),
            phase: CGFloat(wavePhase),
            steps: BreathGeometry.liveActivitySteps
        )
        .frame(width: 18, height: 10)
    }
}

// MARK: - Smooth Right-to-Left Fading Word Ticker

public struct LiveWordTickerView: View {
    public static let defaultMaxCharacters: Int = 36

    public let committed: String
    public let partial: String
    public let isRecording: Bool
    public let isFinalizing: Bool
    public let fontSize: CGFloat
    public let maxCharacters: Int

    public init(
        committed: String,
        partial: String,
        isRecording: Bool = true,
        isFinalizing: Bool,
        fontSize: CGFloat,
        maxCharacters: Int = defaultMaxCharacters
    ) {
        self.committed = committed
        self.partial = partial
        self.isRecording = isRecording
        self.isFinalizing = isFinalizing
        self.fontSize = fontSize
        self.maxCharacters = maxCharacters
    }

    private var window: LiveTickerFormatter.TickerWindow {
        LiveTickerFormatter.format(
            stableText: committed,
            unstableText: partial,
            maxCharacters: maxCharacters
        )
    }

    public var body: some View {
        let displayWindow = window
        let hasText = !displayWindow.isEmpty
        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: fontSize * 1.32)
            .overlay(alignment: .trailing) {
                HStack(spacing: 2) {
                    if hasText {
                        (Text(displayWindow.committed).foregroundColor(WhispyTheme.liveBone)
                            + Text(displayWindow.partial).foregroundColor(WhispyTheme.liveBone.opacity(0.68)))
                            .font(.system(size: fontSize, weight: .regular, design: .serif))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .contentTransition(.identity)
                    } else {
                        Text(isFinalizing ? "Finishing up…" : (isRecording ? "Listening…" : "Done"))
                            .font(.system(size: fontSize, weight: .regular, design: .serif))
                            .foregroundStyle(WhispyTheme.liveMuted)
                            .lineLimit(1)
                            .contentTransition(.identity)
                    }

                    if isRecording || isFinalizing {
                        Rectangle()
                            .fill(WhispyTheme.liveEmber)
                            .frame(width: 1.8, height: fontSize * 0.96)
                            .padding(.leading, 1)
                    }
                }
            }
            .clipped()
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: .black, location: hasText ? 0.16 : 0.04),
                        .init(color: .black, location: 1.0),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
    }
}

// MARK: - Auto-Ticking / Freezing Mono Timer & Interactive Controls

public struct LiveElapsedTimerText: View {
    public let startedAt: Date
    public let isRecording: Bool
    public let isFinalizing: Bool
    public let finalElapsedSeconds: Int?
    public let color: Color

    public init(
        startedAt: Date,
        isRecording: Bool = true,
        isFinalizing: Bool = false,
        finalElapsedSeconds: Int? = nil,
        color: Color
    ) {
        self.startedAt = startedAt
        self.isRecording = isRecording
        self.isFinalizing = isFinalizing
        self.finalElapsedSeconds = finalElapsedSeconds
        self.color = color
    }

    public static func frozenLabel(
        isFinalizing: Bool,
        finalElapsedSeconds: Int?
    ) -> String {
        if let finalElapsedSeconds {
            return LiveActivityPresentation.formatElapsed(finalElapsedSeconds)
        }
        return isFinalizing ? "…" : "DONE"
    }

    public var body: some View {
        Group {
            if isRecording {
                Text(timerInterval: startedAt...Date.distantFuture, countsDown: false)
            } else {
                Text(Self.frozenLabel(isFinalizing: isFinalizing, finalElapsedSeconds: finalElapsedSeconds))
            }
        }
        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
        .monospacedDigit()
        .foregroundStyle(color)
        .multilineTextAlignment(.trailing)
        .frame(width: 38, alignment: .trailing)
    }
}

public struct LiveActivityStopButton: View {
    public let size: CGFloat

    public init(size: CGFloat) {
        self.size = size
    }

    public var body: some View {
        Button(intent: StopWhispyDictationIntent()) {
            ZStack {
                Circle()
                    .fill(WhispyTheme.liveEmber)
                    .frame(width: size, height: size)

                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .fill(WhispyTheme.liveBlack)
                    .frame(width: size * 0.34, height: size * 0.34)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Stop Whispy dictation")
    }
}

public struct LiveActivityCancelButton: View {
    public let size: CGFloat

    public init(size: CGFloat) {
        self.size = size
    }

    public var body: some View {
        Button(intent: CancelWhispyDictationIntent()) {
            ZStack {
                Circle()
                    .fill(WhispyTheme.liveSurface)
                    .frame(width: size, height: size)
                    .overlay(
                        Circle()
                            .strokeBorder(WhispyTheme.liveLine, lineWidth: 1)
                    )

                Image(systemName: "xmark")
                    .font(.system(size: size * 0.38, weight: .semibold))
                    .foregroundStyle(WhispyTheme.liveBone)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Cancel Whispy dictation")
    }
}

public struct LiveActivityCopyButton: View {
    public init() {}

    public var body: some View {
        Button(intent: CopyLastTranscriptIntent()) {
            HStack(spacing: 5) {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 11, weight: .semibold))
                Text("COPY")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .tracking(0.8)
            }
            .foregroundStyle(WhispyTheme.liveBlack)
            .padding(.horizontal, 11)
            .frame(height: 30)
            .background(
                Capsule()
                    .fill(WhispyTheme.liveEmber)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Copy Whispy transcript")
    }
}
