import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

struct WhispyLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: WhispyActivityAttributes.self) { context in
            LockScreenLiveActivityCardView(
                startedAt: context.attributes.startedAt,
                committed: context.state.committedTail,
                partial: context.state.partialTail,
                isRecording: context.state.isRecording,
                isFinalizing: context.state.isFinalizing,
                audioLevel: context.state.audioLevel
            )
            .activityBackgroundTint(WhispyTheme.liveBlack)
            .activitySystemActionForegroundColor(WhispyTheme.liveBone)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    DynamicIslandExpandedLeadingView()
                }

                DynamicIslandExpandedRegion(.trailing) {
                    DynamicIslandExpandedTrailingView(startedAt: context.attributes.startedAt)
                }

                DynamicIslandExpandedRegion(.center) {
                    LiveWordTickerView(
                        committed: context.state.committedTail,
                        partial: context.state.partialTail,
                        isFinalizing: context.state.isFinalizing,
                        fontSize: 19
                    )
                    .padding(.horizontal, 4)
                }

                DynamicIslandExpandedRegion(.bottom) {
                    DynamicIslandExpandedBottomView(modelShortName: context.attributes.modelShortName)
                }
            } compactLeading: {
                DynamicIslandCompactLeadingView()
            } compactTrailing: {
                DynamicIslandCompactTrailingView(startedAt: context.attributes.startedAt)
            } minimal: {
                DynamicIslandMinimalGlyphView()
            }
            .keylineTint(WhispyTheme.liveEmber)
        }
    }
}
