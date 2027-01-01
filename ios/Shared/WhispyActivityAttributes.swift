import Foundation

#if canImport(ActivityKit)
import ActivityKit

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
        public var wavePhase: Double
        public var finalElapsedSeconds: Int?

        public init(
            committedTail: String = "",
            partialTail: String = "",
            hasLeadingTrim: Bool = false,
            wordCount: Int = 0,
            isRecording: Bool = true,
            isFinalizing: Bool = false,
            audioLevel: Float = 0,
            wavePhase: Double = 0,
            finalElapsedSeconds: Int? = nil
        ) {
            self.committedTail = committedTail
            self.partialTail = partialTail
            self.hasLeadingTrim = hasLeadingTrim
            self.wordCount = wordCount
            self.isRecording = isRecording
            self.isFinalizing = isFinalizing
            self.audioLevel = audioLevel
            self.wavePhase = wavePhase
            self.finalElapsedSeconds = finalElapsedSeconds
        }

        public static func from(
            stableText: String,
            unstableText: String,
            isRecording: Bool,
            isFinalizing: Bool,
            audioLevel: Float,
            wavePhase: Double = 0,
            finalElapsedSeconds: Int? = nil,
            maxCharacters: Int = 36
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
                audioLevel: audioLevel,
                wavePhase: wavePhase,
                finalElapsedSeconds: finalElapsedSeconds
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
