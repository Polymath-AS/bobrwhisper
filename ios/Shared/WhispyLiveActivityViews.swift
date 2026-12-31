import AppIntents
import SwiftUI

// MARK: - Shared Lock Screen & Dynamic Island Presentation Views

public struct LockScreenLiveActivityCardView: View {
    public let startedAt: Date
    public let committed: String
    public let partial: String
    public let isRecording: Bool
    public let isFinalizing: Bool
    public let audioLevel: Float

    public init(
        startedAt: Date,
        committed: String,
        partial: String,
        isRecording: Bool,
        isFinalizing: Bool,
        audioLevel: Float
    ) {
        self.startedAt = startedAt
        self.committed = committed
        self.partial = partial
        self.isRecording = isRecording
        self.isFinalizing = isFinalizing
        self.audioLevel = audioLevel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                WhispyIconMark(size: 20, cornerRadius: 5)

                WhispyWordmark(
                    size: 14,
                    inkColor: WhispyTheme.liveBone,
                    accentColor: WhispyTheme.liveEmber
                )

                Spacer(minLength: 8)

                HStack(spacing: 5) {
                    SignalLED(
                        color: isRecording ? WhispyTheme.liveEmber : WhispyTheme.ready,
                        size: 6
                    )
                    LiveElapsedTimerText(
                        startedAt: startedAt,
                        color: WhispyTheme.liveBone
                    )
                }
            }

            LiveWordTickerView(
                committed: committed,
                partial: partial,
                isFinalizing: isFinalizing,
                fontSize: 21
            )

            HStack(spacing: 14) {
                let amp = CGFloat(min(max(audioLevel / 0.12, 0.55), 1.15))
                BreathGlyphView(
                    strokeColor: WhispyTheme.liveBone,
                    dotColor: WhispyTheme.liveEmber,
                    lineWidth: 1.6,
                    dotSize: 4.5,
                    amplitudeScale: amp
                )
                .frame(maxWidth: .infinity)
                .frame(height: 18)

                LiveActivityStopButton(size: 32)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(WhispyTheme.liveBlack)
    }
}

public struct DynamicIslandExpandedLeadingView: View {
    public init() {}

    public var body: some View {
        HStack(spacing: 6) {
            BreathGlyphView(
                strokeColor: WhispyTheme.liveBone,
                dotColor: WhispyTheme.liveEmber,
                lineWidth: 1.6,
                dotSize: 3.5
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

    public init(startedAt: Date) {
        self.startedAt = startedAt
    }

    public var body: some View {
        HStack(spacing: 5) {
            SignalLED(color: WhispyTheme.liveEmber, size: 6)
            LiveElapsedTimerText(startedAt: startedAt, color: WhispyTheme.liveBone)
        }
        .padding(.trailing, 4)
    }
}

public struct DynamicIslandExpandedBottomView: View {
    public let modelShortName: String

    public init(modelShortName: String) {
        self.modelShortName = modelShortName
    }

    public var body: some View {
        HStack {
            Text("\(modelShortName.uppercased()) · ON-DEVICE")
                .monoSilkscreen(size: 9.5, weight: .medium, color: WhispyTheme.liveMuted)
                .lineLimit(1)

            Spacer(minLength: 8)

            LiveActivityStopButton(size: 30)
        }
        .padding(.horizontal, 4)
        .padding(.top, 4)
    }
}

public struct DynamicIslandCompactLeadingView: View {
    public init() {}

    public var body: some View {
        HStack(spacing: 4) {
            SignalLED(color: WhispyTheme.liveEmber, size: 5)
            BreathGlyphView(
                strokeColor: WhispyTheme.liveBone,
                dotColor: WhispyTheme.liveEmber,
                lineWidth: 1.4,
                dotSize: 3.0
            )
            .frame(width: 20, height: 11)
        }
    }
}

public struct DynamicIslandCompactTrailingView: View {
    public let startedAt: Date

    public init(startedAt: Date) {
        self.startedAt = startedAt
    }

    public var body: some View {
        LiveElapsedTimerText(startedAt: startedAt, color: WhispyTheme.liveEmber)
    }
}

public struct DynamicIslandMinimalGlyphView: View {
    public init() {}

    public var body: some View {
        BreathGlyphView(
            strokeColor: WhispyTheme.liveBone,
            dotColor: WhispyTheme.liveEmber,
            lineWidth: 1.4,
            dotSize: 3.0
        )
        .frame(width: 18, height: 10)
    }
}

// MARK: - Right-to-Left Fading Word Ticker

public struct LiveWordTickerView: View {
    public let committed: String
    public let partial: String
    public let isFinalizing: Bool
    public let fontSize: CGFloat

    public init(
        committed: String,
        partial: String,
        isFinalizing: Bool,
        fontSize: CGFloat
    ) {
        self.committed = committed
        self.partial = partial
        self.isFinalizing = isFinalizing
        self.fontSize = fontSize
    }

    private var hasText: Bool {
        !committed.isEmpty || !partial.isEmpty
    }

    public var body: some View {
        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: fontSize * 1.32)
            .overlay(alignment: .trailing) {
                HStack(spacing: 2) {
                    Group {
                        if hasText {
                            (Text(committed).foregroundColor(WhispyTheme.liveBone)
                                + Text(partial).foregroundColor(WhispyTheme.liveBone.opacity(0.45)))
                                .font(.system(size: fontSize, weight: .regular, design: .serif))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .id(committed + "|" + partial)
                                .transition(.push(from: .trailing))
                        } else {
                            Text(isFinalizing ? "Finishing up…" : "Listening…")
                                .font(.system(size: fontSize, weight: .regular, design: .serif))
                                .foregroundStyle(WhispyTheme.liveMuted)
                                .lineLimit(1)
                        }
                    }

                    Rectangle()
                        .fill(WhispyTheme.liveEmber)
                        .frame(width: 1.8, height: fontSize * 0.96)
                        .padding(.leading, 1)
                }
            }
            .clipped()
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: .black, location: hasText ? 0.38 : 0.05),
                        .init(color: .black, location: 1.0),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
    }
}

// MARK: - Auto-Ticking Mono Timer & Interactive Stop Button

public struct LiveElapsedTimerText: View {
    public let startedAt: Date
    public let color: Color

    public init(startedAt: Date, color: Color) {
        self.startedAt = startedAt
        self.color = color
    }

    public var body: some View {
        Text(timerInterval: startedAt...Date.distantFuture, countsDown: false)
            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(color)
            .multilineTextAlignment(.trailing)
            .frame(width: 36, alignment: .trailing)
    }
}

public struct LiveActivityStopButton: View {
    public let size: CGFloat

    public init(size: CGFloat) {
        self.size = size
    }

    public var body: some View {
        Button(intent: ToggleWhispyDictationIntent()) {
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
