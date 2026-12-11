import AppIntents
import Foundation

// The Live Activity's buttons. As Live Activity intents they run in
// YouTube's process (the bridge dylib carries them there); YTKACE listens for
// the Darwin notification, named after the app so two copies don't control
// each other. Run from the extension, the app's id is the extension's without
// its last part.
private func postControl(_ group: String, _ action: String) {
    var parts = (Bundle.main.bundleIdentifier ?? "").split(separator: ".")
    if Bundle.main.bundlePath.hasSuffix(".appex"), parts.count > 1 { parts.removeLast() }
    let name = parts.joined(separator: ".") + ".ytkace." + group + "." + action
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFNotificationName(name as CFString), nil, nil, true)
}

private func postDownloadControl(_ action: String) {
    postControl("downloads", action)
}

struct YTKACESkipBackIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Skip Back"

    func perform() async throws -> some IntentResult {
        postControl("playback", "back")
        return .result()
    }
}

struct YTKACESkipForwardIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Skip Forward"

    func perform() async throws -> some IntentResult {
        postControl("playback", "forward")
        return .result()
    }
}

struct YTKACEPlayPauseIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Play or Pause"

    func perform() async throws -> some IntentResult {
        postControl("playback", "toggle")
        return .result()
    }
}

// The speed buttons wait a moment so YTKACE's update with the new speed is
// in before the activity is drawn again.
struct YTKACESpeedIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Normal Speed"

    func perform() async throws -> some IntentResult {
        postControl("playback", "speed")
        try? await Task.sleep(nanoseconds: 300_000_000)
        return .result()
    }
}

struct YTKACESlowerIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Slower"

    func perform() async throws -> some IntentResult {
        postControl("playback", "slower")
        try? await Task.sleep(nanoseconds: 300_000_000)
        return .result()
    }
}

struct YTKACEFasterIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Faster"

    func perform() async throws -> some IntentResult {
        postControl("playback", "faster")
        try? await Task.sleep(nanoseconds: 300_000_000)
        return .result()
    }
}

struct YTKACEPauseDownloadsIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Pause Downloads"

    func perform() async throws -> some IntentResult {
        postDownloadControl("pause")
        return .result()
    }
}

struct YTKACEResumeDownloadsIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Resume Downloads"

    func perform() async throws -> some IntentResult {
        postDownloadControl("resume")
        return .result()
    }
}

struct YTKACEStopDownloadsIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop Downloads"

    func perform() async throws -> some IntentResult {
        postDownloadControl("stop")
        return .result()
    }
}
