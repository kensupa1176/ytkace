import ActivityKit
import Foundation

// Shared by the widget extension, which draws the activity, and the bridge
// the tweak loads, which starts and updates it. ActivityKit matches the two
// by this type's name.
struct YTKACEActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var header: String
        var title: String
        var subtitle: String
        var progress: Double
        // The video being downloaded, when progress is a whole playlist's.
        var item: Double? = nil
        var paused: Bool? = nil
        // Now playing: the skip buttons' seconds and the playback speed.
        var skip: Int? = nil
        var speed: Double? = nil
        var done: Int
        var total: Int
        var finished: Bool
        var playing: Bool
        var start: Date?
        var end: Date?
        // The artwork as a small JPEG (16:9 for a video, square for music),
        // a colour from it as "RRGGBB", already made to read on dark
        // backgrounds, and the channel. Left out by an older YTKACE.
        var art: Data? = nil
        var tint: String? = nil
        var channel: String? = nil
    }

    // "download" or "playing".
    var kind: String
}
