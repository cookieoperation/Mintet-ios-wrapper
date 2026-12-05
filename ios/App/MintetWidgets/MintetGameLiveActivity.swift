import ActivityKit
import SwiftUI
import WidgetKit

/// Dynamic Island + Lock Screen presentation for an ongoing Mintet game.
struct MintetGameLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: MintetGameActivityAttributes.self) { context in
            MintetGameLockScreenView(state: context.state)
                .activityBackgroundTint(Color(red: 0.04, green: 0.09, blue: 0.07))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        Text(gameEmoji(context.state.game))
                        Text(context.state.game)
                            .font(.caption)
                            .fontWeight(.semibold)
                    }
                }

                DynamicIslandExpandedRegion(.trailing) {
                    MintetTimerText(state: context.state)
                        .font(.system(.headline, design: .rounded).monospacedDigit())
                        .foregroundColor(.mint)
                }

                DynamicIslandExpandedRegion(.center) {
                    Text(context.state.status)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

                DynamicIslandExpandedRegion(.bottom) {
                    HStack(spacing: 14) {
                        Label("\(context.state.score) \(context.state.scoreLabel)", systemImage: "star.fill")
                        Label("\(context.state.players)", systemImage: "person.2.fill")

                        Spacer()

                        if let detail = context.state.detail, !detail.isEmpty {
                            Text(detail)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    .font(.caption2)
                }
            } compactLeading: {
                Text(gameEmoji(context.state.game))
            } compactTrailing: {
                MintetTimerText(state: context.state)
                    .font(.caption2.monospacedDigit())
                    .frame(maxWidth: 52)
            } minimal: {
                Text(gameEmoji(context.state.game))
            }
            .keylineTint(.mint)
        }
    }
}

private struct MintetGameLockScreenView: View {
    let state: MintetGameActivityAttributes.ContentState

    var body: some View {
        HStack(spacing: 12) {
            Text(gameEmoji(state.game))
                .font(.system(size: 34))

            VStack(alignment: .leading, spacing: 2) {
                Text(state.game)
                    .font(.headline)

                Text(state.status)
                    .font(.caption)
                    .foregroundColor(.secondary)

                if let detail = state.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption2)
                        .lineLimit(1)
                        .foregroundColor(.secondary)
                }
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 4) {
                MintetTimerText(state: state)
                    .font(.system(.title3, design: .rounded).monospacedDigit())
                    .foregroundColor(.mint)

                Text("\(state.score) \(state.scoreLabel)")
                    .font(.caption)
                    .fontWeight(.semibold)

                Text(state.players == 1 ? "1 player" : "\(state.players) players")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(14)
    }
}

/// Counts down by itself while the end date is in the future, so the app only
/// has to push when the game state actually changes.
private struct MintetTimerText: View {
    let state: MintetGameActivityAttributes.ContentState

    var body: some View {
        if let end = state.timerEndsAt, end > Date() {
            Text(timerInterval: Date()...max(end, Date().addingTimeInterval(1)), countsDown: true, showsHours: false)
        } else {
            Text(state.timer.isEmpty ? "--:--" : state.timer)
        }
    }
}

private func gameEmoji(_ game: String) -> String {
    game == "Money Quest" ? "🪙" : "🟡"
}
