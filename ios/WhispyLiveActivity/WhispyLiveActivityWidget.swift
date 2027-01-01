import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

struct WhispyLiveActivityWidget: Widget {
    private static let openAppURL = URL(string: "whispy://open")

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: WhispyActivityAttributes.self) { context in
            LockScreenLiveActivityCardView(
                startedAt: context.attributes.startedAt,
                committed: context.state.committedTail,
                partial: context.state.partialTail,
                isRecording: context.state.isRecording,
                isFinalizing: context.state.isFinalizing,
                audioLevel: context.state.audioLevel,
                wavePhase: context.state.wavePhase,
                finalElapsedSeconds: context.state.finalElapsedSeconds
            )
            .widgetURL(Self.openAppURL)
            .activityBackgroundTint(WhispyTheme.liveBlack)
            .activitySystemActionForegroundColor(WhispyTheme.liveBone)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    DynamicIslandExpandedLeadingView(
                        audioLevel: context.state.audioLevel,
                        isRecording: context.state.isRecording,
                        wavePhase: context.state.wavePhase
                    )
                }

                DynamicIslandExpandedRegion(.trailing) {
                    DynamicIslandExpandedTrailingView(
                        startedAt: context.attributes.startedAt,
                        isRecording: context.state.isRecording,
                        isFinalizing: context.state.isFinalizing,
                        finalElapsedSeconds: context.state.finalElapsedSeconds
                    )
                }

                DynamicIslandExpandedRegion(.bottom) {
                    DynamicIslandExpandedBottomView(
                        modelShortName: context.attributes.modelShortName,
                        committed: context.state.committedTail,
                        partial: context.state.partialTail,
                        isRecording: context.state.isRecording,
                        isFinalizing: context.state.isFinalizing,
                        audioLevel: context.state.audioLevel,
                        wavePhase: context.state.wavePhase
                    )
                }
            } compactLeading: {
                DynamicIslandCompactLeadingView(
                    committed: context.state.committedTail,
                    partial: context.state.partialTail,
                    audioLevel: context.state.audioLevel,
                    isRecording: context.state.isRecording,
                    isFinalizing: context.state.isFinalizing,
                    wavePhase: context.state.wavePhase
                )
            } compactTrailing: {
                DynamicIslandCompactTrailingView(
                    startedAt: context.attributes.startedAt,
                    committed: context.state.committedTail,
                    partial: context.state.partialTail,
                    isRecording: context.state.isRecording,
                    isFinalizing: context.state.isFinalizing,
                    finalElapsedSeconds: context.state.finalElapsedSeconds
                )
            } minimal: {
                DynamicIslandMinimalGlyphView(
                    audioLevel: context.state.audioLevel,
                    isRecording: context.state.isRecording,
                    wavePhase: context.state.wavePhase
                )
            }
            .widgetURL(Self.openAppURL)
            .keylineTint(context.state.isRecording ? WhispyTheme.liveEmber : WhispyTheme.ready)
        }
    }
}
