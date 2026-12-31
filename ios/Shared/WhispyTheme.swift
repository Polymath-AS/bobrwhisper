import SwiftUI
import UIKit

/// Polymath × Whispy semantic design tokens matching `polymath-as/design` (`tokens.json`).
/// Stark and square: black ink on white ground (or bone on near-black), sharp 0–4 pt corners,
/// hairline rules, 2 pt ink frames, zero shadows/gradients, and one Ember signal accent.
public enum WhispyTheme {
    // MARK: - Adaptive Polymath Tokens

    public static let surface = Color(
        UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(hex: 0x0E0E0D)
                : UIColor(hex: 0xFFFFFF)
        }
    )

    public static let surfaceMuted = Color(
        UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(hex: 0x1B1B19)
                : UIColor(hex: 0xF3F3F0)
        }
    )

    public static let line = Color(
        UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(hex: 0x2F2F2C)
                : UIColor(hex: 0xDCDCD7)
        }
    )

    public static let lineStrong = Color(
        UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(hex: 0x7A7A73)
                : UIColor(hex: 0x8B8B85)
        }
    )

    public static let ink = Color(
        UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(hex: 0xF4F4F0)
                : UIColor(hex: 0x0B0B0A)
        }
    )

    public static let inkMuted = Color(
        UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(hex: 0xA8A8A1)
                : UIColor(hex: 0x5B5B56)
        }
    )

    /// Ember — the one signal colour, used sparingly for live LED, record key, active state, and wordmark dot.
    public static let accent = Color(
        UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(hex: 0xFF7043)
                : UIColor(hex: 0xC43F17)
        }
    )

    public static let onAccent = Color(
        UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(hex: 0x0B0B0A)
                : UIColor(hex: 0xFFFFFF)
        }
    )

    public static let danger = Color(
        UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(hex: 0xFF5C5C)
                : UIColor(hex: 0xB3261E)
        }
    )

    /// High-contrast adaptive status tones.
    public static let ready = Color(
        UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(hex: 0x4ADE80)
                : UIColor(hex: 0x15803D)
        }
    )

    public static let caution = Color(
        UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(hex: 0xFBBF24)
                : UIColor(hex: 0xB45309)
        }
    )

    // MARK: - Fixed Dark-Ground Tokens (Live Activity, Dynamic Island, Icon)

    public static let liveBlack = Color(red: 0x0B / 255.0, green: 0x0B / 255.0, blue: 0x0A / 255.0)
    public static let liveSurface = Color(red: 0x16 / 255.0, green: 0x16 / 255.0, blue: 0x14 / 255.0)
    public static let liveBone = Color(red: 0xF4 / 255.0, green: 0xF4 / 255.0, blue: 0xF0 / 255.0)
    public static let liveMuted = Color(red: 0xA8 / 255.0, green: 0xA8 / 255.0, blue: 0xA1 / 255.0)
    public static let liveLine = Color(red: 0x2F / 255.0, green: 0x2F / 255.0, blue: 0x2C / 255.0)
    public static let liveEmber = Color(red: 0xFF / 255.0, green: 0x70 / 255.0, blue: 0x43 / 255.0)
}

public enum WhispyFont {
    public static func hero(_ size: CGFloat = 38) -> Font {
        .system(size: size, weight: .regular, design: .serif)
    }

    public static func transcript(_ size: CGFloat = 28) -> Font {
        .system(size: size, weight: .regular, design: .serif)
    }

    public static func mono(_ size: CGFloat = 11, weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

public extension View {
    /// Silkscreen uppercase monospaced label with 0.08em tracking.
    func monoSilkscreen(size: CGFloat = 10.5, weight: Font.Weight = .medium, color: Color = WhispyTheme.inkMuted) -> some View {
        self
            .font(.system(size: size, weight: weight, design: .monospaced))
            .tracking(size * 0.08)
            .textCase(.uppercase)
            .foregroundStyle(color)
    }
}

// MARK: - Monochrome Hardware Controls

/// Stark monochrome pill toggle (ink when ON, hairline muted when OFF — never green or blue).
public struct InstrumentToggleStyle: ToggleStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        HStack {
            configuration.label
            Spacer(minLength: 12)
            Button {
                withAnimation(.easeInOut(duration: 0.14)) {
                    configuration.isOn.toggle()
                }
            } label: {
                ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                    Capsule()
                        .fill(configuration.isOn ? WhispyTheme.ink : WhispyTheme.line)
                        .frame(width: 44, height: 24)
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    configuration.isOn ? WhispyTheme.ink : WhispyTheme.lineStrong,
                                    lineWidth: 1
                                )
                        )

                    Circle()
                        .fill(WhispyTheme.surface)
                        .overlay(
                            Circle()
                                .strokeBorder(
                                    configuration.isOn ? Color.clear : WhispyTheme.lineStrong,
                                    lineWidth: 0.5
                                )
                        )
                        .frame(width: 18, height: 18)
                        .padding(3)
                }
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isButton)
            .accessibilityValue(configuration.isOn ? "On" : "Off")
        }
    }
}

/// Crisp circular status LED (radius-full counterpoint to square frames).
public struct SignalLED: View {
    public let color: Color
    public let size: CGFloat

    public init(color: Color, size: CGFloat = 7) {
        self.color = color
        self.size = size
    }

    public var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
    }
}

/// 5-pip technical spec-sheet meter (`SPEED`, `ACCURACY`, `MEMORY`).
public struct SpecMeterView: View {
    public let label: String
    public let filledCount: Int
    public let totalCount: Int

    public init(label: String, filledCount: Int, totalCount: Int = 5) {
        self.label = label
        self.filledCount = max(0, min(filledCount, totalCount))
        self.totalCount = totalCount
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .monoSilkscreen(size: 9.5, weight: .medium, color: WhispyTheme.inkMuted)
                .lineLimit(1)

            HStack(spacing: 3) {
                ForEach(0..<totalCount, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                        .fill(index < filledCount ? WhispyTheme.ink : WhispyTheme.line)
                        .frame(width: 9, height: 5)
                }
            }
        }
    }
}

private extension UIColor {
    convenience init(hex: UInt32) {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b, alpha: 1.0)
    }
}
