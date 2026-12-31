import AppKit
import SwiftUI

/// First-run onboarding pane styled in the Polymath × Whispy Nordic Instrument language.
struct OnboardingView: View {
    @EnvironmentObject var permissions: PermissionsCoordinator
    @AppStorage("autoPaste") private var autoPaste: Bool = true

    var body: some View {
        VStack(spacing: 0) {
            header

            WhispyDivider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    permissionCard(
                        index: "01",
                        title: "Microphone",
                        subtitle: "Required for voice capture. Audio stays on this Mac and is never uploaded.",
                        state: permissions.microphone,
                        mandatory: true,
                        actionTitle: micActionLabel,
                        action: micPrimaryAction
                    )

                    permissionCard(
                        index: "02",
                        title: "Accessibility",
                        subtitle: "Optional — enables direct auto-paste at your cursor. Without it, transcripts still appear in the Capsule and Logbook.",
                        state: permissions.accessibility,
                        mandatory: false,
                        actionTitle: "Open Accessibility Settings",
                        action: { permissions.openAccessibilitySettings() }
                    )

                    Text("AFTER GRANTING ACCESS IN SYSTEM SETTINGS, STATUS UPDATES AUTOMATICALLY.")
                        .silkscreen(size: 9.5, weight: .regular)
                        .foregroundStyle(WhispyPalette.inkMuted)
                        .padding(.top, 4)
                }
                .padding(24)
                .frame(maxWidth: 640, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .background(WhispyPalette.surface)

            WhispyDivider()

            footer
        }
        .background(WhispyPalette.surface)
        .onAppear { permissions.refresh() }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            // Clearance for hiddenTitleBar traffic lights
            Color.clear.frame(width: 78, height: 1)

            WhispyAppIconMark(size: 38)

            VStack(alignment: .leading, spacing: 2) {
                WhispyWordmark(size: 18)
                Text("A Polymath product")
                    .font(WhispyFont.ui(11.5))
                    .foregroundStyle(WhispyPalette.inkMuted)
            }

            Spacer()

            HStack(spacing: 6) {
                SignalLED(state: overallLEDState, size: 6)
                Text(overallStatusLabel)
                    .silkscreen(size: 10, weight: .semibold)
                    .foregroundStyle(WhispyPalette.inkMuted)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(WhispyPalette.surfaceMuted)
            .overlay(
                RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp)
                    .strokeBorder(WhispyPalette.line, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp))
        }
        .padding(.trailing, 20)
        .padding(.vertical, 14)
        .background(WhispyPalette.surface)
    }

    private var overallLEDState: SignalLED.State {
        if !permissions.micGranted { return .live }
        if !permissions.accessibilityGranted { return .caution }
        return .ready
    }

    private var overallStatusLabel: String {
        if !permissions.micGranted { return "SETUP REQUIRED" }
        if !permissions.accessibilityGranted { return "MIC READY" }
        return "ALL SET"
    }

    // MARK: - Permission Cards

    private var micActionLabel: String {
        switch permissions.microphone {
        case .granted: return "Allowed"
        case .notDetermined: return "Allow Microphone"
        case .denied: return "Open Microphone Settings"
        }
    }

    private func micPrimaryAction() {
        switch permissions.microphone {
        case .notDetermined:
            permissions.requestMicrophone { _ in }
        case .denied:
            permissions.openMicrophoneSettings()
        case .granted:
            break
        }
    }

    @ViewBuilder
    private func permissionCard(
        index: String,
        title: String,
        subtitle: String,
        state: PermissionState,
        mandatory: Bool,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        let isGranted = state == .granted

        HStack(alignment: .top, spacing: 14) {
            Text(index)
                .font(WhispyFont.mono(11, weight: .semibold))
                .foregroundStyle(WhispyPalette.inkMuted)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Text(title)
                        .font(WhispyFont.ui(13.5, weight: .semibold))
                        .foregroundStyle(WhispyPalette.ink)

                    HStack(spacing: 5) {
                        SignalLED(
                            state: isGranted ? .ready : (mandatory ? .live : .caution),
                            size: 6
                        )
                        Text(isGranted ? "ALLOWED" : (mandatory ? "REQUIRED" : "OPTIONAL"))
                            .silkscreen(size: 9.5, weight: .medium)
                            .foregroundStyle(
                                isGranted
                                    ? WhispyPalette.inkMuted
                                    : (mandatory ? WhispyPalette.accent : WhispyPalette.caution)
                            )
                    }
                }

                Text(subtitle)
                    .font(WhispyFont.ui(12))
                    .foregroundStyle(WhispyPalette.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 12)

            if !isGranted {
                Button(actionTitle, action: action)
                    .buttonStyle(InstrumentButtonStyle(mandatory ? .accent : .secondary, compact: true))
            }
        }
        .padding(16)
        .background(WhispyPalette.surfaceMuted)
        .overlay(
            RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp)
                .strokeBorder(
                    !isGranted && mandatory ? WhispyPalette.ink : WhispyPalette.line,
                    lineWidth: !isGranted && mandatory ? WhispyMetric.frame : WhispyMetric.hairline
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp))
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 10) {
            PolymathMakerMark()

            Spacer()

            if permissions.micGranted && !permissions.accessibilityGranted {
                Button("Skip Accessibility") {
                    autoPaste = false
                    permissions.finishOnboarding()
                }
                .buttonStyle(InstrumentButtonStyle(.secondary, compact: true))
            }

            Button("Quit") {
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(InstrumentButtonStyle(.secondary, compact: true))

            Button("Continue") {
                permissions.finishOnboarding()
            }
            .buttonStyle(InstrumentButtonStyle(.accent, compact: true))
            .keyboardShortcut(.defaultAction)
            .disabled(!permissions.micGranted)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(WhispyPalette.surface)
    }
}

#Preview {
    OnboardingView()
        .environmentObject(PermissionsCoordinator())
}
