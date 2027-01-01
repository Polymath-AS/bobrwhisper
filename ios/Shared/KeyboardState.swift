import Foundation

public enum KeyboardStatus: Int, Codable, Equatable, Sendable {
    case idle = 0
    case recording = 1
    case transcribing = 2
    case formatting = 3
    case ready = 4
    case error = 5
}

public enum TranscriptPhase: Int, Codable, Equatable, Sendable {
    case recognizing = 0
    case cleaning = 1
    case final = 2
}

/// Structured live state exchanged atomically between the Whispy host app
/// and the WhispyKeyboard extension via the App Group container.
public struct SharedLiveSnapshot: Codable, Equatable, Sendable {
    public var sessionID: UInt64
    public var revision: UInt64
    public var stableText: String
    public var unstableText: String
    public var phase: TranscriptPhase
    public var isRecording: Bool
    public var statusRaw: Int
    public var audioLevel: Float
    public var warning: String?
    public var hostHeartbeatUnixMs: Int64
    public var selectedModelID: String?
    public var isModelLoaded: Bool
    public var keyboardFullAccessGranted: Bool
    public var keyboardLastSeenUnixMs: Int64
    public var lastTranscript: String
    public var updatedAtUnixMs: Int64

    private enum CodingKeys: String, CodingKey {
        case sessionID
        case revision
        case stableText
        case unstableText
        case phase
        case isRecording
        case statusRaw
        case audioLevel
        case warning
        case hostHeartbeatUnixMs
        case selectedModelID
        case isModelLoaded
        case keyboardFullAccessGranted
        case keyboardLastSeenUnixMs
        case lastTranscript
        case updatedAtUnixMs
    }

    public init(
        sessionID: UInt64 = 0,
        revision: UInt64 = 0,
        stableText: String = "",
        unstableText: String = "",
        phase: TranscriptPhase = .recognizing,
        isRecording: Bool = false,
        statusRaw: Int = KeyboardStatus.idle.rawValue,
        audioLevel: Float = 0,
        warning: String? = nil,
        hostHeartbeatUnixMs: Int64 = 0,
        selectedModelID: String? = nil,
        isModelLoaded: Bool = false,
        keyboardFullAccessGranted: Bool = false,
        keyboardLastSeenUnixMs: Int64 = 0,
        lastTranscript: String = "",
        updatedAtUnixMs: Int64 = SharedLiveSnapshot.nowUnixMs()
    ) {
        self.sessionID = sessionID
        self.revision = revision
        self.stableText = stableText
        self.unstableText = unstableText
        self.phase = phase
        self.isRecording = isRecording
        self.statusRaw = statusRaw
        self.audioLevel = audioLevel
        self.warning = warning
        self.hostHeartbeatUnixMs = hostHeartbeatUnixMs
        self.selectedModelID = selectedModelID
        self.isModelLoaded = isModelLoaded
        self.keyboardFullAccessGranted = keyboardFullAccessGranted
        self.keyboardLastSeenUnixMs = keyboardLastSeenUnixMs
        self.lastTranscript = lastTranscript
        self.updatedAtUnixMs = updatedAtUnixMs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sessionID = try container.decodeIfPresent(UInt64.self, forKey: .sessionID) ?? 0
        revision = try container.decodeIfPresent(UInt64.self, forKey: .revision) ?? 0
        stableText = try container.decodeIfPresent(String.self, forKey: .stableText) ?? ""
        unstableText = try container.decodeIfPresent(String.self, forKey: .unstableText) ?? ""
        phase = try container.decodeIfPresent(TranscriptPhase.self, forKey: .phase) ?? .recognizing
        isRecording = try container.decodeIfPresent(Bool.self, forKey: .isRecording) ?? false
        statusRaw = try container.decodeIfPresent(Int.self, forKey: .statusRaw) ?? KeyboardStatus.idle.rawValue
        audioLevel = try container.decodeIfPresent(Float.self, forKey: .audioLevel) ?? 0
        warning = try container.decodeIfPresent(String.self, forKey: .warning)
        hostHeartbeatUnixMs = try container.decodeIfPresent(Int64.self, forKey: .hostHeartbeatUnixMs) ?? 0
        selectedModelID = try container.decodeIfPresent(String.self, forKey: .selectedModelID)
        isModelLoaded = try container.decodeIfPresent(Bool.self, forKey: .isModelLoaded) ?? false
        keyboardFullAccessGranted = try container.decodeIfPresent(Bool.self, forKey: .keyboardFullAccessGranted) ?? false
        keyboardLastSeenUnixMs = try container.decodeIfPresent(Int64.self, forKey: .keyboardLastSeenUnixMs) ?? 0
        lastTranscript = try container.decodeIfPresent(String.self, forKey: .lastTranscript) ?? ""
        updatedAtUnixMs = try container.decodeIfPresent(Int64.self, forKey: .updatedAtUnixMs) ?? SharedLiveSnapshot.nowUnixMs()
    }

    public var fullText: String {
        stableText + unstableText
    }

    public var bestTranscriptText: String {
        let trimmedLast = lastTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedLast.isEmpty {
            return trimmedLast
        }
        return fullText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var status: KeyboardStatus {
        KeyboardStatus(rawValue: statusRaw) ?? .idle
    }

    public var canRecord: Bool {
        isModelLoaded && selectedModelID != nil
    }

    /// True when the host app recently pulsed a heartbeat (or is actively
    /// recording in background audio mode), meaning Darwin commands will be
    /// handled immediately without switching apps.
    public func isHostWarm(
        nowUnixMs: Int64 = SharedLiveSnapshot.nowUnixMs(),
        thresholdMs: Int64 = 4_000
    ) -> Bool {
        guard hostHeartbeatUnixMs > 0 else { return false }
        let delta = nowUnixMs - hostHeartbeatUnixMs
        return delta >= -5_000 && delta <= thresholdMs
    }

    public static func nowUnixMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000.0)
    }
}

/// Pure, testable state machine for the keyboard's hybrid dictation keycap:
/// - Touch down starts recording immediately.
/// - Hold >= `holdThresholdSeconds` (0.35 s) and release stops & finalizes.
/// - Quick tap < `holdThresholdSeconds` and release locks into hands-free mode
///   until tapped once more.
/// - Drag left or up >= `cancelDragDistance` (45 pt) while holding enters
///   `cancelling` and cancels cleanly on release.
public struct KeyboardDictationGesture: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case idle
        case pressing
        case holding
        case locked
        case cancelling
    }

    public enum Effect: Equatable, Sendable {
        case none
        case startRecording
        case stopRecording
        case cancelRecording
        case enterCancelZone
        case exitCancelZone
    }

    public static let defaultHoldThresholdSeconds: TimeInterval = 0.35
    public static let defaultCancelDragDistance: Double = 45.0

    public let holdThresholdSeconds: TimeInterval
    public let cancelDragDistance: Double

    public private(set) var state: State = .idle
    private var touchDownTimestamp: TimeInterval?

    public init(
        holdThresholdSeconds: TimeInterval = defaultHoldThresholdSeconds,
        cancelDragDistance: Double = defaultCancelDragDistance
    ) {
        self.holdThresholdSeconds = holdThresholdSeconds
        self.cancelDragDistance = cancelDragDistance
    }

    public mutating func touchDown(at timestamp: TimeInterval) -> Effect {
        switch state {
        case .idle:
            touchDownTimestamp = timestamp
            state = .pressing
            return .startRecording
        case .locked:
            touchDownTimestamp = timestamp
            return .none
        case .pressing, .holding, .cancelling:
            return .none
        }
    }

    @discardableResult
    public mutating func holdTimerFired(at timestamp: TimeInterval) -> Effect {
        guard state == .pressing else {
            return .none
        }
        if hasReachedHoldThreshold(at: timestamp) {
            state = .holding
        }
        return .none
    }

    public mutating func dragChanged(
        translationX: Double,
        translationY: Double,
        at timestamp: TimeInterval
    ) -> Effect {
        guard state == .pressing || state == .holding || state == .cancelling else {
            return .none
        }

        let left = max(0.0, -translationX)
        let up = max(0.0, -translationY)
        let inCancelZone = hypot(left, up) >= cancelDragDistance

        if inCancelZone {
            if state != .cancelling {
                state = .cancelling
                return .enterCancelZone
            }
            return .none
        }

        let activeHoldState: State = (touchDownTimestamp == nil || hasReachedHoldThreshold(at: timestamp))
            ? .holding
            : .pressing

        if state == .cancelling {
            state = activeHoldState
            return .exitCancelZone
        }

        if state == .pressing && activeHoldState == .holding {
            state = .holding
        }

        return .none
    }

    public mutating func touchUp(at timestamp: TimeInterval) -> Effect {
        let reachedHold = hasReachedHoldThreshold(at: timestamp)
        touchDownTimestamp = nil

        switch state {
        case .idle:
            return .none
        case .pressing:
            if reachedHold {
                state = .idle
                return .stopRecording
            }
            state = .locked
            return .none
        case .holding:
            state = .idle
            return .stopRecording
        case .cancelling:
            state = .idle
            return .cancelRecording
        case .locked:
            state = .idle
            return .stopRecording
        }
    }

    private func hasReachedHoldThreshold(at timestamp: TimeInterval) -> Bool {
        guard let down = touchDownTimestamp else { return false }
        return (timestamp - down) + 1e-6 >= holdThresholdSeconds
    }

    public mutating func reset() {
        state = .idle
        touchDownTimestamp = nil
    }

    public mutating func syncHostRecording(isRecording: Bool, wasRecording: Bool) {
        if isRecording {
            if state == .idle {
                state = .locked
            }
        } else {
            if state == .locked || wasRecording {
                state = .idle
                touchDownTimestamp = nil
            }
        }
    }
}

/// Pure, testable prefix-diff live insertion engine for `UITextDocumentProxy`.
///
/// Tracks only the text inserted during the active dictation session. Before
/// revising any unstable tail, it verifies `documentContextBeforeInput` still
/// matches what this tracker inserted; if the user moved the cursor or edited
/// the field manually, it permanently detaches live replacement for that
/// session and exposes a one-tap insert fallback instead of corrupting text.
public struct LiveInsertionTracker: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case none
        case edit(deleteBackwardCount: Int, insertText: String)
        case detached(availableText: String)
    }

    public private(set) var activeSessionID: UInt64 = 0
    public private(set) var lastRevision: UInt64 = 0
    public private(set) var appliedText: String = ""
    public private(set) var isDetached: Bool = false
    public private(set) var pendingInsertText: String?
    public private(set) var lastCommittedText: String?

    public init() {}

    public mutating func reset() {
        activeSessionID = 0
        lastRevision = 0
        appliedText = ""
        isDetached = false
        pendingInsertText = nil
        lastCommittedText = nil
    }

    public mutating func markManualInsertCompleted(insertedText: String? = nil) {
        let committed = insertedText ?? pendingInsertText
        pendingInsertText = nil
        appliedText = ""
        isDetached = false
        activeSessionID = 0
        lastRevision = 0
        if let committed, !committed.isEmpty {
            lastCommittedText = committed
        } else {
            lastCommittedText = nil
        }
    }

    public func canUndoLastCommit(documentContextBeforeInput: String?) -> Bool {
        guard let committed = lastCommittedText, !committed.isEmpty,
              let before = documentContextBeforeInput else {
            return false
        }
        return before.hasSuffix(committed)
    }

    /// Returns the number of `deleteBackward()` operations needed to remove
    /// `lastCommittedText` if it still sits immediately before the cursor,
    /// clearing `lastCommittedText` so each commit can only be undone once.
    public mutating func consumeUndoLastCommit(documentContextBeforeInput: String?) -> Int? {
        guard canUndoLastCommit(documentContextBeforeInput: documentContextBeforeInput),
              let committed = lastCommittedText else {
            return nil
        }
        lastCommittedText = nil
        return committed.count
    }

    public mutating func apply(
        snapshot: SharedLiveSnapshot,
        documentContextBeforeInput: String?
    ) -> Action {
        let targetText = snapshot.fullText
        guard snapshot.sessionID != 0 else {
            return .none
        }

        // New recording session: start fresh.
        if snapshot.sessionID != activeSessionID {
            activeSessionID = snapshot.sessionID
            lastRevision = 0
            appliedText = ""
            isDetached = false
            pendingInsertText = nil
            lastCommittedText = nil
        }

        // Ignore duplicate or out-of-order revisions.
        guard snapshot.revision > lastRevision else {
            return .none
        }

        if targetText.isEmpty && appliedText.isEmpty {
            lastRevision = snapshot.revision
            if snapshot.phase == .final {
                finishSession(committedText: nil)
            }
            return .none
        }

        if isDetached {
            lastRevision = snapshot.revision
            let trimmed = targetText.trimmingCharacters(in: .whitespacesAndNewlines)
            pendingInsertText = trimmed.isEmpty ? nil : targetText
            if snapshot.phase == .final {
                activeSessionID = 0
                lastRevision = 0
                appliedText = ""
            }
            return trimmed.isEmpty ? .none : .detached(availableText: targetText)
        }

        // Verify ownership of previously inserted text before deleting anything.
        if !appliedText.isEmpty {
            guard Self.contextMatchesAppliedTail(
                appliedText: appliedText,
                documentContextBeforeInput: documentContextBeforeInput
            ) else {
                isDetached = true
                lastRevision = snapshot.revision
                pendingInsertText = targetText.isEmpty ? nil : targetText
                if snapshot.phase == .final {
                    activeSessionID = 0
                    lastRevision = 0
                    appliedText = ""
                }
                return targetText.isEmpty ? .none : .detached(availableText: targetText)
            }
        }

        let commonCount = Self.commonPrefixCharacterCount(appliedText, targetText)
        let deleteCount = appliedText.count - commonCount
        let insertSuffix = String(targetText.dropFirst(commonCount))

        // Guard against deleting beyond what UITextDocumentProxy can observe
        // when the context window is shorter than appliedText.
        if deleteCount > 0, let before = documentContextBeforeInput, deleteCount > before.count {
            isDetached = true
            lastRevision = snapshot.revision
            pendingInsertText = targetText
            return .detached(availableText: targetText)
        }

        lastRevision = snapshot.revision
        appliedText = targetText

        if snapshot.phase == .final {
            finishSession(committedText: targetText.isEmpty ? nil : targetText)
        }

        if deleteCount == 0 && insertSuffix.isEmpty {
            return .none
        }
        return .edit(deleteBackwardCount: deleteCount, insertText: insertSuffix)
    }

    private mutating func finishSession(committedText: String?) {
        activeSessionID = 0
        lastRevision = 0
        appliedText = ""
        isDetached = false
        pendingInsertText = nil
        lastCommittedText = committedText
    }

    private static func contextMatchesAppliedTail(
        appliedText: String,
        documentContextBeforeInput: String?
    ) -> Bool {
        guard let before = documentContextBeforeInput, !before.isEmpty else {
            return false
        }
        if appliedText.count <= before.count {
            return before.hasSuffix(appliedText)
        }
        // Proxy truncated long text before cursor: check the visible suffix aligns.
        return appliedText.hasSuffix(before)
    }

    private static func commonPrefixCharacterCount(_ lhs: String, _ rhs: String) -> Int {
        var count = 0
        var li = lhs.startIndex
        var ri = rhs.startIndex
        while li < lhs.endIndex && ri < rhs.endIndex && lhs[li] == rhs[ri] {
            count += 1
            li = lhs.index(after: li)
            ri = rhs.index(after: ri)
        }
        return count
    }
}

/// Pure, testable formatter producing right-anchored word ticker windows for
/// Dynamic Island, Lock Screen Live Activities, and the Keyboard live strip.
/// New words enter from the right and older words drop cleanly off the left edge.
public enum LiveTickerFormatter {
    public struct TickerWindow: Equatable, Sendable {
        public let committed: String
        public let partial: String
        public let hasLeadingTrim: Bool
        public let wordCount: Int

        public init(
            committed: String,
            partial: String,
            hasLeadingTrim: Bool,
            wordCount: Int
        ) {
            self.committed = committed
            self.partial = partial
            self.hasLeadingTrim = hasLeadingTrim
            self.wordCount = wordCount
        }

        public var isEmpty: Bool {
            committed.isEmpty && partial.isEmpty
        }

        public var combined: String {
            committed + partial
        }
    }

    /// Slices the trailing `maxCharacters` window of `stableText + unstableText`
    /// while preserving word boundaries when possible and maintaining the exact
    /// committed-vs-partial split so streaming words render at 45% opacity.
    public static func format(
        stableText: String,
        unstableText: String,
        maxCharacters: Int = 44
    ) -> TickerWindow {
        let normalizedStable = collapseNewlines(stableText)
        let normalizedUnstable = collapseNewlines(unstableText)
        let full = normalizedStable + normalizedUnstable
        let trimmedFull = full.trimmingCharacters(in: .whitespacesAndNewlines)
        let totalWords = countWords(in: trimmedFull)

        guard !trimmedFull.isEmpty else {
            return TickerWindow(committed: "", partial: "", hasLeadingTrim: false, wordCount: 0)
        }

        let budget = max(8, maxCharacters)
        let fullCount = full.count
        let stableCount = normalizedStable.count

        guard fullCount > budget else {
            let leadingSpaces = full.prefix { $0 == " " }.count
            let startOffset = min(leadingSpaces, fullCount)
            let (committed, partial) = slice(
                full: full,
                stableCount: stableCount,
                fromOffset: startOffset
            )
            return TickerWindow(
                committed: committed,
                partial: partial,
                hasLeadingTrim: false,
                wordCount: totalWords
            )
        }

        var cutOffset = fullCount - budget
        let cutIndex = full.index(full.startIndex, offsetBy: cutOffset)

        // Advance past a split word to the next whitespace boundary if it keeps
        // a meaningful trailing tail (at least ~35% of the window).
        if cutOffset > 0 {
            let prevIndex = full.index(before: cutIndex)
            if full[prevIndex] != " " && full[cutIndex] != " " {
                if let nextSpace = full[cutIndex...].firstIndex(of: " ") {
                    let afterSpace = full.index(after: nextSpace)
                    let remaining = full.distance(from: afterSpace, to: full.endIndex)
                    if remaining >= max(6, budget / 3) {
                        cutOffset = full.distance(from: full.startIndex, to: afterSpace)
                    }
                }
            }
        }

        // Skip leading whitespace at the cut point.
        var startIndex = full.index(full.startIndex, offsetBy: cutOffset)
        while startIndex < full.endIndex && full[startIndex] == " " {
            startIndex = full.index(after: startIndex)
            cutOffset += 1
        }

        let (committed, partial) = slice(
            full: full,
            stableCount: stableCount,
            fromOffset: cutOffset
        )

        return TickerWindow(
            committed: committed,
            partial: partial,
            hasLeadingTrim: cutOffset > 0,
            wordCount: totalWords
        )
    }

    /// Compact single-tail string for tight Dynamic Island or keyboard strip slots.
    public static func compactTail(
        stableText: String,
        unstableText: String,
        maxCharacters: Int = 16
    ) -> String {
        let window = format(
            stableText: stableText,
            unstableText: unstableText,
            maxCharacters: maxCharacters
        )
        return window.combined.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Compact committed-vs-partial trailing window for the Compact Dynamic Island slot.
    public static func compactWindow(
        stableText: String,
        unstableText: String,
        maxCharacters: Int = 22
    ) -> TickerWindow {
        format(
            stableText: stableText,
            unstableText: unstableText,
            maxCharacters: maxCharacters
        )
    }

    public static func countWords(in text: String) -> Int {
        text.split { $0.isWhitespace || $0.isNewline }.count
    }

    private static func collapseNewlines(_ input: String) -> String {
        input
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    private static func slice(
        full: String,
        stableCount: Int,
        fromOffset startOffset: Int
    ) -> (committed: String, partial: String) {
        let clampedStart = min(max(0, startOffset), full.count)
        let startIdx = full.index(full.startIndex, offsetBy: clampedStart)
        let splitOffset = max(clampedStart, min(stableCount, full.count))
        let splitIdx = full.index(full.startIndex, offsetBy: splitOffset)

        let committed = String(full[startIdx..<splitIdx])
        let partial = String(full[splitIdx..<full.endIndex])
        return (committed, partial)
    }
}
