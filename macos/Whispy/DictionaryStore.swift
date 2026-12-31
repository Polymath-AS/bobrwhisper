import Foundation

/// A single entry in `dictionary.txt`.
///
/// Supports three forms:
/// - Plain vocabulary phrase: `Whispy` (or `* Whispy`)
/// - Word replacement rule: `spoken -> replacement` (or `* spoken -> replacement`)
/// - Voice snippet rule: `trigger => expansion` (or `* trigger => expansion`)
struct DictionaryEntry: Identifiable, Equatable, Hashable {
    enum RuleKind: Equatable, Hashable {
        case vocabulary
        case replacement
        case snippet
    }

    struct ParsedRule: Equatable, Hashable {
        let kind: RuleKind
        let trigger: String?
        let target: String?
    }

    let id: UUID
    var phrase: String
    var isStarred: Bool

    init(id: UUID = UUID(), phrase: String, isStarred: Bool = false) {
        self.id = id
        self.phrase = phrase
        self.isStarred = isStarred
    }

    var parsedRule: ParsedRule {
        Self.parseRule(phrase) ?? ParsedRule(kind: .vocabulary, trigger: nil, target: nil)
    }

    var kind: RuleKind { parsedRule.kind }
    var trigger: String? { parsedRule.trigger }
    var target: String? { parsedRule.target }

    /// The token injected into Whisper/TinyASR's 768-byte decoder bias prompt:
    /// the replacement target for `->` / `=>` rules, or the whole phrase for
    /// plain vocabulary entries (matching `src/DictionaryStore.zig`).
    var promptPhrase: String {
        target ?? phrase
    }

    /// Display label using a clean `→` arrow for replacement and snippet chips.
    var displayLabel: String {
        if let trigger, let target {
            return "\(trigger) → \(target)"
        }
        return phrase
    }

    /// Parses `phrase` into a vocabulary term, `->` replacement, or `=>` snippet.
    /// Returns `nil` if an arrow separator is present with an empty left or right side.
    static func parseRule(_ raw: String) -> ParsedRule? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let snippetRange = trimmed.range(of: "=>")
        let replaceRange = trimmed.range(of: "->")

        let chosen: (kind: RuleKind, range: Range<String.Index>)?
        switch (snippetRange, replaceRange) {
        case let (.some(s), .some(r)):
            chosen = s.lowerBound <= r.lowerBound ? (.snippet, s) : (.replacement, r)
        case let (.some(s), .none):
            chosen = (.snippet, s)
        case let (.none, .some(r)):
            chosen = (.replacement, r)
        case (.none, .none):
            chosen = nil
        }

        guard let (kind, range) = chosen else {
            return ParsedRule(kind: .vocabulary, trigger: nil, target: nil)
        }

        let lhs = trimmed[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let rhs = trimmed[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lhs.isEmpty, !rhs.isEmpty else {
            return nil
        }
        return ParsedRule(kind: kind, trigger: lhs, target: rhs)
    }

    /// Canonical serialized form for a validated rule (`lhs -> rhs` / `lhs => rhs`).
    static func canonicalPhrase(for raw: String) -> String? {
        guard let parsed = parseRule(raw) else { return nil }
        switch parsed.kind {
        case .vocabulary:
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        case .replacement:
            guard let trigger = parsed.trigger, let target = parsed.target else { return nil }
            return "\(trigger) -> \(target)"
        case .snippet:
            guard let trigger = parsed.trigger, let target = parsed.target else { return nil }
            return "\(trigger) => \(target)"
        }
    }
}

/// Pure, round-trip-preserving model of `~/.whispy/models/dictionary.txt`.
///
/// Mirrors the parsing and prompt-budget semantics of `src/DictionaryStore.zig`:
/// - `#` lines and blank lines are preserved across edits.
/// - Lines starting with `*` are starred and emitted first in the decoder prompt.
/// - Lines with `->` (word replacement) or `=>` (voice snippet) preserve both
///   sides on disk while biasing the decoder with the target phrase.
/// - The initial-prompt budget is capped at 768 UTF-8 bytes (`", "`-joined).
struct DictionaryDocument: Equatable {
    static let maxPromptBytes = 768

    enum Line: Equatable {
        case comment(String)
        case blank
        case entry(DictionaryEntry)
    }

    struct PromptBudget: Equatable {
        let usedBytes: Int
        let maxBytes: Int
        let includedCount: Int
        let totalCount: Int
        let promptPreview: String

        var truncatedCount: Int {
            max(0, totalCount - includedCount)
        }

        var fraction: Double {
            guard maxBytes > 0 else { return 0 }
            return min(1.0, Double(usedBytes) / Double(maxBytes))
        }

        var isNearLimit: Bool {
            usedBytes >= Int(Double(maxBytes) * 0.85)
        }

        var isOverBudget: Bool {
            truncatedCount > 0
        }
    }

    private(set) var lines: [Line]

    init(lines: [Line] = []) {
        self.lines = lines
    }

    static func parse(_ content: String) -> DictionaryDocument {
        guard !content.isEmpty else { return DictionaryDocument() }

        var rawLines = content.components(separatedBy: "\n")
        if rawLines.last == "" {
            rawLines.removeLast()
        }

        var parsed: [Line] = []
        parsed.reserveCapacity(rawLines.count)

        for raw in rawLines {
            let lineWithoutCR = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
            let trimmed = lineWithoutCR.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                parsed.append(.blank)
                continue
            }
            if trimmed.hasPrefix("#") {
                parsed.append(.comment(lineWithoutCR))
                continue
            }
            if trimmed.hasPrefix("*") {
                let body = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
                if !body.isEmpty {
                    parsed.append(.entry(DictionaryEntry(phrase: body, isStarred: true)))
                }
            } else {
                parsed.append(.entry(DictionaryEntry(phrase: trimmed, isStarred: false)))
            }
        }

        return DictionaryDocument(lines: parsed)
    }

    func serialize() -> String {
        guard !lines.isEmpty else { return "" }
        let serializedLines = lines.map { line -> String in
            switch line {
            case .comment(let text):
                return text
            case .blank:
                return ""
            case .entry(let entry):
                return entry.isStarred ? "* \(entry.phrase)" : entry.phrase
            }
        }
        return serializedLines.joined(separator: "\n") + "\n"
    }

    /// All entries in file order.
    var entries: [DictionaryEntry] {
        lines.compactMap { line in
            if case .entry(let entry) = line { return entry }
            return nil
        }
    }

    /// Starred entries first (preserving relative order), then unstarred entries.
    /// Matches `DictionaryStore.loadFromModelsDir` in `src/DictionaryStore.zig`.
    var orderedEntriesForPrompt: [DictionaryEntry] {
        var starred: [DictionaryEntry] = []
        var regular: [DictionaryEntry] = []
        for entry in entries {
            if entry.isStarred {
                starred.append(entry)
            } else {
                regular.append(entry)
            }
        }
        return starred + regular
    }

    var starredCount: Int {
        entries.reduce(0) { $0 + ($1.isStarred ? 1 : 0) }
    }

    /// Compute exact UTF-8 prompt bytes and which entries fit under the 768-byte cap.
    func promptBudget(maxBytes: Int = DictionaryDocument.maxPromptBytes) -> PromptBudget {
        let ordered = orderedEntriesForPrompt
        var prompt = ""
        var usedBytes = 0
        var included = 0

        for entry in ordered {
            let token = entry.promptPhrase
            let phraseBytes = token.utf8.count
            guard phraseBytes > 0 else { continue }
            let sepBytes = included == 0 ? 0 : 2
            if usedBytes + sepBytes + phraseBytes > maxBytes {
                break
            }
            if sepBytes > 0 {
                prompt.append(", ")
            }
            prompt.append(token)
            usedBytes += sepBytes + phraseBytes
            included += 1
        }

        return PromptBudget(
            usedBytes: usedBytes,
            maxBytes: maxBytes,
            includedCount: included,
            totalCount: ordered.count,
            promptPreview: prompt
        )
    }

    /// Returns the IDs of entries that fit inside the current prompt budget.
    func includedEntryIDs(maxBytes: Int = DictionaryDocument.maxPromptBytes) -> Set<UUID> {
        let ordered = orderedEntriesForPrompt
        var usedBytes = 0
        var ids: Set<UUID> = []

        for entry in ordered {
            let phraseBytes = entry.promptPhrase.utf8.count
            guard phraseBytes > 0 else { continue }
            let sepBytes = ids.isEmpty ? 0 : 2
            if usedBytes + sepBytes + phraseBytes > maxBytes {
                break
            }
            usedBytes += sepBytes + phraseBytes
            ids.insert(entry.id)
        }
        return ids
    }

    /// Add a phrase, replacement (`spoken -> replacement`), or snippet (`trigger => snippet`),
    /// ignoring empty/whitespace, malformed empty-side arrows, or case-insensitive duplicates.
    @discardableResult
    mutating func add(phrase rawPhrase: String, starred: Bool = false) -> Bool {
        let cleaned = rawPhrase
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty,
              !cleaned.hasPrefix("#"),
              !cleaned.hasPrefix("*"),
              let parsed = DictionaryEntry.parseRule(cleaned),
              let canonical = DictionaryEntry.canonicalPhrase(for: cleaned) else {
            return false
        }

        let normalized = canonical.lowercased()
        let normalizedTrigger = parsed.trigger?.lowercased()
        if entries.contains(where: { existing in
            if existing.phrase.lowercased() == normalized { return true }
            if let normalizedTrigger,
               let existingTrigger = existing.trigger?.lowercased(),
               existing.kind == parsed.kind,
               existingTrigger == normalizedTrigger {
                return true
            }
            return false
        }) {
            return false
        }

        lines.append(.entry(DictionaryEntry(phrase: canonical, isStarred: starred)))
        return true
    }

    @discardableResult
    mutating func remove(id: UUID) -> Bool {
        guard let index = lines.firstIndex(where: { line in
            if case .entry(let entry) = line { return entry.id == id }
            return false
        }) else {
            return false
        }
        lines.remove(at: index)
        return true
    }

    @discardableResult
    mutating func toggleStar(id: UUID) -> Bool {
        guard let index = lines.firstIndex(where: { line in
            if case .entry(let entry) = line { return entry.id == id }
            return false
        }) else {
            return false
        }
        if case .entry(var entry) = lines[index] {
            entry.isStarred.toggle()
            lines[index] = .entry(entry)
            return true
        }
        return false
    }
}

/// Observable store backed by `~/.whispy/models/dictionary.txt`.
///
/// The Zig core automatically reloads `dictionary.txt` on every recording start,
/// so persisting changes atomically here takes effect immediately on the next
/// utterance without restarting or reloading models.
final class DictionaryStore: ObservableObject {
    @Published private(set) var document: DictionaryDocument = DictionaryDocument()
    @Published private(set) var lastError: String?

    let fileURL: URL

    static var defaultFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".whispy/models/dictionary.txt")
    }

    init(fileURL: URL = DictionaryStore.defaultFileURL) {
        self.fileURL = fileURL
        reload()
    }

    var entries: [DictionaryEntry] {
        document.orderedEntriesForPrompt
    }

    var budget: DictionaryDocument.PromptBudget {
        document.promptBudget()
    }

    var includedEntryIDs: Set<UUID> {
        document.includedEntryIDs()
    }

    func reload() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            document = DictionaryDocument()
            lastError = nil
            return
        }
        do {
            let content = try String(contentsOf: fileURL, encoding: .utf8)
            document = DictionaryDocument.parse(content)
            lastError = nil
        } catch {
            lastError = "Could not read dictionary.txt: \(error.localizedDescription)"
        }
    }

    @discardableResult
    func addPhrase(_ phrase: String, starred: Bool = false) -> Bool {
        guard document.add(phrase: phrase, starred: starred) else { return false }
        save()
        return true
    }

    func removeEntry(id: UUID) {
        guard document.remove(id: id) else { return }
        save()
    }

    func toggleStar(id: UUID) {
        guard document.toggleStar(id: id) else { return }
        save()
    }

    func ensureFileExistsForEditing() {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            let starter = """
            # Whispy custom vocabulary, replacements, and snippets (one rule per line)
            # Prefix high-priority names or terms with * to keep them first in the 768-byte decoder prompt.
            # Use -> to replace a word (e.g. whisky -> Whispy), or => for a snippet (e.g. my email => hello@example.com).
            """
            try? (starter + "\n").write(to: fileURL, atomically: true, encoding: .utf8)
            reload()
        }
    }

    private func save() {
        let dir = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let content = document.serialize()
            try content.write(to: fileURL, atomically: true, encoding: .utf8)
            lastError = nil
        } catch {
            lastError = "Could not save dictionary.txt: \(error.localizedDescription)"
        }
    }
}
