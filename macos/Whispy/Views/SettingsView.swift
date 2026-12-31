import AppKit
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var permissions: PermissionsCoordinator
    @EnvironmentObject var dictionary: DictionaryStore
    @EnvironmentObject var launchAtLogin: LaunchAtLoginController

    var body: some View {
        TabView {
            GeneralSettingsView()
                .tabItem {
                    Label("General", systemImage: "gear")
                }
                .environmentObject(appState)
                .environmentObject(permissions)
                .environmentObject(launchAtLogin)

            ModelsSettingsView()
                .tabItem {
                    Label("Models", systemImage: "cpu")
                }
                .environmentObject(appState)

            DictionarySettingsView()
                .tabItem {
                    Label("Dictionary", systemImage: "character.book.closed")
                }
                .environmentObject(dictionary)

            AboutView()
                .tabItem {
                    Label("About", systemImage: "info.circle")
                }
        }
        .frame(width: 600, height: 640)
    }
}

/// Inline permission row used in the General settings tab. Mirrors the pill
/// styling of `MainWindowView.statusPill` so settings feels visually
/// consistent with the dashboard.
struct PermissionStatusRow: View {
    let title: String
    let subtitle: String
    let state: PermissionState
    let mandatory: Bool
    let onAction: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                    statusPill
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if state != .granted {
                Button(actionLabel, action: onAction)
                    .buttonStyle(.bordered)
            }
        }
        .padding(.vertical, 2)
    }

    private var statusPill: some View {
        let (label, color): (String, Color) = {
            switch state {
            case .granted: return ("Granted", .green)
            case .denied: return (mandatory ? "Required" : "Not granted", mandatory ? .orange : .yellow)
            case .notDetermined: return ("Not requested", .yellow)
            }
        }()

        return Text(label)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.14))
            .overlay(Capsule().stroke(color.opacity(0.35), lineWidth: 0.5))
            .clipShape(Capsule())
    }

    private var actionLabel: String {
        switch state {
        case .granted: return "Granted"
        case .notDetermined: return "Grant"
        case .denied: return "Open Settings"
        }
    }
}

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

    var body: some View {
        Form {
            Section("Permissions") {
                PermissionStatusRow(
                    title: "Microphone",
                    subtitle: "Required for recording.",
                    state: permissions.microphone,
                    mandatory: true,
                    onAction: {
                        switch permissions.microphone {
                        case .notDetermined: permissions.requestMicrophone { _ in }
                        case .denied: permissions.openMicrophoneSettings()
                        case .granted: break
                        }
                    }
                )

                PermissionStatusRow(
                    title: "Accessibility",
                    subtitle: "Required for auto-paste only.",
                    state: permissions.accessibility,
                    mandatory: false,
                    onAction: { permissions.openAccessibilitySettings() }
                )

                Button("Re-run Onboarding...") {
                    (NSApp.delegate as? AppDelegate)?.relaunchOnboarding()
                }
            }

            Section("App Microphone") {
                Picker("Record from", selection: $appState.selectedInputDeviceID) {
                    Text("Follow system default").tag("")
                    ForEach(appState.inputDevices) { device in
                        Text(device.name).tag(device.id)
                    }
                }
                .disabled(appState.isRecording)
                Text("Whispy records from this microphone without changing the system input device. The selection applies to the next recording.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Startup") {
                HStack {
                    Toggle("Launch at login", isOn: launchAtLoginBinding)
                    Spacer()
                    if launchAtLogin.status == .requiresApproval {
                        Button("Open Login Items") {
                            launchAtLogin.openLoginItemsSettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                if launchAtLogin.status == .requiresApproval {
                    Text("macOS requires your approval in System Settings → General → Login Items.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if launchAtLogin.status == .notFound {
                    Text("Launch at login is available when Whispy is installed in Applications.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Dictation & Formatting") {
                Picker("Mode", selection: $appState.dictationMode) {
                    ForEach(DictationMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                Text(appState.dictationMode.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if appState.dictationMode == .general {
                    Picker("Tone", selection: $appState.tone) {
                        ForEach(Tone.allCases) { tone in
                            Text(tone.rawValue).tag(tone)
                        }
                    }
                }

                Toggle(
                    "Use local AI writing cleanup",
                    isOn: Binding(
                        get: { appState.hasInstalledCleanupModel && appState.useLLMFormatting },
                        set: { appState.useLLMFormatting = $0 }
                    )
                )
                .disabled(!appState.hasInstalledCleanupModel || appState.dictationMode == .literal)

                if !appState.hasInstalledCleanupModel {
                    Text("Download a cleanup model in the Models tab to enable on-device AI formatting.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if appState.dictationMode == .literal {
                    Text("AI cleanup is bypassed in Literal mode.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let active = appState.activeCleanupModel, appState.useLLMFormatting {
                    Text("Active cleanup model: \(active.displayName) (\(active.sizeLabel))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Toggle("Whisper / Quiet speech mode", isOn: $appState.whisperMode)
                Text("Relaxes voice-activity thresholds for soft or whispered dictation.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Auto-paste after transcription", isOn: $autoPaste)
                    .disabled(!permissions.accessibilityGranted)
                if !permissions.accessibilityGranted {
                    Text("Auto-paste needs Accessibility permission.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Hotkey") {
                Picker("Activation combo", selection: $hotkeyCombo) {
                    Text("Option (⌥) + Space").tag("option+space")
                    Text("Fn + Option (⌥)").tag("fn+option")
                    Text("Fn + Option (⌥) + Cmd (⌘)").tag("fn+option+cmd")
                    Text("Fn + Cmd (⌘)").tag("fn+cmd")
                    Text("Option (⌥) + Cmd (⌘)").tag("option+cmd")
                    Text("Control (⌃) + Option (⌥)").tag("control+option")
                }
                Text("Hold the keys to record, release to transcribe")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear {
            appState.refreshInputDevices()
            appState.refreshCleanupModelInstallations()
            launchAtLogin.refresh()
        }
    }
}

struct ModelsSettingsView: View {
    @EnvironmentObject var appState: AppState
    @AppStorage("defaultModel") private var defaultModelKey: String = ""
    @State private var groupSelections: [String: String] = [:]
    @State private var showLegacyCleanupModels: Bool = false

    private var defaultModelID: String {
        resolveLegacyStoredModelID(defaultModelKey)
    }

    private var nonWhisperModels: [SpeechModelDescriptor] {
        appState.availableModels.filter { !$0.isWhisperFamily }
    }

    private var whisperModels: [SpeechModelDescriptor] {
        appState.availableModels.filter(\.isWhisperFamily)
    }

    private var installedLegacyCleanupModels: [CleanupModelDescriptor] {
        CleanupModelDescriptor.legacyCatalog.filter { appState.cleanupModelExists($0) }
    }

    private func modelStatus(_ model: SpeechModelDescriptor) -> String {
        if appState.modelExists(model) {
            if defaultModelID == model.id {
                return "Downloaded (Default)"
            }
            return "Downloaded"
        } else {
            return "Not downloaded"
        }
    }

    var body: some View {
        Form {
            if !nonWhisperModels.isEmpty {
                Section("Streaming Speech Models") {
                    ForEach(nonWhisperModels) { model in
                        standaloneSpeechModelRow(model)
                    }
                }
            }

            Section("Whisper Speech Models") {
                ForEach(modelGroups) { group in
                    modelRow(group: group)
                }

                if appState.isDownloading {
                    HStack {
                        ProgressView(value: appState.downloadProgress)
                            .progressViewStyle(.linear)

                        Button("Cancel") {
                            appState.cancelDownload()
                        }
                        .buttonStyle(.borderless)
                    }
                }

                Text("Larger models are more accurate but slower. The last loaded model becomes the default and auto-loads on startup.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("Writing Cleanup (On-Device LLM)") {
                ForEach(CleanupModelDescriptor.primaryCatalog) { model in
                    cleanupModelRow(model)
                }

                DisclosureGroup(
                    "Legacy Compatible Models (\(installedLegacyCleanupModels.count) installed)",
                    isExpanded: $showLegacyCleanupModels
                ) {
                    ForEach(CleanupModelDescriptor.legacyCatalog) { model in
                        cleanupModelRow(model)
                    }
                }

                if appState.isDownloadingCleanupModel {
                    HStack {
                        ProgressView(value: appState.cleanupModelDownloadProgress)
                            .progressViewStyle(.linear)

                        Button("Cancel") {
                            appState.cancelCleanupModelDownload()
                        }
                        .buttonStyle(.borderless)
                    }
                }

                Text("Optional and entirely on-device. When installed, Whispy automatically enables AI cleanup for punctuation, self-corrections, and Prompting/Code polish.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("Model Location") {
                Text(appState.modelsDirectory.path)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)

                Button("Open in Finder") {
                    NSWorkspace.shared.open(appState.modelsDirectory)
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear {
            appState.refreshCleanupModelInstallations()
        }
    }

    // MARK: - Non-Whisper runtime row (e.g. TinyASR)

    @ViewBuilder
    private func standaloneSpeechModelRow(_ model: SpeechModelDescriptor) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(model.displayName)
                        .font(.system(size: 13, weight: .semibold))
                    modelBadge(model.runtimeBadge, color: .accentColor)
                    if model.supportsStreaming {
                        modelBadge("Streaming", color: .green)
                    }
                    if let ram = model.ramBadge {
                        modelBadge(ram, color: .secondary)
                    }
                }

                Text("\(model.formattedSize) • \(modelStatus(model))")
                    .font(.caption)
                    .foregroundColor(appState.modelExists(model) ? .green : .secondary)
            }

            Spacer()

            speechActionButton(for: model)
        }
        .padding(.vertical, 2)
    }

    // MARK: - Grouped Whisper row rendering

    private var modelGroups: [ModelSizeGroup] {
        var keyed: [String: [SpeechModelDescriptor]] = [:]
        var order: [String] = []
        for model in whisperModels {
            let key = groupKey(for: model)
            if keyed[key] == nil { order.append(key) }
            keyed[key, default: []].append(model)
        }
        return order.compactMap { key in
            guard var variants = keyed[key], !variants.isEmpty else { return nil }
            variants.sort { lhs, rhs in
                !lhs.isEnglishOnly && rhs.isEnglishOnly
            }
            let baseName = variants[0].displayName
                .replacingOccurrences(of: " English", with: "")
            return ModelSizeGroup(id: key, baseDisplayName: baseName, variants: variants)
        }
    }

    private func groupKey(for model: SpeechModelDescriptor) -> String {
        model.isEnglishOnly ? String(model.id.dropLast(3)) : model.id
    }

    private func currentVariant(for group: ModelSizeGroup) -> SpeechModelDescriptor {
        if let chosen = groupSelections[group.id],
           let v = group.variants.first(where: { $0.id == chosen }) {
            return v
        }
        if let v = group.variants.first(where: { $0.id == appState.selectedModelID }) {
            return v
        }
        if let v = group.variants.first(where: { $0.id == defaultModelID }) {
            return v
        }
        return group.variants[0]
    }

    private func variantBinding(for group: ModelSizeGroup) -> Binding<String> {
        Binding(
            get: { currentVariant(for: group).id },
            set: { groupSelections[group.id] = $0 }
        )
    }

    @ViewBuilder
    private func modelRow(group: ModelSizeGroup) -> some View {
        let current = currentVariant(for: group)

        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(group.baseDisplayName)
                    if let ram = current.ramBadge {
                        modelBadge(ram, color: .secondary)
                    }
                }
                Text(modelStatus(current))
                    .font(.caption)
                    .foregroundColor(appState.modelExists(current) ? .green : .secondary)
            }

            Spacer()

            if group.variants.count > 1 {
                Picker("", selection: variantBinding(for: group)) {
                    ForEach(group.variants) { variant in
                        Text(variant.isEnglishOnly ? "English" : "Multilingual")
                            .tag(variant.id)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 120)
            }

            speechActionButton(for: current)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func speechActionButton(for model: SpeechModelDescriptor) -> some View {
        if appState.modelExists(model) {
            if appState.selectedModelID == model.id && appState.isModelLoaded {
                Button("Loaded") {}
                    .disabled(true)
                    .buttonStyle(.borderedProminent)
            } else {
                Button("Load") {
                    appState.selectedModelID = model.id
                    appState.loadModel()
                }
                .buttonStyle(.bordered)
            }
        } else {
            Button("Download") {
                appState.selectedModelID = model.id
                appState.downloadModel(model)
            }
            .disabled(appState.isDownloading || model.downloadURL == nil)
            .buttonStyle(.bordered)
        }
    }

    @ViewBuilder
    private func cleanupModelRow(_ model: CleanupModelDescriptor) -> some View {
        let installed = appState.cleanupModelExists(model)
        let selected = installed && appState.activeCleanupModel?.id == model.id

        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(model.displayName)
                    if model.isRecommended {
                        modelBadge("Recommended", color: .accentColor)
                    }
                }
                Text("\(model.detail) • \(model.sizeLabel)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                if installed {
                    Text(selected ? "Downloaded (Active)" : "Downloaded")
                        .font(.caption)
                        .foregroundColor(.green)
                }
            }

            Spacer()

            if selected {
                Button("Active") {}
                    .disabled(true)
                    .buttonStyle(.borderedProminent)
            } else if installed {
                Button("Use") {
                    appState.selectCleanupModel(model)
                }
                .disabled(appState.isRecording)
                .buttonStyle(.bordered)
            } else {
                Button("Download") {
                    appState.downloadCleanupModel(model)
                }
                .disabled(appState.isDownloadingCleanupModel)
                .buttonStyle(.bordered)
            }

            if installed {
                Button {
                    appState.deleteCleanupModel(model)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .disabled(appState.isRecording)
                .help("Delete local GGUF file")
            }
        }
        .padding(.vertical, 2)
    }

    private func modelBadge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.12))
            .clipShape(Capsule())
    }
}

struct DictionarySettingsView: View {
    @EnvironmentObject var dictionary: DictionaryStore
    @State private var newPhrase: String = ""
    @State private var newPhraseStarred: Bool = false
    @State private var searchText: String = ""

    private var filteredEntries: [DictionaryEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return dictionary.entries }
        return dictionary.entries.filter {
            $0.phrase.localizedCaseInsensitiveContains(query)
        }
    }

    private var budget: DictionaryDocument.PromptBudget {
        dictionary.budget
    }

    private var includedIDs: Set<UUID> {
        dictionary.includedEntryIDs
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    TextField("Add proper noun, product name, or technical term…", text: $newPhrase)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(addPhrase)

                    Toggle(isOn: $newPhraseStarred) {
                        Image(systemName: newPhraseStarred ? "star.fill" : "star")
                            .foregroundStyle(newPhraseStarred ? .yellow : .secondary)
                    }
                    .toggleStyle(.button)
                    .help("Starred phrases are placed first in the decoder prompt")

                    Button("Add", action: addPhrase)
                        .buttonStyle(.borderedProminent)
                        .disabled(newPhrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                budgetBar

                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                        TextField("Filter vocabulary", text: $searchText)
                            .textFieldStyle(.plain)
                        if !searchText.isEmpty {
                            Button {
                                searchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color(nsColor: .controlBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                    Text("\(filteredEntries.count) of \(dictionary.entries.count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(16)

            Divider()

            if filteredEntries.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "character.book.closed")
                        .font(.system(size: 24))
                        .foregroundStyle(.secondary)
                    Text(dictionary.entries.isEmpty ? "No custom vocabulary yet" : "No matching terms")
                        .font(.headline)
                    Text("Add names, acronyms, and project identifiers. Starred items are prioritized within the 768-byte decoder prompt.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(filteredEntries) { entry in
                        let inBudget = includedIDs.contains(entry.id)
                        HStack(spacing: 10) {
                            Button {
                                dictionary.toggleStar(id: entry.id)
                            } label: {
                                Image(systemName: entry.isStarred ? "star.fill" : "star")
                                    .foregroundStyle(entry.isStarred ? .yellow : .secondary)
                            }
                            .buttonStyle(.plain)
                            .help(entry.isStarred ? "Remove priority star" : "Prioritize first in prompt")

                            Text(entry.phrase)
                                .font(.system(size: 13))
                                .foregroundStyle(inBudget ? .primary : .secondary)

                            Spacer()

                            if !inBudget {
                                Text("Over budget")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.orange)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.orange.opacity(0.14))
                                    .clipShape(Capsule())
                            }

                            Button {
                                dictionary.removeEntry(id: entry.id)
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Remove phrase")
                        }
                        .padding(.vertical, 2)
                    }
                }
                .listStyle(.inset)
            }

            Divider()

            HStack(spacing: 10) {
                if let error = dictionary.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                } else {
                    Text(dictionary.fileURL.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer()

                Button("Reload") {
                    dictionary.reload()
                }
                .controlSize(.small)

                Button("Open File") {
                    dictionary.ensureFileExistsForEditing()
                    NSWorkspace.shared.open(dictionary.fileURL)
                }
                .controlSize(.small)

                Button("Reveal") {
                    dictionary.ensureFileExistsForEditing()
                    NSWorkspace.shared.activateFileViewerSelecting([dictionary.fileURL])
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .onAppear {
            dictionary.reload()
        }
    }

    private var budgetBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Decoder prompt budget")
                    .font(.caption.weight(.medium))
                Spacer()
                Text("\(budget.usedBytes) / \(budget.maxBytes) bytes (\(budget.includedCount)/\(budget.totalCount) active)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(budgetColor)
            }

            ProgressView(value: budget.fraction)
                .tint(budgetColor)

            if budget.isOverBudget {
                Text("\(budget.truncatedCount) unstarred term(s) exceed the 768-byte decoder limit. Star critical terms to keep them active.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var budgetColor: Color {
        if budget.isOverBudget { return .orange }
        if budget.isNearLimit { return .yellow }
        return .accentColor
    }

    private func addPhrase() {
        if dictionary.addPhrase(newPhrase, starred: newPhraseStarred) {
            newPhrase = ""
        }
    }
}

private struct ModelSizeGroup: Identifiable {
    let id: String
    let baseDisplayName: String
    let variants: [SpeechModelDescriptor]
}

extension SpeechModelDescriptor {
    /// True for models trained on English audio only (`.en` suffix in the id).
    /// These can transcribe but cannot do language detection or translation.
    var isEnglishOnly: Bool { id.hasSuffix(".en") }
}

struct AboutView: View {
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "waveform.circle.fill")
                .font(.system(size: 64))
                .foregroundColor(.accentColor)

            Text("Whispy")
                .font(.title)
                .fontWeight(.bold)

            Text("v0.1.0")
                .foregroundColor(.secondary)

            Text("100% local, privacy-first voice-to-text")
                .font(.caption)
                .foregroundColor(.secondary)

            Divider()
                .padding(.horizontal, 40)

            VStack(alignment: .leading, spacing: 4) {
                FeatureRow(icon: "lock.shield", text: "No cloud, no subscriptions")
                FeatureRow(icon: "cpu", text: "Powered by Whisper.cpp & TinyASR")
                FeatureRow(icon: "sparkles", text: "AI formatting via llama.cpp")
                FeatureRow(icon: "globe", text: "100+ languages")
            }

            Spacer()

            Link("GitHub", destination: URL(string: "https://github.com/polymath-as/bobrwhisper")!)
                .font(.caption)
        }
        .padding()
    }
}

struct FeatureRow: View {
    let icon: String
    let text: String

    var body: some View {
        HStack {
            Image(systemName: icon)
                .frame(width: 20)
                .foregroundColor(.accentColor)
            Text(text)
                .font(.caption)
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
