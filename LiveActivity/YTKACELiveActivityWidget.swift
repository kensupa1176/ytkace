import ActivityKit
import AppIntents
import SwiftUI
import UIKit
import WidgetKit

// A colour as numbers, to mix and to tell how light it is.
struct YTKACERGB {
    var red: Double
    var green: Double
    var blue: Double

    var color: Color { Color(red: red, green: green, blue: blue) }

    // Roughly how light it looks, 0 to 1.
    var luma: Double { 0.2126 * red + 0.7152 * green + 0.0722 * blue }

    // `amount` of this over `base`.
    func mixed(_ amount: Double, over base: YTKACERGB) -> YTKACERGB {
        YTKACERGB(red: base.red + (red - base.red) * amount,
                  green: base.green + (green - base.green) * amount,
                  blue: base.blue + (blue - base.blue) * amount)
    }
}

extension YTKACERGB {
    // "RRGGBB", with or without a "#"; nil for anything else.
    init?(hex: String?) {
        guard var digits = hex?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if digits.hasPrefix("#") { digits.removeFirst() }
        guard digits.count == 6, digits.allSatisfy(\.isHexDigit),
              let value = UInt32(digits, radix: 16) else { return nil }
        self.init(red: Double((value >> 16) & 0xFF) / 255.0,
                  green: Double((value >> 8) & 0xFF) / 255.0,
                  blue: Double(value & 0xFF) / 255.0)
    }
}

private let accentRGB = YTKACERGB(red: 1.0, green: 0.0, blue: 0.2)
private let accent = accentRGB.color

// The colours of one activity: the artwork's, or the app's red without one.
struct YTKACEPalette {
    let tint: Color
    // Glyphs on the tint: dark on a light colour, white otherwise.
    let onTint: Color
    // A quarter of the tint over near-black, so each video has its own mood
    // and white text still reads on it.
    let background: Color

    init(_ hex: String?) {
        let rgb = YTKACERGB(hex: hex) ?? accentRGB
        tint = rgb.color
        onTint = rgb.luma > 0.6 ? Color.black.opacity(0.85) : Color.white
        background = rgb.mixed(0.25, over: YTKACERGB(red: 0.04, green: 0.04, blue: 0.05)).color
    }
}

// "YTPRO", as the extension's Info.plist names the app.
private let appName = ((Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
    ?? "YTPRO").uppercased()

extension YTKACEActivityAttributes.ContentState {
    var artwork: UIImage? { art.flatMap { UIImage(data: $0) } }

    // Before the channel had a field of its own it followed the header's " · ".
    var channelName: String? {
        if let channel = channel, !channel.isEmpty { return channel }
        guard let range = header.range(of: " · ") else { return nil }
        let name = header[range.upperBound...].trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    // The video from its start to its end in real time, at the current speed.
    var span: ClosedRange<Date>? {
        guard let start = start, let end = end, end > start else { return nil }
        return start...end
    }

    var playbackSpeed: Double { speed ?? 1.0 }
    var speedChanged: Bool { abs(playbackSpeed - 1.0) > 0.01 }
}

private extension ClosedRange where Bound == Date {
    var seconds: TimeInterval { upperBound.timeIntervalSince(lowerBound) }
}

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

// "4:05" or "1:02:03", the way Text(timerInterval:) writes it.
private func clock(_ seconds: Double) -> String {
    let whole = seconds.isFinite ? Int(min(max(seconds, 0.0), 359_999.0).rounded()) : 0
    let hours = whole / 3600, minutes = whole / 60 % 60, rest = whole % 60
    return hours > 0 ? String(format: "%ld:%02ld:%02ld", hours, minutes, rest)
        : String(format: "%ld:%02ld", minutes, rest)
}

// Room for the longest time a label shows, so the bar beside it keeps still
// as the time runs (the digits are tabular).
private func clockWidth(_ seconds: Double, size: CGFloat, sign: Bool = false) -> CGFloat {
    let text = clock(seconds)
    let digits = CGFloat(text.filter(\.isNumber).count + (sign ? 1 : 0))
    let colons = CGFloat(text.filter { $0 == ":" }.count)
    return ((digits * 0.66 + colons * 0.34) * size + 3.0).rounded(.up)
}

// Time left with a minus sign, running on its own.
private func countdown(_ span: ClosedRange<Date>) -> Text {
    Text(verbatim: "\u{2212}") + Text(timerInterval: span, countsDown: true)
}

// Drawn from shapes, sized from the value on every update.
struct YTKACEBar: View {
    let value: Double
    let height: CGFloat
    var opacity: Double = 1.0
    // The app's red unless given.
    var color: Color? = nil

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.18))
                Capsule().fill((color ?? accent).opacity(opacity))
                    .frame(width: proxy.size.width * min(max(value, 0.0), 1.0))
            }
        }
        .frame(height: height)
    }
}

// The thumbnail with a hairline edge, or the tint and a symbol without one.
// A video's is 16:9 (so is the stand-in); music's square art stays square.
struct YTKACEArtwork: View {
    let image: UIImage?
    let tint: Color
    let height: CGFloat
    let radius: CGFloat
    var square = false
    // Dims the thumbnail under a pause sign.
    var paused = false

    private var width: CGFloat {
        if square { return height }
        if let size = image?.size, size.height > 0, size.width / size.height < 1.25 { return height }
        return (height * 16.0 / 9.0).rounded()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        ZStack {
            if let image = image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: width, height: height)
                if paused {
                    Color.black.opacity(0.4)
                    Image(systemName: "pause.fill")
                        .font(.system(size: (height * 0.32).rounded(), weight: .bold))
                        .foregroundStyle(.white)
                }
            } else {
                LinearGradient(colors: [tint, tint.opacity(0.45)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: paused ? "pause.fill" : "play.rectangle.fill")
                    .font(.system(size: (height * 0.4).rounded(), weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.92))
            }
        }
        .frame(width: width, height: height)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
        .accessibilityHidden(true)
    }
}

private let japanese = Locale.preferredLanguages.first?.hasPrefix("ja") ?? false

private func text(_ english: String, _ japaneseText: String) -> String {
    japanese ? japaneseText : english
}

// Pause or resume, and stop everything.
struct YTKACEDownloadButtons: View {
    let state: YTKACEActivityAttributes.ContentState
    var tint: Color? = nil

    var body: some View {
        HStack(spacing: 8) {
            if state.paused == true {
                Button(intent: YTKACEResumeDownloadsIntent()) {
                    Label(text("Resume", "再開"), systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .tint(tint ?? accent)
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
    return text + "×"
}

// The speed when it isn't 1×, in the artwork's colour.
struct YTKACESpeedChip: View {
    let speed: Double
    let tint: Color

    var body: some View {
        Text(speedText(speed))
            .font(.system(size: 10, weight: .bold, design: .rounded).monospacedDigit())
            .foregroundStyle(tint)
            .contentTransition(.numericText())
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(tint.opacity(0.18)))
            .overlay(Capsule().strokeBorder(tint.opacity(0.4), lineWidth: 0.5))
            .fixedSize()
    }
}

// The app's name, small and spaced out, with the speed chip across from it.
// A fixed height, so the chip coming and going doesn't move the title.
struct YTKACENowPlayingHeader: View {
    let state: YTKACEActivityAttributes.ContentState
    let tint: Color

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "play.rectangle.fill")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(tint)
            Text(appName)
                .font(.system(size: 10, weight: .bold))
                .tracking(1.2)
                .foregroundStyle(Color.white.opacity(0.55))
                .lineLimit(1)
            Spacer(minLength: 6)
            if state.speedChanged {
                YTKACESpeedChip(speed: state.playbackSpeed, tint: tint)
            }
        }
        .frame(height: 15)
    }
}

// One transport button's face: a glyph on a capsule.
struct YTKACEControlFace: View {
    let symbol: String
    var size: CGFloat = 15
    var glyph: Color = .white
    var capsule: Color = Color.white.opacity(0.12)

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(glyph)
            .contentTransition(.symbolEffect(.replace))
            .frame(maxWidth: .infinity)
            .frame(height: 32)
            .background(Capsule().fill(capsule))
            .contentShape(Capsule())
    }
}

// Skip back, play or pause (in the artwork's colour), skip forward, and the
// speed with − and + on each side of it (tapping the speed goes to 1× and
// back), for what's playing.
struct YTKACEPlaybackButtons: View {
    let state: YTKACEActivityAttributes.ContentState
    let palette: YTKACEPalette

    var body: some View {
        let skip = state.skip ?? 10
        HStack(spacing: 8) {
            Button(intent: YTKACESkipBackIntent()) {
                YTKACEControlFace(symbol: skipSymbol("gobackward", skip))
            }
            Button(intent: YTKACEPlayPauseIntent()) {
                YTKACEControlFace(symbol: state.playing ? "pause.fill" : "play.fill", size: 17,
                                  glyph: palette.onTint, capsule: palette.tint)
            }
            Button(intent: YTKACESkipForwardIntent()) {
                YTKACEControlFace(symbol: skipSymbol("goforward", skip))
            }
            YTKACESpeedControl(speed: state.playbackSpeed, tint: palette.tint)
                .layoutPriority(1)
        }
        .buttonStyle(.plain)
    }
}

struct YTKACESpeedControl: View {
    let speed: Double
    let tint: Color

    var body: some View {
        HStack(spacing: 0) {
            Button(intent: YTKACESlowerIntent()) {
                Image(systemName: "minus")
                    .font(.system(size: 12, weight: .bold))
                    .frame(width: 28, height: 32)
                    .contentShape(Rectangle())
            }
            divider
            Button(intent: YTKACESpeedIntent()) {
                Text(speedText(speed))
                    .font(.system(size: 13, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(abs(speed - 1.0) > 0.01 ? tint : Color.white)
                    .contentTransition(.numericText())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .padding(.horizontal, 4)
                    .frame(minWidth: 40, minHeight: 32)
                    .contentShape(Rectangle())
            }
            divider
            Button(intent: YTKACEFasterIntent()) {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .bold))
                    .frame(width: 28, height: 32)
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .padding(.horizontal, 2)
        .background(Capsule().fill(Color.white.opacity(0.12)))
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.14))
            .frame(width: 0.5, height: 14)
    }
}

// Time gone, the bar and time left. Playing, all three run on their own
// between updates; paused, they stop where the video did. Without the
// video's length there are no times, and a pause sign when paused.
struct YTKACEPlaybackProgress: View {
    let state: YTKACEActivityAttributes.ContentState
    let tint: Color

    var body: some View {
        HStack(spacing: 8) {
            if let span = state.span {
                let length = span.seconds
                if state.playing {
                    if state.speedChanged {
                        // The span runs in real time at this speed; a timer can't
                        // show the video's own position, so its place stays empty.
                        Color.clear.frame(width: clockWidth(length, size: 11), height: 1)
                    } else {
                        Text(timerInterval: span, countsDown: false)
                            .multilineTextAlignment(.leading)
                            .frame(width: clockWidth(length, size: 11), alignment: .leading)
                    }
                    ProgressView(timerInterval: span, countsDown: false) {
                        EmptyView()
                    } currentValueLabel: {
                        EmptyView()
                    }
                    .tint(tint)
                    countdown(span)
                        .multilineTextAlignment(.trailing)
                        .frame(width: clockWidth(length, size: 11, sign: true), alignment: .trailing)
                } else {
                    let elapsed = length * min(max(state.progress, 0.0), 1.0)
                    Text(verbatim: clock(elapsed))
                        .frame(width: clockWidth(length, size: 11), alignment: .leading)
                    YTKACEBar(value: state.progress, height: 4, opacity: 0.55, color: tint)
                    Text(verbatim: "\u{2212}" + clock(length - elapsed))
                        .frame(width: clockWidth(length, size: 11, sign: true), alignment: .trailing)
                }
            } else {
                if !state.playing {
                    Image(systemName: "pause.fill")
                        .font(.system(size: 9, weight: .bold))
                }
                YTKACEBar(value: state.progress, height: 4, opacity: state.playing ? 1.0 : 0.55,
                          color: tint)
            }
        }
        .font(.system(size: 11, weight: .semibold).monospacedDigit())
        .foregroundStyle(Color.white.opacity(0.7))
        .lineLimit(1)
        .frame(height: 14)
    }
}

// Now Playing on the Lock Screen and in the banner. Kept under the 160 pt
// iOS allows: the times sit beside the bar, not under it.
struct YTKACENowPlayingView: View {
    let state: YTKACEActivityAttributes.ContentState

    var body: some View {
        let palette = YTKACEPalette(state.tint)
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                YTKACEArtwork(image: state.artwork, tint: palette.tint, height: 56, radius: 8,
                              paused: !state.playing)
                VStack(alignment: .leading, spacing: 1) {
                    YTKACENowPlayingHeader(state: state, tint: palette.tint)
                    Text(state.title)
                        .font(.subheadline.weight(.semibold).leading(.tight))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    if let channel = state.channelName {
                        Text(channel)
                            .font(.caption)
                            .foregroundStyle(Color.white.opacity(0.7))
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            YTKACEPlaybackProgress(state: state, tint: palette.tint)
                .padding(.top, 10)
            YTKACEPlaybackButtons(state: state, palette: palette)
                .padding(.top, 9)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background {
            // A faint glow of the artwork's colour from behind it.
            RadialGradient(colors: [palette.tint.opacity(0.2), .clear],
                           center: UnitPoint(x: 0.1, y: 0.2), startRadius: 0, endRadius: 240)
        }
    }
}

// Time left beside the Dynamic Island while playing, a pause sign while paused.
struct YTKACEIslandTime: View {
    let state: YTKACEActivityAttributes.ContentState
    let tint: Color

    var body: some View {
        if state.playing, let span = state.span {
            Text(timerInterval: span, countsDown: true)
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .multilineTextAlignment(.trailing)
                .lineLimit(1)
                .frame(width: clockWidth(span.seconds, size: 13))
                .foregroundStyle(tint)
        } else {
            Image(systemName: state.playing ? "waveform" : "pause.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(tint)
        }
    }
}

struct YTKACEProgressRow: View {
    let kind: String
    let state: YTKACEActivityAttributes.ContentState
    var tint: Color? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            YTKACEBar(value: state.finished ? 1.0 : state.progress, height: 5, color: tint)
            // The video in progress, under the playlist's bar.
            if kind == "download", !state.finished, let item = state.item {
                YTKACEBar(value: item, height: 2, opacity: 0.6, color: tint)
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

// A download's thumbnail with its state on a badge, or the state on the
// app's red when there's no thumbnail.
struct YTKACEStatusIcon: View {
    let kind: String
    let state: YTKACEActivityAttributes.ContentState
    let tint: Color

    var body: some View {
        if let image = state.artwork {
            YTKACEArtwork(image: image, tint: tint, height: 46, radius: 11, square: true)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: symbol(kind, state))
                        .font(.system(size: 15, weight: .bold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(Color.white, tint)
                        .background(Circle().fill(Color.black).padding(-1.5))
                        .offset(x: 5, y: 5)
                }
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(tint)
                Image(systemName: symbol(kind, state))
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
            }
            .frame(width: 46, height: 46)
        }
    }
}

// Downloads (and the test).
struct YTKACELockScreenView: View {
    let kind: String
    let state: YTKACEActivityAttributes.ContentState

    var body: some View {
        let tint = YTKACEPalette(state.tint).tint
        HStack(alignment: .center, spacing: 12) {
            YTKACEStatusIcon(kind: kind, state: state, tint: tint)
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
                YTKACEProgressRow(kind: kind, state: state, tint: tint)
                if kind == "download", !state.finished {
                    YTKACEDownloadButtons(state: state, tint: tint)
                        .padding(.top, 2)
                }
            }
        }
        .padding(14)
    }
}

// The video's own dark mood behind Now Playing (and a download that has
// artwork); otherwise the dark glass from before.
private func backgroundTint(_ kind: String, _ state: YTKACEActivityAttributes.ContentState) -> Color {
    kind == "playing" || state.tint != nil
        ? YTKACEPalette(state.tint).background : Color.black.opacity(0.78)
}

private func nowPlayingIsland(_ state: YTKACEActivityAttributes.ContentState) -> DynamicIsland {
    let palette = YTKACEPalette(state.tint)
    let image = state.artwork
    return DynamicIsland {
        DynamicIslandExpandedRegion(.leading) {
            YTKACEArtwork(image: image, tint: palette.tint, height: 36, radius: 8,
                          paused: !state.playing)
                .padding(.leading, 4)
        }
        DynamicIslandExpandedRegion(.trailing) {
            Group {
                if state.speedChanged {
                    YTKACESpeedChip(speed: state.playbackSpeed, tint: palette.tint)
                } else {
                    Image(systemName: "waveform")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(palette.tint)
                        .opacity(state.playing ? 1.0 : 0.35)
                }
            }
            .padding(.trailing, 4)
        }
        DynamicIslandExpandedRegion(.center) {
            VStack(alignment: .leading, spacing: 1) {
                Text(state.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if let channel = state.channelName {
                    Text(channel)
                        .font(.caption)
                        .foregroundStyle(Color.white.opacity(0.7))
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        DynamicIslandExpandedRegion(.bottom) {
            VStack(spacing: 10) {
                YTKACEPlaybackProgress(state: state, tint: palette.tint)
                YTKACEPlaybackButtons(state: state, palette: palette)
            }
            .padding(.top, 6)
        }
    } compactLeading: {
        YTKACEArtwork(image: image, tint: palette.tint, height: 20, radius: 5)
    } compactTrailing: {
        YTKACEIslandTime(state: state, tint: palette.tint)
    } minimal: {
        YTKACEArtwork(image: image, tint: palette.tint, height: 22, radius: 11, square: true)
    }
    .keylineTint(palette.tint)
}

// Downloads (and the test).
private func statusIsland(_ kind: String, _ state: YTKACEActivityAttributes.ContentState) -> DynamicIsland {
    let tint = YTKACEPalette(state.tint).tint
    return DynamicIsland {
        DynamicIslandExpandedRegion(.leading) {
            Image(systemName: symbol(kind, state))
                .font(.title2)
                .foregroundStyle(tint)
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
                YTKACEProgressRow(kind: kind, state: state, tint: tint)
                if kind == "download", !state.finished {
                    YTKACEDownloadButtons(state: state, tint: tint)
                }
            }
        }
    } compactLeading: {
        Image(systemName: symbol(kind, state))
            .foregroundStyle(tint)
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
                .foregroundStyle(tint)
        }
    } minimal: {
        Image(systemName: symbol(kind, state))
            .foregroundStyle(tint)
    }
    .keylineTint(tint)
}

struct YTKACELiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: YTKACEActivityAttributes.self) { context in
            Group {
                if context.attributes.kind == "playing" {
                    YTKACENowPlayingView(state: context.state)
                } else {
                    YTKACELockScreenView(kind: context.attributes.kind, state: context.state)
                }
            }
            // The background is dark in light mode too, so the system's
            // colours (secondary text, button fills) are the dark ones.
            .environment(\.colorScheme, .dark)
            .activityBackgroundTint(backgroundTint(context.attributes.kind, context.state))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            if context.attributes.kind == "playing" {
                return nowPlayingIsland(context.state)
            }
            return statusIsland(context.attributes.kind, context.state)
        }
    }
}
