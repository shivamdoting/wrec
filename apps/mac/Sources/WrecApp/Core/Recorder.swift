// The one observable model behind the whole UI.
//
// Performance contract:
// - `@Observable` gives per-property invalidation: a metrics tick re-renders
//   only the metrics text, not the pickers; a settings change never touches
//   the transport views.
// - Zero timers at idle. The 500ms job poll is a structured task that exists
//   only between `record.start` and a terminal status, then vanishes.
// - Every daemon round trip happens inside the `DaemonClient` actor; the main
//   thread only ever assigns already-decoded value types.
// - Display strings (menu bar title, metrics line) are precomputed here once
//   per state change so view bodies do string interpolation exactly never.

import AppKit
import AVFoundation
import CoreFoundation
import CoreGraphics
import Foundation
import Observation

struct WrecToast: Identifiable, Equatable, Sendable {
    let id = UUID()
    let text: String
    let isError: Bool
}

struct RecMeta: Sendable {
    let durationSecs: Double?
    let resolutionLabel: String?
    let hasAudio: Bool
    let thumbnail: NSImage?
}

struct RecItem: Identifiable, Sendable {
    let url: URL
    let name: String
    let sizeBytes: UInt64
    let modifiedAt: Date
    var durationSecs: Double? = nil
    var resolutionLabel: String? = nil
    var hasAudio: Bool = false
    var thumbnail: NSImage? = nil

    var id: URL { url }

    var cacheKey: String {
        "\(url.path)#\(Int(modifiedAt.timeIntervalSince1970))#\(sizeBytes)"
    }
}

enum RecorderPhase: Equatable, Sendable {
    case idle
    case loadingTargets
    case starting
    case recording
    case pausing
    case paused
    case resuming
    case stopping
    case failed(String)

    var isActiveSession: Bool {
        switch self {
        case .starting, .recording, .pausing, .paused, .resuming, .stopping: true
        default: false
        }
    }

    var isBusy: Bool {
        switch self {
        case .starting, .pausing, .resuming, .stopping, .loadingTargets: true
        default: false
        }
    }
}

@MainActor
@Observable
final class RecorderModel {
    // State the UI observes.
    private(set) var phase: RecorderPhase = .idle
    private(set) var targets: [CaptureTarget] = []
    private(set) var recentRecs: [RecItem] = []
    private(set) var metrics: RecorderMetrics?
    private(set) var screenPermission: PermissionStatus = .unknown
    private(set) var micPermission: PermissionStatus = .unknown
    private(set) var lastRecordingDir: URL?
    private(set) var toasts: [WrecToast] = []
    private(set) var refreshing = false
    var settings: RecorderSettings
    var selectedTargetKey: String?
    var showNerdLogs: Bool
    var autoOpenAfterRecording: Bool

    /// Live recording time, frozen while the completed file is being finalized.
    private(set) var menuBarText: String = ""
    /// `12.3 mb · 4.1 mbps · 1260 f` while recording.
    private(set) var metricsText: String = ""
    /// Compact timer string `0:14` while recording/paused.
    private(set) var elapsedText: String = "0:00"

    @ObservationIgnored private let daemon = DaemonClient()
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var activeJobId: UInt64?
    @ObservationIgnored private var activeOutputPath: String?
    @ObservationIgnored private var stoppingMenuBarText: String?
    @ObservationIgnored private var lastTargetsRefresh: Date = .distantPast
    @ObservationIgnored private var targetsRefreshInFlight = false
    @ObservationIgnored private var screenWatcher: Task<Void, Never>?
    @ObservationIgnored private var recMetaTask: Task<Void, Never>?
    @ObservationIgnored private var recMetaCache: [String: RecMeta] = [:]
    @ObservationIgnored private let micIndicator = MicIndicatorPanel()

    init() {
        let config = ConfigStore.load()
        settings = config.settings
        selectedTargetKey = config.selectedTargetKey
        showNerdLogs = config.showNerdLogs
        autoOpenAfterRecording = config.autoOpenAfterRecording

        Task { await bootstrap() }
    }

    var visibleTargets: [CaptureTarget] {
        targets.filter { $0.kind == settings.source }
    }

    /// Selection is always within the current source kind — switching
    /// Display/Window must never leave a hidden target armed.
    var selectedTarget: CaptureTarget? {
        let visible = visibleTargets
        guard let key = selectedTargetKey else { return visible.first }
        return visible.first { $0.key == key } ?? visible.first
    }

    var canRecord: Bool {
        screenPermission.isGranted && selectedTarget != nil && !phase.isBusy
            && (!settings.includeMicrophone || micPermission.isGranted)
    }

    // MARK: - Bootstrap

    private func bootstrap() async {
        // Passive: an observer costs nothing at idle. It's the only way the
        // app learns about a job it didn't start itself (e.g. from the CLI),
        // since there is deliberately no idle polling to notice one.
        observeJobChangedNotifications()

        await refreshMicPermission()
        // Permission prompts belong behind the explicit Grant button. When
        // access already exists, this also runs the first target sweep.
        await refreshScreenPermission(requestIfNeeded: false)
        await adoptRunningJob()

        // Displays are the one target class that changes without the user
        // touching wrec; refresh on plug/unplug instead of on every open.
        screenWatcher = Task { [weak self] in
            let changes = NotificationCenter.default
                .notifications(named: NSApplication.didChangeScreenParametersNotification)
                .map { _ in () }
            for await _ in changes {
                await self?.refreshTargets()
            }
        }
    }

    /// The daemon posts this distributed notification (no payload) after
    /// every job transition. The C callback can't capture `self`, so the
    /// observer pointer carries it across, and it hops back onto the
    /// MainActor before touching model state.
    private func observeJobChangedNotifications() {
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDistributedCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else { return }
                let model = Unmanaged<RecorderModel>.fromOpaque(observer).takeUnretainedValue()
                Task { @MainActor in
                    await model.adoptRunningJob()
                }
            },
            WrecChannel.current.jobChangedNotification as CFString,
            nil,
            .deliverImmediately
        )
    }

    /// The production model lives for the whole process, but anything that
    /// creates a short-lived instance (tests) must not leave the center
    /// holding a dangling observer pointer.
    deinit {
        CFNotificationCenterRemoveObserver(
            CFNotificationCenterGetDistributedCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            CFNotificationName(WrecChannel.current.jobChangedNotification as CFString),
            nil
        )
    }

    /// If a daemon is already recording (e.g. started from the CLI, or the
    /// app relaunched mid-session), attach to it instead of pretending idle.
    /// Keyed on the daemon's job id, not just "is one tracked": back-to-back
    /// CLI recordings can start a new job before the old job's poll loop has
    /// seen its terminal snapshot, and a guard on the stale id would drop the
    /// new job's only notification. Same-id deliveries stay no-ops.
    func adoptRunningJob() async {
        guard let status = try? await daemon.status(), let jobId = status.activeJobId else { return }
        guard jobId != activeJobId else { return }
        if let outgoing = activeJobId {
            // Hand the session over; the old poll loop would otherwise keep
            // painting a dead job's timer over the new one's. Its terminal
            // snapshot still owes the user the Saved toast (and auto-open),
            // so deliver that before tearing the session down.
            if let final = try? await daemon.showJob(outgoing), final.status.isTerminal {
                apply(final)
            } else {
                finishSession()
            }
        }
        activeJobId = jobId
        startPolling(jobId)
    }

    // MARK: - Permissions

    func refreshScreenPermission(requestIfNeeded: Bool) async {
        var granted = CGPreflightScreenCaptureAccess()
        if requestIfNeeded && !granted {
            // Bring the menu-bar app forward so macOS can present its consent
            // sheet. That sheet owns the Open System Settings action; opening
            // Settings ourselves would put both interfaces on screen at once.
            NSApp.activate(ignoringOtherApps: true)
            granted = CGRequestScreenCaptureAccess()
        }
        screenPermission = granted ? .granted : .missing
        if granted, targets.isEmpty {
            await refreshTargets()
        }
    }

    func refreshMicPermission() async {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: micPermission = .granted
        case .notDetermined: micPermission = .unknown
        default: micPermission = .missing
        }
        // A persisted mic preference without the permission behind it (revoked
        // in System Settings, config migrated to another machine) would render
        // the toggle off — making the clearing branch unreachable — while
        // `canRecord` stays false. Reconcile so config never outruns TCC.
        if !micPermission.isGranted && settings.includeMicrophone {
            update { $0.includeMicrophone = false }
        }
    }

    func requestMicPermission() async {
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        micPermission = granted ? .granted : .missing
        if !granted {
            NSWorkspace.shared.open(
                URL(
                    string:
                        "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
                )!)
        }
    }

    // MARK: - Targets

    func refreshTargets() async {
        guard screenPermission.isGranted else { return }
        // Bootstrap and the permission refresh race to populate an empty
        // list; one engine sweep is enough (MainActor makes this race-free).
        guard !targetsRefreshInFlight else { return }
        targetsRefreshInFlight = true
        defer { targetsRefreshInFlight = false }
        // Busy only when there is nothing to render yet. A refresh over a
        // cached list swaps the contents in place; entering a busy phase
        // here made every popover open flicker disabled → enabled.
        if targets.isEmpty, phase == .idle { phase = .loadingTargets }
        do {
            try await daemon.ensure()
            targets = try await daemon.listTargets()
            lastTargetsRefresh = Date()
        } catch {
            show(toast: "\(error)", isError: true)
        }
        if phase == .loadingTargets { phase = .idle }
    }

    var totalRecsBytes: UInt64 {
        recentRecs.reduce(0) { $0 + $1.sizeBytes }
    }

    /// On-demand scan of `settings.outputDir` for recent recordings + lazy
    /// background thumbnail/duration extraction. Never polls at idle.
    func refreshRecs() async {
        let dirPath = settings.outputDir
        let excludedPath = activeOutputPath.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        var recs = await Task.detached(priority: .utility) {
            Self.scanRecs(in: dirPath, excludingPath: excludedPath)
        }.value

        // Apply already-cached thumbnails & durations immediately for 0ms paints.
        var uncached: [(URL, String)] = []
        for idx in recs.indices {
            let key = recs[idx].cacheKey
            if let cached = recMetaCache[key] {
                recs[idx].durationSecs = cached.durationSecs
                recs[idx].resolutionLabel = cached.resolutionLabel
                recs[idx].hasAudio = cached.hasAudio
                recs[idx].thumbnail = cached.thumbnail
            } else {
                uncached.append((recs[idx].url, key))
            }
        }

        recentRecs = recs
        if lastRecordingDir == nil, let first = recs.first {
            lastRecordingDir = first.url.deletingLastPathComponent()
        }

        guard !uncached.isEmpty else { return }
        recMetaTask?.cancel()
        recMetaTask = Task { [weak self] in
            for (url, key) in uncached {
                if Task.isCancelled { return }
                let meta = await Self.extractRecMeta(for: url)
                if Task.isCancelled { return }
                guard let self else { return }
                self.recMetaCache[key] = meta
                if self.recMetaCache.count > 48 {
                    let activeKeys = Set(self.recentRecs.map(\.cacheKey))
                    self.recMetaCache = self.recMetaCache.filter { activeKeys.contains($0.key) }
                }
                if let idx = self.recentRecs.firstIndex(where: { $0.cacheKey == key }) {
                    self.recentRecs[idx].durationSecs = meta.durationSecs
                    self.recentRecs[idx].resolutionLabel = meta.resolutionLabel
                    self.recentRecs[idx].hasAudio = meta.hasAudio
                    self.recentRecs[idx].thumbnail = meta.thumbnail
                }
            }
        }
    }

    func isActiveOutput(_ url: URL) -> Bool {
        guard let activeOutputPath else { return false }
        return url.standardizedFileURL.path
            == URL(fileURLWithPath: activeOutputPath).standardizedFileURL.path
    }

    func refreshAll() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        await refreshMicPermission()
        if !screenPermission.isGranted {
            await refreshScreenPermission(requestIfNeeded: false)
        }
        await refreshTargets()
        await refreshRecs()
        await adoptRunningJob()
    }

    func trashRec(_ rec: RecItem) {
        guard !isActiveOutput(rec.url) else {
            show(toast: "recording in progress", isError: true)
            return
        }
        do {
            try Platform.trash(rec.url)
            recentRecs.removeAll { $0.id == rec.id }
            recMetaCache.removeValue(forKey: rec.cacheKey)
            show(toast: "trashed \(rec.name)")
        } catch {
            show(toast: "could not trash \(rec.name)", isError: true)
        }
    }

    func copyRec(_ rec: RecItem) {
        guard !isActiveOutput(rec.url) else {
            show(toast: "recording in progress", isError: true)
            return
        }
        Platform.copyFileToClipboard(rec.url)
        show(toast: "copied \(rec.name)")
    }

    private nonisolated static func scanRecs(
        in dirPath: String,
        excludingPath: String?
    ) -> [RecItem] {
        let dir = URL(fileURLWithPath: dirPath, isDirectory: true)
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard
            let urls = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles]
            )
        else { return [] }

        let videoExts: Set<String> = ["mov", "mp4", "m4v"]
        var items: [RecItem] = []
        items.reserveCapacity(urls.count)
        for url in urls where videoExts.contains(url.pathExtension.lowercased()) {
            if let excludingPath, url.standardizedFileURL.path == excludingPath {
                continue
            }
            guard let vals = try? url.resourceValues(forKeys: keys), vals.isRegularFile == true
            else { continue }
            items.append(
                RecItem(
                    url: url,
                    name: url.lastPathComponent,
                    sizeBytes: UInt64(max(0, vals.fileSize ?? 0)),
                    modifiedAt: vals.contentModificationDate ?? .distantPast
                )
            )
        }
        items.sort { $0.modifiedAt > $1.modifiedAt }
        if items.count > 24 {
            items.removeSubrange(24...)
        }
        return items
    }

    private nonisolated static func extractRecMeta(for url: URL) async -> RecMeta {
        let asset = AVURLAsset(url: url)
        var durationSecs: Double?
        var resLabel: String?
        var hasAudio = false

        if let dur = try? await asset.load(.duration), dur.isNumeric, dur.seconds.isFinite,
            dur.seconds > 0
        {
            durationSecs = dur.seconds
        }

        if let videoTracks = try? await asset.loadTracks(withMediaType: .video),
            let first = videoTracks.first,
            let natural = try? await first.load(.naturalSize)
        {
            let h = Int(abs(natural.height).rounded())
            if h >= 2100 {
                resLabel = "4K"
            } else if h >= 1400 {
                resLabel = "2K"
            } else if h >= 1000 {
                resLabel = "1080P"
            } else if h >= 700 {
                resLabel = "720P"
            } else if h > 0 {
                resLabel = "\(h)P"
            }
        }

        if let audioTracks = try? await asset.loadTracks(withMediaType: .audio) {
            hasAudio = !audioTracks.isEmpty
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 140, height: 88)
        let targetSec = min(0.5, max(0, (durationSecs ?? 0) * 0.25))
        let time = CMTime(seconds: targetSec, preferredTimescale: 600)

        var thumb: NSImage?
        if let cg = try? await generator.image(at: time).image {
            thumb = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }

        return RecMeta(
            durationSecs: durationSecs,
            resolutionLabel: resLabel,
            hasAudio: hasAudio,
            thumbnail: thumb
        )
    }

    /// Freshness without per-open cost: window lists rot fast, display
    /// lists basically never. Called on popover open and on switching the
    /// source to Window; the TTL keeps segment toggling and rapid re-opens
    /// from spawning a capture engine each time.
    func refreshTargetsIfStale() async {
        guard settings.source == .window else { return }
        guard Date().timeIntervalSince(lastTargetsRefresh) > 15 else { return }
        await refreshTargets()
    }

    // MARK: - Transport

    func toggleRecording() {
        if let jobId = activeJobId {
            transition(to: .stopping) { [daemon] in try await daemon.stopJob(jobId) }
            return
        }
        guard let target = selectedTarget, canRecord else { return }
        let params = StartRecordingParams(target: target, settings: settings)
        phase = .starting
        stoppingMenuBarText = nil
        menuBarText = Self.menuBarText(phase: phase, metrics: metrics)
        Task {
            do {
                try await daemon.ensure()
                let job = try await daemon.startRecording(params)
                activeJobId = job.id
                apply(job)
                startPolling(job.id)
            } catch {
                phase = .failed("\(error)")
                show(toast: "\(error)", isError: true)
            }
        }
    }

    func togglePause() {
        guard let jobId = activeJobId else { return }
        if phase == .paused {
            transition(to: .resuming) { [daemon] in try await daemon.resumeJob(jobId) }
        } else if phase == .recording {
            transition(to: .pausing) { [daemon] in try await daemon.pauseJob(jobId) }
        }
    }

    private func transition(
        to phase: RecorderPhase,
        _ op: @escaping @Sendable () async throws -> JobSnapshot
    ) {
        let previous = self.phase
        self.phase = phase
        if phase == .stopping {
            let frozen = Self.menuBarText(phase: .recording, metrics: metrics)
            stoppingMenuBarText = frozen
            menuBarText = frozen
        } else {
            menuBarText = Self.menuBarText(phase: phase, metrics: metrics)
        }
        Task {
            do {
                apply(try await op())
            } catch {
                // Roll the optimistic phase back so the transport doesn't
                // stay disabled after a failed pause/resume/stop.
                if self.phase == phase {
                    self.phase = previous
                    self.stoppingMenuBarText = nil
                    self.menuBarText = Self.menuBarText(phase: previous, metrics: self.metrics)
                }
                show(toast: "\(error)", isError: true)
            }
        }
    }

    // MARK: - Live watch stream (exists only while a job is live)

    private func startPolling(_ jobId: UInt64) {
        pollTask?.cancel()
        pollTask = Task { [daemon] in
            // Prefer persistent `job.watch` push stream (0 polling sockets).
            // Fall back to `showJob` only if connected to an older daemon or
            // after an unexpected disconnect.
            do {
                for try await job in daemon.watchJob(jobId) {
                    if Task.isCancelled { return }
                    self.apply(job)
                    if job.status.isTerminal { return }
                }
            } catch {
                if Task.isCancelled { return }
            }

            // Fallback / reconnect check
            var consecutiveFailures = 0
            while !Task.isCancelled {
                guard let job = try? await daemon.showJob(jobId) else {
                    consecutiveFailures += 1
                    if consecutiveFailures >= 10 {
                        self.finishSession()
                        self.phase = .failed("lost contact with the recording daemon")
                        self.show(toast: "lost contact with daemon", isError: true)
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(500))
                    continue
                }
                consecutiveFailures = 0
                if Task.isCancelled { return }
                self.apply(job)
                if job.status.isTerminal { break }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func apply(_ job: JobSnapshot) {
        // Metrics first: terminal branches below clear the session (including
        // metrics), and nothing may repopulate them afterwards or the next
        // recording briefly flashes the previous session's numbers.
        if let latest = job.latestMetrics, latest != metrics {
            metrics = latest
            metricsText = Self.format(metrics: latest)
            elapsedText = String(format: "%d:%02d", latest.elapsedSecs / 60, latest.elapsedSecs % 60)
        }

        switch job.status {
        case .queued, .starting: phase = .starting
        case .recording: phase = .recording
        case .paused: phase = .paused
        case .finishing: phase = .stopping
        case .completed:
            finishSession()
            if let path = job.outputPath {
                let url = URL(fileURLWithPath: path)
                let directory = url.deletingLastPathComponent()
                lastRecordingDir = directory
                show(toast: "saved \(url.lastPathComponent)")
                Task { await refreshRecs() }
                if autoOpenAfterRecording {
                    Platform.open(directory)
                }
            }
        case .failed:
            finishSession()
            let message = job.latestErrorMessage ?? "recording failed"
            phase = .failed(message)
            show(toast: message, isError: true)
        case .cancelled:
            finishSession()
        }

        if !job.status.isTerminal {
            if let path = job.outputPath, path != activeOutputPath {
                activeOutputPath = path
                let activeStd = URL(fileURLWithPath: path).standardizedFileURL.path
                recentRecs.removeAll { $0.url.standardizedFileURL.path == activeStd }
            }
            let showMic = (job.settings?.includeMicrophone == true)
                && (job.settings?.showMicIndicator ?? true)
                && (job.status == .recording || job.status == .starting || job.status == .paused)
            let displayId = job.target?.kind == .display ? job.target?.id : nil
            micIndicator.update(visible: showMic, displayId: displayId)

            if phase == .stopping {
                if stoppingMenuBarText == nil {
                    stoppingMenuBarText = Self.menuBarText(phase: .recording, metrics: metrics)
                }
                menuBarText = stoppingMenuBarText ?? ""
            } else {
                menuBarText = Self.menuBarText(phase: phase, metrics: metrics)
            }
        }
    }

    private func finishSession() {
        micIndicator.hide()
        pollTask?.cancel()
        pollTask = nil
        activeJobId = nil
        activeOutputPath = nil
        stoppingMenuBarText = nil
        phase = .idle
        metrics = nil
        metricsText = ""
        elapsedText = "0:00"
        menuBarText = ""
    }

    // MARK: - Settings mutations (each persists exactly once)

    func update(_ mutate: (inout RecorderSettings) -> Void) {
        mutate(&settings)
        settings.applyPresetLimits()
        persist()
    }

    func select(targetKey: String) {
        selectedTargetKey = targetKey
        persist()
    }

    func setShowNerdLogs(_ value: Bool) {
        showNerdLogs = value
        persist()
    }

    func setAutoOpenAfterRecording(_ value: Bool) {
        autoOpenAfterRecording = value
        persist()
    }

    private func persist() {
        let config = AppConfig(
            settings: settings,
            selectedTargetKey: selectedTargetKey,
            showNerdLogs: showNerdLogs,
            autoOpenAfterRecording: autoOpenAfterRecording
        )
        ConfigStore.save(config)
    }

    // MARK: - Quit

    /// Stop any live job first and give the daemon a moment to reach a
    /// terminal state so the file is finalized, then quit regardless — the
    /// user asked to leave, and the daemon is a separate process.
    func quit() {
        guard let jobId = activeJobId else {
            NSApp.terminate(nil)
            return
        }
        pollTask?.cancel()
        pollTask = nil
        phase = .stopping
        // Use a separate short-timeout client so a cancelled in-flight poll
        // cannot leave quit queued behind the normal 10-second socket timeout.
        let quitDaemon = DaemonClient(timeoutSeconds: 1)
        Task { [quitDaemon] in
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            var consecutiveFailures = 0
            _ = try? await quitDaemon.stopJob(jobId)
            while ContinuousClock.now < deadline {
                if let job = try? await quitDaemon.showJob(jobId) {
                    consecutiveFailures = 0
                    if job.status.isTerminal { break }
                } else {
                    consecutiveFailures += 1
                    if consecutiveFailures >= 4 { break }
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
            NSApp.terminate(nil)
        }
    }

    // MARK: - Toasts

    func show(toast message: String, isError: Bool = false) {
        let item = WrecToast(text: message, isError: isError)
        toasts.append(item)
        if toasts.count > 3 {
            toasts.removeFirst(toasts.count - 3)
        }
    }

    func dismissToast(_ id: UUID) {
        toasts.removeAll { $0.id == id }
    }

    #if DEBUG
    /// Populates realistic state for `WREC_UI_PREVIEW` snapshots without a daemon.
    func applyPreviewState(recording: Bool) {
        screenPermission = .granted
        micPermission = .granted
        targets = [
            CaptureTarget(id: 1, name: "Built-in Retina Display", kind: .display),
            CaptureTarget(id: 2, name: "Studio Display", kind: .display),
            CaptureTarget(id: 42, name: "Ghostty — wrec", kind: .window),
            CaptureTarget(id: 43, name: "Safari — github.com/shivamdoting/wrec", kind: .window),
        ]
        selectedTargetKey = "display:1"
        recentRecs = [
            RecItem(
                url: URL(fileURLWithPath: "/tmp/wrec-2027-01-01-22-41-10.mov"),
                name: "wrec-2027-01-01-22-41-10.mov",
                sizeBytes: 18_420_000,
                modifiedAt: Date().addingTimeInterval(-95),
                durationSecs: 18,
                resolutionLabel: "1080P",
                hasAudio: true,
                thumbnail: Self.previewThumb(
                    top: NSColor(srgbRed: 0.12, green: 0.28, blue: 0.56, alpha: 1),
                    accent: NSColor(srgbRed: 0.24, green: 0.68, blue: 0.96, alpha: 1)
                )
            ),
            RecItem(
                url: URL(fileURLWithPath: "/tmp/wrec-2027-01-01-21-15-04.mov"),
                name: "wrec-2027-01-01-21-15-04.mov",
                sizeBytes: 64_800_000,
                modifiedAt: Date().addingTimeInterval(-5400),
                durationSecs: 161,
                resolutionLabel: "4K",
                hasAudio: true,
                thumbnail: Self.previewThumb(
                    top: NSColor(srgbRed: 0.16, green: 0.38, blue: 0.24, alpha: 1),
                    accent: NSColor(srgbRed: 0.38, green: 0.78, blue: 0.42, alpha: 1)
                )
            ),
            RecItem(
                url: URL(fileURLWithPath: "/tmp/wrec-2027-01-01-18-02-33.mov"),
                name: "wrec-2027-01-01-18-02-33.mov",
                sizeBytes: 4_120_000,
                modifiedAt: Date().addingTimeInterval(-17_200),
                durationSecs: 7,
                resolutionLabel: "720P",
                hasAudio: false,
                thumbnail: Self.previewThumb(
                    top: NSColor(srgbRed: 0.42, green: 0.18, blue: 0.44, alpha: 1),
                    accent: NSColor(srgbRed: 0.96, green: 0.62, blue: 0.18, alpha: 1)
                )
            ),
        ]
        if recording {
            phase = .recording
            let sample = RecorderMetrics(
                elapsedSecs: 84,
                outputBytes: 14_820_000,
                estimatedBitrateMbps: 1.4,
                frames: 2520,
                droppedFrames: 0
            )
            metrics = sample
            metricsText = Self.format(metrics: sample)
            elapsedText = "1:24"
            menuBarText = "1:24"
            showNerdLogs = true
        }
    }

    private static func previewThumb(top: NSColor, accent: NSColor) -> NSImage {
        let size = NSSize(width: 112, height: 68)
        return NSImage(size: size, flipped: false) { rect in
            top.setFill()
            rect.fill()
            NSColor(white: 0.08, alpha: 0.85).setFill()
            NSRect(x: 10, y: 10, width: 92, height: 46).fill()
            accent.setFill()
            NSRect(x: 10, y: 48, width: 92, height: 8).fill()
            NSColor(white: 0.9, alpha: 0.7).setFill()
            NSRect(x: 18, y: 34, width: 52, height: 4).fill()
            NSRect(x: 18, y: 24, width: 70, height: 4).fill()
            return true
        }
    }
    #endif

    // MARK: - Formatting (precomputed, views never interpolate)

    private static func format(metrics: RecorderMetrics) -> String {
        let size = WrecFormat.bytes(metrics.outputBytes)
        var text = String(format: "%@ · %.1f mbps", size, Double(metrics.estimatedBitrateMbps))
        if let frames = metrics.frames {
            text += " · \(frames) f"
        }
        return text
    }

    private static func menuBarText(phase: RecorderPhase, metrics: RecorderMetrics?) -> String {
        switch phase {
        case .recording, .pausing, .paused, .resuming:
            guard let metrics else { return "REC" }
            return String(
                format: "%d:%02d", metrics.elapsedSecs / 60, metrics.elapsedSecs % 60)
        case .stopping: return ""
        case .starting: return "…"
        default: return ""
        }
    }
}
