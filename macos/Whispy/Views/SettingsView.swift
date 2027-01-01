import AppKit
import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "General"
    case models = "Models"
    case dictionary = "Dictionary"
    case about = "About"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .general: return "slider.horizontal.3"
        case .models: return "square.stack.3d.up"
        case .dictionary: return "textformat"
        case .about: return "info.circle"
        }
    }

    var idealHeight: CGFloat {
        switch self {
        case .general: return 684
        case .models: return 684
        case .dictionary: return 538
        case .about: return 564
        }
    }
}

/// Unifies the macOS Settings window titlebar with the Polymath canvas:
/// transparent titlebar, dynamic surface window background, preference toolbar style
/// (centered active pane title), and no grey separator band.
private struct SettingsWindowConfigurator: NSViewRepresentable {
    let title: String

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            apply(to: view.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            apply(to: nsView.window)
        }
    }

    private func apply(to window: NSWindow?) {
        guard let window else { return }
        window.toolbar = nil
        window.title = title
        window.styleMask.insert(.fullSizeContentView)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.backgroundColor = NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor(hex: isDark ? 0x0E0E0D : 0xFFFFFF)
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var permissions: PermissionsCoordinator
    @EnvironmentObject var dictionary: DictionaryStore
    @EnvironmentObject var launchAtLogin: LaunchAtLoginController

    @State private var selectedTab: SettingsTab

    init(initialTab: SettingsTab = .general) {
        _selectedTab = State(initialValue: initialTab)
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Text(selectedTab.rawValue)
                    .font(WhispyFont.ui(12.5, weight: .semibold))
                    .foregroundStyle(WhispyPalette.inkMuted)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 28)
            .background(WhispyPalette.surface)

            tabBar

            WhispyDivider()

            Group {
                switch selectedTab {
                case .general:
                    GeneralSettingsView()
                case .models:
                    ModelsSettingsView()
                case .dictionary:
                    DictionarySettingsView()
                case .about:
                    AboutView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 540, height: selectedTab.idealHeight)
        .background(WhispyPalette.surface)
        .ignoresSafeArea(.container, edges: .top)
        .toolbarBackground(.hidden, for: .windowToolbar)
        .background(SettingsWindowConfigurator(title: selectedTab.rawValue))
        .animation(.easeOut(duration: 0.14), value: selectedTab)
        .onAppear {
            permissions.refresh()
        }
    }

    private var tabBar: some View {
        HStack(spacing: 26) {
            ForEach(Array(SettingsTab.allCases.enumerated()), id: \.element.id) { index, tab in
                let isSelected = selectedTab == tab
                Button {
                    selectedTab = tab
                } label: {
                    VStack(spacing: 5) {
                        Image(systemName: tab.icon)
                            .font(.system(size: 14, weight: isSelected ? .medium : .regular))
                            .foregroundStyle(isSelected ? WhispyPalette.ink : WhispyPalette.inkMuted)
                            .frame(height: 16)

                        Text(tab.rawValue)
                            .font(WhispyFont.ui(11, weight: isSelected ? .medium : .regular))
                            .foregroundStyle(isSelected ? WhispyPalette.ink : WhispyPalette.inkMuted)

                        Circle()
                            .fill(isSelected ? WhispyPalette.accent : Color.clear)
                            .frame(width: 4, height: 4)
                    }
                    .padding(.horizontal, 6)
                    .padding(.top, 10)
                    .padding(.bottom, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                .accessibilityLabel(tab.rawValue)
            }
        }
        .frame(maxWidth: .infinity)
        .background(WhispyPalette.surface)
    }
}

// MARK: - General Tab

struct GeneralSettingsView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var permissions: PermissionsCoordinator
    @EnvironmentObject var launchAtLogin: LaunchAtLoginController
    @AppStorage("autoPaste") private var autoPaste = true
    @AppStorage("hotkeyCombo") private var hotkeyCombo = "option+space"

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { launchAtLogin.isEnabled },
            set: { newValue in
                launchAtLogin.setEnabled(newValue) { warning in
                    appState.presentWarning(warning)
                }
            }
        )
    }

    private var textCleanupSubtitle: String {
        if !appState.hasInstalledCleanupModel {
            return "Download a cleanup model in Models to enable"
        }
        if appState.dictationMode == .literal {
            return "Bypassed when style is set to Raw"
        }
        return "Fix punctuation and filler words locally"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                WhispySection("DICTATION") {
                    settingsRow(
                        title: "Style",
                        subtitle: appState.dictationMode.subtitle
                    ) {
                        sharpMenuPicker(label: appState.dictationMode.displayName) {
                            ForEach(DictationMode.allCases) { mode in
                                Button {
                                    appState.dictationMode = mode
                                } label: {
                                    HStack {
                                        Text(mode.displayName)
                                        if appState.dictationMode == mode {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                    }

                    WhispyDivider().padding(.horizontal, 16)

                    Toggle(isOn: $appState.smartAppStyle) {
                        rowLabels(
                            title: "Smart app style",
                            subtitle: "Use Code style automatically in editors and terminals"
                        )
                    }
                    .toggleStyle(InstrumentToggleStyle())
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)

                    WhispyDivider().padding(.horizontal, 16)

                    settingsRow(
                        title: "Hotkey",
                        subtitle: "Hold to speak · double-tap to lock · Esc to cancel"
                    ) {
                        HStack(spacing: 8) {
                            HStack(spacing: 4) {
                                ForEach(HotkeyKeycaps.tokens(for: hotkeyCombo), id: \.self) { token in
                                    KeycapView(label: token, fontSize: 10.5)
                                }
                            }

                            Menu {
                                ForEach(HotkeyKeycaps.allCombos, id: \.self) { combo in
                                    Button {
                                        hotkeyCombo = combo
                                    } label: {
                                        HStack {
                                            Text(HotkeyKeycaps.displayLabel(for: combo))
                                            if hotkeyCombo == combo {
                                                Image(systemName: "checkmark")
                                            }
                                        }
                                    }
                                }
                            } label: {
                                Text("CHANGE")
                                    .silkscreen(size: 9.5, weight: .medium)
                                    .foregroundStyle(WhispyPalette.inkMuted)
                            }
                            .buttonStyle(.plain)
                            .menuIndicator(.hidden)
                            .fixedSize()
                        }
                    }

                    WhispyDivider().padding(.horizontal, 16)

                    settingsRow(
                        title: "Paste last dictation",
                        subtitle: "Re-paste your most recent transcript anywhere"
                    ) {
                        HStack(spacing: 4) {
                            KeycapView(label: "⌥", fontSize: 10.5)
                            KeycapView(label: "⇧", fontSize: 10.5)
                            KeycapView(label: "V", fontSize: 10.5)
                        }
                    }

                    WhispyDivider().padding(.horizontal, 16)

                    settingsRow(title: "Microphone") {
                        sharpMenuPicker(label: selectedMicrophoneName) {
                            Button {
                                appState.selectedInputDeviceID = ""
                            } label: {
                                HStack {
                                    Text("System Default")
                                    if appState.selectedInputDeviceID.isEmpty {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                            ForEach(appState.inputDevices) { device in
                                Button {
                                    appState.selectedInputDeviceID = device.id
                                } label: {
                                    HStack {
                                        Text(device.name)
                                        if appState.selectedInputDeviceID == device.id {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                        .disabled(appState.isRecording)
                    }

                    WhispyDivider().padding(.horizontal, 16)

                    settingsRow(
                        title: "While recording audio",
                        subtitle: appState.recordingAudioBehavior.subtitle
                    ) {
                        sharpMenuPicker(label: appState.recordingAudioBehavior.displayName) {
                            ForEach(RecordingAudioBehavior.allCases) { behavior in
                                Button {
                                    appState.recordingAudioBehavior = behavior
                                } label: {
                                    HStack {
                                        Text(behavior.displayName)
                                        if appState.recordingAudioBehavior == behavior {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                    }

                    WhispyDivider().padding(.horizontal, 16)

                    Toggle(isOn: $appState.soundCuesEnabled) {
                        rowLabels(
                            title: "Sound cues",
                            subtitle: "Subtle tactile cues on start, stop, and cancel"
                        )
                    }
                    .toggleStyle(InstrumentToggleStyle())
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)

                    WhispyDivider().padding(.horizontal, 16)

                    Toggle(isOn: $autoPaste) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Auto-paste into active app")
                                .font(WhispyFont.ui(12.5, weight: .regular))
                                .foregroundStyle(WhispyPalette.ink)
                            Text(
                                permissions.accessibilityGranted
                                    ? "Inserts text directly at your cursor"
                                    : "Grant Accessibility to enable"
                            )
                            .font(WhispyFont.ui(12))
                            .foregroundStyle(WhispyPalette.inkMuted)
                        }
                    }
                    .toggleStyle(InstrumentToggleStyle(visuallyDisabled: !permissions.accessibilityGranted))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)

                    WhispyDivider().padding(.horizontal, 16)

                    Toggle(
                        isOn: Binding(
                            get: { appState.hasInstalledCleanupModel && appState.useLLMFormatting },
                            set: { appState.useLLMFormatting = $0 }
                        )
                    ) {
                        rowLabels(
                            title: "Text cleanup",
                            subtitle: textCleanupSubtitle
                        )
                    }
                    .toggleStyle(InstrumentToggleStyle(
                        visuallyDisabled: !appState.hasInstalledCleanupModel || appState.dictationMode == .literal
                    ))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)

                    WhispyDivider().padding(.horizontal, 16)

                    Toggle(isOn: $appState.whisperMode) {
                        rowLabels(
                            title: "Quiet speech",
                            subtitle: "Boost sensitivity for whispering"
                        )
                    }
                    .toggleStyle(InstrumentToggleStyle())
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }

                WhispySection("SYSTEM") {
                    Toggle(isOn: launchAtLoginBinding) {
                        rowLabels(
                            title: "Launch at login",
                            subtitle: launchAtLoginSubtitle
                        )
                    }
                    .toggleStyle(InstrumentToggleStyle())
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)

                    if launchAtLogin.status == .requiresApproval {
                        WhispyDivider().padding(.horizontal, 16)
                        HStack {
                            Spacer()
                            Button("Open Login Items") {
                                launchAtLogin.openLoginItemsSettings()
                            }
                            .buttonStyle(InstrumentButtonStyle(.secondary, compact: true))
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    }

                    WhispyDivider().padding(.horizontal, 16)

                    settingsRow(title: "Microphone access") {
                        permissionControl(
                            state: permissions.microphone,
                            actionTitle: permissions.microphone == .notDetermined ? "Allow" : "Open Settings"
                        ) {
                            switch permissions.microphone {
                            case .notDetermined: permissions.requestMicrophone { _ in }
                            case .denied: permissions.openMicrophoneSettings()
                            case .granted: break
                            }
                        }
                    }

                    WhispyDivider().padding(.horizontal, 16)

                    settingsRow(title: "Accessibility") {
                        permissionControl(
                            state: permissions.accessibility,
                            actionTitle: "Open Settings"
                        ) {
                            permissions.openAccessibilitySettings()
                        }
                    }
                }
            }
            .padding(20)
        }
        .background(WhispyPalette.surface)
        .onAppear {
            permissions.refresh()
            appState.refreshInputDevices()
            appState.refreshCleanupModelInstallations()
            launchAtLogin.refresh()
        }
    }

    private var selectedMicrophoneName: String {
        if appState.selectedInputDeviceID.isEmpty {
            return "System Default"
        }
        return appState.inputDevices.first(where: { $0.id == appState.selectedInputDeviceID })?.name ?? "System Default"
    }

    private var launchAtLoginSubtitle: String? {
        switch launchAtLogin.status {
        case .requiresApproval:
            return "Approve Whispy in System Settings → Login Items"
        case .notFound:
            return "Available once Whispy is in Applications"
        default:
            return nil
        }
    }

    private func rowLabels(title: String, subtitle: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(WhispyFont.ui(12.5, weight: .regular))
                .foregroundStyle(WhispyPalette.ink)
            if let subtitle {
                Text(subtitle)
                    .font(WhispyFont.ui(11))
                    .foregroundStyle(WhispyPalette.inkMuted)
            }
        }
    }

    private func settingsRow<Trailing: View>(
        title: String,
        subtitle: String? = nil,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            rowLabels(title: title, subtitle: subtitle)
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func sharpMenuPicker<MenuContent: View>(
        label: String,
        @ViewBuilder content: () -> MenuContent
    ) -> some View {
        Menu {
            content()
        } label: {
            HStack(spacing: 8) {
                Text(label)
                    .font(WhispyFont.ui(11.5, weight: .regular))
                    .foregroundStyle(WhispyPalette.ink)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(WhispyPalette.inkMuted)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(WhispyPalette.surface)
            .overlay(
                RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp)
                    .strokeBorder(WhispyPalette.lineStrong, lineWidth: WhispyMetric.hairline)
            )
            .clipShape(RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp))
        }
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    @ViewBuilder
    private func permissionControl(
        state: PermissionState,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        if state == .granted {
            HStack(spacing: 6) {
                SignalLED(state: .ready, size: 6)
                Text("ALLOWED")
                    .silkscreen(size: 9.5, weight: .medium)
                    .foregroundStyle(WhispyPalette.inkMuted)
            }
        } else {
            HStack(spacing: 10) {
                HStack(spacing: 5) {
                    SignalLED(state: .caution, size: 6)
                    Text("NOT ALLOWED")
                        .silkscreen(size: 9.5, weight: .medium)
                        .foregroundStyle(WhispyPalette.caution)
                }

                Button(actionTitle, action: action)
                    .buttonStyle(InstrumentButtonStyle(.secondary, compact: true))
            }
        }
    }
}

// MARK: - Models Tab (Spec-Sheet Layout)

struct ModelsSettingsView: View {
    @EnvironmentObject var appState: AppState
    @State private var preferMultilingual: Bool = false
    @State private var showMoreSpeechModels: Bool = false
    @State private var showLegacyCleanupModels: Bool = false

    private static let speechOrder: [String: Int] = [
        "tinyasr-en": 0,
        "whisper-large-v3-turbo": 1,
        "whisper-small": 2,
        "whisper-base": 3,
        "whisper-tiny": 4,
        "whisper-medium": 5,
        "whisper-large-v3": 6,
    ]

    private static let secondarySpeechBaseIDs: Set<String> = [
        "whisper-tiny",
        "whisper-medium",
        "whisper-large-v3",
    ]

    private var allResolvedSpeechModels: [SpeechModelDescriptor] {
        var nonWhisper: [SpeechModelDescriptor] = []
        var whisperByGroup: [String: [SpeechModelDescriptor]] = [:]
        var groupOrder: [String] = []

        for model in appState.availableModels {
            if !model.isWhisperFamily {
                nonWhisper.append(model)
            } else {
                let key = model.isEnglishOnly ? String(model.id.dropLast(3)) : model.id
                if whisperByGroup[key] == nil { groupOrder.append(key) }
                whisperByGroup[key, default: []].append(model)
            }
        }

        let resolvedWhisper: [SpeechModelDescriptor] = groupOrder.compactMap { key in
            guard let variants = whisperByGroup[key], !variants.isEmpty else { return nil }
            if variants.count == 1 {
                return variants[0]
            }
            if preferMultilingual {
                return variants.first(where: { !$0.isEnglishOnly }) ?? variants[0]
            } else {
                return variants.first(where: { $0.isEnglishOnly }) ?? variants[0]
            }
        }

        return (nonWhisper + resolvedWhisper).sorted { lhs, rhs in
            let lOrder = Self.speechOrder[baseModelID(lhs)] ?? 99
            let rOrder = Self.speechOrder[baseModelID(rhs)] ?? 99
            return lOrder < rOrder
        }
    }

    private func baseModelID(_ model: SpeechModelDescriptor) -> String {
        model.isEnglishOnly ? String(model.id.dropLast(3)) : model.id
    }

    private var primarySpeechModels: [SpeechModelDescriptor] {
        allResolvedSpeechModels.filter { model in
            !Self.secondarySpeechBaseIDs.contains(baseModelID(model))
                || appState.modelExists(model)
                || appState.selectedModelID == model.id
        }
    }

    private var secondarySpeechModels: [SpeechModelDescriptor] {
        let primaryIDs = Set(primarySpeechModels.map(\.id))
        return allResolvedSpeechModels.filter { !primaryIDs.contains($0.id) }
    }

    private var installedLegacyCleanupModels: [CleanupModelDescriptor] {
        CleanupModelDescriptor.legacyCatalog.filter { appState.cleanupModelExists($0) }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    WhispySection("SPEECH RECOGNITION") {
                        Menu {
                            Button {
                                preferMultilingual = false
                            } label: {
                                HStack {
                                    Text("English")
                                    if !preferMultilingual { Image(systemName: "checkmark") }
                                }
                            }
                            Button {
                                preferMultilingual = true
                            } label: {
                                HStack {
                                    Text("Multilingual")
                                    if preferMultilingual { Image(systemName: "checkmark") }
                                }
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Text(preferMultilingual ? "Multilingual" : "English")
                                    .font(WhispyFont.ui(11, weight: .regular))
                                    .foregroundStyle(WhispyPalette.ink)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 8, weight: .semibold))
                                    .foregroundStyle(WhispyPalette.inkMuted)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(WhispyPalette.surface)
                            .overlay(
                                RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp)
                                    .strokeBorder(WhispyPalette.lineStrong, lineWidth: WhispyMetric.hairline)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp))
                        }
                        .buttonStyle(.plain)
                        .menuIndicator(.hidden)
                        .fixedSize()
                    } content: {
                        ForEach(Array(primarySpeechModels.enumerated()), id: \.element.id) { index, model in
                            if index > 0 { WhispyDivider().padding(.horizontal, 16) }
                            speechModelRow(model)
                        }

                        if !secondarySpeechModels.isEmpty {
                            WhispyDivider().padding(.horizontal, 16)
                            disclosureToggleRow(
                                title: "More Whisper models",
                                count: secondarySpeechModels.count,
                                isExpanded: $showMoreSpeechModels
                            )

                            if showMoreSpeechModels {
                                ForEach(secondarySpeechModels) { model in
                                    WhispyDivider().padding(.horizontal, 16)
                                    speechModelRow(model)
                                }
                            }
                        }
                    }

                    WhispySection("TEXT CLEANUP") {
                        ForEach(Array(CleanupModelDescriptor.primaryCatalog.enumerated()), id: \.element.id) { index, model in
                            if index > 0 { WhispyDivider().padding(.horizontal, 16) }
                            cleanupModelRow(model)
                        }

                        if !installedLegacyCleanupModels.isEmpty {
                            WhispyDivider().padding(.horizontal, 16)
                            disclosureToggleRow(
                                title: "Other installed models",
                                count: installedLegacyCleanupModels.count,
                                isExpanded: $showLegacyCleanupModels
                            )

                            if showLegacyCleanupModels {
                                ForEach(installedLegacyCleanupModels) { model in
                                    WhispyDivider().padding(.horizontal, 16)
                                    cleanupModelRow(model)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 16)
            }

            WhispyDivider()

            HStack {
                Text(modelsFooterCaption)
                    .silkscreen(size: 9.5, weight: .regular)
                    .monospacedDigit()
                    .foregroundStyle(WhispyPalette.inkMuted)

                Spacer()

                Button {
                    NSWorkspace.shared.open(appState.modelsDirectory)
                } label: {
                    Text("Show in Finder")
                        .font(WhispyFont.ui(11.5, weight: .medium))
                        .foregroundStyle(WhispyPalette.ink)
                        .underline()
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(WhispyPalette.surface)
        }
        .background(WhispyPalette.surface)
        .onAppear {
            appState.refreshCleanupModelInstallations()
            if let loaded = appState.loadedSpeechModel,
               loaded.isWhisperFamily,
               !loaded.isEnglishOnly,
               loaded.id != "whisper-large-v3",
               loaded.id != "whisper-large-v3-turbo" {
                preferMultilingual = true
            }
        }
    }

    private var modelsFooterCaption: String {
        if let usage = appState.installedModelsDiskUsageLabel {
            return "ALL MODELS RUN ON THIS MAC · \(usage)"
        }
        return "ALL MODELS RUN ON THIS MAC"
    }

    private func disclosureToggleRow(title: String, count: Int, isExpanded: Binding<Bool>) -> some View {
        Button {
            withAnimation(.easeOut(duration: 0.14)) {
                isExpanded.wrappedValue.toggle()
            }
        } label: {
            HStack {
                Text(title)
                    .font(WhispyFont.ui(12))
                    .foregroundStyle(WhispyPalette.inkMuted)
                Spacer()
                HStack(spacing: 5) {
                    Text("\(count)")
                        .font(WhispyFont.mono(10.5))
                        .monospacedDigit()
                        .foregroundStyle(WhispyPalette.inkMuted)
                    Image(systemName: isExpanded.wrappedValue ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(WhispyPalette.inkMuted)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func speechModelRow(_ model: SpeechModelDescriptor) -> some View {
        let isInstalled = appState.modelExists(model)
        let isActive = appState.selectedModelID == model.id && appState.isModelLoaded
        let isLoading = appState.selectedModelID == model.id && appState.isLoadingModel
        let isDownloadingThis = appState.isDownloading && appState.downloadingModelID == model.id

        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.cleanDisplayName)
                    .font(WhispyFont.ui(12.5, weight: .medium))
                    .foregroundStyle(WhispyPalette.ink)
                    .lineLimit(1)
                Text(model.specSubtitle)
                    .silkscreen(size: 9.5, weight: .regular)
                    .foregroundStyle(WhispyPalette.inkMuted)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            SpecMeterView(speed: model.speedRating, accuracy: model.accuracyRating)
                .frame(width: 74, alignment: .leading)

            HStack(spacing: 6) {
                if isDownloadingThis {
                    flatDownloadProgress(
                        progress: appState.downloadProgress,
                        sizeLabel: model.displaySizeLabel
                    ) {
                        appState.cancelDownload()
                    }
                } else if isLoading {
                    HStack(spacing: 5) {
                        SignalLED(state: .caution, size: 6)
                        Text("LOADING")
                            .silkscreen(size: 9.5, weight: .medium)
                            .foregroundStyle(WhispyPalette.inkMuted)
                    }
                } else if isActive {
                    activeLEDControl
                } else if isInstalled {
                    Button("Use") {
                        appState.selectedModelID = model.id
                        appState.loadModel()
                    }
                    .buttonStyle(InstrumentButtonStyle(.secondary, compact: true))
                    .disabled(appState.isRecording || appState.isLoadingModel)

                    Button {
                        appState.deleteSpeechModel(model)
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11))
                            .foregroundStyle(WhispyPalette.inkMuted)
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .disabled(appState.isRecording)
                    .help("Delete downloaded model")
                } else {
                    Button {
                        appState.selectedModelID = model.id
                        appState.downloadModel(model)
                    } label: {
                        Text("↓ Get")
                    }
                    .buttonStyle(InstrumentButtonStyle(.secondary, compact: true))
                    .disabled(appState.isDownloading || model.downloadURL == nil)
                }
            }
            .frame(minWidth: 90, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func cleanupModelRow(_ model: CleanupModelDescriptor) -> some View {
        let isInstalled = appState.cleanupModelExists(model)
        let isActive = isInstalled && appState.activeCleanupModel?.id == model.id
        let isDownloadingThis = appState.isDownloadingCleanupModel && appState.downloadingCleanupModelID == model.id

        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.displayName)
                    .font(WhispyFont.ui(12.5, weight: .medium))
                    .foregroundStyle(WhispyPalette.ink)
                    .lineLimit(1)
                Text(model.specSubtitle)
                    .silkscreen(size: 9.5, weight: .regular)
                    .foregroundStyle(WhispyPalette.inkMuted)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            SpecMeterView(speed: model.speedRating, accuracy: model.accuracyRating)
                .frame(width: 74, alignment: .leading)

            HStack(spacing: 6) {
                if isDownloadingThis {
                    flatDownloadProgress(
                        progress: appState.cleanupModelDownloadProgress,
                        sizeLabel: model.sizeLabel
                    ) {
                        appState.cancelCleanupModelDownload()
                    }
                } else if isActive {
                    activeLEDControl
                } else if isInstalled {
                    Button("Use") {
                        appState.selectCleanupModel(model)
                    }
                    .buttonStyle(InstrumentButtonStyle(.secondary, compact: true))
                    .disabled(appState.isRecording)

                    Button {
                        appState.deleteCleanupModel(model)
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11))
                            .foregroundStyle(WhispyPalette.inkMuted)
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .disabled(appState.isRecording)
                    .help("Delete downloaded model")
                } else {
                    Button {
                        appState.downloadCleanupModel(model)
                    } label: {
                        Text("↓ Get")
                    }
                    .buttonStyle(InstrumentButtonStyle(.secondary, compact: true))
                    .disabled(appState.isDownloadingCleanupModel)
                }
            }
            .frame(minWidth: 90, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var activeLEDControl: some View {
        HStack(spacing: 6) {
            SignalLED(state: .live, size: 6)
            Text("ACTIVE")
                .silkscreen(size: 9.5, weight: .semibold)
                .foregroundStyle(WhispyPalette.ink)
        }
    }

    private func flatDownloadProgress(
        progress: Double,
        sizeLabel: String,
        onCancel: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack(spacing: 6) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Rectangle()
                            .fill(WhispyPalette.line)
                        Rectangle()
                            .fill(WhispyPalette.accent)
                            .frame(width: geo.size.width * max(0.03, min(1, progress)))
                    }
                }
                .frame(width: 72, height: 2)

                Button(action: onCancel) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(WhispyPalette.inkMuted)
                }
                .buttonStyle(.plain)
                .help("Cancel download")
            }

            Text("\(Int(progress * 100))% · \(sizeLabel.uppercased())")
                .font(WhispyFont.mono(9))
                .monospacedDigit()
                .foregroundStyle(WhispyPalette.inkMuted)
        }
    }
}

// MARK: - Dictionary Tab (Word Chip Grid + Breath Card)

struct DictionarySettingsView: View {
    @EnvironmentObject var dictionary: DictionaryStore
    @State private var newPhrase: String = ""
    @State private var isMenuHovered: Bool = false

    private var budget: DictionaryDocument.PromptBudget {
        dictionary.budget
    }

    private var includedIDs: Set<UUID> {
        dictionary.includedEntryIDs
    }

    var body: some View {
        VStack(spacing: 0) {
            // Sharp inline add bar
            HStack(spacing: 8) {
                TextField("Use -> to replace a word, or => for a snippet", text: $newPhrase)
                    .textFieldStyle(.plain)
                    .font(WhispyFont.ui(12.5))
                    .foregroundStyle(WhispyPalette.ink)
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(WhispyPalette.surfaceMuted)
                    .overlay(
                        RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp)
                            .strokeBorder(WhispyPalette.lineStrong, lineWidth: WhispyMetric.hairline)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp))
                    .onSubmit(addPhrase)

                Button(action: addPhrase) {
                    HStack(spacing: 5) {
                        Text("Add")
                        KeycapView(label: "↵", fontSize: 9.5)
                    }
                }
                .buttonStyle(InstrumentButtonStyle(.secondary, compact: true))
                .disabled(newPhrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Menu {
                    Button("Open File") {
                        dictionary.ensureFileExistsForEditing()
                        NSWorkspace.shared.open(dictionary.fileURL)
                    }
                    Button("Reveal in Finder") {
                        dictionary.ensureFileExistsForEditing()
                        NSWorkspace.shared.activateFileViewerSelecting([dictionary.fileURL])
                    }
                    Divider()
                    Button("Reload") {
                        dictionary.reload()
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(isMenuHovered ? WhispyPalette.ink : WhispyPalette.inkMuted)
                        .frame(width: 28, height: 28)
                        .background(isMenuHovered ? WhispyPalette.surfaceMuted : Color.clear)
                        .clipShape(RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp))
                }
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .onHover { isMenuHovered = $0 }
                .help("Dictionary options")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !dictionary.entries.isEmpty {
                        HStack {
                            Text("YOUR WORDS · \(dictionary.entries.count)")
                                .silkscreen(size: 10, weight: .semibold)
                                .monospacedDigit()
                                .foregroundStyle(WhispyPalette.inkMuted)
                            Spacer()
                            Text("CLICK ★ TO PRIORITIZE")
                                .silkscreen(size: 9.5, weight: .regular)
                                .foregroundStyle(WhispyPalette.inkMuted.opacity(0.75))
                        }

                        ChipFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                            ForEach(dictionary.entries) { entry in
                                wordChip(entry: entry, inBudget: includedIDs.contains(entry.id))
                            }
                        }
                    }

                    // Dashed "Teach Whispy your words." card with the Breath curve
                    HStack(spacing: 18) {
                        BreathGlyphView(
                            strokeColor: WhispyPalette.ink,
                            dotColor: WhispyPalette.accent,
                            lineWidth: 1.5,
                            dotDiameter: 4
                        )
                        .frame(width: 60, height: 26)

                        VStack(alignment: .leading, spacing: 5) {
                            Text("Teach Whispy your words.")
                                .font(WhispyFont.transcript(18, weight: .regular))
                                .foregroundStyle(WhispyPalette.ink)

                            Text("Names, acronyms and technical terms get a boost during recognition. Use -> to replace a word, or => for a snippet. Star key terms to keep them prioritized.")
                                .font(WhispyFont.ui(11.5))
                                .foregroundStyle(WhispyPalette.inkMuted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(
                        RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp)
                            .strokeBorder(
                                WhispyPalette.line,
                                style: StrokeStyle(lineWidth: 1, dash: [4, 4])
                            )
                    )
                    .padding(.top, dictionary.entries.isEmpty ? 32 : 4)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 18)
            }

            if let error = dictionary.lastError {
                WhispyDivider()
                HStack(spacing: 6) {
                    SignalLED(state: .caution, size: 6)
                    Text(error)
                        .font(WhispyFont.ui(11))
                        .foregroundStyle(WhispyPalette.caution)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
            } else if budget.isOverBudget {
                WhispyDivider()
                HStack(spacing: 6) {
                    SignalLED(state: .caution, size: 6)
                    Text("Some unstarred words exceed the recognition limit. Star important words to prioritize them.")
                        .font(WhispyFont.ui(11))
                        .foregroundStyle(WhispyPalette.caution)
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
            }

            WhispyDivider()

            HStack {
                Text("STORED ON THIS MAC · NEVER UPLOADED")
                    .silkscreen(size: 9.5, weight: .regular)
                    .foregroundStyle(WhispyPalette.inkMuted)

                Spacer()

                Button {
                    dictionary.ensureFileExistsForEditing()
                    NSWorkspace.shared.open(dictionary.fileURL)
                } label: {
                    Text("Open file…")
                        .font(WhispyFont.ui(11.5, weight: .medium))
                        .foregroundStyle(WhispyPalette.ink)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .background(WhispyPalette.surface)
        .onAppear {
            dictionary.reload()
        }
    }

    private func wordChip(entry: DictionaryEntry, inBudget: Bool) -> some View {
        HStack(spacing: 6) {
            Button {
                dictionary.toggleStar(id: entry.id)
            } label: {
                Image(systemName: entry.isStarred ? "star.fill" : "star")
                    .font(.system(size: 9.5))
                    .foregroundStyle(entry.isStarred ? WhispyPalette.accent : WhispyPalette.inkMuted.opacity(0.5))
            }
            .buttonStyle(.plain)
            .help(entry.isStarred ? "Remove priority" : "Prioritize this word")

            if let trigger = entry.trigger, let target = entry.target {
                HStack(spacing: 4) {
                    Text(trigger)
                        .foregroundStyle(WhispyPalette.inkMuted)
                    Text("→")
                        .foregroundStyle(entry.kind == .snippet ? WhispyPalette.accent : WhispyPalette.inkMuted)
                    Text(target)
                        .foregroundStyle(inBudget ? WhispyPalette.ink : WhispyPalette.inkMuted)
                }
                .font(WhispyFont.mono(11.5, weight: .regular))
            } else {
                Text(entry.phrase)
                    .font(WhispyFont.mono(11.5, weight: .regular))
                    .foregroundStyle(inBudget ? WhispyPalette.ink : WhispyPalette.inkMuted)
            }

            Button {
                dictionary.removeEntry(id: entry.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(WhispyPalette.inkMuted)
            }
            .buttonStyle(.plain)
            .help("Remove word")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(WhispyPalette.surfaceMuted)
        .overlay(
            RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp)
                .strokeBorder(
                    entry.isStarred ? WhispyPalette.lineStrong : WhispyPalette.line,
                    lineWidth: 1
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp))
    }

    private func addPhrase() {
        if dictionary.addPhrase(newPhrase, starred: false) {
            newPhrase = ""
        }
    }
}

// MARK: - About Tab (Polymath × Whispy)

struct AboutView: View {
    @State private var showAcknowledgements: Bool = false

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
    }

    var body: some View {
        VStack(spacing: 0) {
            WhispyAppIconMark(size: 64)
                .padding(.top, 42)
                .padding(.bottom, 16)

            WhispyWordmark(size: 28)

            Text("A Polymath product")
                .font(WhispyFont.ui(12.5))
                .foregroundStyle(WhispyPalette.inkMuted)
                .padding(.top, 4)

            Text("VERSION \(appVersion) · WHISPER.CPP · TINYASR · LLAMA.CPP · ZIG 0.16")
                .silkscreen(size: 9.5, weight: .regular)
                .foregroundStyle(WhispyPalette.inkMuted.opacity(0.75))
                .padding(.top, 10)

            PolymathLogoView(width: 118, color: WhispyPalette.ink)
                .padding(.top, 26)
                .padding(.bottom, 24)

            Text("Made in Ås, Norway. Everything Whispy hears\nstays on this Mac.")
                .font(WhispyFont.transcript(13.5))
                .lineSpacing(3)
                .foregroundStyle(WhispyPalette.inkMuted)
                .multilineTextAlignment(.center)

            HStack(spacing: 10) {
                Button("Acknowledgements") {
                    showAcknowledgements = true
                }
                .buttonStyle(InstrumentButtonStyle(.secondary, compact: true))

                Button {
                    if let url = URL(string: "https://polymath.as") {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    Text("polymath.as ↗")
                }
                .buttonStyle(InstrumentButtonStyle(.secondary, compact: true))
            }
            .padding(.top, 22)

            Spacer(minLength: 16)

            Text("© 2026 POLYMATH AS")
                .silkscreen(size: 9.5, weight: .regular)
                .foregroundStyle(WhispyPalette.inkMuted.opacity(0.65))
                .padding(.bottom, 18)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WhispyPalette.surface)
        .sheet(isPresented: $showAcknowledgements) {
            acknowledgementsSheet
        }
    }

    private var acknowledgementsSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("ACKNOWLEDGEMENTS")
                    .silkscreen(size: 11, weight: .semibold)
                    .foregroundStyle(WhispyPalette.ink)
                Spacer()
                Button("Done") {
                    showAcknowledgements = false
                }
                .buttonStyle(InstrumentButtonStyle(.secondary, compact: true))
            }

            WhispyDivider()

            VStack(alignment: .leading, spacing: 10) {
                acknowledgementRow(name: "whisper.cpp", detail: "Local speech recognition engine")
                acknowledgementRow(name: "TinyASR", detail: "Streaming transducer speech recognition")
                acknowledgementRow(name: "llama.cpp", detail: "On-device text cleanup inference")
                acknowledgementRow(name: "Silero VAD", detail: "Local voice activity detection")
            }

            Spacer()

            HStack {
                PolymathMakerMark()
                Spacer()
                Link("GitHub ↗", destination: URL(string: "https://github.com/polymath-as/bobrwhisper")!)
                    .font(WhispyFont.mono(10.5))
                    .foregroundStyle(WhispyPalette.ink)
            }
        }
        .padding(20)
        .frame(width: 380, height: 260)
        .background(WhispyPalette.surface)
    }

    private func acknowledgementRow(name: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name)
                .font(WhispyFont.mono(12, weight: .medium))
                .foregroundStyle(WhispyPalette.ink)
            Text(detail)
                .font(WhispyFont.ui(11.5))
                .foregroundStyle(WhispyPalette.inkMuted)
        }
    }
}

#Preview {
    SettingsView()
        .environmentObject(AppState())
        .environmentObject(PermissionsCoordinator())
        .environmentObject(DictionaryStore())
        .environmentObject(LaunchAtLoginController(observeActivation: false))
}
