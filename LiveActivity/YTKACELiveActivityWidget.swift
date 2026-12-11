import ActivityKit
import AppIntents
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
        if state.finished { return "checkmark.circle.fill" }
        return state.paused == true ? "pause.circle.fill" : "arrow.down.circle.fill"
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

private let japanese = Locale.preferredLanguages.first?.hasPrefix("ja") ?? false

private func text(_ english: String, _ japaneseText: String) -> String {
    japanese ? japaneseText : english
}

// Pause or resume, and stop everything.
struct YTKACEDownloadButtons: View {
    let state: YTKACEActivityAttributes.ContentState

    var body: some View {
        HStack(spacing: 8) {
            if state.paused == true {
                Button(intent: YTKACEResumeDownloadsIntent()) {
                    Label(text("Resume", "再開"), systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .tint(accent)
            } else {
                Button(intent: YTKACEPauseDownloadsIntent()) {
                    Label(text("Pause", "一時停止"), systemImage: "pause.fill")
                        .frame(maxWidth: .infinity)
                }
                .tint(.white)
            }
            Button(intent: YTKACEStopDownloadsIntent()) {
                Label(text("Stop", "停止"), systemImage: "stop.fill")
                    .frame(maxWidth: .infinity)
            }
            .tint(.red)
        }
        .buttonStyle(.bordered)
        .font(.caption.weight(.semibold))
        .labelStyle(.titleAndIcon)
    }
}

private func skipSymbol(_ base: String, _ seconds: Int) -> String {
    [5, 10, 15, 30, 45, 60, 75, 90].contains(seconds) ? "\(base).\(seconds)" : base
}

private func speedText(_ speed: Double) -> String {
    let text = String(format: "%.2f", speed)
        .replacingOccurrences(of: #"\.?0+$"#, with: "", options: .regularExpression)
    return text + "x"
}

// Skip back, play or pause, skip forward, and the speed with − and + on
// each side of it (tapping the speed goes to 1x and back), for what's playing.
struct YTKACEPlaybackButtons: View {
    let state: YTKACEActivityAttributes.ContentState

    var body: some View {
        let skip = state.skip ?? 10
        HStack(spacing: 6) {
            Button(intent: YTKACESkipBackIntent()) {
                Image(systemName: skipSymbol("gobackward", skip)).frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            Button(intent: YTKACEPlayPauseIntent()) {
                Image(systemName: state.playing ? "pause.fill" : "play.fill").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            Button(intent: YTKACESkipForwardIntent()) {
                Image(systemName: skipSymbol("goforward", skip)).frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            YTKACESpeedControl(speed: state.speed ?? 1.0)
                .layoutPriority(1)
        }
        .tint(.white)
        .font(.body.weight(.semibold))
    }
}

struct YTKACESpeedControl: View {
    let speed: Double

    var body: some View {
        HStack(spacing: 0) {
            Button(intent: YTKACESlowerIntent()) {
                Image(systemName: "minus")
                    .font(.footnote.weight(.bold))
                    .frame(width: 26, height: 30)
                    .contentShape(Rectangle())
            }
            Button(intent: YTKACESpeedIntent()) {
                Text(speedText(speed))
                    .font(.footnote.weight(.bold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(minWidth: 34, minHeight: 30)
                    .contentShape(Rectangle())
            }
            Button(intent: YTKACEFasterIntent()) {
                Image(systemName: "plus")
                    .font(.footnote.weight(.bold))
                    .frame(width: 26, height: 30)
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .padding(.horizontal, 2)
        .background(Capsule().fill(Color.white.opacity(0.16)))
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
                if kind == "download", !state.finished {
                    YTKACEDownloadButtons(state: state)
                        .padding(.top, 2)
                }
                if kind == "playing" {
                    YTKACEPlaybackButtons(state: state)
                        .padding(.top, 2)
                }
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
                    VStack(spacing: 6) {
                        YTKACEProgressRow(kind: kind, state: state)
                        if kind == "download", !state.finished {
                            YTKACEDownloadButtons(state: state)
                        }
                        if kind == "playing" {
                            YTKACEPlaybackButtons(state: state)
                        }
                    }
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
