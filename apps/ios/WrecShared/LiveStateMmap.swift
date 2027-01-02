// Zero-XPC shared memory + Darwin notification bridge between the ReplayKit
// Broadcast Upload Extension (`WrecBroadcast`) and the host app / WidgetKit.
//
// Layout is a fixed 128-byte POD struct inside `group.ing.shivam.wrec/live-state.mmap`
// (falling back to local Documents when running unsigned in unit tests).

import Darwin
import Foundation

enum WrecDarwinNotify {
    static let stateChanged = "ing.shivam.wrec.broadcast.state"
    static let requestStop = "ing.shivam.wrec.broadcast.stop"
    static let requestTogglePause = "ing.shivam.wrec.broadcast.pause"

    static func post(_ name: String) {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(
            center,
            CFNotificationName(name as CFString),
            nil,
            nil,
            true
        )
    }
}

enum BroadcastPhaseCode: UInt32, Sendable {
    case idle = 0
    case starting = 1
    case recording = 2
    case paused = 3
    case finishing = 4
    case failed = 5
}

struct LiveBroadcastSnapshot: Equatable, Sendable {
    var version: UInt32 = 1
    var phase: BroadcastPhaseCode = .idle
    var startedAtMs: UInt64 = 0
    var updatedAtMs: UInt64 = 0
    var elapsedSecs: UInt64 = 0
    var outputBytes: UInt64 = 0
    var videoFrames: UInt64 = 0
    var droppedFrames: UInt64 = 0
    var audioPackets: UInt64 = 0
    var fragmentsFlushed: UInt64 = 0
    var bitrateKbps: UInt32 = 0
    var rssKb: UInt32 = 0
    var width: UInt32 = 0
    var height: UInt32 = 0

    var rssMb: Double { Double(rssKb) / 1024.0 }
    var bitrateMbps: Float { Float(bitrateKbps) / 1000.0 }
}

/// Binary wire layout (little-endian, 96 bytes fixed) written atomically to
/// the shared mmap file so readers never see half-written JSON.
final class LiveStateStore: @unchecked Sendable {
    static let shared = LiveStateStore()
    static let byteLength = 96

    private let containerURL: URL

    init(containerURL: URL? = nil) {
        if let custom = containerURL {
            self.containerURL = custom
        } else if let group = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: WrecTheme.appGroupID
        ) {
            self.containerURL = group
        } else {
            self.containerURL = FileManager.default.urls(
                for: .documentDirectory, in: .userDomainMask
            ).first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        }
    }

    var stateFileURL: URL {
        containerURL.appendingPathComponent("live-state.mmap")
    }

    var recordingsDirectoryURL: URL {
        let dir = containerURL.appendingPathComponent("recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    var sharedDefaults: UserDefaults {
        UserDefaults(suiteName: WrecTheme.appGroupID) ?? .standard
    }

    func saveLocalSettings(_ settings: RecorderSettings) {
        if let data = try? JSONEncoder().encode(settings) {
            sharedDefaults.set(data, forKey: "wrec.local.settings")
        }
    }

    func loadLocalSettings() -> RecorderSettings {
        guard let data = sharedDefaults.data(forKey: "wrec.local.settings"),
              let decoded = try? JSONDecoder().decode(RecorderSettings.self, from: data)
        else { return RecorderSettings() }
        return decoded
    }

    func write(_ snap: LiveBroadcastSnapshot) {
        var bytes = [UInt8](repeating: 0, count: Self.byteLength)
        bytes.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: snap.version.littleEndian, toByteOffset: 0, as: UInt32.self)
            raw.storeBytes(of: snap.phase.rawValue.littleEndian, toByteOffset: 4, as: UInt32.self)
            raw.storeBytes(of: snap.startedAtMs.littleEndian, toByteOffset: 8, as: UInt64.self)
            raw.storeBytes(of: snap.updatedAtMs.littleEndian, toByteOffset: 16, as: UInt64.self)
            raw.storeBytes(of: snap.elapsedSecs.littleEndian, toByteOffset: 24, as: UInt64.self)
            raw.storeBytes(of: snap.outputBytes.littleEndian, toByteOffset: 32, as: UInt64.self)
            raw.storeBytes(of: snap.videoFrames.littleEndian, toByteOffset: 40, as: UInt64.self)
            raw.storeBytes(of: snap.droppedFrames.littleEndian, toByteOffset: 48, as: UInt64.self)
            raw.storeBytes(of: snap.audioPackets.littleEndian, toByteOffset: 56, as: UInt64.self)
            raw.storeBytes(of: snap.fragmentsFlushed.littleEndian, toByteOffset: 64, as: UInt64.self)
            raw.storeBytes(of: snap.bitrateKbps.littleEndian, toByteOffset: 72, as: UInt32.self)
            raw.storeBytes(of: snap.rssKb.littleEndian, toByteOffset: 76, as: UInt32.self)
            raw.storeBytes(of: snap.width.littleEndian, toByteOffset: 80, as: UInt32.self)
            raw.storeBytes(of: snap.height.littleEndian, toByteOffset: 84, as: UInt32.self)
        }

        let path = stateFileURL.path
        let fd = open(path, O_RDWR | O_CREAT, 0o644)
        guard fd >= 0 else { return }
        defer { close(fd) }
        _ = ftruncate(fd, off_t(Self.byteLength))
        _ = bytes.withUnsafeBytes { ptr in
            pwrite(fd, ptr.baseAddress, Self.byteLength, 0)
        }
    }

    func read() -> LiveBroadcastSnapshot {
        let path = stateFileURL.path
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return LiveBroadcastSnapshot() }
        defer { close(fd) }
        var bytes = [UInt8](repeating: 0, count: Self.byteLength)
        let n = bytes.withUnsafeMutableBytes { ptr in
            pread(fd, ptr.baseAddress, Self.byteLength, 0)
        }
        guard n == Self.byteLength else { return LiveBroadcastSnapshot() }
        return bytes.withUnsafeBytes { raw in
            var s = LiveBroadcastSnapshot()
            s.version = UInt32(littleEndian: raw.load(fromByteOffset: 0, as: UInt32.self))
            let rawPhase = UInt32(littleEndian: raw.load(fromByteOffset: 4, as: UInt32.self))
            s.phase = BroadcastPhaseCode(rawValue: rawPhase) ?? .idle
            s.startedAtMs = UInt64(littleEndian: raw.load(fromByteOffset: 8, as: UInt64.self))
            s.updatedAtMs = UInt64(littleEndian: raw.load(fromByteOffset: 16, as: UInt64.self))
            s.elapsedSecs = UInt64(littleEndian: raw.load(fromByteOffset: 24, as: UInt64.self))
            s.outputBytes = UInt64(littleEndian: raw.load(fromByteOffset: 32, as: UInt64.self))
            s.videoFrames = UInt64(littleEndian: raw.load(fromByteOffset: 40, as: UInt64.self))
            s.droppedFrames = UInt64(littleEndian: raw.load(fromByteOffset: 48, as: UInt64.self))
            s.audioPackets = UInt64(littleEndian: raw.load(fromByteOffset: 56, as: UInt64.self))
            s.fragmentsFlushed = UInt64(littleEndian: raw.load(fromByteOffset: 64, as: UInt64.self))
            s.bitrateKbps = UInt32(littleEndian: raw.load(fromByteOffset: 72, as: UInt32.self))
            s.rssKb = UInt32(littleEndian: raw.load(fromByteOffset: 76, as: UInt32.self))
            s.width = UInt32(littleEndian: raw.load(fromByteOffset: 80, as: UInt32.self))
            s.height = UInt32(littleEndian: raw.load(fromByteOffset: 84, as: UInt32.self))
            return s
        }
    }

    func listLocalClips() -> [ClipItem] {
        let dir = recordingsDirectoryURL
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return urls
            .filter { ["mov", "mp4"].contains($0.pathExtension.lowercased()) }
            .compactMap { url -> ClipItem? in
                let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let size = UInt64(vals?.fileSize ?? 0)
                let date = vals?.contentModificationDate ?? Date()
                return ClipItem(
                    id: "local:\(url.lastPathComponent)",
                    remoteId: nil,
                    filename: url.lastPathComponent,
                    localURL: url,
                    origin: .local,
                    nodeName: "LOCAL",
                    createdAt: date,
                    durationMs: nil,
                    sizeBytes: size,
                    codec: "hevc"
                )
            }
            .sorted { $0.createdAt > $1.createdAt }
    }

    /// Reads the process's real physical footprint (the exact metric Apple's
    /// jetsam daemon checks against the 50 MB Broadcast Extension ceiling).
    static func currentPhysFootprintKB() -> UInt32 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
        let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return 0 }
        return UInt32(clamping: info.phys_footprint / 1024)
    }
}
