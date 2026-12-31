import SwiftUI

struct MenuBarView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var permissions: PermissionsCoordinator
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @AppStorage("hotkeyCombo") private var hotkeyCombo: String = "option+space"

    @State private var copiedID: UUID?

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header: whispy. + LED + active model subtitle
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .center) {
                    WhispyWordmark(size: 16)
                    Spacer()
                    HStack(spacing: 5) {
                        SignalLED(state: ledState, size: 6)
                        Text(statusBadge)
                            .silkscreen(size: 9.5, weight: .semibold)
                            .foregroundStyle(appState.isRecording ? WhispyPalette.accent : WhispyPalette.inkMuted)
                    }
                }

                Text(modelSubtitle)
                    .silkscreen(size: 9, weight: .regular)
                    .foregroundStyle(WhispyPalette.inkMuted)
                    .lineLimit(1)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            if let warning = appState.warningMessage {
                WhispyDivider()
                HStack(spacing: 6) {
                    SignalLED(state: .caution, size: 6)
                    Text(warning)
                        .font(WhispyFont.ui(11.5))
                        .foregroundStyle(WhispyPalette.ink)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(WhispyPalette.caution.opacity(0.1))
                .contentShape(Rectangle())
                .onTapGesture { appState.dismissWarning() }
            }

            WhispyDivider()

            // Primary controls
            VStack(spacing: 0) {
                popoverActionRow(
                    title: appState.isRecording ? "Stop Dictation" : "Start Dictation",
                    isDisabled: appState.status == .transcribing || appState.status == .formatting || appState.isLoadingModel
                ) {
                    if appState.isRecording {
                        appState.stopRecording()
                    } else {
                        appState.startRecording()
                    }
                } trailing: {
                    HStack(spacing: 3) {
                        ForEach(HotkeyKeycaps.tokens(for: hotkeyCombo), id: \.self) { token in
                            KeycapView(label: token, fontSize: 9.5)
                        }
                    }
                }

                // Style submenu row
                HStack {
                    Text("Style")
                        .font(WhispyFont.ui(12.5))
                        .foregroundStyle(WhispyPalette.ink)
                    Spacer()
                    Menu {
                        Picker("Style", selection: $appState.dictationMode) {
                            ForEach(DictationMode.allCases) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .pickerStyle(.inline)
                    } label: {
                        Text(appState.dictationMode.displayName)
                            .font(WhispyFont.ui(12))
                            .foregroundStyle(WhispyPalette.inkMuted)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)

                // Microphone selector row
                HStack {
                    Text("Microphone")
                        .font(WhispyFont.ui(12.5))
                        .foregroundStyle(WhispyPalette.ink)
                    Spacer()
                    Menu {
                        Picker("Microphone", selection: $appState.selectedInputDeviceID) {
                            Text("System Default").tag("")
                            ForEach(appState.inputDevices) { device in
                                Text(device.name).tag(device.id)
                            }
                        }
                        .pickerStyle(.inline)
                    } label: {
                        Text(selectedMicrophoneName)
                            .font(WhispyFont.ui(12))
                            .foregroundStyle(WhispyPalette.inkMuted)
                            .lineLimit(1)
                    }
                    .menuStyle(.borderlessButton)
                    .disabled(appState.isRecording)
                    .fixedSize()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
            }
            .padding(.vertical, 4)

            // Recent entries in New York serif
            if !appState.transcriptLog.isEmpty {
                WhispyDivider()

                VStack(alignment: .leading, spacing: 2) {
                    Text("RECENT")
                        .silkscreen(size: 9, weight: .semibold)
                        .foregroundStyle(WhispyPalette.inkMuted)
                        .padding(.horizontal, 14)
                        .padding(.top, 9)
                        .padding(.bottom, 4)

                    ForEach(appState.transcriptLog.prefix(3)) { entry in
                        Button {
                            appState.copyTranscript(entry.text)
                            copiedID = entry.id
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                                if copiedID == entry.id { copiedID = nil }
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Text(entry.text)
                                    .font(WhispyFont.transcript(12.5))
                                    .foregroundStyle(WhispyPalette.ink)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                if copiedID == entry.id {
                                    Text("COPIED")
                                        .silkscreen(size: 9, weight: .medium)
                                        .foregroundStyle(WhispyPalette.ready)
                                } else {
                                    Text(Self.timeFormatter.string(from: entry.createdAt))
                                        .font(WhispyFont.mono(10))
                                        .monospacedDigit()
                                        .foregroundStyle(WhispyPalette.inkMuted)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.bottom, 6)
            }

            WhispyDivider()

            // Navigation & Quit with physical keycaps
            VStack(spacing: 0) {
                popoverActionRow(title: "Open Logbook") {
                    openWindow(id: "dashboard")
                    NSApp.activate(ignoringOtherApps: true)
                } trailing: {
                    HStack(spacing: 3) {
                        KeycapView(label: "⌘", fontSize: 9.5)
                        KeycapView(label: "L", fontSize: 9.5)
                    }
                }

                popoverActionRow(title: "Settings…") {
                    openSettings()
                    NSApp.activate(ignoringOtherApps: true)
                } trailing: {
                    HStack(spacing: 3) {
                        KeycapView(label: "⌘", fontSize: 9.5)
                        KeycapView(label: ",", fontSize: 9.5)
                    }
                }

                if !permissions.micGranted || !permissions.accessibilityGranted {
                    popoverActionRow(title: "Check Permissions…") {
                        (NSApp.delegate as? AppDelegate)?.relaunchOnboarding()
                    } trailing: {
                        SignalLED(state: .caution, size: 6)
                    }
                }

                popoverActionRow(title: "Quit Whispy") {
                    NSApplication.shared.terminate(nil)
                } trailing: {
                    HStack(spacing: 3) {
                        KeycapView(label: "⌘", fontSize: 9.5)
                        KeycapView(label: "Q", fontSize: 9.5)
                    }
                }
            }
            .padding(.vertical, 4)

            WhispyDivider()

            // Maker mark footer
            HStack {
                PolymathMakerMark()
                Spacer()
                Text("V0.1")
                    .silkscreen(size: 9, weight: .regular)
                    .foregroundStyle(WhispyPalette.inkMuted)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
        .frame(width: 292)
        .background(WhispyPalette.surface)
        .onAppear {
            appState.refreshInputDevices()
        }
    }

    private func popoverActionRow<Trailing: View>(
        title: String,
        isDisabled: Bool = false,
        action: @escaping () -> Void,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .font(WhispyFont.ui(12.5))
                    .foregroundStyle(WhispyPalette.ink)
                Spacer()
                trailing()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1)
    }

    private var ledState: SignalLED.State {
        if appState.isRecording { return .live }
        if appState.isLoadingModel || appState.status == .transcribing || appState.status == .formatting {
            return .caution
        }
        if appState.status == .error { return .fault }
        return appState.isModelLoaded ? .ready : .muted
    }

    private var statusBadge: String {
        if appState.isRecording { return "LIVE" }
        if appState.isLoadingModel { return "LOADING" }
        if appState.status == .transcribing || appState.status == .formatting { return "SETTLING" }
        if appState.status == .error { return "ERROR" }
        return appState.isModelLoaded ? "READY" : "IDLE"
    }

    private var modelSubtitle: String {
        if let speech = appState.loadedSpeechModel {
            return "\(speech.cleanDisplayName) · LOCAL"
        }
        return "NO MODEL LOADED · LOCAL"
    }

    private var selectedMicrophoneName: String {
        if appState.selectedInputDeviceID.isEmpty {
            return "System Default"
        }
        return appState.inputDevices.first(where: { $0.id == appState.selectedInputDeviceID })?.name ?? "System Default"
    }
}

#Preview {
    MenuBarView()
        .environmentObject(AppState())
        .environmentObject(PermissionsCoordinator())
}
