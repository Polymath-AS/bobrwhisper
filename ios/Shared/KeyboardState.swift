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
    public var updatedAtUnixMs: Int64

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
        self.updatedAtUnixMs = updatedAtUnixMs
    }

    public var fullText: String {
        stableText + unstableText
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

    public init() {}

    public mutating func reset() {
        activeSessionID = 0
        lastRevision = 0
        appliedText = ""
        isDetached = false
        pendingInsertText = nil
    }

    public mutating func markManualInsertCompleted() {
        pendingInsertText = nil
        appliedText = ""
        isDetached = false
        activeSessionID = 0
        lastRevision = 0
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
        }

        // Ignore duplicate or out-of-order revisions.
        guard snapshot.revision > lastRevision else {
            return .none
        }

        if targetText.isEmpty && appliedText.isEmpty {
            lastRevision = snapshot.revision
            if snapshot.phase == .final {
                finishSession()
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
            finishSession()
        }

        if deleteCount == 0 && insertSuffix.isEmpty {
            return .none
        }
        return .edit(deleteBackwardCount: deleteCount, insertText: insertSuffix)
    }

    private mutating func finishSession() {
        activeSessionID = 0
        lastRevision = 0
        appliedText = ""
        isDetached = false
        pendingInsertText = nil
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
