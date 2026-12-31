import SwiftUI
import UIKit

struct SettingsView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding: Bool = false
    @State private var showingAllModels: Bool = false

    private static let featuredModelOrder: [String] = [
        "tinyasr-en",
        "whisper-tiny.en",
        "whisper-base",
    ]

    private var featuredModels: [SpeechModelDescriptor] {
        var result: [SpeechModelDescriptor] = []
        var includedIDs: Set<String> = []

        for id in Self.featuredModelOrder {
            if let model = appState.availableModels.first(where: { $0.id == id }) {
                result.append(model)
                includedIDs.insert(model.id)
            }
        }

        for model in appState.availableModels where !includedIDs.contains(model.id) {
            if appState.modelExists(model)
                || (appState.selectedModelID == model.id && appState.isModelLoaded)
                || appState.downloadingModelID == model.id {
                result.append(model)
                includedIDs.insert(model.id)
            }
        }

        if result.isEmpty {
            return Array(appState.availableModels.prefix(3))
        }
        return result
    }

    private var additionalModelCount: Int {
        max(0, appState.availableModels.count - featuredModels.count)
    }

    private var keyboardStepsCompleted: Int {
        var count = 0
        if appState.isKeyboardEnabled { count += 1 }
        if appState.isKeyboardFullAccessGranted { count += 1 }
        if appState.keyboardLastSeenUnixMs > 0 { count += 1 }
        return count
    }

    var body: some View {
        NavigationStack {
            ZStack {
                WhispyTheme.surface
                    .ignoresSafeArea()

                VStack(spacing: 0) {
                    // Stark flat header matching Panel C
                    ZStack {
                        Text("Settings")
                            .font(.system(size: 16.5, weight: .semibold))
                            .foregroundStyle(WhispyTheme.ink)

                        HStack {
                            Spacer()
                            Button("Done") {
                                dismiss()
                            }
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(WhispyTheme.ink)
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                    .padding(.bottom, 14)

                    ScrollView(showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 22) {
                            if let error = appState.errorMessage, !error.isEmpty {
                                settingsErrorBanner(error)
                            }
                            speechModelsSection
                            dictationSection
                            keyboardSetupSection
                            aboutPolymathSection
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 6)
                        .padding(.bottom, 32)
                    }
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(isPresented: $showingAllModels) {
                AllModelsView()
                    .environmentObject(appState)
            }
            .onAppear {
                appState.refreshKeyboardInstallationStatus()
                appState.refreshAppleIntelligenceAvailability()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    appState.refreshKeyboardInstallationStatus()
                    appState.refreshAppleIntelligenceAvailability()
                }
            }
        }
    }

    // MARK: - SPEECH MODELS

    private var speechModelsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("SPEECH MODELS")
                    .monoSilkscreen(size: 10, weight: .medium, color: WhispyTheme.inkMuted)
                Spacer()
                Text("ON-DEVICE")
                    .monoSilkscreen(size: 10, weight: .medium, color: WhispyTheme.inkMuted)
            }

            VStack(spacing: 0) {
                ForEach(Array(featuredModels.enumerated()), id: \.element.id) { index, model in
                    PolymathModelRow(model: model)
                        .environmentObject(appState)

                    if index < featuredModels.count - 1 || additionalModelCount > 0 {
                        rowDivider
                    }
                }

                if additionalModelCount > 0 {
                    Button {
                        showingAllModels = true
                    } label: {
                        HStack {
                            Text("More models")
                                .font(.system(size: 15, weight: .regular))
                                .foregroundStyle(WhispyTheme.ink)
                            Spacer()
                            Text("\(additionalModelCount)")
                                .font(WhispyFont.mono(11.5, weight: .regular))
                                .foregroundStyle(WhispyTheme.inkMuted)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(WhispyTheme.inkMuted)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 13)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .background(groupSurface)
        }
    }

    // MARK: - DICTATION

    private var dictationSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("DICTATION")
                .monoSilkscreen(size: 10, weight: .medium, color: WhispyTheme.inkMuted)

            VStack(alignment: .leading, spacing: 0) {
                Text("TEXT FORMATTING")
                    .monoSilkscreen(size: 9.5, weight: .medium, color: WhispyTheme.inkMuted)
                    .padding(.horizontal, 14)
                    .padding(.top, 12)
                    .padding(.bottom, 4)

                ForEach(Tone.allCases) { option in
                    let isSelected = appState.tone == option
                    Button {
                        appState.tone = option
                    } label: {
                        HStack(alignment: .center, spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.displayName)
                                    .font(.system(size: 15, weight: isSelected ? .semibold : .regular))
                                    .foregroundStyle(WhispyTheme.ink)
                                Text(option.description)
                                    .font(.system(size: 12.5, weight: .regular))
                                    .foregroundStyle(WhispyTheme.inkMuted)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 8)
                            if isSelected {
                                HStack(spacing: 6) {
                                    SignalLED(color: WhispyTheme.accent, size: 6.5)
                                    Text("ACTIVE")
                                        .monoSilkscreen(size: 9.5, weight: .semibold, color: WhispyTheme.ink)
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(option.displayName): \(option.description)")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])

                    rowDivider
                }

                smartFormattingRow

                rowDivider

                Toggle("Quiet speech", isOn: $appState.whisperMode)
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(WhispyTheme.ink)
                    .toggleStyle(InstrumentToggleStyle())
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
            }
            .background(groupSurface)
        }
    }

    private var smartFormattingRow: some View {
        let availability = appState.appleIntelligenceAvailability
        let isAvailable = availability.isAvailable
        let toggleBinding = Binding<Bool>(
            get: { isAvailable && appState.smartFormattingEnabled },
            set: { newValue in
                guard isAvailable else { return }
                appState.smartFormattingEnabled = newValue
            }
        )

        return Toggle(isOn: toggleBinding) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Smart formatting")
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(isAvailable ? WhispyTheme.ink : WhispyTheme.inkMuted)
                Text(availability.settingsSubtitle)
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(WhispyTheme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .toggleStyle(InstrumentToggleStyle())
        .disabled(!isAvailable)
        .opacity(isAvailable ? 1.0 : 0.65)
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .accessibilityLabel("Smart formatting: \(availability.settingsSubtitle)")
    }

    // MARK: - KEYBOARD SETUP

    private var keyboardSetupSection: some View {
        let keyboardInstalled = appState.isKeyboardEnabled
        let fullAccessGranted = appState.isKeyboardFullAccessGranted
        let keyboardSeen = appState.keyboardLastSeenUnixMs > 0
        let settingsURL = URL(string: UIApplication.openSettingsURLString)

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("KEYBOARD SETUP")
                    .monoSilkscreen(size: 10, weight: .medium, color: WhispyTheme.inkMuted)
                Spacer()
                Text("\(keyboardStepsCompleted) / 3")
                    .monoSilkscreen(size: 10, weight: .medium, color: WhispyTheme.inkMuted)
            }

            VStack(spacing: 0) {
                keyboardStepRow(
                    number: "01",
                    title: "Add Whispy Keyboard",
                    statusLabel: keyboardInstalled ? "ENABLED" : "NOT ADDED",
                    statusTextColor: keyboardInstalled ? WhispyTheme.ready : WhispyTheme.danger,
                    destination: settingsURL
                )

                rowDivider

                keyboardStepRow(
                    number: "02",
                    title: "Allow Full Access",
                    statusLabel: fullAccessGranted ? "GRANTED" : "NOT GRANTED",
                    statusTextColor: fullAccessGranted ? WhispyTheme.ready : WhispyTheme.danger,
                    destination: settingsURL
                )

                rowDivider

                HStack(spacing: 12) {
                    Text("03")
                        .font(WhispyFont.mono(11, weight: .medium))
                        .foregroundStyle(WhispyTheme.inkMuted)

                    HStack(spacing: 5) {
                        Text("Switch with")
                            .font(.system(size: 14.5, weight: .regular))
                            .foregroundStyle((keyboardInstalled || keyboardSeen) ? WhispyTheme.ink : WhispyTheme.inkMuted)
                        Image(systemName: "globe")
                            .font(.system(size: 13, weight: .regular))
                            .foregroundStyle((keyboardInstalled || keyboardSeen) ? WhispyTheme.ink : WhispyTheme.inkMuted)
                    }

                    Spacer()

                    Text(keyboardSeen ? "DONE" : (keyboardInstalled ? "TRY IT" : "PENDING"))
                        .monoSilkscreen(
                            size: 9.5,
                            weight: .semibold,
                            color: keyboardSeen ? WhispyTheme.ready : (keyboardInstalled ? WhispyTheme.ink : WhispyTheme.inkMuted)
                        )
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 13)

                rowDivider

                Button {
                    hasCompletedOnboarding = false
                    dismiss()
                } label: {
                    HStack {
                        Text("Replay onboarding")
                            .font(.system(size: 14.5, weight: .regular))
                            .foregroundStyle(WhispyTheme.ink)
                        Spacer()
                        Text("GUIDE ↗")
                            .monoSilkscreen(size: 9.5, weight: .semibold, color: WhispyTheme.inkMuted)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 13)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .background(groupSurface)

            Text("Don't see Keyboards under Whispy? Open Settings → General → Keyboard → Keyboards → Add New Keyboard… → Whispy, then tap Whispy → Allow Full Access.")
                .font(.system(size: 12.5, weight: .regular))
                .lineSpacing(3)
                .foregroundStyle(WhispyTheme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
        }
    }

    @ViewBuilder
    private func keyboardStepRow(
        number: String,
        title: String,
        statusLabel: String,
        statusTextColor: Color = WhispyTheme.inkMuted,
        destination: URL?
    ) -> some View {
        let content = HStack(spacing: 12) {
            Text(number)
                .font(WhispyFont.mono(11, weight: .medium))
                .foregroundStyle(WhispyTheme.inkMuted)

            Text(title)
                .font(.system(size: 14.5, weight: .regular))
                .foregroundStyle(WhispyTheme.ink)
                .lineLimit(1)

            Spacer()

            Text(statusLabel)
                .monoSilkscreen(size: 9.5, weight: .semibold, color: statusTextColor)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .contentShape(Rectangle())

        if let destination {
            Link(destination: destination) {
                content
            }
            .buttonStyle(.plain)
        } else {
            content
        }
    }

    // MARK: - ABOUT POLYMATH

    private var aboutPolymathSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("ABOUT")
                .monoSilkscreen(size: 10, weight: .medium, color: WhispyTheme.inkMuted)

            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 14) {
                    WhispyIconMark(size: 44, cornerRadius: 10)

                    VStack(alignment: .leading, spacing: 2) {
                        WhispyWordmark(size: 20)
                        Text("A Polymath product")
                            .font(.system(size: 13, weight: .regular))
                            .foregroundStyle(WhispyTheme.inkMuted)
                    }

                    Spacer()
                }

                Rectangle()
                    .fill(WhispyTheme.line)
                    .frame(height: 1)

                // Exact Polymath open-frame logo from polymath-as/design/assets/logos/polymath-logo.svg
                PolymathLogoView(width: 124, color: WhispyTheme.ink)
                    .padding(.vertical, 2)

                Text("Made in Ås, Norway. Everything Whispy hears stays on this iPhone.")
                    .font(.system(size: 13, weight: .regular))
                    .lineSpacing(3)
                    .foregroundStyle(WhispyTheme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)

                HStack {
                    Text("V0.1.0 · © 2026 POLYMATH AS")
                        .monoSilkscreen(size: 9.5, weight: .medium, color: WhispyTheme.inkMuted)
                    Spacer()
                    Link(destination: URL(string: "https://github.com/polymath-as/bobrwhisper")!) {
                        Text("GITHUB ↗")
                            .monoSilkscreen(size: 9.5, weight: .semibold, color: WhispyTheme.ink)
                    }
                }
            }
            .padding(16)
            .background(groupSurface)
        }
    }

    // MARK: - Helpers

    private func settingsErrorBanner(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Text("ERROR")
                    .monoSilkscreen(size: 9.5, weight: .semibold, color: WhispyTheme.danger)
                Spacer()
                Button {
                    appState.dismissError()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(WhispyTheme.inkMuted)
                        .padding(2)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss error")
            }

            Text(message)
                .font(.system(size: 13, weight: .medium))
                .lineSpacing(2)
                .foregroundStyle(WhispyTheme.danger)
                .fixedSize(horizontal: false, vertical: true)

            if !appState.isDownloading && !appState.isLoadingModel {
                Button {
                    appState.retryModelSetup()
                } label: {
                    Text("Retry")
                        .monoSilkscreen(size: 10, weight: .semibold, color: WhispyTheme.surface)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Rectangle().fill(WhispyTheme.danger))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WhispyTheme.surfaceMuted)
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(WhispyTheme.danger, lineWidth: 1.5)
        )
    }

    private var groupSurface: some View {
        RoundedRectangle(cornerRadius: 4, style: .continuous)
            .fill(WhispyTheme.surfaceMuted)
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(WhispyTheme.line, lineWidth: 1)
            )
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(WhispyTheme.line)
            .frame(height: 1)
            .padding(.horizontal, 14)
    }
}

// MARK: - Polymath Model Row

struct PolymathModelRow: View {
    let model: SpeechModelDescriptor
    @EnvironmentObject var appState: AppState

    private var isDownloaded: Bool {
        appState.modelExists(model)
    }

    private var isSelected: Bool {
        appState.selectedModelID == model.id && appState.isModelLoaded
    }

    private var isLoadingThisModel: Bool {
        appState.isLoadingModel && appState.selectedModelID == model.id
    }

    private var isDownloading: Bool {
        appState.isDownloading && appState.downloadingModelID == model.id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                handlePrimaryAction()
            } label: {
                HStack(spacing: 10) {
                    Text(model.cleanDisplayName)
                        .font(.system(size: 15, weight: isSelected ? .medium : .regular))
                        .foregroundStyle(WhispyTheme.ink)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    trailingIndicator
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(appState.isDownloading && !isDownloading)

            if isDownloading {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Rectangle()
                            .fill(WhispyTheme.line)
                            .frame(height: 3)
                        Rectangle()
                            .fill(WhispyTheme.accent)
                            .frame(width: max(3, geo.size.width * appState.downloadProgress), height: 3)
                    }
                }
                .frame(height: 3)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .contextMenu {
            if isDownloaded {
                Button(role: .destructive) {
                    appState.deleteModel(model)
                } label: {
                    Label("Remove Model", systemImage: "trash")
                }
            }
        }
    }

    @ViewBuilder
    private var trailingIndicator: some View {
        if isDownloading {
            HStack(spacing: 8) {
                Text("\(Int(appState.downloadProgress * 100))%")
                    .font(WhispyFont.mono(11, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(WhispyTheme.accent)
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(WhispyTheme.inkMuted)
            }
        } else if isLoadingThisModel {
            Text("LOADING")
                .monoSilkscreen(size: 9.5, weight: .semibold, color: WhispyTheme.inkMuted)
        } else if isSelected {
            HStack(spacing: 6) {
                SignalLED(color: WhispyTheme.accent, size: 6.5)
                Text("ACTIVE")
                    .monoSilkscreen(size: 9.5, weight: .semibold, color: WhispyTheme.ink)
            }
        } else if isDownloaded {
            HStack(spacing: 10) {
                Text("USE")
                    .monoSilkscreen(size: 9.5, weight: .semibold, color: WhispyTheme.ink)
                Button {
                    appState.deleteModel(model)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(WhispyTheme.inkMuted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Delete \(model.cleanDisplayName)")
            }
        } else {
            HStack(spacing: 8) {
                Text(model.formattedSize)
                    .font(WhispyFont.mono(11, weight: .regular))
                    .foregroundStyle(WhispyTheme.inkMuted)
                Image(systemName: "arrow.down.to.line")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(WhispyTheme.inkMuted)
            }
        }
    }

    private func handlePrimaryAction() {
        if isDownloading {
            appState.cancelDownload()
        } else if !isDownloaded {
            guard !appState.isDownloading else { return }
            appState.selectedModelID = model.id
            appState.downloadModel(model)
        } else if !isSelected {
            appState.selectedModelID = model.id
            appState.loadModel()
        }
    }
}

// MARK: - Full Model Catalog

private struct AllModelsView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    private var streamingModels: [SpeechModelDescriptor] {
        appState.availableModels.filter { $0.runtime == .tinyasr }
    }

    private var englishModels: [SpeechModelDescriptor] {
        appState.availableModels.filter { $0.runtime != .tinyasr && $0.isEnglishOnly }
    }

    private var multilingualModels: [SpeechModelDescriptor] {
        appState.availableModels.filter { $0.runtime != .tinyasr && !$0.isEnglishOnly }
    }

    var body: some View {
        ZStack {
            WhispyTheme.surface
                .ignoresSafeArea()

            VStack(spacing: 0) {
                HStack {
                    Button {
                        dismiss()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 13, weight: .semibold))
                            Text("Settings")
                                .font(.system(size: 15, weight: .medium))
                        }
                        .foregroundStyle(WhispyTheme.ink)
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Text("ALL MODELS")
                        .monoSilkscreen(size: 11, weight: .semibold, color: WhispyTheme.ink)

                    Spacer()

                    Color.clear.frame(width: 68, height: 1)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)

                Rectangle()
                    .fill(WhispyTheme.line)
                    .frame(height: 1)

                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 22) {
                        if let error = appState.errorMessage, !error.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(alignment: .top, spacing: 8) {
                                    Text("ERROR")
                                        .monoSilkscreen(size: 9.5, weight: .semibold, color: WhispyTheme.danger)
                                    Spacer()
                                    Button {
                                        appState.dismissError()
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(WhispyTheme.inkMuted)
                                            .padding(2)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Dismiss error")
                                }

                                Text(error)
                                    .font(.system(size: 13, weight: .medium))
                                    .lineSpacing(2)
                                    .foregroundStyle(WhispyTheme.danger)
                                    .fixedSize(horizontal: false, vertical: true)

                                if !appState.isDownloading && !appState.isLoadingModel {
                                    Button {
                                        appState.retryModelSetup()
                                    } label: {
                                        Text("Retry")
                                            .monoSilkscreen(size: 10, weight: .semibold, color: WhispyTheme.surface)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 7)
                                            .background(Rectangle().fill(WhispyTheme.danger))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(WhispyTheme.surfaceMuted)
                            .overlay(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(WhispyTheme.danger, lineWidth: 1.5)
                            )
                        }
                        if !streamingModels.isEmpty {
                            modelGroup(title: "FAST STREAMING", models: streamingModels)
                        }
                        if !englishModels.isEmpty {
                            modelGroup(title: "ENGLISH", models: englishModels)
                        }
                        if !multilingualModels.isEmpty {
                            modelGroup(title: "MULTILINGUAL", models: multilingualModels)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 20)
                }
            }
        }
        .toolbar(.hidden, for: .navigationBar)
    }

    private func modelGroup(title: String, models: [SpeechModelDescriptor]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .monoSilkscreen(size: 10, weight: .medium, color: WhispyTheme.inkMuted)

            VStack(spacing: 0) {
                ForEach(Array(models.enumerated()), id: \.element.id) { index, model in
                    PolymathModelRow(model: model)
                        .environmentObject(appState)

                    if index < models.count - 1 {
                        Rectangle()
                            .fill(WhispyTheme.line)
                            .frame(height: 1)
                    }
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(WhispyTheme.surfaceMuted)
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(WhispyTheme.line, lineWidth: 1)
                    )
            )
        }
    }
}

#Preview {
    SettingsView()
        .environmentObject(AppState())
}
