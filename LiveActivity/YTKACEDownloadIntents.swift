import AppIntents
import Foundation

// The Live Activity's buttons run these in the widget extension. YTKACE in
// YouTube listens for the Darwin notification, named after the app (the
// extension's id with its last part dropped) so two copies don't control
// each other.
private func postDownloadControl(_ action: String) {
    var parts = (Bundle.main.bundleIdentifier ?? "").split(separator: ".")
    if parts.count > 1 { parts.removeLast() }
    let name = parts.joined(separator: ".") + ".ytkace.downloads." + action
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFNotificationName(name as CFString), nil, nil, true)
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
