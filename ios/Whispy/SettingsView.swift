import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    private var mobileFastModels: [SpeechModelDescriptor] {
        appState.availableModels.filter { $0.runtime == .tinyasr }
    }

    private var englishWhisperModels: [SpeechModelDescriptor] {
        appState.availableModels.filter { $0.runtime != .tinyasr && $0.isEnglishOnly }
    }

    private var multilingualWhisperModels: [SpeechModelDescriptor] {
        appState.availableModels.filter { $0.runtime != .tinyasr && !$0.isEnglishOnly }
    }

    var body: some View {
        NavigationStack {
            List {
                if !mobileFastModels.isEmpty {
                    Section {
                        ForEach(mobileFastModels) { model in
                            ModelRow(model: model)
                                .environmentObject(appState)
                        }
                    } header: {
                        Text("Recommended for Mobile (Low RAM)")
                    } footer: {
                        Text("TinyASR runs streaming on-device with a compact memory footprint ideal for background keyboard dictation.")
                    }
                }

                if !englishWhisperModels.isEmpty {
                    Section {
                        ForEach(englishWhisperModels) { model in
                            ModelRow(model: model)
                                .environmentObject(appState)
                        }
                    } header: {
                        Text("English Speech Models")
                    } footer: {
                        Text("Compact English-only models offer faster transcription and lower memory use than multilingual models.")
                    }
                }

                Section {
                    ForEach(multilingualWhisperModels) { model in
                        ModelRow(model: model)
                            .environmentObject(appState)
                    }
                } header: {
                    Text("Multilingual Speech Models")
                } footer: {
                    Text("Larger models are more accurate but use more memory. Models are stored locally in the shared Whispy App Group container.")
                }

                transcriptionSection
                keyboardSection
                aboutSection
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }

    private var transcriptionSection: some View {
        Section {
            Picker("Tone", selection: $appState.tone) {
                ForEach(Tone.allCases) { tone in
                    Label(tone.rawValue, systemImage: tone.icon)
                        .tag(tone)
                }
            }

            Toggle("Remove Filler Words", isOn: $appState.removeFillerWords)
            Toggle("Auto-Punctuate", isOn: $appState.autoPunctuate)
            Toggle("Quiet / Whisper Speech", isOn: $appState.whisperMode)
        } header: {
            Text("Transcription")
        } footer: {
            Text("Quiet Speech lowers VAD sensitivity for soft or whispered dictation.")
        }
    }

    private var keyboardSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Label("Enable Whispy Keyboard", systemImage: "keyboard")
                    .font(.subheadline.weight(.semibold))
                Text("Go to Settings → General → Keyboard → Keyboards → Add New Keyboard → Whispy, then enable Allow Full Access so the keyboard can receive live local transcripts from Whispy.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)

            if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                Link(destination: settingsURL) {
                    Label("Open iOS Settings", systemImage: "gear")
                }
            }
        } header: {
            Text("Live Dictation Keyboard")
        }
    }

    private var aboutSection: some View {
        Section {
            HStack {
                Text("Version")
                Spacer()
                Text("0.1.0")
                    .foregroundColor(.secondary)
            }

            NavigationLink {
                AboutView()
            } label: {
                Text("About Whispy")
            }

            Link(destination: URL(string: "https://github.com/polymath-as/bobrwhisper")!) {
                HStack {
                    Text("GitHub")
                    Spacer()
                    Image(systemName: "arrow.up.right.square")
                        .foregroundColor(.secondary)
                }
            }
        } header: {
            Text("About")
        }
    }
}

struct ModelRow: View {
    let model: SpeechModelDescriptor
    @EnvironmentObject var appState: AppState

    private var isDownloaded: Bool {
        appState.modelExists(model)
    }

    private var isSelected: Bool {
        appState.selectedModelID == model.id && appState.isModelLoaded
    }

    private var isDownloading: Bool {
        appState.isDownloading && appState.selectedModelID == model.id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(model.displayName)
                            .font(.subheadline.weight(.semibold))

                        if isSelected {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.green)
                        }
                    }

                    Text(model.detailsText)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Spacer()

                modelButton
            }

            if isDownloading {
                ProgressView(value: appState.downloadProgress)
                    .progressViewStyle(.linear)

                HStack {
                    Text("\(Int(appState.downloadProgress * 100))%")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    Spacer()

                    Button("Cancel") {
                        appState.cancelDownload()
                    }
                    .font(.caption)
                }
            }
        }
        .padding(.vertical, 4)
        .swipeActions(edge: .trailing) {
            if isDownloaded {
                Button(role: .destructive) {
                    appState.deleteModel(model)
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
    }

    @ViewBuilder
    private var modelButton: some View {
        if isDownloading {
            ProgressView()
                .progressViewStyle(.circular)
        } else if !isDownloaded {
            Button("Download") {
                appState.selectedModelID = model.id
                appState.downloadModel(model)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(appState.isDownloading)
        } else if isSelected {
            Button("Unload") {
                appState.unloadModel()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        } else {
            Button("Load") {
                appState.selectedModelID = model.id
                appState.loadModel()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }
}

struct AboutView: View {
    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 12) {
                    Image(systemName: "waveform.circle.fill")
                        .font(.system(size: 80))
                        .foregroundColor(.accentColor)

                    Text("Whispy")
                        .font(.largeTitle)
                        .fontWeight(.bold)

                    Text("v0.1.0")
                        .foregroundColor(.secondary)
                }
                .padding(.top, 40)

                Text("100% local, privacy-first voice-to-text")
                    .font(.headline)
                    .multilineTextAlignment(.center)

                Divider()
                    .padding(.horizontal, 40)

                VStack(alignment: .leading, spacing: 16) {
                    FeatureRow(
                        icon: "lock.shield.fill",
                        title: "Private by Design",
                        description: "All processing happens on-device. Your voice never leaves your phone."
                    )
                    FeatureRow(
                        icon: "keyboard.fill",
                        title: "Live Dictation Keyboard",
                        description: "Streams transcripts directly into any app using Apple's public App Group and Darwin notification APIs."
                    )
                    FeatureRow(
                        icon: "cpu.fill",
                        title: "Compact On-Device ASR",
                        description: "Supports fast low-memory speech models tuned for mobile dictation."
                    )
                    FeatureRow(
                        icon: "bolt.fill",
                        title: "Metal Accelerated",
                        description: "Leverages Apple Silicon for fast, low-latency transcription."
                    )
                }
                .padding(.horizontal)

                Spacer(minLength: 40)
            }
        }
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct FeatureRow: View {
    let icon: String
    let title: String
    let description: String

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundColor(.accentColor)
                .frame(width: 32)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)

                Text(description)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
        }
    }
}

#Preview {
    SettingsView()
        .environmentObject(AppState())
}
