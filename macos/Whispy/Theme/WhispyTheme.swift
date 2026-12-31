import AppKit
import SwiftUI

// MARK: - Polymath × Whispy Color Tokens

enum WhispyPalette {
    static let surface = dynamic(light: 0xFFFFFF, dark: 0x0E0E0D)
    static let surfaceMuted = dynamic(light: 0xF3F3F0, dark: 0x1B1B19)
    static let line = dynamic(light: 0xDCDCD7, dark: 0x2F2F2C)
    static let lineStrong = dynamic(light: 0x8B8B85, dark: 0x7A7A73)
    static let ink = dynamic(light: 0x0B0B0A, dark: 0xF4F4F0)
    static let inkMuted = dynamic(light: 0x5B5B56, dark: 0xA8A8A1)
    static let accent = dynamic(light: 0xC43F17, dark: 0xFF7043)
    static let onAccent = dynamic(light: 0xFFFFFF, dark: 0x0B0B0A)
    static let danger = dynamic(light: 0xB3261E, dark: 0xFF5C5C)
    static let ready = dynamic(light: 0x15803D, dark: 0x4ADE80)
    static let caution = dynamic(light: 0xB45309, dark: 0xFBBF24)

    // Fixed dark-instrument surfaces (Capsule & AppIcon)
    static let capsuleBlack = Color(hex: 0x0B0B0A)
    static let capsuleBorder = Color(hex: 0x2F2F2C)
    static let bone = Color(hex: 0xF4F4F0)
    static let emberDark = Color(hex: 0xFF7043)

    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor(hex: isDark ? dark : light)
        })
    }
}

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1.0) {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        self.init(srgbRed: r, green: g, blue: b, alpha: alpha)
    }
}

extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}

// MARK: - Typography

enum WhispyFont {
    static func ui(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .default)
    }

    static func transcript(_ size: CGFloat = 15, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .serif)
    }

    static func mono(_ size: CGFloat = 11, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

struct SilkscreenLabelModifier: ViewModifier {
    let size: CGFloat
    let weight: Font.Weight

    func body(content: Content) -> some View {
        content
            .font(WhispyFont.mono(size, weight: weight))
            .tracking(size * 0.08)
            .textCase(.uppercase)
    }
}

extension View {
    func silkscreen(size: CGFloat = 10, weight: Font.Weight = .medium) -> some View {
        modifier(SilkscreenLabelModifier(size: size, weight: weight))
    }
}

// MARK: - Metrics

enum WhispyMetric {
    static let radiusNone: CGFloat = 0
    static let radiusSharp: CGFloat = 2
    static let radiusKeycap: CGFloat = 3
    static let hairline: CGFloat = 1
    static let frame: CGFloat = 2
}

// MARK: - Monochrome Toggle Style (Never Blue/Green)

struct InstrumentToggleStyle: ToggleStyle {
    var visuallyDisabled: Bool = false
    @Environment(\.isEnabled) private var envEnabled

    private var effectivelyEnabled: Bool {
        envEnabled && !visuallyDisabled
    }

    func makeBody(configuration: Configuration) -> some View {
        let isOn = configuration.isOn
        let enabled = effectivelyEnabled
        let trackFill: Color = {
            if isOn {
                return enabled ? WhispyPalette.ink : WhispyPalette.ink.opacity(0.35)
            }
            return WhispyPalette.surfaceMuted
        }()
        let trackBorder: Color = {
            if isOn {
                return enabled ? WhispyPalette.ink : WhispyPalette.ink.opacity(0.35)
            }
            return enabled ? WhispyPalette.lineStrong : WhispyPalette.lineStrong.opacity(0.35)
        }()
        let knobFill: Color = {
            if isOn {
                return WhispyPalette.surface
            }
            return enabled ? WhispyPalette.inkMuted : WhispyPalette.inkMuted.opacity(0.45)
        }()

        return HStack(spacing: 12) {
            configuration.label
            Spacer(minLength: 8)
            Button {
                guard enabled else { return }
                withAnimation(.easeOut(duration: 0.12)) {
                    configuration.isOn.toggle()
                }
            } label: {
                ZStack(alignment: isOn ? .trailing : .leading) {
                    Capsule()
                        .fill(trackFill)
                        .overlay(
                            Capsule()
                                .strokeBorder(trackBorder, lineWidth: 1)
                        )
                        .frame(width: 34, height: 19)

                    Circle()
                        .fill(knobFill)
                        .frame(width: 13, height: 13)
                        .padding(3)
                }
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isButton)
        }
    }
}

// MARK: - Sharp Instrument Button Style (2px Brand Frame)

struct InstrumentButtonStyle: ButtonStyle {
    enum Variant {
        case secondary
        case ink
        case accent
        case ghost
    }

    let variant: Variant
    let compact: Bool
    @Environment(\.isEnabled) private var isEnabled

    init(_ variant: Variant = .secondary, compact: Bool = false) {
        self.variant = variant
        self.compact = compact
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(WhispyFont.ui(compact ? 11.5 : 12, weight: .medium))
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, compact ? 10 : 12)
            .padding(.vertical, compact ? 4.5 : 6)
            .background(backgroundColor(pressed: configuration.isPressed))
            .overlay(
                RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp)
                    .strokeBorder(borderColor, lineWidth: borderWidth)
            )
            .clipShape(RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp))
            .opacity(isEnabled ? (configuration.isPressed ? 0.85 : 1.0) : 0.45)
    }

    private var foregroundColor: Color {
        switch variant {
        case .secondary, .ghost:
            return WhispyPalette.ink
        case .ink:
            return WhispyPalette.surface
        case .accent:
            return WhispyPalette.onAccent
        }
    }

    private func backgroundColor(pressed: Bool) -> Color {
        switch variant {
        case .secondary:
            return pressed ? WhispyPalette.surfaceMuted : WhispyPalette.surface
        case .ink:
            return WhispyPalette.ink
        case .accent:
            return WhispyPalette.accent
        case .ghost:
            return pressed ? WhispyPalette.surfaceMuted : .clear
        }
    }

    private var borderColor: Color {
        switch variant {
        case .secondary:
            return WhispyPalette.ink
        case .ink:
            return WhispyPalette.ink
        case .accent:
            return WhispyPalette.accent
        case .ghost:
            return .clear
        }
    }

    private var borderWidth: CGFloat {
        switch variant {
        case .secondary, .ink, .accent:
            return WhispyMetric.frame
        case .ghost:
            return 0
        }
    }
}

// MARK: - Borderless Hover Icon Button

struct BorderlessHoverIconButton: View {
    let systemImage: String
    let help: String
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(isHovered ? WhispyPalette.ink : WhispyPalette.inkMuted)
                .frame(width: 28, height: 28)
                .background(isHovered ? WhispyPalette.surfaceMuted : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
    }
}

// MARK: - Physical Keycap

struct KeycapView: View {
    let label: String
    var fontSize: CGFloat = 10.5

    var body: some View {
        Text(label)
            .font(WhispyFont.mono(fontSize, weight: .medium))
            .foregroundStyle(WhispyPalette.inkMuted)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, label.count <= 1 ? 5 : 6)
            .padding(.vertical, 2)
            .frame(minWidth: 20, minHeight: 20)
            .background(WhispyPalette.surfaceMuted)
            .overlay(
                RoundedRectangle(cornerRadius: WhispyMetric.radiusKeycap)
                    .strokeBorder(WhispyPalette.lineStrong, lineWidth: WhispyMetric.hairline)
            )
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(WhispyPalette.lineStrong.opacity(0.4))
                    .frame(height: 1)
                    .padding(.horizontal, 1)
            }
            .clipShape(RoundedRectangle(cornerRadius: WhispyMetric.radiusKeycap))
    }
}

// MARK: - Signal LED

struct SignalLED: View {
    enum State {
        case live
        case ready
        case caution
        case fault
        case muted
    }

    let state: State
    var size: CGFloat = 6

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
    }

    private var color: Color {
        switch state {
        case .live: return WhispyPalette.accent
        case .ready: return WhispyPalette.ready
        case .caution: return WhispyPalette.caution
        case .fault: return WhispyPalette.danger
        case .muted: return WhispyPalette.inkMuted.opacity(0.55)
        }
    }
}

// MARK: - 5-Pip Spec Meter (SPD / ACC)

struct SpecMeterView: View {
    let speed: Int
    let accuracy: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            pipRow(label: "SPD", value: speed)
            pipRow(label: "ACC", value: accuracy)
        }
    }

    private func pipRow(label: String, value: Int) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(WhispyFont.mono(9, weight: .medium))
                .tracking(0.6)
                .foregroundStyle(WhispyPalette.inkMuted.opacity(0.75))
                .frame(width: 24, alignment: .leading)

            HStack(spacing: 2) {
                ForEach(1...5, id: \.self) { index in
                    Rectangle()
                        .fill(index <= value ? WhispyPalette.inkMuted : WhispyPalette.line)
                        .frame(width: 6, height: 3)
                }
            }
        }
    }
}

// MARK: - Silkscreen Section & Hairline Group

struct WhispySection<Content: View, Trailing: View>: View {
    let title: String
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let content: () -> Content

    init(
        _ title: String,
        @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() },
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.trailing = trailing
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center) {
                Text(title)
                    .silkscreen(size: 10.5, weight: .semibold)
                    .foregroundStyle(WhispyPalette.inkMuted)
                Spacer()
                trailing()
            }

            VStack(spacing: 0) {
                content()
            }
            .background(WhispyPalette.surfaceMuted)
            .overlay(
                RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp)
                    .strokeBorder(WhispyPalette.line, lineWidth: WhispyMetric.hairline)
            )
            .clipShape(RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp))
        }
    }
}

struct WhispyDivider: View {
    var body: some View {
        Rectangle()
            .fill(WhispyPalette.line)
            .frame(height: WhispyMetric.hairline)
    }
}

// MARK: - Hotkey Keycaps Helper

enum HotkeyKeycaps {
    static func tokens(for combo: String) -> [String] {
        switch combo {
        case "fn": return ["fn"]
        case "right_option": return ["Right ⌥"]
        case "fn+option": return ["fn", "⌥"]
        case "fn+option+cmd": return ["fn", "⌥", "⌘"]
        case "fn+cmd": return ["fn", "⌘"]
        case "option+cmd": return ["⌥", "⌘"]
        case "control+option": return ["⌃", "⌥"]
        default: return ["⌥", "Space"]
        }
    }

    static func displayLabel(for combo: String) -> String {
        switch combo {
        case "fn": return "Fn / Globe"
        case "right_option": return "Right Option (Right ⌥)"
        case "fn+option": return "Fn + Option (⌥)"
        case "fn+option+cmd": return "Fn + Option (⌥) + Command (⌘)"
        case "fn+cmd": return "Fn + Command (⌘)"
        case "option+cmd": return "Option (⌥) + Command (⌘)"
        case "control+option": return "Control (⌃) + Option (⌥)"
        default: return "Option (⌥) + Space"
        }
    }

    static let allCombos: [String] = [
        "fn",
        "right_option",
        "option+space",
        "fn+option",
        "option+cmd",
        "control+option",
        "fn+cmd",
        "fn+option+cmd",
    ]
}

// MARK: - Wrapping Chip Layout

struct ChipFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        computeLayout(maxWidth: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = computeLayout(maxWidth: bounds.width, subviews: subviews)
        for (index, origin) in result.origins.enumerated() {
            subviews[index].place(
                at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                proposal: .unspecified
            )
        }
    }

    private func computeLayout(maxWidth: CGFloat, subviews: Subviews) -> (size: CGSize, origins: [CGPoint]) {
        var origins: [CGPoint] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > maxWidth, x > 0 {
                y += rowHeight + verticalSpacing
                x = 0
                rowHeight = 0
            }
            origins.append(CGPoint(x: x, y: y))
            x += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }

        let totalHeight = origins.isEmpty ? 0 : y + rowHeight
        return (CGSize(width: maxWidth.isFinite ? maxWidth : x, height: totalHeight), origins)
    }
}
