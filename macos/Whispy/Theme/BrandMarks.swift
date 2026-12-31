import AppKit
import SwiftUI

// MARK: - Whispy Wordmark ("whispy.")

struct WhispyWordmark: View {
    var size: CGFloat = 15
    var inkColor: Color = WhispyPalette.ink
    var dotColor: Color = WhispyPalette.accent

    var body: some View {
        HStack(spacing: 0) {
            Text("whispy")
                .foregroundStyle(inkColor)
            Text(".")
                .foregroundStyle(dotColor)
        }
        .font(.system(size: size, weight: .semibold, design: .default))
        .tracking(-size * 0.025)
    }
}

// MARK: - Shared Breath Geometry (Single Source of Truth)

/// Canonical Polymath × Whispy Breath curve:
/// `y = cy - A * (1 - 0.72 * u) * sin(2π * 2.5 * u)` for `u ∈ [0, 1]`, 240 samples.
///
/// Canonical 0–100 unit box:
/// - Stroke: `x` from `19` to `70`, `cy = 50`, `A = 15.5`, stroke width `6.2`.
/// - Dot: centre `(80, 50)`, radius `6.6` (diameter `13.2`), `#ff7043`.
enum BreathGeometry {
    static let sampleCount = 240
    static let cycles = 2.5
    static let decayFactor = 0.72

    // Canonical 0–100 unit icon glyph grid (cusp-free span + visible gap to Ember dot)
    static let unitStartX: Double = 17.0
    static let unitEndX: Double = 72.0
    static let unitCenterY: Double = 50.0
    static let unitAmplitude: Double = 15.5
    static let unitStrokeWidth: Double = 5.4
    static let unitDotCenterX: Double = 82.0
    static let unitDotCenterY: Double = 50.0
    static let unitDotRadius: Double = 6.4

    /// Sample canonical Breath points into an arbitrary `startX...endX`, `centerY`, `amplitude`.
    static func points(
        startX: Double,
        endX: Double,
        centerY: Double,
        amplitude: Double,
        phase: Double = 0.0,
        samples: Int = sampleCount
    ) -> [CGPoint] {
        let count = max(2, samples)
        var result: [CGPoint] = []
        result.reserveCapacity(count + 1)
        let spanX = endX - startX

        for i in 0...count {
            let u = Double(i) / Double(count)
            let x = startX + u * spanX
            let y = centerY - amplitude * (1.0 - decayFactor * u) * sin(2.0 * Double.pi * cycles * u - phase)
            result.append(CGPoint(x: x, y: y))
        }
        return result
    }

    static func path(
        startX: Double,
        endX: Double,
        centerY: Double,
        amplitude: Double,
        phase: Double = 0.0,
        samples: Int = sampleCount
    ) -> Path {
        let pts = points(
            startX: startX,
            endX: endX,
            centerY: centerY,
            amplitude: amplitude,
            phase: phase,
            samples: samples
        )
        var path = Path()
        if let first = pts.first {
            path.move(to: first)
            for pt in pts.dropFirst() {
                path.addLine(to: pt)
            }
        }
        return path
    }
}

private struct BreathCurveShape: Shape {
    var phase: Double = 0.0
    var energy: Double = 1.0
    var lineWidth: CGFloat = 1.8
    var dotDiameter: CGFloat = 4.5
    var gap: CGFloat = 4.0

    func path(in rect: CGRect) -> Path {
        let startX = Double(lineWidth) * 0.5
        let endX = max(startX + 4.0, Double(rect.width) - Double(dotDiameter) - Double(gap) - Double(lineWidth) * 0.5)
        let centerY = Double(rect.midY)
        let amplitude = max(1.5, (Double(rect.height) - Double(lineWidth) * 2.0) * 0.45) * energy
        return BreathGeometry.path(
            startX: startX,
            endX: endX,
            centerY: centerY,
            amplitude: amplitude,
            phase: phase,
            samples: BreathGeometry.sampleCount
        )
    }
}

private struct IconGridBreathShape: Shape {
    func path(in rect: CGRect) -> Path {
        let s = Double(min(rect.width, rect.height)) / 100.0
        let ox = Double(rect.minX)
        let oy = Double(rect.minY)
        return BreathGeometry.path(
            startX: ox + BreathGeometry.unitStartX * s,
            endX: ox + BreathGeometry.unitEndX * s,
            centerY: oy + BreathGeometry.unitCenterY * s,
            amplitude: BreathGeometry.unitAmplitude * s,
            phase: 0.0,
            samples: BreathGeometry.sampleCount
        )
    }
}

// MARK: - The Breath Glyph (Static)

struct BreathGlyphView: View {
    var strokeColor: Color = WhispyPalette.ink
    var dotColor: Color = WhispyPalette.accent
    var lineWidth: CGFloat = 1.8
    var dotDiameter: CGFloat = 4.5

    var body: some View {
        let gap = max(3.0, dotDiameter * 0.75)
        ZStack(alignment: .trailing) {
            BreathCurveShape(
                phase: 0.0,
                energy: 1.0,
                lineWidth: lineWidth,
                dotDiameter: dotDiameter,
                gap: gap
            )
            .stroke(
                strokeColor,
                style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
            )

            Circle()
                .fill(dotColor)
                .frame(width: dotDiameter, height: dotDiameter)
                .padding(.trailing, 0.5)
        }
    }
}

// MARK: - Live Audio-Reactive Breath Wave

struct LiveBreathWaveView: View {
    let audioLevel: Float
    let isLive: Bool
    var isSettling: Bool = false
    var strokeColor: Color = WhispyPalette.ink
    var dotColor: Color = WhispyPalette.accent
    var lineWidth: CGFloat = 1.6

    var body: some View {
        if isLive {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                let phase = timeline.date.timeIntervalSinceReferenceDate * 6.5
                let energy = max(0.36, min(1.0, Double(audioLevel) * 9.5 + 0.36))
                waveView(phase: phase, energy: energy)
            }
        } else if isSettling {
            settlingView
        } else {
            waveView(phase: 0.0, energy: 0.38)
        }
    }

    private func waveView(phase: Double, energy: Double) -> some View {
        let dotSize: CGFloat = isLive ? 4.5 : 3.5
        return ZStack(alignment: .trailing) {
            BreathCurveShape(
                phase: phase,
                energy: energy,
                lineWidth: lineWidth,
                dotDiameter: dotSize,
                gap: 4.5
            )
            .stroke(
                strokeColor.opacity(isLive ? 0.95 : 0.48),
                style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
            )

            Circle()
                .fill(isLive ? dotColor : strokeColor.opacity(0.45))
                .frame(width: dotSize, height: dotSize)
                .padding(.trailing, 0.5)
        }
    }

    private var settlingView: some View {
        HStack(spacing: 0) {
            Rectangle()
                .fill(strokeColor.opacity(0.55))
                .frame(height: 1.2)
                .padding(.leading, 12)
                .padding(.trailing, 2)

            Rectangle()
                .fill(dotColor)
                .frame(width: 1.5, height: 12)
                .padding(.trailing, 10)
        }
    }
}

// MARK: - Whispy AppIcon Visual Mark (Canonical 0–100 Unit Grid)

struct WhispyAppIconMark: View {
    var size: CGFloat = 64

    var body: some View {
        let cornerRadius = size * (185.0 / 824.0)
        let strokeWidth = size * (CGFloat(BreathGeometry.unitStrokeWidth) / 100.0)
        let dotDiameter = size * (CGFloat(BreathGeometry.unitDotRadius * 2.0) / 100.0)
        let dotX = size * (CGFloat(BreathGeometry.unitDotCenterX) / 100.0)
        let dotY = size * (CGFloat(BreathGeometry.unitDotCenterY) / 100.0)

        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(WhispyPalette.capsuleBlack)

            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: max(1, size * (2.0 / 824.0)))

            IconGridBreathShape()
                .stroke(
                    WhispyPalette.bone,
                    style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round)
                )

            Circle()
                .fill(WhispyPalette.emberDark)
                .frame(width: dotDiameter, height: dotDiameter)
                .position(x: dotX, y: dotY)
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Exact Polymath Brand Vectors (Black/White Only — Nonzero Fill Rule)

private enum SVGPathStep {
    case rect(CGFloat, CGFloat, CGFloat, CGFloat)
    case move(CGFloat, CGFloat)
    case line(CGFloat, CGFloat)
    case quad(CGFloat, CGFloat, CGFloat, CGFloat) // cx, cy, x, y
    case close
}

private func buildScaledSVGPath(_ steps: [SVGPathStep], viewBoxWidth: CGFloat, viewBoxHeight: CGFloat, in rect: CGRect) -> Path {
    let sx = rect.width / viewBoxWidth
    let sy = rect.height / viewBoxHeight
    let ox = rect.minX
    let oy = rect.minY
    var path = Path()
    for step in steps {
        switch step {
        case let .rect(x, y, w, h):
            path.addRect(CGRect(x: ox + x * sx, y: oy + y * sy, width: w * sx, height: h * sy))
        case let .move(x, y):
            path.move(to: CGPoint(x: ox + x * sx, y: oy + y * sy))
        case let .line(x, y):
            path.addLine(to: CGPoint(x: ox + x * sx, y: oy + y * sy))
        case let .quad(cx, cy, x, y):
            path.addQuadCurve(
                to: CGPoint(x: ox + x * sx, y: oy + y * sy),
                control: CGPoint(x: ox + cx * sx, y: oy + cy * sy)
            )
        case .close:
            path.closeSubpath()
        }
    }
    return path
}

/// Exact vector geometry from `polymath-as/design/assets/logos/polymath-logo.svg`
/// (`viewBox="0 0 182.49 100"`). Render strictly in `WhispyPalette.ink` (nonzero fill).
struct PolymathLogoShape: Shape {
    static let aspectRatio: CGFloat = 182.49 / 100.0

    private static let frameSteps: [SVGPathStep] = [
        .rect(0, 0, 100, 2.2),
        .rect(0, 97.8, 100, 2.2),
        .rect(0, 0, 2.2, 100),
        .rect(97.8, 0, 2.2, 34.91),
        .rect(97.8, 65.09, 2.2, 34.91),
    ]

    private static let pSteps: [SVGPathStep] = [
        .move(40.76, 59.2), .line(40.76, 40.8), .line(47.68, 40.8),
        .quad(49.91, 40.8, 51.37, 41.55), .quad(52.83, 42.3, 53.54, 43.58),
        .quad(54.26, 44.87, 54.26, 46.5), .quad(54.26, 48.01, 53.57, 49.3),
        .quad(52.88, 50.59, 51.43, 51.38), .quad(49.97, 52.17, 47.68, 52.17),
        .line(44.31, 52.17), .line(44.31, 59.2), .close,
        .move(44.31, 49.3), .line(47.46, 49.3),
        .quad(49.15, 49.3, 49.9, 48.54), .quad(50.64, 47.78, 50.64, 46.5),
        .quad(50.64, 45.17, 49.9, 44.43), .quad(49.15, 43.69, 47.46, 43.69),
        .line(44.31, 43.69), .close,
    ]

    private static let oSteps: [SVGPathStep] = [
        .move(65.99, 59.52),
        .quad(63.27, 59.52, 61.19, 58.31), .quad(59.11, 57.11, 57.94, 54.97),
        .quad(56.76, 52.82, 56.76, 50.0), .quad(56.76, 47.19, 57.94, 45.05),
        .quad(59.11, 42.9, 61.19, 41.69), .quad(63.27, 40.48, 65.99, 40.48),
        .quad(68.74, 40.48, 70.83, 41.69), .quad(72.91, 42.9, 74.08, 45.05),
        .quad(75.24, 47.19, 75.24, 50.0), .quad(75.24, 52.82, 74.08, 54.97),
        .quad(72.91, 57.11, 70.83, 58.31), .quad(68.74, 59.52, 65.99, 59.52), .close,
        .move(66.0, 56.32),
        .quad(67.71, 56.32, 68.98, 55.55), .quad(70.24, 54.79, 70.93, 53.37),
        .quad(71.62, 51.95, 71.62, 50.0), .quad(71.62, 48.03, 70.93, 46.62),
        .quad(70.24, 45.21, 68.98, 44.45), .quad(67.71, 43.69, 66.0, 43.69),
        .quad(64.3, 43.69, 63.03, 44.45), .quad(61.77, 45.21, 61.07, 46.62),
        .quad(60.38, 48.03, 60.38, 50.0), .quad(60.38, 51.95, 61.07, 53.37),
        .quad(61.77, 54.79, 63.03, 55.55), .quad(64.3, 56.32, 66.0, 56.32), .close,
    ]

    private static let lymSteps: [SVGPathStep] = [
        // L
        .move(78.69, 59.2), .line(78.69, 40.8), .line(82.24, 40.8),
        .line(82.24, 56.44), .line(90.32, 56.44), .line(90.32, 59.2), .close,
        // Y
        .move(95.97, 59.2), .line(95.97, 52.73), .line(89.76, 40.8),
        .line(93.78, 40.8), .line(98.24, 50.14), .line(97.3, 50.14),
        .line(101.73, 40.8), .line(105.71, 40.8), .line(99.51, 52.73),
        .line(99.51, 59.2), .close,
        // M
        .move(108.34, 59.2), .line(108.34, 40.8), .line(112.58, 40.8),
        .line(118.3, 52.26), .line(123.96, 40.8), .line(128.19, 40.8),
        .line(128.19, 59.2), .line(124.65, 59.2), .line(124.65, 46.81),
        .line(119.68, 56.57), .line(116.87, 56.57), .line(111.89, 46.8),
        .line(111.89, 59.2), .close,
    ]

    private static let athSteps: [SVGPathStep] = [
        // A
        .move(131.05, 59.2), .line(137.77, 40.8), .line(141.79, 40.8),
        .line(148.5, 59.2), .line(144.74, 59.2), .line(139.76, 44.85),
        .line(134.76, 59.2), .close,
        .move(134.01, 55.02), .line(134.95, 52.25), .line(144.31, 52.25),
        .line(145.24, 55.02), .close,
        // T
        .move(153.7, 59.2), .line(153.7, 43.66), .line(148.32, 43.66),
        .line(148.32, 40.8), .line(162.61, 40.8), .line(162.61, 43.66),
        .line(157.24, 43.66), .line(157.24, 59.2), .close,
        // H
        .move(177.19, 59.2), .line(177.19, 40.8), .line(180.74, 40.8),
        .line(180.74, 59.2), .close,
        .move(165.59, 59.2), .line(165.59, 40.8), .line(169.14, 40.8),
        .line(169.14, 59.2), .close,
        .move(168.66, 51.24), .line(168.66, 48.37), .line(177.78, 48.37),
        .line(177.78, 51.24), .close,
    ]

    func path(in rect: CGRect) -> Path {
        let allSteps = Self.frameSteps + Self.pSteps + Self.oSteps + Self.lymSteps + Self.athSteps
        return buildScaledSVGPath(allSteps, viewBoxWidth: 182.49, viewBoxHeight: 100.0, in: rect)
    }
}

/// Exact vector geometry from `polymath-as/design/assets/symbol/polymath-symbol.svg`
/// (`viewBox="0 0 71.18 64"`). Render strictly in `WhispyPalette.ink` (nonzero fill).
struct PolymathSymbolShape: Shape {
    static let aspectRatio: CGFloat = 71.18 / 64.0

    private static let steps: [SVGPathStep] = [
        .rect(0, 0, 64, 7),
        .rect(0, 57, 64, 7),
        .rect(0, 0, 7, 64),
        .rect(57, 0, 7, 11.84),
        .rect(57, 52.16, 7, 11.84),
        .move(49.41, 46), .line(49.41, 18), .line(59.95, 18),
        .quad(63.34, 18, 65.56, 19.14), .quad(67.78, 20.28, 68.87, 22.24),
        .quad(69.96, 24.19, 69.96, 26.67), .quad(69.96, 28.98, 68.91, 30.94),
        .quad(67.86, 32.89, 65.64, 34.1), .quad(63.42, 35.3, 59.95, 35.3),
        .line(54.81, 35.3), .line(54.81, 46), .close,
        .move(54.81, 30.94), .line(59.61, 30.94),
        .quad(62.18, 30.94, 63.32, 29.78), .quad(64.45, 28.62, 64.45, 26.67),
        .quad(64.45, 24.66, 63.32, 23.52), .quad(62.18, 22.39, 59.61, 22.39),
        .line(54.81, 22.39), .close,
    ]

    func path(in rect: CGRect) -> Path {
        buildScaledSVGPath(Self.steps, viewBoxWidth: 71.18, viewBoxHeight: 64.0, in: rect)
    }
}

struct PolymathLogoView: View {
    var width: CGFloat = 118
    var color: Color = WhispyPalette.ink

    var body: some View {
        PolymathLogoShape()
            .fill(color)
            .frame(width: width, height: width / PolymathLogoShape.aspectRatio)
            .accessibilityLabel("Polymath")
    }
}

struct PolymathSymbolView: View {
    var height: CGFloat = 12.5
    var color: Color = WhispyPalette.inkMuted

    var body: some View {
        PolymathSymbolShape()
            .fill(color)
            .frame(width: height * PolymathSymbolShape.aspectRatio, height: height)
            .accessibilityHidden(true)
    }
}

struct PolymathMakerMark: View {
    var body: some View {
        HStack(spacing: 6) {
            PolymathSymbolView(height: 12.5, color: WhispyPalette.inkMuted)
            Text("Made by Polymath")
                .font(WhispyFont.ui(11.5, weight: .medium))
                .foregroundStyle(WhispyPalette.inkMuted)
        }
    }
}

// MARK: - Menu Bar Breath Template Icon (Shared BreathGeometry)

enum MenuBarBreathImage {
    static func make(isRecording: Bool) -> NSImage {
        let size = NSSize(width: 24, height: 18)
        let image = NSImage(size: size, flipped: true) { rect in
            let s = Double(rect.height) / 100.0
            let ox = (Double(rect.width) - 100.0 * s) * 0.5
            let scaleX = 1.18

            let startX = ox + (BreathGeometry.unitStartX - 6.0) * s * scaleX
            let endX = ox + (BreathGeometry.unitEndX - 2.0) * s * scaleX
            let centerY = Double(rect.midY)
            let amplitude = BreathGeometry.unitAmplitude * s * 1.45
            let strokeWidth: CGFloat = 1.55
            let dotDiameter: CGFloat = 3.5

            let pts = BreathGeometry.points(
                startX: startX,
                endX: endX,
                centerY: centerY,
                amplitude: amplitude,
                phase: 0.0,
                samples: BreathGeometry.sampleCount
            )

            let path = NSBezierPath()
            path.lineWidth = strokeWidth
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            if let first = pts.first {
                path.move(to: first)
                for pt in pts.dropFirst() {
                    path.line(to: pt)
                }
            }

            if isRecording {
                NSColor.labelColor.setStroke()
                path.stroke()
                NSColor(hex: 0xFF7043).setFill()
            } else {
                NSColor.black.setStroke()
                path.stroke()
                NSColor.black.setFill()
            }

            let dotCenterX = CGFloat(endX) + 3.2
            let dotRect = NSRect(
                x: dotCenterX - dotDiameter * 0.5,
                y: CGFloat(centerY) - dotDiameter * 0.5,
                width: dotDiameter,
                height: dotDiameter
            )
            NSBezierPath(ovalIn: dotRect).fill()
            return true
        }
        image.isTemplate = !isRecording
        return image
    }
}
