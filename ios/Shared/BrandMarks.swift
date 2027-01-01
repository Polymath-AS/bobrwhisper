import SwiftUI

// MARK: - Whispy Wordmark

/// `whispy.` wordmark with signature Ember period.
public struct WhispyWordmark: View {
    public let size: CGFloat
    public let inkColor: Color
    public let accentColor: Color

    public init(
        size: CGFloat = 22,
        inkColor: Color = WhispyTheme.ink,
        accentColor: Color = WhispyTheme.accent
    ) {
        self.size = size
        self.inkColor = inkColor
        self.accentColor = accentColor
    }

    public var body: some View {
        (Text("whispy").foregroundColor(inkColor)
            + Text(".").foregroundColor(accentColor))
            .font(.system(size: size, weight: .semibold, design: .default))
            .tracking(-size * 0.025)
    }
}

// MARK: - The Breath (Whispy Signature Acoustic Curve)

/// Canonical Breath curve geometry shared across AppIcon, `BreathGlyphView`,
/// `LiveBreathWaveView`, and `WhispyIconMark`:
/// `y = cy - A * (1 - 0.72 * u) * sin(2π * 2.5 * u)` for `u ∈ [0, 1]`.
public enum BreathGeometry {
    public static let canonicalCycles: CGFloat = 2.5
    public static let decayFactor: CGFloat = 0.72
    public static let defaultSteps: Int = 72
    public static let liveActivitySteps: Int = 32
    public static let minimumSamples: Int = defaultSteps

    public static func sampleY(
        u: CGFloat,
        midY: CGFloat,
        amplitude: CGFloat,
        phase: CGFloat = 0,
        cycles: CGFloat = canonicalCycles
    ) -> CGFloat {
        let envelope = 1.0 - decayFactor * u
        let wave = sin(u * .pi * 2.0 * cycles - phase)
        return midY - amplitude * envelope * wave
    }
}

/// Continuous decaying sine wave representing spoken breath settling to quiet.
public struct BreathCurveShape: Shape {
    public var amplitudeScale: CGFloat
    public var phase: CGFloat
    public var cycles: CGFloat
    public var steps: Int

    public init(
        amplitudeScale: CGFloat = 1.0,
        phase: CGFloat = 0,
        cycles: CGFloat = BreathGeometry.canonicalCycles,
        steps: Int = BreathGeometry.defaultSteps
    ) {
        self.amplitudeScale = amplitudeScale
        self.phase = phase
        self.cycles = cycles
        self.steps = max(8, steps)
    }

    public var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(amplitudeScale, phase) }
        set {
            amplitudeScale = newValue.first
            phase = newValue.second
        }
    }

    public func path(in rect: CGRect) -> Path {
        var path = Path()
        guard rect.width > 1, rect.height > 1 else { return path }

        let samples = max(8, steps)
        let midY = rect.midY
        let maxAmp = (rect.height * 0.44) * amplitudeScale

        for i in 0...samples {
            let u = CGFloat(i) / CGFloat(samples)
            let x = rect.minX + u * rect.width
            let y = BreathGeometry.sampleY(
                u: u,
                midY: midY,
                amplitude: maxAmp,
                phase: phase,
                cycles: cycles
            )
            if i == 0 {
                path.move(to: CGPoint(x: x, y: y))
            } else {
                path.addLine(to: CGPoint(x: x, y: y))
            }
        }
        return path
    }
}

/// Static or snapshot-animated Breath mark (continuous decaying curve + Ember LED dot at right tip).
public struct BreathGlyphView: View {
    public let strokeColor: Color
    public let dotColor: Color
    public let lineWidth: CGFloat
    public let dotSize: CGFloat
    public let amplitudeScale: CGFloat
    public let phase: CGFloat
    public let steps: Int

    public init(
        strokeColor: Color = WhispyTheme.ink,
        dotColor: Color = WhispyTheme.accent,
        lineWidth: CGFloat = 1.8,
        dotSize: CGFloat = 4.5,
        amplitudeScale: CGFloat = 1.0,
        phase: CGFloat = 0,
        steps: Int = BreathGeometry.defaultSteps
    ) {
        self.strokeColor = strokeColor
        self.dotColor = dotColor
        self.lineWidth = lineWidth
        self.dotSize = dotSize
        self.amplitudeScale = amplitudeScale
        self.phase = phase
        self.steps = max(8, steps)
    }

    public var body: some View {
        HStack(spacing: max(3, dotSize * 0.85)) {
            BreathCurveShape(
                amplitudeScale: amplitudeScale,
                phase: phase,
                cycles: BreathGeometry.canonicalCycles,
                steps: steps
            )
            .stroke(
                strokeColor,
                style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
            )

            Circle()
                .fill(dotColor)
                .frame(width: dotSize, height: dotSize)
        }
    }
}

/// Audio-reactive continuous Breath wave (only moves when audio is live; never vertical bars).
public struct LiveBreathWaveView: View {
    public let audioLevel: Float
    public let isLive: Bool
    public let strokeColor: Color
    public let dotColor: Color
    public let lineWidth: CGFloat
    public let dotSize: CGFloat

    public init(
        audioLevel: Float,
        isLive: Bool,
        strokeColor: Color = WhispyTheme.ink,
        dotColor: Color = WhispyTheme.accent,
        lineWidth: CGFloat = 1.8,
        dotSize: CGFloat = 5.0
    ) {
        self.audioLevel = audioLevel
        self.isLive = isLive
        self.strokeColor = strokeColor
        self.dotColor = dotColor
        self.lineWidth = lineWidth
        self.dotSize = dotSize
    }

    public var body: some View {
        if isLive {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                let elapsed = context.date.timeIntervalSinceReferenceDate
                let normalized = CGFloat(min(max(audioLevel / 0.10, 0.28), 1.15))
                let breathing = 0.88 + 0.12 * sin(elapsed * 2.6)
                let amplitude = min(1.15, normalized * CGFloat(breathing))
                let phase = CGFloat(elapsed.truncatingRemainder(dividingBy: 100.0)) * 3.4

                HStack(spacing: 6) {
                    BreathCurveShape(
                        amplitudeScale: amplitude,
                        phase: phase,
                        cycles: BreathGeometry.canonicalCycles
                    )
                    .stroke(
                        strokeColor,
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
                    )

                    Circle()
                        .fill(dotColor)
                        .frame(width: dotSize, height: dotSize)
                }
            }
        } else {
            BreathGlyphView(
                strokeColor: strokeColor,
                dotColor: dotColor,
                lineWidth: lineWidth,
                dotSize: dotSize,
                amplitudeScale: 0.72
            )
        }
    }
}

/// Square flat AppIcon lockup using the exact cusp-free 0–100 Breath icon proportions
/// (`x 15 → 71`, `cy 50`, `A 9.6`, stroke `4.8`, dot `(82.5, 50)` `r 6.2`).
public struct WhispyIconMark: View {
    public let size: CGFloat
    public let cornerRadius: CGFloat
    public let steps: Int

    public init(
        size: CGFloat = 44,
        cornerRadius: CGFloat = 10,
        steps: Int = BreathGeometry.defaultSteps
    ) {
        self.size = size
        self.cornerRadius = cornerRadius
        self.steps = max(8, steps)
    }

    public var body: some View {
        Canvas { context, canvasSize in
            let s = min(canvasSize.width, canvasSize.height) / 100.0
            let ox = (canvasSize.width - 100.0 * s) * 0.5
            let oy = (canvasSize.height - 100.0 * s) * 0.5

            var wavePath = Path()
            let samples = max(8, steps)
            let x0 = ox + 15.0 * s
            let span = 56.0 * s
            let cy = oy + 50.0 * s
            let amp = 9.6 * s

            for i in 0...samples {
                let u = CGFloat(i) / CGFloat(samples)
                let x = x0 + u * span
                let y = BreathGeometry.sampleY(u: u, midY: cy, amplitude: amp)
                if i == 0 {
                    wavePath.move(to: CGPoint(x: x, y: y))
                } else {
                    wavePath.addLine(to: CGPoint(x: x, y: y))
                }
            }

            context.stroke(
                wavePath,
                with: .color(WhispyTheme.liveBone),
                style: StrokeStyle(lineWidth: 4.8 * s, lineCap: .round, lineJoin: .round)
            )

            let dotR = 6.2 * s
            let dotRect = CGRect(
                x: ox + 82.5 * s - dotR,
                y: oy + 50.0 * s - dotR,
                width: dotR * 2,
                height: dotR * 2
            )
            context.fill(Path(ellipseIn: dotRect), with: .color(WhispyTheme.liveEmber))
        }
        .background(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(WhispyTheme.liveBlack)
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .frame(width: size, height: size)
    }
}

// MARK: - Exact Polymath Marks (polymath-as/design)

/// Exact vector geometry from `polymath-as/design/assets/logos/polymath-logo.svg`
/// (`viewBox="0 0 182.49 100"`). Render strictly in black or white, width >= 96 pt.
public struct PolymathLogoShape: Shape {
    public static let aspectRatio: CGFloat = 182.49 / 100.0

    public init() {}

    public func path(in rect: CGRect) -> Path {
        var path = Path()
        let sx = rect.width / 182.49
        let sy = rect.height / 100.0

        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }

        func addRect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) {
            path.addRect(CGRect(x: rect.minX + x * sx, y: rect.minY + y * sy, width: w * sx, height: h * sy))
        }

        // Open square frame
        addRect(0, 0, 100, 2.2)
        addRect(0, 97.8, 100, 2.2)
        addRect(0, 0, 2.2, 100)
        addRect(97.8, 0, 2.2, 34.91)
        addRect(97.8, 65.09, 2.2, 34.91)

        // P (outer + inner counter)
        path.move(to: pt(40.76, 59.2))
        path.addLine(to: pt(40.76, 40.8))
        path.addLine(to: pt(47.68, 40.8))
        path.addQuadCurve(to: pt(51.37, 41.55), control: pt(49.91, 40.8))
        path.addQuadCurve(to: pt(53.54, 43.58), control: pt(52.83, 42.3))
        path.addQuadCurve(to: pt(54.26, 46.5), control: pt(54.26, 44.87))
        path.addQuadCurve(to: pt(53.57, 49.3), control: pt(54.26, 48.01))
        path.addQuadCurve(to: pt(51.43, 51.38), control: pt(52.88, 50.59))
        path.addQuadCurve(to: pt(47.68, 52.17), control: pt(49.97, 52.17))
        path.addLine(to: pt(44.31, 52.17))
        path.addLine(to: pt(44.31, 59.2))
        path.closeSubpath()

        path.move(to: pt(44.31, 49.3))
        path.addLine(to: pt(47.46, 49.3))
        path.addQuadCurve(to: pt(49.9, 48.54), control: pt(49.15, 49.3))
        path.addQuadCurve(to: pt(50.64, 46.5), control: pt(50.64, 47.78))
        path.addQuadCurve(to: pt(49.9, 44.43), control: pt(50.64, 45.17))
        path.addQuadCurve(to: pt(47.46, 43.69), control: pt(49.15, 43.69))
        path.addLine(to: pt(44.31, 43.69))
        path.closeSubpath()

        // O (outer + inner counter)
        path.move(to: pt(65.99, 59.52))
        path.addQuadCurve(to: pt(61.19, 58.31), control: pt(63.27, 59.52))
        path.addQuadCurve(to: pt(57.94, 54.97), control: pt(59.11, 57.11))
        path.addQuadCurve(to: pt(56.76, 50), control: pt(56.76, 52.82))
        path.addQuadCurve(to: pt(57.94, 45.05), control: pt(56.76, 47.19))
        path.addQuadCurve(to: pt(61.19, 41.69), control: pt(59.11, 42.9))
        path.addQuadCurve(to: pt(65.99, 40.48), control: pt(63.27, 40.48))
        path.addQuadCurve(to: pt(70.83, 41.69), control: pt(68.74, 40.48))
        path.addQuadCurve(to: pt(74.08, 45.05), control: pt(72.91, 42.9))
        path.addQuadCurve(to: pt(75.24, 50), control: pt(75.24, 47.19))
        path.addQuadCurve(to: pt(74.08, 54.97), control: pt(75.24, 52.82))
        path.addQuadCurve(to: pt(70.83, 58.31), control: pt(72.91, 57.11))
        path.addQuadCurve(to: pt(65.99, 59.52), control: pt(68.74, 59.52))
        path.closeSubpath()

        path.move(to: pt(66, 56.32))
        path.addQuadCurve(to: pt(68.98, 55.55), control: pt(67.71, 56.32))
        path.addQuadCurve(to: pt(70.93, 53.37), control: pt(70.24, 54.79))
        path.addQuadCurve(to: pt(71.62, 50), control: pt(71.62, 51.95))
        path.addQuadCurve(to: pt(70.93, 46.62), control: pt(71.62, 48.03))
        path.addQuadCurve(to: pt(68.98, 44.45), control: pt(70.24, 45.21))
        path.addQuadCurve(to: pt(66, 43.69), control: pt(67.71, 43.69))
        path.addQuadCurve(to: pt(63.03, 44.45), control: pt(64.3, 43.69))
        path.addQuadCurve(to: pt(61.07, 46.62), control: pt(61.77, 45.21))
        path.addQuadCurve(to: pt(60.38, 50), control: pt(60.38, 48.03))
        path.addQuadCurve(to: pt(61.07, 53.37), control: pt(60.38, 51.95))
        path.addQuadCurve(to: pt(63.03, 55.55), control: pt(61.77, 54.79))
        path.addQuadCurve(to: pt(66, 56.32), control: pt(64.3, 56.32))
        path.closeSubpath()

        // L
        path.move(to: pt(78.69, 59.2))
        path.addLine(to: pt(78.69, 40.8))
        path.addLine(to: pt(82.24, 40.8))
        path.addLine(to: pt(82.24, 56.44))
        path.addLine(to: pt(90.32, 56.44))
        path.addLine(to: pt(90.32, 59.2))
        path.closeSubpath()

        // Y
        path.move(to: pt(95.97, 59.2))
        path.addLine(to: pt(95.97, 52.73))
        path.addLine(to: pt(89.76, 40.8))
        path.addLine(to: pt(93.78, 40.8))
        path.addLine(to: pt(98.24, 50.14))
        path.addLine(to: pt(97.3, 50.14))
        path.addLine(to: pt(101.73, 40.8))
        path.addLine(to: pt(105.71, 40.8))
        path.addLine(to: pt(99.51, 52.73))
        path.addLine(to: pt(99.51, 59.2))
        path.closeSubpath()

        // M
        path.move(to: pt(108.34, 59.2))
        path.addLine(to: pt(108.34, 40.8))
        path.addLine(to: pt(112.58, 40.8))
        path.addLine(to: pt(118.3, 52.26))
        path.addLine(to: pt(123.96, 40.8))
        path.addLine(to: pt(128.19, 40.8))
        path.addLine(to: pt(128.19, 59.2))
        path.addLine(to: pt(124.65, 59.2))
        path.addLine(to: pt(124.65, 46.81))
        path.addLine(to: pt(119.68, 56.57))
        path.addLine(to: pt(116.87, 56.57))
        path.addLine(to: pt(111.89, 46.8))
        path.addLine(to: pt(111.89, 59.2))
        path.closeSubpath()

        // A
        path.move(to: pt(131.05, 59.2))
        path.addLine(to: pt(137.77, 40.8))
        path.addLine(to: pt(141.79, 40.8))
        path.addLine(to: pt(148.5, 59.2))
        path.addLine(to: pt(144.74, 59.2))
        path.addLine(to: pt(139.76, 44.85))
        path.addLine(to: pt(134.76, 59.2))
        path.closeSubpath()

        path.move(to: pt(134.01, 55.02))
        path.addLine(to: pt(134.95, 52.25))
        path.addLine(to: pt(144.31, 52.25))
        path.addLine(to: pt(145.24, 55.02))
        path.closeSubpath()

        // T
        path.move(to: pt(153.7, 59.2))
        path.addLine(to: pt(153.7, 43.66))
        path.addLine(to: pt(148.32, 43.66))
        path.addLine(to: pt(148.32, 40.8))
        path.addLine(to: pt(162.61, 40.8))
        path.addLine(to: pt(162.61, 43.66))
        path.addLine(to: pt(157.24, 43.66))
        path.addLine(to: pt(157.24, 59.2))
        path.closeSubpath()

        // H
        path.move(to: pt(177.19, 59.2))
        path.addLine(to: pt(177.19, 40.8))
        path.addLine(to: pt(180.74, 40.8))
        path.addLine(to: pt(180.74, 59.2))
        path.closeSubpath()

        path.move(to: pt(165.59, 59.2))
        path.addLine(to: pt(165.59, 40.8))
        path.addLine(to: pt(169.14, 40.8))
        path.addLine(to: pt(169.14, 59.2))
        path.closeSubpath()

        path.move(to: pt(168.66, 51.24))
        path.addLine(to: pt(168.66, 48.37))
        path.addLine(to: pt(177.78, 48.37))
        path.addLine(to: pt(177.78, 51.24))
        path.closeSubpath()

        return path
    }
}

/// Exact vector geometry from `polymath-as/design/assets/symbol/polymath-symbol.svg`
/// (`viewBox="0 0 71.18 64"`). Replaces the full logo below 96 pt; never beside it.
public struct PolymathSymbolShape: Shape {
    public static let aspectRatio: CGFloat = 71.18 / 64.0

    public init() {}

    public func path(in rect: CGRect) -> Path {
        var path = Path()
        let sx = rect.width / 71.18
        let sy = rect.height / 64.0

        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }

        func addRect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) {
            path.addRect(CGRect(x: rect.minX + x * sx, y: rect.minY + y * sy, width: w * sx, height: h * sy))
        }

        // Open square frame
        addRect(0, 0, 64, 7)
        addRect(0, 57, 64, 7)
        addRect(0, 0, 7, 64)
        addRect(57, 0, 7, 11.84)
        addRect(57, 52.16, 7, 11.84)

        // Breaking-out P (outer + inner counter)
        path.move(to: pt(49.41, 46))
        path.addLine(to: pt(49.41, 18))
        path.addLine(to: pt(59.95, 18))
        path.addQuadCurve(to: pt(65.56, 19.14), control: pt(63.34, 18))
        path.addQuadCurve(to: pt(68.87, 22.24), control: pt(67.78, 20.28))
        path.addQuadCurve(to: pt(69.96, 26.67), control: pt(69.96, 24.19))
        path.addQuadCurve(to: pt(68.91, 30.94), control: pt(69.96, 28.98))
        path.addQuadCurve(to: pt(65.64, 34.1), control: pt(67.86, 32.89))
        path.addQuadCurve(to: pt(59.95, 35.3), control: pt(63.42, 35.3))
        path.addLine(to: pt(54.81, 35.3))
        path.addLine(to: pt(54.81, 46))
        path.closeSubpath()

        path.move(to: pt(54.81, 30.94))
        path.addLine(to: pt(59.61, 30.94))
        path.addQuadCurve(to: pt(63.32, 29.78), control: pt(62.18, 30.94))
        path.addQuadCurve(to: pt(64.45, 26.67), control: pt(64.45, 28.62))
        path.addQuadCurve(to: pt(63.32, 23.52), control: pt(64.45, 24.66))
        path.addQuadCurve(to: pt(59.61, 22.39), control: pt(62.18, 22.39))
        path.addLine(to: pt(54.81, 22.39))
        path.closeSubpath()

        return path
    }
}

public struct PolymathLogoView: View {
    public let width: CGFloat
    public let color: Color

    public init(width: CGFloat = 132, color: Color = WhispyTheme.ink) {
        self.width = max(96, width)
        self.color = color
    }

    public var body: some View {
        PolymathLogoShape()
            .fill(color, style: FillStyle(eoFill: false))
            .frame(width: width, height: width / PolymathLogoShape.aspectRatio)
            .accessibilityLabel("Polymath")
    }
}

public struct PolymathSymbolView: View {
    public let height: CGFloat
    public let color: Color

    public init(height: CGFloat = 14, color: Color = WhispyTheme.inkMuted) {
        self.height = height
        self.color = color
    }

    public var body: some View {
        PolymathSymbolShape()
            .fill(color, style: FillStyle(eoFill: false))
            .frame(width: height * PolymathSymbolShape.aspectRatio, height: height)
            .accessibilityLabel("Polymath")
    }
}
