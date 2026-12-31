import SwiftUI

struct MainWindowView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var permissions: PermissionsCoordinator
    @Environment(\.openSettings) private var openSettings

    @State private var searchText: String = ""
    @State private var hoveredEntryID: UUID?
    @State private var copiedEntryID: UUID?

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    private static let dayHeaderFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()

    private var filteredEntries: [TranscriptLogEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return appState.transcriptLog }
        return appState.transcriptLog.filter {
            $0.text.localizedCaseInsensitiveContains(query)
        }
    }

    private var groupedEntries: [DateSection] {
        let calendar = Calendar.current
        var sections: [DateSection] = []
        var indexByDay: [Date: Int] = [:]

        for entry in filteredEntries {
            let day = calendar.startOfDay(for: entry.createdAt)
            if let existing = indexByDay[day] {
                sections[existing].entries.append(entry)
            } else {
                indexByDay[day] = sections.count
                sections.append(DateSection(day: day, title: sectionTitle(for: day, calendar: calendar), entries: [entry]))
            }
        }
        return sections
    }

    var body: some View {
        Group {
            if permissions.isOnboardingActive {
                OnboardingView()
            } else {
                dashboardBody
            }
        }
        .navigationTitle("Whispy")
        .frame(minWidth: 940, minHeight: 620)
        .toolbar {
            if !permissions.isOnboardingActive {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button(appState.isRecording ? "Stop Recording" : "Start Recording") {
                        if appState.isRecording {
                            appState.stopRecording()
                        } else {
                            appState.startRecording()
                        }
                    }

                    Button("Copy Latest") {
                        appState.copyToClipboard()
                    }
                    .disabled(appState.transcriptLog.isEmpty)

                    Button("Clear Log") {
                        appState.clearTranscriptLog()
                    }
                    .disabled(appState.transcriptLog.isEmpty)

                    Button("Settings") {
                        openSettings()
                    }
                }
            }
        }
        .onAppear {
            if permissions.shouldAutoShowOnLaunch {
                permissions.beginOnboarding()
            }
        }
    }

    private var dashboardBody: some View {
        VStack(spacing: 0) {
            dashboardHeader

            Divider()

            tableHeader

            Divider()

            if appState.transcriptLog.isEmpty {
                emptyState
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredEntries.isEmpty {
                noSearchResultsState
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                        ForEach(groupedEntries) { section in
                            Section {
                                ForEach(Array(section.entries.enumerated()), id: \.element.id) { index, entry in
                                    tableRow(entry: entry, index: index)
                                    Divider()
                                }
                            } header: {
                                sectionHeader(section)
                            }
                        }
                    }
                }
                .background(Color(nsColor: .textBackgroundColor))
            }
        }
    }

    private var dashboardHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            statusPill
            modeMenuPill
            if appState.isLLMFormattingEffective, let cleanup = appState.activeCleanupModel {
                metricPill(title: "Cleanup AI", value: cleanup.displayName)
            }
            metricPill(title: "Entries", value: "\(filteredEntries.count)")
            metricPill(title: "Words", value: "\(totalWordCount)")
            metricPill(title: "Chars", value: "\(totalCharCount)")

            Spacer()

            searchField
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)

            TextField("Search history…", text: $searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 12))

            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(width: 220)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var modeMenuPill: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Mode")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Menu {
                ForEach(DictationMode.allCases) { mode in
                    Button {
                        appState.dictationMode = mode
                    } label: {
                        HStack {
                            Label(mode.displayName, systemImage: mode.icon)
                            if appState.dictationMode == mode {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: appState.dictationMode.icon)
                        .font(.system(size: 11))
                    Text(appState.dictationMode.shortBadge)
                        .font(.system(size: 13, weight: .semibold))
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var statusPill: some View {
        HStack(spacing: 8) {
            Image(systemName: appState.statusIcon)
            Text(appState.statusText)
        }
        .font(.system(size: 12, weight: .semibold))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(statusColor.opacity(0.14))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(statusColor.opacity(0.35), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func metricPill(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var tableHeader: some View {
        HStack(spacing: 12) {
            Text("Time")
                .frame(width: 84, alignment: .leading)

            Text("Stats")
                .frame(width: 92, alignment: .leading)

            Text("Transcript")
                .frame(maxWidth: .infinity, alignment: .leading)

            Text("")
                .frame(width: 68)
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func sectionHeader(_ section: DateSection) -> some View {
        HStack {
            Text(section.title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            Spacer()
            Text("\(section.entries.count) \(section.entries.count == 1 ? "entry" : "entries")")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.95))
    }

    private func tableRow(entry: TranscriptLogEntry, index: Int) -> some View {
        let isHovered = hoveredEntryID == entry.id
        let isCopied = copiedEntryID == entry.id

        return HStack(alignment: .top, spacing: 12) {
            Text(Self.timeFormatter.string(from: entry.createdAt))
                .font(.system(size: 12, weight: .regular, design: .monospaced))
                .frame(width: 84, alignment: .leading)

            Text("\(wordCount(entry.text))w · \(entry.text.count)c")
                .font(.system(size: 11, weight: .regular, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 92, alignment: .leading)

            Text(entry.text)
                .font(.system(size: 13))
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)

            Group {
                if isHovered || isCopied {
                    Button {
                        appState.copyTranscript(entry.text)
                        copiedEntryID = entry.id
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            if copiedEntryID == entry.id {
                                copiedEntryID = nil
                            }
                        }
                    } label: {
                        Label(isCopied ? "Copied" : "Copy", systemImage: isCopied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .frame(width: 68, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(index.isMultiple(of: 2) ? Color.clear : Color(nsColor: .underPageBackgroundColor).opacity(0.35))
        .contentShape(Rectangle())
        .onHover { hovering in
            hoveredEntryID = hovering ? entry.id : (hoveredEntryID == entry.id ? nil : hoveredEntryID)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "list.bullet.rectangle")
                .font(.system(size: 26))
                .foregroundStyle(.secondary)

            Text("No log entries yet")
                .font(.headline)

            Text("Start and stop recording to build a timestamped transcription log.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var noSearchResultsState: some View {
        VStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 26))
                .foregroundStyle(.secondary)

            Text("No matching transcripts")
                .font(.headline)

            Text("Try a different search query or clear the filter.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Button("Clear Search") {
                searchText = ""
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    private var totalWordCount: Int {
        filteredEntries.reduce(0) { partial, entry in
            partial + wordCount(entry.text)
        }
    }

    private var totalCharCount: Int {
        filteredEntries.reduce(0) { partial, entry in
            partial + entry.text.count
        }
    }

    private func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
    }

    private func sectionTitle(for day: Date, calendar: Calendar) -> String {
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        return Self.dayHeaderFormatter.string(from: day)
    }

    private var statusColor: Color {
        switch appState.status {
        case .idle: return .gray
        case .recording: return .red
        case .transcribing, .formatting: return .blue
        case .ready: return .green
        case .error: return .orange
        }
    }
}

private struct DateSection: Identifiable {
    let day: Date
    let title: String
    var entries: [TranscriptLogEntry]

    var id: Date { day }
}

#Preview {
    MainWindowView()
        .environmentObject(AppState())
        .environmentObject(PermissionsCoordinator())
}
