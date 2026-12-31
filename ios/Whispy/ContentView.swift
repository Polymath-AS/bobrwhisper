import SwiftUI

struct ContentView: View {
    @EnvironmentObject var appState: AppState
    @State private var showingSettings = false

    private static let logTimestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    if appState.launchedFromKeyboard && (appState.isRecording || appState.isWarmForKeyboard) {
                        keyboardDictationBanner
                    }

                    if let warning = appState.warningMessage {
                        warningBanner(warning)
                    }

                    statusSection

                    if appState.isRecording || !appState.lastTranscript.isEmpty {
                        liveTranscriptCard
                    }

                    if !appState.isModelLoaded {
                        modelPrompt
                    }

                    if !appState.transcriptLog.isEmpty {
                        transcriptSection
                    }

                    Spacer(minLength: 110)
                }
                .padding()
            }
            .safeAreaInset(edge: .bottom) {
                recordControlBar
            }
            .navigationTitle("Whispy")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if appState.isModelLoaded {
                        Label(appState.activeModelDisplayName, systemImage: "cpu")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showingSettings = true
                    } label: {
                        Image(systemName: "gear")
                    }
                    .accessibilityLabel("Settings")
                }
            }
            .sheet(isPresented: $showingSettings) {
                SettingsView()
                    .environmentObject(appState)
            }
        }
        .onAppear {
            appState.createApp()
        }
    }

    // MARK: - Keyboard Background Banner

    private var keyboardDictationBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: appState.isRecording ? "waveform.badge.mic" : "keyboard")
                .font(.title3)
                .foregroundStyle(.white)

            VStack(alignment: .leading, spacing: 2) {
                Text(appState.isRecording ? "Dictating — switch back to your app" : "Keyboard Audio Ready")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Text(
                    appState.isRecording
                        ? "Live text is streaming directly to Whispy Keyboard."
                        : "Switch back to any app to dictate without leaving it."
                )
                .font(.caption)
                .foregroundStyle(.white.opacity(0.88))
            }

            Spacer(minLength: 4)

            Button {
                appState.dismissKeyboardBanner()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.white.opacity(0.8))
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(appState.isRecording ? Color.red : Color.accentColor)
        )
    }

    private func warningBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                appState.dismissWarning()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(Color.orange.opacity(0.14))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Status & Live Preview

    private var statusSection: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color(appState.statusColor).opacity(0.14))
                    .frame(width: 112, height: 112)

                Circle()
                    .stroke(Color(appState.statusColor), lineWidth: 3)
                    .frame(width: 112, height: 112)

                if appState.isRecording {
                    HostAudioLevelBars(level: appState.audioLevel)
                } else {
                    Image(systemName: appState.statusIcon)
                        .font(.system(size: 44))
                        .foregroundColor(Color(appState.statusColor))
                }
            }

            Text(appState.statusText)
                .font(.headline)
                .foregroundColor(.secondary)

            HStack(spacing: 8) {
                Label(appState.tone.rawValue, systemImage: appState.tone.icon)
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color(.systemGray6))
                    .clipShape(Capsule())

                if appState.isWarmForKeyboard {
                    Label("Keyboard Ready", systemImage: "bolt.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.green.opacity(0.12))
                        .clipShape(Capsule())
                }
            }
        }
        .padding(.top, 12)
    }

    private var liveTranscriptCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(appState.isRecording ? "Live Transcript" : "Latest Transcript")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !appState.lastTranscript.isEmpty {
                    Button {
                        appState.copyToClipboard(appState.lastTranscript)
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                            .font(.caption)
                    }
                }
            }

            if appState.stableTranscript.isEmpty && appState.unstableTranscript.isEmpty {
                Text("Speak now — words appear here as you talk.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                (Text(appState.stableTranscript).foregroundColor(.primary)
                    + Text(appState.unstableTranscript).foregroundColor(.secondary))
                    .font(.body)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }
        .padding(14)
        .background(Color(.systemGray6))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - Activity Log

    private var transcriptSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Activity Log")
                    .font(.headline)

                Text("\(appState.transcriptLog.count)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Color(.systemGray5))
                    .clipShape(Capsule())

                Spacer()

                Button {
                    appState.clearTranscript()
                } label: {
                    Image(systemName: "trash")
                        .foregroundColor(.secondary)
                }
                .accessibilityLabel("Clear transcript log")
            }

            VStack(spacing: 0) {
                ForEach(appState.transcriptLog) { entry in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(Self.logTimestampFormatter.string(from: entry.createdAt))
                                .font(.caption2.monospacedDigit())
                                .foregroundColor(.secondary)
                            Spacer()
                            Button {
                                appState.copyToClipboard(entry.text)
                            } label: {
                                Image(systemName: "doc.on.doc")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Text(entry.text)
                            .font(.body)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)

                    if entry.id != appState.transcriptLog.last?.id {
                        Divider()
                    }
                }
            }
            .background(Color(.systemGray6))
            .cornerRadius(12)

            HStack(spacing: 12) {
                Button {
                    appState.copyToClipboard()
                } label: {
                    Label("Copy Latest", systemImage: "doc.on.doc")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                ShareLink(item: appState.latestTranscriptText) {
                    Label("Share", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private var modelPrompt: some View {
        VStack(spacing: 12) {
            Image(systemName: "cpu")
                .font(.system(size: 38))
                .foregroundColor(.secondary)

            Text("No Speech Model Loaded")
                .font(.headline)

            Text("Download a fast, low-memory on-device speech model to start dictating in Whispy or from the Whispy Keyboard.")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)

            Button("Choose Model in Settings") {
                showingSettings = true
            }
            .buttonStyle(.borderedProminent)
        }
        .padding()
        .frame(maxWidth: .infinity)
        .background(Color(.systemGray6))
        .cornerRadius(16)
    }

    // MARK: - Bottom Record Controls

    private var recordControlBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 24) {
                if appState.isRecording {
                    Button {
                        appState.cancelRecording()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.headline)
                            .foregroundStyle(.secondary)
                            .frame(width: 48, height: 48)
                            .background(Color(.systemGray5))
                            .clipShape(Circle())
                    }
                    .accessibilityLabel("Cancel recording")
                }

                Button {
                    if appState.isRecording {
                        appState.stopRecording()
                    } else {
                        appState.startRecording()
                    }
                } label: {
                    ZStack {
                        Circle()
                            .fill(appState.isRecording ? Color.red : Color.accentColor)
                            .frame(width: 78, height: 78)
                            .shadow(
                                color: (appState.isRecording ? Color.red : Color.accentColor).opacity(0.35),
                                radius: 10
                            )

                        if appState.isRecording {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color.white)
                                .frame(width: 26, height: 26)
                        } else {
                            Image(systemName: "mic.fill")
                                .font(.system(size: 30))
                                .foregroundColor(.white)
                        }
                    }
                }
                .disabled(!appState.isModelLoaded || appState.status == .transcribing)
                .opacity(appState.isModelLoaded ? 1 : 0.45)

                if appState.isRecording {
                    Color.clear.frame(width: 48, height: 48)
                }
            }

            Text(appState.isRecording ? "Tap to stop & finalize" : "Tap to dictate")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(.bottom, 18)
        .padding(.top, 10)
        .frame(maxWidth: .infinity)
        .background(
            LinearGradient(
                colors: [Color(.systemBackground).opacity(0), Color(.systemBackground)],
                startPoint: .top,
                endPoint: .center
            )
        )
    }
}

private struct HostAudioLevelBars: View {
    let level: Float
    private let scales: [CGFloat] = [0.45, 0.75, 1.0, 0.75, 0.45]

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<scales.count, id: \.self) { index in
                let normalized = CGFloat(min(max(level / 0.12, 0.08), 1.0))
                RoundedRectangle(cornerRadius: 2.5)
                    .fill(Color.red)
                    .frame(width: 5, height: max(8, normalized * 46 * scales[index]))
                    .animation(.easeOut(duration: 0.08), value: level)
            }
        }
        .frame(height: 48)
    }
}

#Preview {
    ContentView()
        .environmentObject(AppState())
}
