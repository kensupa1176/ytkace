import ActivityKit
import SwiftUI
import WidgetKit

private let accent = Color(red: 1.0, green: 0.0, blue: 0.2)

@main
struct YTKACELiveActivityBundle: WidgetBundle {
    var body: some Widget {
        YTKACELiveActivity()
    }
}

private func symbol(_ kind: String, _ state: YTKACEActivityAttributes.ContentState) -> String {
    if kind == "download" {
        return state.finished ? "checkmark.circle.fill" : "arrow.down.circle.fill"
    }
    return state.playing ? "play.circle.fill" : "pause.circle.fill"
}

// Drawn from shapes, sized from the value on every update.
struct YTKACEBar: View {
    let value: Double
    let height: CGFloat
    var opacity: Double = 1.0

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.18))
                Capsule().fill(accent.opacity(opacity))
                    .frame(width: proxy.size.width * min(max(value, 0.0), 1.0))
            }
        }
        .frame(height: height)
    }
}

struct YTKACEProgressRow: View {
    let kind: String
    let state: YTKACEActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if kind == "playing", state.playing, let start = state.start, let end = state.end, end > start {
                // Runs on its own between updates.
                ProgressView(timerInterval: start...end, countsDown: false) {
                    EmptyView()
                } currentValueLabel: {
                    EmptyView()
                }
                .tint(accent)
            } else {
                YTKACEBar(value: state.finished ? 1.0 : state.progress, height: 5)
                // The video in progress, under the playlist's bar.
                if kind == "download", !state.finished, let item = state.item {
                    YTKACEBar(value: item, height: 2, opacity: 0.6)
                }
            }
            if !state.subtitle.isEmpty {
                Text(state.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

struct YTKACELockScreenView: View {
    let kind: String
    let state: YTKACEActivityAttributes.ContentState

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(accent)
                Image(systemName: symbol(kind, state))
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
            }
            .frame(width: 46, height: 46)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(state.header)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    if kind == "download", state.total > 1 {
                        Text("\(state.done)/\(state.total)")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Text(state.title)
                    .font(.headline)
                    .lineLimit(1)
                YTKACEProgressRow(kind: kind, state: state)
            }
        }
        .padding(14)
    }
}

struct YTKACELiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: YTKACEActivityAttributes.self) { context in
            YTKACELockScreenView(kind: context.attributes.kind, state: context.state)
                .activityBackgroundTint(Color.black.opacity(0.78))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let kind = context.attributes.kind
            let state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: symbol(kind, state))
                        .font(.title2)
                        .foregroundStyle(accent)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if kind == "download", state.total > 1 {
                        Text("\(state.done)/\(state.total)")
                            .font(.headline.monospacedDigit())
                    }
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(spacing: 2) {
                        Text(state.header)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Text(state.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    YTKACEProgressRow(kind: kind, state: state)
                }
            } compactLeading: {
                Image(systemName: symbol(kind, state))
                    .foregroundStyle(accent)
            } compactTrailing: {
                if kind == "download" {
                    if state.total > 1 {
                        Text("\(state.done)/\(state.total)")
                            .font(.caption2.monospacedDigit())
                    } else {
                        Text("\(Int((state.finished ? 1.0 : state.progress) * 100))%")
                            .font(.caption2.monospacedDigit())
                    }
                } else {
                    Image(systemName: state.playing ? "waveform" : "pause.fill")
                        .foregroundStyle(accent)
                }
            } minimal: {
                Image(systemName: symbol(kind, state))
                    .foregroundStyle(accent)
            }
        }
    }
}
