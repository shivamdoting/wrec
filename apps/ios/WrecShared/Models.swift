// Domain models mirroring crates/domain and crates/control so iOS speaks the
// exact same wire schema as the macOS app and Rust CLI.

import Foundation

enum WrecMode: String, CaseIterable, Codable, Sendable {
    case thisPhone = "iphone"
    case mac = "mac"

    var label: String {
        switch self {
        case .thisPhone: "THIS IPHONE"
        case .mac: "MAC"
        }
    }
}

enum CaptureSourceKind: String, CaseIterable, Codable, Hashable, Sendable {
    case display
    case window

    var label: String {
        switch self {
        case .display: "Display"
        case .window: "Window"
        }
    }
}

enum Codec: String, CaseIterable, Codable, Hashable, Sendable {
    case hevc
    case h264

    var label: String {
        switch self {
        case .hevc: "HEVC (.mov)"
        case .h264: "H.264 (.mov)"
        }
    }

    var shortLabel: String {
        switch self {
        case .hevc: "HEVC"
        case .h264: "H.264"
        }
    }
}

enum Quality: String, CaseIterable, Codable, Hashable, Sendable {
    case efficient
    case balanced
    case high

    var label: String {
        switch self {
        case .efficient: "Efficient"
        case .balanced: "Balanced"
        case .high: "High"
        }
    }

    var maxResolution: Resolution? {
        switch self {
        case .efficient: .r720p
        case .balanced: .r1080p
        case .high: nil
        }
    }

    var maxFps: FrameRate {
        switch self {
        case .high: .fps60
        case .efficient, .balanced: .fps30
        }
    }
}

enum Resolution: String, CaseIterable, Codable, Hashable, Sendable {
    case native
    case r720p = "720p"
    case r1080p = "1080p"
    case r2k = "2k"
    case r4k = "4k"

    var label: String {
        switch self {
        case .native: "Native"
        case .r720p: "720p"
        case .r1080p: "1080p"
        case .r2k: "2K"
        case .r4k: "4K"
        }
    }

    var rank: Int {
        switch self {
        case .r720p: 0
        case .r1080p: 1
        case .r2k: 2
        case .r4k: 3
        case .native: 4
        }
    }

    static var iosCases: [Resolution] {
        [.r720p, .r1080p, .native]
    }
}

enum FrameRate: String, CaseIterable, Codable, Hashable, Sendable {
    case fps30 = "30"
    case fps60 = "60"

    var label: String {
        switch self {
        case .fps30: "30 FPS"
        case .fps60: "60 FPS"
        }
    }

    var numeric: Int32 {
        switch self {
        case .fps30: 30
        case .fps60: 60
        }
    }
}

struct RecorderSettings: Codable, Equatable, Sendable {
    var source: CaptureSourceKind = .display
    var codec: Codec = .hevc
    var quality: Quality = .high
    var resolution: Resolution = .r1080p
    var fps: FrameRate = .fps30
    var includeSystemAudio: Bool = true
    var includeMicrophone: Bool = false
    var includeCursor: Bool = true
    var hideWrec: Bool = true

    func effectiveResolution() -> Resolution {
        guard let max = quality.maxResolution else { return resolution }
        return resolution.rank > max.rank ? max : resolution
    }

    func effectiveFps() -> FrameRate {
        if quality.maxFps == .fps30 && fps == .fps60 {
            return .fps30
        }
        return fps
    }

    /// Clamps resolution and FPS when the user chooses a lower preset.
    mutating func applyPresetLimits() {
        resolution = effectiveResolution()
        fps = effectiveFps()
    }

    /// Sets resolution directly, lifting quality to `.high` if the current preset would cap it.
    mutating func setResolution(_ next: Resolution) {
        resolution = next
        if let cap = quality.maxResolution, next.rank > cap.rank {
            quality = .high
        }
    }

    /// Sets FPS directly, lifting quality to `.high` if the current preset would cap it.
    mutating func setFps(_ next: FrameRate) {
        fps = next
        if next == .fps60 && quality.maxFps == .fps30 {
            quality = .high
        }
    }

    var presetSummary: String {
        "\(codec.shortLabel) · \(effectiveResolution().label) · \(effectiveFps().numeric) FPS · \(quality.label)"
    }
}

struct CaptureTarget: Codable, Identifiable, Hashable, Sendable {
    let id: UInt64
    let name: String
    let kind: CaptureSourceKind

    var key: String { "\(kind.rawValue):\(id)" }
}

struct RecorderMetrics: Codable, Equatable, Sendable {
    let elapsedSecs: UInt64
    let outputBytes: UInt64
    let estimatedBitrateMbps: Float
    let frames: UInt64?
    let droppedFrames: UInt64?
}

enum JobStatus: String, Codable, Sendable {
    case queued, starting, recording, paused, finishing, completed, failed, cancelled

    var isActive: Bool {
        switch self {
        case .queued, .starting, .recording, .paused, .finishing: true
        case .completed, .failed, .cancelled: false
        }
    }
}

struct JobSnapshot: Codable, Sendable {
    let id: UInt64
    let status: JobStatus
    let target: CaptureTarget?
    let outputPath: String?
    let createdAtMs: UInt64
    let updatedAtMs: UInt64
    let startedAtMs: UInt64?
    let finishedAtMs: UInt64?
}

struct WatchEvent: Codable, Sendable {
    let event: String
    let timestampMs: UInt64
    let jobId: UInt64?
    let status: JobStatus?
    let metrics: RecorderMetrics?
    let job: JobSnapshot?
}

struct ClipItem: Identifiable, Hashable, Sendable {
    enum Origin: String, Hashable, Sendable {
        case local
        case mac
    }

    let id: String
    let remoteId: UInt64?
    let filename: String
    let localURL: URL?
    let origin: Origin
    let nodeName: String
    let createdAt: Date
    let durationMs: Int64?
    let sizeBytes: UInt64
    let codec: String

    var sizeText: String {
        let mb = Double(sizeBytes) / 1_048_576.0
        if mb >= 100 {
            return String(format: "%.0f MB", mb)
        }
        return String(format: "%.1f MB", mb)
    }

    var durationText: String? {
        guard let ms = durationMs, ms > 0 else { return nil }
        let secs = Int(ms / 1000)
        return String(format: "%02d:%02d", secs / 60, secs % 60)
    }
}

struct PairedMacNode: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var name: String
    var lanHost: String?
    var tailscaleHost: String?
    var port: Int
    var token: String
    var channel: String

    var endpoints: [(label: String, host: String)] {
        var list: [(String, String)] = []
        if let lan = lanHost, !lan.isEmpty { list.append(("LAN", lan)) }
        if let ts = tailscaleHost, !ts.isEmpty { list.append(("TS", ts)) }
        return list
    }
}

struct PairingPayload: Equatable, Sendable {
    let code: String
    let port: Int
    let hostName: String
    let lanIP: String?
    let tailscaleIP: String?

    /// Parses `wrec://pair?code=123456&port=7420&host=MBP&lan=192.168.1.5&ts=100.84.2.9`
    static func parse(uri: String) -> PairingPayload? {
        guard let comps = URLComponents(string: uri.trimmingCharacters(in: .whitespacesAndNewlines)),
              comps.scheme == "wrec",
              comps.host == "pair"
        else { return nil }
        let items = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        guard let code = items["code"], !code.isEmpty else { return nil }
        let port = Int(items["port"] ?? "") ?? 7420
        let host = items["host"]?.isEmpty == false ? items["host"]! : "Mac"
        let lan = items["lan"]?.isEmpty == false ? items["lan"] : nil
        let ts = items["ts"]?.isEmpty == false ? items["ts"] : nil
        return PairingPayload(code: code, port: port, hostName: host, lanIP: lan, tailscaleIP: ts)
    }
}

enum Formatters {
    static func clock(_ totalSecs: UInt64) -> String {
        let h = totalSecs / 3600
        let m = (totalSecs % 3600) / 60
        let s = totalSecs % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    static func metricsLine(bytes: UInt64, mbps: Float, dropped: UInt64) -> String {
        let mb = Double(bytes) / 1_048_576.0
        let dropStr = dropped == 0 ? "0 drop" : "\(dropped) drop"
        return String(format: "%.1f MB · %.1f Mbps · %@", mb, mbps, dropStr)
    }
}
