import AppIntents
import Foundation

// The Live Activity's buttons run these in the widget extension. YTKACE in
// YouTube listens for the Darwin notification, named after the app (the
// extension's id with its last part dropped) so two copies don't control
// each other.
private func postControl(_ group: String, _ action: String) {
    var parts = (Bundle.main.bundleIdentifier ?? "").split(separator: ".")
    if parts.count > 1 { parts.removeLast() }
    let name = parts.joined(separator: ".") + ".ytkace." + group + "." + action
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFNotificationName(name as CFString), nil, nil, true)
}

private func postDownloadControl(_ action: String) {
    postControl("downloads", action)
}

struct YTKACESkipBackIntent: AppIntent {
    static let title: LocalizedStringResource = "Skip Back"

    func perform() async throws -> some IntentResult {
        postControl("playback", "back")
        return .result()
    }
}

struct YTKACESkipForwardIntent: AppIntent {
    static let title: LocalizedStringResource = "Skip Forward"

    func perform() async throws -> some IntentResult {
        postControl("playback", "forward")
        return .result()
    }
}

struct YTKACEPlayPauseIntent: AppIntent {
    static let title: LocalizedStringResource = "Play or Pause"

    func perform() async throws -> some IntentResult {
        postControl("playback", "toggle")
        return .result()
    }
}

struct YTKACESpeedIntent: AppIntent {
    static let title: LocalizedStringResource = "Change Speed"

    func perform() async throws -> some IntentResult {
        postControl("playback", "speed")
        return .result()
    }
}

struct YTKACEPauseDownloadsIntent: AppIntent {
    static let title: LocalizedStringResource = "Pause Downloads"

    func perform() async throws -> some IntentResult {
        postDownloadControl("pause")
        return .result()
    }
}

struct YTKACEResumeDownloadsIntent: AppIntent {
    static let title: LocalizedStringResource = "Resume Downloads"

    func perform() async throws -> some IntentResult {
        postDownloadControl("resume")
        return .result()
    }
}

struct YTKACEStopDownloadsIntent: AppIntent {
    static let title: LocalizedStringResource = "Stop Downloads"

    func perform() async throws -> some IntentResult {
        postDownloadControl("stop")
        return .result()
    }
}
