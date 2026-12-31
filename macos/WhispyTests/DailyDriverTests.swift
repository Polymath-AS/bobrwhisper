import XCTest
import WhispyKit
@testable import Whispy

final class DailyDriverTests: XCTestCase {
    // MARK: - DictionaryDocument & DictionaryStore

    func testDictionaryRoundTripPreservesCommentsAndStars() {
        let input = """
        # Team names
        * Whispy
        * Sourcegraph

        # Acronyms
        GGUF
        Zig
        """

        var doc = DictionaryDocument.parse(input)
        XCTAssertEqual(doc.entries.count, 4)
        XCTAssertEqual(doc.starredCount, 2)
        XCTAssertEqual(
            doc.orderedEntriesForPrompt.map(\.phrase),
            ["Whispy", "Sourcegraph", "GGUF", "Zig"]
        )

        // Toggle star on an unstarred item and add a new entry; comments remain intact.
        let zigID = try! XCTUnwrap(doc.entries.first(where: { $0.phrase == "Zig" })?.id)
        XCTAssertTrue(doc.toggleStar(id: zigID))
        XCTAssertTrue(doc.add(phrase: "TinyASR", starred: false))
        // Case-insensitive duplicate and syntax-conflicting prefixes are rejected.
        XCTAssertFalse(doc.add(phrase: "whispy", starred: true))
        XCTAssertFalse(doc.add(phrase: "   ", starred: false))
        XCTAssertFalse(doc.add(phrase: "# not a phrase", starred: false))
        XCTAssertFalse(doc.add(phrase: "* prefixed", starred: false))

        XCTAssertEqual(
            doc.orderedEntriesForPrompt.map(\.phrase),
            ["Whispy", "Sourcegraph", "Zig", "GGUF", "TinyASR"]
        )

        let serialized = doc.serialize()
        XCTAssertTrue(serialized.contains("# Team names"))
        XCTAssertTrue(serialized.contains("# Acronyms"))
        XCTAssertTrue(serialized.contains("* Zig"))

        let reparsed = DictionaryDocument.parse(serialized)
        XCTAssertEqual(
            reparsed.entries.map { ($0.phrase, $0.isStarred) }.map { "\($0.0):\($0.1)" },
            doc.entries.map { ($0.phrase, $0.isStarred) }.map { "\($0.0):\($0.1)" }
        )
    }

    func testDictionaryPromptBudgetRespectsUTF8CapAndStarPriority() {
        var doc = DictionaryDocument()
        // Add 60 unstarred 16-byte phrases (~1080 bytes total, well over 768)
        for index in 0..<60 {
            XCTAssertTrue(doc.add(phrase: String(format: "TermNumber%06d", index), starred: false))
        }
        // Add a starred multi-byte UTF-8 term after all unstarred items
        XCTAssertTrue(doc.add(phrase: "Søren🚀", starred: true))

        let budget = doc.promptBudget()
        XCTAssertLessThanOrEqual(budget.usedBytes, DictionaryDocument.maxPromptBytes)
        XCTAssertGreaterThan(budget.usedBytes, 0)
        XCTAssertTrue(budget.isOverBudget)
        XCTAssertGreaterThan(budget.truncatedCount, 0)
        // Starred entry MUST come first in the prompt even though it was added last.
        XCTAssertTrue(budget.promptPreview.hasPrefix("Søren🚀, "))
        XCTAssertEqual(budget.promptPreview.utf8.count, budget.usedBytes)

        let includedIDs = doc.includedEntryIDs()
        let starredEntry = try! XCTUnwrap(doc.entries.first(where: { $0.phrase == "Søren🚀" }))
        XCTAssertTrue(includedIDs.contains(starredEntry.id))
        XCTAssertEqual(includedIDs.count, budget.includedCount)
    }

    func testDictionaryStoreAtomicPersistenceOnDisk() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("whispy-dict-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("dictionary.txt")
        let store = DictionaryStore(fileURL: fileURL)
        XCTAssertTrue(store.entries.isEmpty)

        XCTAssertTrue(store.addPhrase("llama.cpp", starred: true))
        XCTAssertTrue(store.addPhrase("whisper.cpp", starred: false))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        let reloaded = DictionaryStore(fileURL: fileURL)
        XCTAssertEqual(reloaded.entries.map(\.phrase), ["llama.cpp", "whisper.cpp"])
        XCTAssertEqual(reloaded.entries.map(\.isStarred), [true, false])
    }

    // MARK: - DictationMode Mapping

    func testDictationModeStandardMapping() {
        XCTAssertEqual(DictationMode.standard.displayName, "Standard")
        XCTAssertEqual(DictationMode.standard.shortName, "Standard")
        XCTAssertEqual(DictationMode.code.displayName, "Code")
        XCTAssertEqual(DictationMode.literal.displayName, "Raw")

        // Backwards-compatible migration from legacy stored raw values.
        XCTAssertEqual(DictationMode.fromStoredValue("general"), .standard)
        XCTAssertEqual(DictationMode.fromStoredValue("standard"), .standard)
        XCTAssertEqual(DictationMode.fromStoredValue("prompting"), .code)
        XCTAssertEqual(DictationMode.fromStoredValue("code"), .code)
        XCTAssertEqual(DictationMode.fromStoredValue("literal"), .literal)
        XCTAssertEqual(DictationMode.fromStoredValue("raw"), .literal)
        XCTAssertEqual(DictationMode.fromStoredValue(nil), .standard)

        let neutralWithLLM = DictationMode.standard.recordingParameters(
            tone: .neutral,
            useLLMFormatting: true,
            hasInstalledCleanupModel: true,
            whisperMode: false
        )
        XCTAssertEqual(neutralWithLLM.postprocessMode, WHISPY_POSTPROCESS_CONSERVATIVE)
        XCTAssertEqual(neutralWithLLM.tone, WHISPY_TONE_NEUTRAL)
        XCTAssertTrue(neutralWithLLM.useLLMFormatting)
        XCTAssertTrue(neutralWithLLM.removeFillerWords)
        XCTAssertFalse(neutralWithLLM.whisperMode)

        let formalWithLLM = DictationMode.standard.recordingParameters(
            tone: .formal,
            useLLMFormatting: true,
            hasInstalledCleanupModel: true,
            whisperMode: true
        )
        XCTAssertEqual(formalWithLLM.postprocessMode, WHISPY_POSTPROCESS_POLISH)
        XCTAssertEqual(formalWithLLM.tone, WHISPY_TONE_FORMAL)
        XCTAssertTrue(formalWithLLM.useLLMFormatting)
        XCTAssertTrue(formalWithLLM.whisperMode)

        let standardLLMDisabled = DictationMode.standard.recordingParameters(
            tone: .formal,
            useLLMFormatting: false,
            hasInstalledCleanupModel: true,
            whisperMode: false
        )
        XCTAssertEqual(standardLLMDisabled.postprocessMode, WHISPY_POSTPROCESS_LITERAL)
        XCTAssertEqual(standardLLMDisabled.tone, WHISPY_TONE_FORMAL)
        XCTAssertFalse(standardLLMDisabled.useLLMFormatting)

        let noModelInstalled = DictationMode.standard.recordingParameters(
            tone: .formal,
            useLLMFormatting: true,
            hasInstalledCleanupModel: false,
            whisperMode: false
        )
        XCTAssertEqual(noModelInstalled.postprocessMode, WHISPY_POSTPROCESS_CONSERVATIVE)
        XCTAssertFalse(noModelInstalled.useLLMFormatting)
    }

    func testDictationModeCodeAndRawMapping() {
        let codeWithLLM = DictationMode.code.recordingParameters(
            tone: .casual,
            useLLMFormatting: true,
            hasInstalledCleanupModel: true,
            whisperMode: false
        )
        XCTAssertEqual(codeWithLLM.postprocessMode, WHISPY_POSTPROCESS_POLISH)
        XCTAssertEqual(codeWithLLM.tone, WHISPY_TONE_CODE)
        XCTAssertTrue(codeWithLLM.useLLMFormatting)

        let codeLLMDisabled = DictationMode.code.recordingParameters(
            tone: .neutral,
            useLLMFormatting: false,
            hasInstalledCleanupModel: true,
            whisperMode: true
        )
        XCTAssertEqual(codeLLMDisabled.postprocessMode, WHISPY_POSTPROCESS_LITERAL)
        XCTAssertEqual(codeLLMDisabled.tone, WHISPY_TONE_CODE)
        XCTAssertFalse(codeLLMDisabled.useLLMFormatting)
        XCTAssertTrue(codeLLMDisabled.whisperMode)

        let raw = DictationMode.literal.recordingParameters(
            tone: .formal,
            useLLMFormatting: true,
            hasInstalledCleanupModel: true,
            whisperMode: false
        )
        XCTAssertEqual(raw.postprocessMode, WHISPY_POSTPROCESS_LITERAL)
        XCTAssertEqual(raw.tone, WHISPY_TONE_NEUTRAL)
        XCTAssertFalse(raw.removeFillerWords)
        XCTAssertFalse(raw.useLLMFormatting)
    }

    func testFreshUserUseLLMFormattingDefaultsOnWithoutPersistingFalse() throws {
        let suiteName = "com.whispy.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Fresh user with no stored key defaults to true (auto-activates as soon as a GGUF is installed).
        XCTAssertNil(defaults.object(forKey: AppState.useLLMFormattingKey))
        XCTAssertTrue(AppState.initialUseLLMFormatting(defaults: defaults))
        // Reading the default does not write a stale false into UserDefaults.
        XCTAssertNil(defaults.object(forKey: AppState.useLLMFormattingKey))

        // Explicit opt-out persists and is respected on subsequent launches.
        defaults.set(false, forKey: AppState.useLLMFormattingKey)
        XCTAssertFalse(AppState.initialUseLLMFormatting(defaults: defaults))
    }

    // MARK: - Cleanup Model Catalog & ASR Runtime Metadata

    func testCleanupModelCatalogDefaultsAndPriority() {
        XCTAssertEqual(CleanupModelDescriptor.defaultID, "qwen3.5-0.8b")
        XCTAssertEqual(
            CleanupModelDescriptor.primaryCatalog.map(\.id),
            ["qwen3.5-0.8b", "gemma3-1b", "qwen3.5-2b"]
        )
        XCTAssertEqual(
            CleanupModelDescriptor.legacyCatalog.map(\.id),
            ["qwen2.5-0.5b", "llama3.2-1b"]
        )

        let qwen35 = try! XCTUnwrap(CleanupModelDescriptor.model(id: "qwen3.5-0.8b"))
        XCTAssertEqual(qwen35.localFilename, "Qwen3.5-0.8B-Q4_K_M.gguf")
        XCTAssertTrue(qwen35.isRecommended)

        // Prefers newer primary model when both newer and legacy models are installed.
        let preferred = CleanupModelDescriptor.preferredInstalledModel(
            installedIDs: ["qwen2.5-0.5b", "gemma3-1b", "qwen3.5-0.8b"]
        )
        XCTAssertEqual(preferred?.id, "qwen3.5-0.8b")

        // Falls back cleanly to already-installed legacy models.
        let legacyOnly = CleanupModelDescriptor.preferredInstalledModel(
            installedIDs: ["llama3.2-1b"]
        )
        XCTAssertEqual(legacyOnly?.id, "llama3.2-1b")
    }

    func testNonWhisperTinyASRRuntimeDetection() {
        let runtime = ModelRuntime(cValue: WHISPY_MODEL_RUNTIME_WHISPER_CPP, family: "tinyasr")
        XCTAssertEqual(runtime, .tinyasr)

        let descriptor = SpeechModelDescriptor(
            id: "tinyasr-en",
            displayName: "TinyASR English (INT4 Zipformer, ~38 MB)",
            family: "tinyasr",
            runtime: runtime,
            localFilename: "en-ru-uk.tzf",
            downloadURL: nil,
            sizeBytes: 38_257_705,
            capabilities: SpeechModelDescriptor.streamPartialCapabilityBit | 1,
            availableOnThisDevice: true
        )
        XCTAssertFalse(descriptor.isWhisperFamily)
        XCTAssertTrue(descriptor.supportsStreaming)
        XCTAssertEqual(descriptor.cleanDisplayName, "TinyASR English")
        XCTAssertEqual(descriptor.subtitleText, "38 MB · Fast streaming, low memory")

        let turbo = SpeechModelDescriptor(
            id: "whisper-large-v3-turbo",
            displayName: "Whisper Large Turbo (~809 MB)",
            family: "whisper",
            runtime: .whisperCpp,
            localFilename: "ggml-large-v3-turbo.bin",
            downloadURL: nil,
            sizeBytes: 809 * 1024 * 1024,
            capabilities: SpeechModelDescriptor.streamPartialCapabilityBit | 1,
            availableOnThisDevice: true
        )
        XCTAssertEqual(turbo.cleanDisplayName, "Whisper Large v3 Turbo")
        XCTAssertEqual(turbo.displaySizeLabel, "1.5 GB")
        XCTAssertEqual(turbo.subtitleText, "1.5 GB · Highest accuracy")
    }

    // MARK: - LaunchAtLoginController

    func testLaunchAtLoginControllerTransitionsAndWarnings() {
        final class MockLaunchService: LaunchAtLoginService {
            var currentStatus: LaunchAtLoginStatus = .disabled
            var nextError: Error?
            var registerResult: LaunchAtLoginStatus = .enabled
            var openedSettings = false

            func register() throws {
                if let nextError { throw nextError }
                currentStatus = registerResult
            }

            func unregister() throws {
                if let nextError { throw nextError }
                currentStatus = .disabled
            }

            func openSystemSettingsLoginItems() {
                openedSettings = true
            }
        }

        let mock = MockLaunchService()
        let controller = LaunchAtLoginController(service: mock, observeActivation: false)
        XCTAssertFalse(controller.isEnabled)

        var warnings: [String] = []
        controller.setEnabled(true) { warnings.append($0) }
        XCTAssertTrue(controller.isEnabled)
        XCTAssertTrue(warnings.isEmpty)

        controller.setEnabled(false) { warnings.append($0) }
        XCTAssertFalse(controller.isEnabled)

        // Requires approval surfaces an actionable warning.
        mock.registerResult = .requiresApproval
        controller.setEnabled(true) { warnings.append($0) }
        XCTAssertEqual(controller.status, .requiresApproval)
        XCTAssertEqual(warnings.count, 1)

        controller.openLoginItemsSettings()
        XCTAssertTrue(mock.openedSettings)
    }
}
