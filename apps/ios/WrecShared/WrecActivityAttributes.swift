// ActivityKit attributes shared between the host app and WrecWidgets.

import ActivityKit
import Foundation

struct WrecActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var isPaused: Bool
        var outputBytes: UInt64
        var bitrateMbps: Float
        var droppedFrames: UInt64
        var rssMb: Double?
        var statusLabel: String
    }

    var mode: String         // "THIS IPHONE" or "MAC · MBP-16"
    var presetLabel: String  // "HEVC · 1080P · 60"
    var startedAt: Date
    var isRemoteMac: Bool
}
