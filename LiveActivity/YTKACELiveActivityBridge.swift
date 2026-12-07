import ActivityKit
import Foundation

// Loaded into YouTube next to YTKACE.dylib. ActivityKit is Swift only, so the
// tweak calls these through the Objective-C runtime.
@objc(YTKACELiveActivityBridge)
public final class YTKACELiveActivityBridge: NSObject {
    private static var activities: [String: Activity<YTKACEActivityAttributes>] = [:]

    // The last request that failed, for YTKACE's log.
    @objc public static var lastError: String = ""

    @objc public static var available: Bool {
        ActivityAuthorizationInfo().areActivitiesEnabled
    }

    private static func current(_ kind: String) -> Activity<YTKACEActivityAttributes>? {
        if let activity = activities[kind], activity.activityState == .active {
            return activity
        }
        // One left from before YouTube restarted.
        let existing = Activity<YTKACEActivityAttributes>.activities.first {
            $0.attributes.kind == kind && $0.activityState == .active
        }
        activities[kind] = existing
        return existing
    }

    // A negative item means there's no separate video progress.
    @objc(updateKind:header:title:subtitle:progress:item:paused:skip:speed:done:total:finished:playing:start:end:)
    public static func update(kind: String, header: String, title: String, subtitle: String,
                              progress: Double, item: Double, paused: Bool, skip: Int, speed: Double,
                              done: Int, total: Int, finished: Bool, playing: Bool,
                              start: Date?, end: Date?) -> Bool {
        let state = YTKACEActivityAttributes.ContentState(
            header: header, title: title, subtitle: subtitle, progress: progress,
            item: item >= 0 ? item : nil, paused: paused,
            skip: skip > 0 ? skip : nil, speed: speed > 0 ? speed : nil,
            done: done, total: total, finished: finished, playing: playing,
            start: start, end: end)
        let content = ActivityContent(state: state, staleDate: nil)
        if let activity = current(kind) {
            Task { await activity.update(content) }
            return true
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            lastError = "\(kind): Live Activities are off for this app"
            return false
        }
        do {
            activities[kind] = try Activity.request(
                attributes: YTKACEActivityAttributes(kind: kind), content: content, pushType: nil)
            return true
        } catch {
            lastError = "\(kind): \(error)"
            return false
        }
    }

    // Shows a sample activity for 15 seconds. "ok", "disabled" or the error.
    @objc(startTest)
    public static func startTest() -> String {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return "disabled" }
        let state = YTKACEActivityAttributes.ContentState(
            header: "YTPRO", title: "Live Activity", subtitle: "15s", progress: 0.5,
            done: 1, total: 2, finished: false, playing: false, start: nil, end: nil)
        do {
            let activity = try Activity.request(
                attributes: YTKACEActivityAttributes(kind: "test"),
                content: ActivityContent(state: state, staleDate: nil), pushType: nil)
            Task {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                await activity.end(nil, dismissalPolicy: .immediate)
            }
            return "ok"
        } catch {
            return String(describing: error)
        }
    }

    // Leaves the last state up for `after` seconds, then removes it.
    @objc(endKind:after:)
    public static func end(kind: String, after: Double) {
        guard let activity = current(kind) else { return }
        activities[kind] = nil
        let policy: ActivityUIDismissalPolicy = after > 0
            ? .after(Date().addingTimeInterval(after)) : .immediate
        Task { await activity.end(nil, dismissalPolicy: policy) }
    }
}
