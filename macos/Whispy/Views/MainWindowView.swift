import AppKit
import SwiftUI

struct MainWindowView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var permissions: PermissionsCoordinator
    @Environment(\.openSettings) private var openSettings
    @AppStorage("hotkeyCombo") private var hotkeyCombo: String = "option+space"

    @State private var searchText: String = ""
    @State private var hoveredEntryID: UUID?
    @State private var copiedEntryID: UUID?
    @State private var showClearConfirmation: Bool = false
    @FocusState private var isSearchFocused: Bool

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    private static let dayHeaderFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE d MMM yyyy"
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
                sections.append(DateSection(
                    day: day,
                    title: sectionTitle(for: day, calendar: calendar),
                    entries: [entry]
                ))
            }
        }
        return sections
    }

    var body: some View {
        Group {
            if permissions.isOnboardingActive {
                OnboardingView()
            } else {
                logbookBody
            }
        }
        .background(WhispyPalette.surface)
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 780, minHeight: 500)
        .confirmationDialog(
            "Clear all transcripts?",
            isPresented: $showClearConfirmation,
            titleVisibility: .visible
        ) {
            Button("Clear Logbook", role: .destructive) {
                appState.clearTranscriptLog()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes all saved transcripts from this Mac.")
        }
        .onAppear {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--show-dashboard") {
                return
            }
            #endif
            if permissions.shouldAutoShowOnLaunch {
                permissions.beginOnboarding()
            }
        }
    }

    // MARK: - Logbook Layout

    private var logbookBody: some View {
        VStack(spacing: 0) {
            topChrome

            WhispyDivider()

            if let warning = appState.warningMessage {
                warningStrip(warning)
                WhispyDivider()
            }

            logbookContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            WhispyDivider()

            silkscreenFooter
        }
        .background(WhispyPalette.surface)
        .background(
            Group {
                Button("") {
                    isSearchFocused = true
                }
                .keyboardShortcut("f", modifiers: .command)

                Button("") {
                    if !appState.transcriptLog.isEmpty {
                        showClearConfirmation = true
                    }
                }
                .keyboardShortcut(.delete, modifiers: .command)
            }
            .opacity(0)
            .allowsHitTesting(false)
        )
    }

    // MARK: - Top Chrome with 2px Ink-Framed Transport Strip

    private var topChrome: some View {
        HStack(spacing: 16) {
            // Leading clearance for native macOS traffic lights under hiddenTitleBar
            HStack(spacing: 0) {
                Color.clear.frame(width: 82, height: 1)
                WhispyWordmark(size: 15)
            }

            Spacer(minLength: 8)

            transportStrip

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                searchInput

                BorderlessHoverIconButton(
                    systemImage: "slider.horizontal.3",
                    help: "Settings (⌘,)"
                ) {
                    openSettings()
                }
            }
        }
        .padding(.trailing, 14)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .frame(height: 52)
        .background(WhispyPalette.surface)
    }

    /// The one 2px ink-framed instrument focus surface on the Logbook.
    private var transportStrip: some View {
        let isBusy = appState.status == .transcribing || appState.status == .formatting || appState.isLoadingModel
        let isLive = appState.isRecording

        return HStack(spacing: 10) {
            // Record / Stop key: monochrome idle ring + Ember dot; Ember fill only when live
            Button {
                if isLive {
                    appState.stopRecording()
                } else {
                    appState.startRecording()
                }
            } label: {
                ZStack {
                    if isLive {
                        Circle()
                            .fill(WhispyPalette.accent)
                            .frame(width: 28, height: 28)

                        RoundedRectangle(cornerRadius: 2)
                            .fill(WhispyPalette.onAccent)
                            .frame(width: 10, height: 10)
                    } else {
                        Circle()
                            .fill(WhispyPalette.surface)
                            .frame(width: 28, height: 28)

                        Circle()
                            .strokeBorder(WhispyPalette.accent, lineWidth: 2)
                            .frame(width: 24, height: 24)

                        Circle()
                            .fill(WhispyPalette.accent)
                            .frame(width: 8, height: 8)
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(isBusy)
            .opacity(isBusy ? 0.5 : 1)
            .help(isLive ? "Stop dictation" : "Start dictation")

            // Physical hotkey keycaps
            HStack(spacing: 4) {
                ForEach(HotkeyKeycaps.tokens(for: hotkeyCombo), id: \.self) { token in
                    KeycapView(label: token, fontSize: 10)
                }
            }
            .fixedSize()

            Rectangle()
                .fill(WhispyPalette.line)
                .frame(width: 1, height: 16)

            // Live continuous Breath wave (fixed 128pt width, 10pt gap to readout)
            LiveBreathWaveView(
                audioLevel: appState.audioLevel,
                isLive: isLive,
                isSettling: appState.status == .transcribing || appState.status == .formatting,
                strokeColor: WhispyPalette.ink,
                dotColor: WhispyPalette.accent,
                lineWidth: 1.5
            )
            .frame(width: 128, height: 18)

            // Mono status readout
            HStack(spacing: 5) {
                SignalLED(state: ledState, size: 6)

                Text(transportReadout)
                    .silkscreen(size: 10, weight: .medium)
                    .monospacedDigit()
                    .foregroundStyle(isLive ? WhispyPalette.accent : WhispyPalette.inkMuted)
            }
            .fixedSize()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(WhispyPalette.surface)
        .overlay(
            RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp)
                .strokeBorder(WhispyPalette.ink, lineWidth: WhispyMetric.frame)
        )
        .clipShape(RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp))
    }

    private var searchInput: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(WhispyPalette.inkMuted)

            TextField("Search transcripts", text: $searchText)
                .textFieldStyle(.plain)
                .font(WhispyFont.ui(12))
                .foregroundStyle(WhispyPalette.ink)
                .focused($isSearchFocused)

            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(WhispyPalette.inkMuted)
                }
                .buttonStyle(.plain)
            } else {
                KeycapView(label: "⌘F", fontSize: 9.5)
            }
        }
        .padding(.horizontal, 8)
        .frame(width: 204, height: 28)
        .background(WhispyPalette.surfaceMuted)
        .overlay(
            RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp)
                .strokeBorder(WhispyPalette.lineStrong, lineWidth: WhispyMetric.hairline)
        )
        .clipShape(RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp))
    }

    // MARK: - Warning Strip

    private func warningStrip(_ message: String) -> some View {
        HStack(spacing: 8) {
            SignalLED(state: .caution, size: 6)

            Text(message)
                .font(WhispyFont.ui(12))
                .foregroundStyle(WhispyPalette.ink)
                .lineLimit(2)

            Spacer(minLength: 8)

            Button {
                appState.dismissWarning()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(WhispyPalette.inkMuted)
            }
            .buttonStyle(.plain)
            .help("Dismiss")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(WhispyPalette.caution.opacity(0.1))
    }

    // MARK: - Main Content (Live Card + Serif Logbook Entries)

    @ViewBuilder
    private var logbookContent: some View {
        let showLiveCard = appState.isRecording || appState.status == .transcribing || appState.status == .formatting

        if !showLiveCard && appState.transcriptLog.isEmpty {
            emptyState
        } else if !showLiveCard && filteredEntries.isEmpty {
            noSearchResultsState
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if showLiveCard {
                        liveEntryCard
                            .padding(.horizontal, 20)
                            .padding(.top, 16)
                            .padding(.bottom, 8)
                    }

                    ForEach(groupedEntries) { section in
                        daySectionHeader(section)

                        ForEach(section.entries) { entry in
                            transcriptRow(entry: entry)
                        }
                    }
                }
                .padding(.bottom, 24)
            }
            .background(WhispyPalette.surface)
        }
    }

    private var liveEntryCard: some View {
        let isSettling = appState.status == .transcribing || appState.status == .formatting

        return HStack(alignment: .top, spacing: 16) {
            HStack(spacing: 5) {
                SignalLED(state: isSettling ? .muted : .live, size: 6)
                Text(isSettling ? "SETTLING" : "LIVE")
                    .silkscreen(size: 10, weight: .semibold)
                    .foregroundStyle(isSettling ? WhispyPalette.inkMuted : WhispyPalette.accent)
            }
            .frame(width: 68, alignment: .leading)
            .padding(.top, 4)

            VStack(alignment: .leading, spacing: 6) {
                liveSerifText

                HStack(spacing: 6) {
                    Text(isSettling ? "TRANSCRIBING" : "RECORDING")
                    Text("·")
                    Text(formatDuration(appState.recordingElapsedSeconds))
                        .monospacedDigit()
                    if let target = appState.lastTargetAppName {
                        Text("·")
                        Text("→ \(target)")
                    }
                    Text("·")
                    Text((appState.activeRecordingMode ?? appState.dictationMode).displayName)
                }
                .silkscreen(size: 9.5, weight: .regular)
                .foregroundStyle(WhispyPalette.inkMuted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if appState.isRecording {
                Button {
                    appState.cancelRecording()
                } label: {
                    KeycapView(label: "esc", fontSize: 10)
                }
                .buttonStyle(.plain)
                .help("Cancel dictation")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(WhispyPalette.accent.opacity(0.06))
        .overlay(
            RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp)
                .strokeBorder(WhispyPalette.accent.opacity(0.75), lineWidth: WhispyMetric.hairline)
        )
        .clipShape(RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp))
    }

    private var liveSerifText: some View {
        let stable = appState.stableTranscript
        let unstable = appState.unstableTranscript
        let hasText = !stable.isEmpty || !unstable.isEmpty

        return Group {
            if hasText {
                (Text(stable)
                    .foregroundColor(WhispyPalette.ink)
                + Text(unstable)
                    .foregroundColor(WhispyPalette.ink.opacity(0.45))
                + Text("|")
                    .foregroundColor(WhispyPalette.accent))
                .font(WhispyFont.transcript(15.5))
                .lineSpacing(4)
            } else {
                HStack(spacing: 4) {
                    Text("Listening…")
                        .font(WhispyFont.transcript(15.5))
                        .foregroundStyle(WhispyPalette.inkMuted)
                    Rectangle()
                        .fill(WhispyPalette.accent)
                        .frame(width: 1.5, height: 15)
                }
            }
        }
    }

    private func daySectionHeader(_ section: DateSection) -> some View {
        let words = section.entries.reduce(0) { $0 + wordCount($1.text) }
        let entryLabel = section.entries.count == 1 ? "ENTRY" : "ENTRIES"
        let wordLabel = words == 1 ? "WORD" : "WORDS"

        return VStack(spacing: 0) {
            HStack {
                Text(section.title)
                    .silkscreen(size: 10, weight: .medium)
                    .foregroundStyle(WhispyPalette.inkMuted)

                Spacer()

                Text("\(section.entries.count) \(entryLabel) · \(words) \(wordLabel)")
                    .silkscreen(size: 10, weight: .regular)
                    .monospacedDigit()
                    .foregroundStyle(WhispyPalette.inkMuted.opacity(0.6))
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 9)

            WhispyDivider()
                .padding(.horizontal, 20)
        }
    }

    private func transcriptRow(entry: TranscriptLogEntry) -> some View {
        let isHovered = hoveredEntryID == entry.id
        let isCopied = copiedEntryID == entry.id
        let words = wordCount(entry.text)

        return HStack(alignment: .top, spacing: 16) {
            Text(Self.timeFormatter.string(from: entry.createdAt))
                .font(WhispyFont.mono(11, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(WhispyPalette.inkMuted)
                .frame(width: 68, alignment: .leading)
                .padding(.top, 3)

            VStack(alignment: .leading, spacing: 7) {
                Text(entry.text)
                    .font(WhispyFont.transcript(15.5))
                    .lineSpacing(4.5)
                    .lineLimit(3)
                    .foregroundStyle(WhispyPalette.ink)
                    .frame(maxWidth: 880, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)

                Text("\(words) \(words == 1 ? "WORD" : "WORDS") · \(appState.dictationMode.displayName.uppercased())")
                    .silkscreen(size: 9.5, weight: .regular)
                    .monospacedDigit()
                    .foregroundStyle(WhispyPalette.inkMuted.opacity(0.6))
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 4) {
                rowIconButton(
                    systemImage: isCopied ? "checkmark" : "doc.on.doc",
                    tint: isCopied ? WhispyPalette.ready : WhispyPalette.inkMuted,
                    help: isCopied ? "Copied" : "Copy transcript"
                ) {
                    copyEntry(entry)
                }

                rowIconButton(
                    systemImage: "trash",
                    tint: WhispyPalette.inkMuted,
                    help: "Remove from view"
                ) {
                    appState.removeTranscriptEntry(id: entry.id)
                }
            }
            .opacity(isHovered || isCopied ? 1 : 0)
            .allowsHitTesting(isHovered || isCopied)
            .padding(.top, 1)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 15)
        .background(isHovered ? WhispyPalette.surfaceMuted : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            copyEntry(entry)
        }
        .contextMenu {
            Button("Copy Transcript") {
                copyEntry(entry)
            }
            Button("Remove Entry", role: .destructive) {
                appState.removeTranscriptEntry(id: entry.id)
            }
        }
        .onHover { hovering in
            hoveredEntryID = hovering ? entry.id : (hoveredEntryID == entry.id ? nil : hoveredEntryID)
        }
    }

    private func rowIconButton(
        systemImage: String,
        tint: Color,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 26, height: 26)
                .background(WhispyPalette.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp)
                        .strokeBorder(WhispyPalette.lineStrong.opacity(0.65), lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func copyEntry(_ entry: TranscriptLogEntry) {
        appState.copyTranscript(entry.text)
        copiedEntryID = entry.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if copiedEntryID == entry.id {
                copiedEntryID = nil
            }
        }
    }

    // MARK: - Empty & Search States

    private var emptyState: some View {
        VStack(spacing: 16) {
            VStack(spacing: 14) {
                BreathGlyphView(
                    strokeColor: WhispyPalette.ink,
                    dotColor: WhispyPalette.accent,
                    lineWidth: 2,
                    dotDiameter: 5
                )
                .frame(width: 72, height: 28)

                VStack(spacing: 6) {
                    Text("Your voice journal is ready.")
                        .font(WhispyFont.transcript(19))
                        .foregroundStyle(WhispyPalette.ink)

                    HStack(spacing: 5) {
                        Text("Hold")
                            .font(WhispyFont.ui(12.5))
                            .foregroundStyle(WhispyPalette.inkMuted)
                        ForEach(HotkeyKeycaps.tokens(for: hotkeyCombo), id: \.self) { token in
                            KeycapView(label: token, fontSize: 10)
                        }
                        Text("or press the record key above.")
                            .font(WhispyFont.ui(12.5))
                            .foregroundStyle(WhispyPalette.inkMuted)
                    }
                }

                Text("EVERYTHING WHISPY HEARS STAYS ON THIS MAC")
                    .silkscreen(size: 9.5, weight: .medium)
                    .foregroundStyle(WhispyPalette.inkMuted.opacity(0.75))
                    .padding(.top, 2)
            }
            .padding(.horizontal, 36)
            .padding(.vertical, 32)
            .overlay(
                RoundedRectangle(cornerRadius: WhispyMetric.radiusSharp)
                    .strokeBorder(
                        WhispyPalette.line,
                        style: StrokeStyle(lineWidth: 1, dash: [4, 4])
                    )
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var noSearchResultsState: some View {
        VStack(spacing: 10) {
            Text("No matching transcripts.")
                .font(WhispyFont.transcript(17))
                .foregroundStyle(WhispyPalette.ink)

            Text("NO ENTRIES MATCH \"\(searchText.uppercased())\"")
                .silkscreen(size: 10, weight: .regular)
                .foregroundStyle(WhispyPalette.inkMuted)

            Button("Clear Search") {
                searchText = ""
            }
            .buttonStyle(InstrumentButtonStyle(.secondary, compact: true))
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Silkscreen Bottom Footer

    private var silkscreenFooter: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                SignalLED(state: ledState, size: 6)

                Text(footerLeftLabel)
                    .silkscreen(size: 9.5, weight: .medium)
                    .foregroundStyle(WhispyPalette.inkMuted)
                    .lineLimit(1)
            }

            Spacer(minLength: 12)

            if weeklyWordCount > 0 {
                let mins = max(1, Int((Double(weeklyWordCount) / 40.0).rounded()))
                Text("THIS WEEK \(weeklyWordCount) WORDS · ≈ \(mins) MIN SAVED")
                    .silkscreen(size: 9.5, weight: .regular)
                    .monospacedDigit()
                    .foregroundStyle(WhispyPalette.inkMuted.opacity(0.7))

                Spacer(minLength: 12)
            }

            HStack(spacing: 12) {
                Menu {
                    Picker("Style", selection: $appState.dictationMode) {
                        ForEach(DictationMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.inline)
                } label: {
                    HStack(spacing: 4) {
                        Text(appState.dictationMode.displayName)
                            .silkscreen(size: 10.5, weight: .regular)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .medium))
                    }
                    .foregroundStyle(WhispyPalette.inkMuted)
                }
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Dictation style")

                Rectangle()
                    .fill(WhispyPalette.line)
                    .frame(width: 1, height: 12)

                PolymathMakerMark()
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 30)
        .background(WhispyPalette.surface)
    }

    private var weeklyWordCount: Int {
        guard let weekAgo = Calendar.current.date(byAdding: .day, value: -7, to: Date()) else { return 0 }
        return appState.transcriptLog
            .filter { $0.createdAt >= weekAgo }
            .reduce(0) { $0 + wordCount($1.text) }
    }

    // MARK: - Helpers

    private var ledState: SignalLED.State {
        if appState.isRecording { return .live }
        if appState.isLoadingModel || appState.status == .transcribing || appState.status == .formatting {
            return .caution
        }
        if appState.status == .error { return .fault }
        return appState.isModelLoaded ? .ready : .muted
    }

    private var transportReadout: String {
        if appState.isRecording {
            return "LIVE \(formatDuration(appState.recordingElapsedSeconds))"
        }
        if appState.isLoadingModel {
            return "LOADING"
        }
        switch appState.status {
        case .transcribing, .formatting:
            return "SETTLING"
        case .error:
            return "ERROR"
        default:
            return appState.isModelLoaded ? "READY" : "NO MODEL"
        }
    }

    private var footerLeftLabel: String {
        var parts: [String] = []
        if appState.isRecording {
            parts.append("LIVE")
        } else if appState.isLoadingModel {
            parts.append("LOADING")
        } else if appState.status == .error {
            parts.append("ERROR")
        } else {
            parts.append("READY")
        }
        if let speech = appState.loadedSpeechModel {
            parts.append(speech.cleanDisplayName)
        }
        if appState.isLLMFormattingEffective, let cleanup = appState.activeCleanupModel {
            parts.append(cleanup.displayName)
        }
        return parts.joined(separator: " · ")
    }

    private var totalWordCount: Int {
        filteredEntries.reduce(0) { $0 + wordCount($1.text) }
    }

    private func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
    }

    private func formatDuration(_ totalSeconds: Int) -> String {
        String(format: "%02d:%02d", totalSeconds / 60, totalSeconds % 60)
    }

    private func sectionTitle(for day: Date, calendar: Calendar) -> String {
        let formatted = Self.dayHeaderFormatter.string(from: day)
        if calendar.isDateInToday(day) { return "TODAY · \(formatted)" }
        if calendar.isDateInYesterday(day) { return "YESTERDAY · \(formatted)" }
        return formatted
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
