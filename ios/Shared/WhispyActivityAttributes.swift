import Foundation

#if canImport(ActivityKit)
import ActivityKit
#endif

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

#if canImport(ActivityKit)
@available(iOS 16.1, *)
public struct WhispyActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable, Sendable {
        public var committedTail: String
        public var partialTail: String
        public var hasLeadingTrim: Bool
        public var wordCount: Int
        public var isRecording: Bool
        public var isFinalizing: Bool
        public var audioLevel: Float

        public init(
            committedTail: String = "",
            partialTail: String = "",
            hasLeadingTrim: Bool = false,
            wordCount: Int = 0,
            isRecording: Bool = true,
            isFinalizing: Bool = false,
            audioLevel: Float = 0
        ) {
            self.committedTail = committedTail
            self.partialTail = partialTail
            self.hasLeadingTrim = hasLeadingTrim
            self.wordCount = wordCount
            self.isRecording = isRecording
            self.isFinalizing = isFinalizing
            self.audioLevel = audioLevel
        }

        public static func from(
            stableText: String,
            unstableText: String,
            isRecording: Bool,
            isFinalizing: Bool,
            audioLevel: Float,
            maxCharacters: Int = 44
        ) -> ContentState {
            let window = LiveTickerFormatter.format(
                stableText: stableText,
                unstableText: unstableText,
                maxCharacters: maxCharacters
            )
            return ContentState(
                committedTail: window.committed,
                partialTail: window.partial,
                hasLeadingTrim: window.hasLeadingTrim,
                wordCount: window.wordCount,
                isRecording: isRecording,
                isFinalizing: isFinalizing,
                audioLevel: audioLevel
            )
        }
    }

    public var modelShortName: String
    public var languageCode: String
    public var startedAt: Date

    public init(
        modelShortName: String,
        languageCode: String = "EN",
        startedAt: Date = Date()
    ) {
        self.modelShortName = modelShortName
        self.languageCode = languageCode
        self.startedAt = startedAt
    }
}
#endif
