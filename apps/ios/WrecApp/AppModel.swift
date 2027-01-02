// Single @Observable brain for Wrec iOS: coordinates local ReplayKit extension
// state (via LiveStateMmap + Darwin notifications), ActivityKit Live Activities,
// and remote Mac daemon sessions (via job.watch).

import ActivityKit
import Foundation
import Observation
import Photos
import UIKit

@MainActor
@Observable
final class WrecAppModel {
    var mode: WrecMode = .thisPhone {
        didSet {
            if mode == .mac {
                Task { await refreshMacState() }
            }
        }
    }

    // Shared settings (persisted to App Group UserDefaults so WrecBroadcast reads them).
    var settings: RecorderSettings = LiveStateStore.shared.loadLocalSettings() {
        didSet { LiveStateStore.shared.saveLocalSettings(settings) }
    }

    // Local iPhone broadcast state
    private(set) var localSnapshot = LiveBroadcastSnapshot()

    // Mac Companion state
    private(set) var pairedNodes: [PairedMacNode] = []
    var activeNodeId: String?
    private(set) var macReachability: RemoteMacClient.Reachability?
    private(set) var macTargets: [CaptureTarget] = []
    var selectedMacTargetKey: String?
    private(set) var macActiveJob: JobSnapshot?
    private(set) var macMetrics: RecorderMetrics?
    private(set) var isConnectingMac = false

    // Clips & UI
    private(set) var clips: [ClipItem] = []
    private(set) var isLoadingClips = false
    var toast: String?
    var showClipsSheet = false
    var showNodesSheet = false
    var shareFileURL: URL?

    @ObservationIgnored private let remote = RemoteMacClient()
    @ObservationIgnored private var watchTask: Task<Void, Never>?
    @ObservationIgnored private var localPollTask: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?

    init() {
        loadPairedNodes()
        refreshLocalSnapshot()
        refreshLocalClips()
        installLocalDarwinObserver()
    }

    // MARK: - Computed

    var activeNode: PairedMacNode? {
        guard let id = activeNodeId else { return pairedNodes.first }
        return pairedNodes.first { $0.id == id } ?? pairedNodes.first
    }

    var visibleMacTargets: [CaptureTarget] {
        macTargets.filter { $0.kind == settings.source }
    }

    var selectedMacTarget: CaptureTarget? {
        let vis = visibleMacTargets
        if let key = selectedMacTargetKey, let found = vis.first(where: { $0.key == key }) {
            return found
        }
        return vis.first
    }

    var isLocalLive: Bool {
        localSnapshot.phase == .starting || localSnapshot.phase == .recording || localSnapshot.phase == .paused
    }

    var isMacLive: Bool {
        macActiveJob?.status.isActive == true
    }

    var isCurrentModeLive: Bool {
        mode == .thisPhone ? isLocalLive : isMacLive
    }

    var isCurrentModePaused: Bool {
        if mode == .thisPhone { return localSnapshot.phase == .paused }
        return macActiveJob?.status == .paused
    }

    // MARK: - Local iPhone Controls

    func refreshLocalSnapshot() {
        let snap = LiveStateStore.shared.read()
        // Treat stale snapshots (> 6s without update while recording) as idle (e.g. post-SIGKILL).
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        if snap.phase != .idle && snap.updatedAtMs > 0 && nowMs > snap.updatedAtMs + 6_000 {
            localSnapshot = LiveBroadcastSnapshot()
        } else {
            localSnapshot = snap
        }
        syncLiveActivity()
        if localSnapshot.phase == .idle {
            refreshLocalClips()
        }
    }

    func toggleLocalPause() {
        WrecDarwinNotify.post(WrecDarwinNotify.requestTogglePause)
    }

    func stopLocalBroadcast() {
        WrecDarwinNotify.post(WrecDarwinNotify.requestStop)
        showToast("Stopping iPhone recording…")
    }

    private func installLocalDarwinObserver() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(
            center,
            observer,
            { _, obs, _, _, _ in
                guard let obs else { return }
                let model = Unmanaged<WrecAppModel>.fromOpaque(obs).takeUnretainedValue()
                Task { @MainActor in
                    model.refreshLocalSnapshot()
                }
            },
            WrecDarwinNotify.stateChanged as CFString,
            nil,
            .deliverImmediately
        )
    }

    // MARK: - Mac Companion

    func refreshMacState() async {
        guard let node = activeNode else {
            macReachability = nil
            macTargets = []
            macActiveJob = nil
            return
        }
        isConnectingMac = true
        defer { isConnectingMac = false }

        guard let reach = await remote.resolveEndpoint(for: node) else {
            macReachability = nil
            showToast("\(node.name) unreachable on LAN or Tailscale")
            return
        }
        macReachability = reach

        do {
            async let targetsTask = remote.listTargets(node: node, host: reach.host)
            async let jobTask = remote.activeJob(node: node, host: reach.host)
            macTargets = try await targetsTask
            macActiveJob = try await jobTask
            if let job = macActiveJob, job.status.isActive {
                startWatchingMac(node: node, host: reach.host, jobId: job.id)
            }
            syncLiveActivity()
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func startMacRecording() async {
        guard let node = activeNode, let reach = macReachability else {
            showToast("Pair or reconnect to a Mac first")
            showNodesSheet = true
            return
        }
        do {
            let job = try await remote.startRecording(
                node: node,
                host: reach.host,
                target: selectedMacTarget,
                settings: settings
            )
            macActiveJob = job
            macMetrics = nil
            startWatchingMac(node: node, host: reach.host, jobId: job.id)
            syncLiveActivity()
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func toggleMacPause() async {
        guard let node = activeNode, let reach = macReachability, let job = macActiveJob else { return }
        do {
            macActiveJob = job.status == .paused
                ? try await remote.resumeJob(node: node, host: reach.host, jobId: job.id)
                : try await remote.pauseJob(node: node, host: reach.host, jobId: job.id)
            syncLiveActivity()
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func stopMacRecording() async {
        guard let node = activeNode, let reach = macReachability, let job = macActiveJob else { return }
        do {
            macActiveJob = try await remote.stopJob(node: node, host: reach.host, jobId: job.id)
            syncLiveActivity()
        } catch {
            showToast(error.localizedDescription)
        }
    }

    private func startWatchingMac(node: PairedMacNode, host: String, jobId: UInt64) {
        watchTask?.cancel()
        watchTask = Task { [weak self] in
            guard let self else { return }
            do {
                let stream = await remote.watchStream(node: node, host: host, jobId: jobId)
                for try await ev in stream {
                    if let job = ev.job {
                        self.macActiveJob = job
                    }
                    if let metrics = ev.metrics {
                        self.macMetrics = metrics
                    }
                    self.syncLiveActivity()
                    if ev.event == "job.finished" {
                        self.showToast("Mac recording saved")
                        await self.refreshAllClips()
                        break
                    }
                }
            } catch {
                // Stream closed on backgrounding or stop — silent unless foreground error.
            }
        }
    }

    // MARK: - Pairing

    func pairWithURI(_ uri: String) async {
        guard let payload = PairingPayload.parse(uri: uri) else {
            showToast("Invalid Wrec pairing QR / URI")
            return
        }
        await pair(payload: payload)
    }

    func pair(payload: PairingPayload) async {
        do {
            let node = try await remote.pair(payload: payload, deviceName: UIDevice.current.name)
            pairedNodes.removeAll { $0.id == node.id || $0.name == node.name }
            pairedNodes.insert(node, at: 0)
            activeNodeId = node.id
            savePairedNodes()
            showNodesSheet = false
            mode = .mac
            showToast("Paired with \(node.name)")
            await refreshMacState()
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func removeNode(_ node: PairedMacNode) {
        pairedNodes.removeAll { $0.id == node.id }
        if activeNodeId == node.id { activeNodeId = pairedNodes.first?.id }
        savePairedNodes()
    }

    private func loadPairedNodes() {
        guard let data = LiveStateStore.shared.sharedDefaults.data(forKey: "wrec.paired.nodes"),
              let nodes = try? JSONDecoder().decode([PairedMacNode].self, from: data)
        else { return }
        pairedNodes = nodes
        activeNodeId = nodes.first?.id
    }

    private func savePairedNodes() {
        if let data = try? JSONEncoder().encode(pairedNodes) {
            LiveStateStore.shared.sharedDefaults.set(data, forKey: "wrec.paired.nodes")
        }
    }

    // MARK: - Clips & Handoff

    func refreshLocalClips() {
        let local = LiveStateStore.shared.listLocalClips()
        let remoteOnly = clips.filter { $0.origin == .mac }
        clips = (local + remoteOnly).sorted { $0.createdAt > $1.createdAt }
    }

    private func resolveReachability(for node: PairedMacNode) async -> RemoteMacClient.Reachability? {
        if let existing = macReachability { return existing }
        let resolved = await remote.resolveEndpoint(for: node)
        macReachability = resolved
        return resolved
    }

    func refreshAllClips() async {
        isLoadingClips = true
        defer { isLoadingClips = false }
        let local = LiveStateStore.shared.listLocalClips()
        var remoteClips: [ClipItem] = []
        if let node = activeNode, let reach = await resolveReachability(for: node) {
            remoteClips = (try? await remote.listClips(node: node, host: reach.host)) ?? []
        }
        clips = (local + remoteClips).sorted { $0.createdAt > $1.createdAt }
    }

    func pullClip(_ clip: ClipItem) async {
        guard let node = activeNode,
              let reach = await resolveReachability(for: node)
        else {
            showToast("Mac unreachable")
            return
        }
        do {
            showToast("Pulling \(clip.filename)…")
            let url = try await remote.pullClip(node: node, host: reach.host, clip: clip)
            shareFileURL = url
            showToast("Ready to share \(clip.filename)")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func pushClipToMac(_ clip: ClipItem) async {
        guard let localURL = clip.localURL,
              let node = activeNode,
              let reach = await resolveReachability(for: node)
        else {
            showToast("Pair a Mac first to push clips")
            return
        }
        do {
            showToast("Pushing to \(node.name)…")
            try await remote.pushClip(node: node, host: reach.host, fileURL: localURL)
            showToast("Saved in \(node.name) ~/Movies/Wrec")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func saveClipToPhotos(_ clip: ClipItem) async {
        guard let localURL = clip.localURL else { return }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            showToast("Allow Photos access in Settings to save clips")
            return
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: localURL)
            }
            showToast("Saved to Photos")
        } catch {
            showToast("Save failed: \(error.localizedDescription)")
        }
    }

    func deleteLocalClip(_ clip: ClipItem) {
        guard let url = clip.localURL else { return }
        try? FileManager.default.removeItem(at: url)
        refreshLocalClips()
    }

    // MARK: - Live Activity (Dynamic Island + Lock Screen)

    private func syncLiveActivity() {
        let activeLocal = isLocalLive
        let activeMac = isMacLive
        guard activeLocal || activeMac else {
            Task {
                for act in Activity<WrecActivityAttributes>.activities {
                    await act.end(nil, dismissalPolicy: .immediate)
                }
            }
            return
        }

        let contentState: WrecActivityAttributes.ContentState
        let modeTitle: String
        let startedAt: Date
        let isRemote: Bool

        if activeLocal {
            isRemote = false
            modeTitle = "THIS IPHONE"
            startedAt = localSnapshot.startedAtMs > 0
                ? Date(timeIntervalSince1970: Double(localSnapshot.startedAtMs) / 1000.0)
                : Date()
            contentState = WrecActivityAttributes.ContentState(
                isPaused: localSnapshot.phase == .paused,
                outputBytes: localSnapshot.outputBytes,
                bitrateMbps: localSnapshot.bitrateMbps,
                droppedFrames: localSnapshot.droppedFrames,
                rssMb: localSnapshot.rssMb,
                statusLabel: localSnapshot.phase == .paused ? "PAUSED" : "REC"
            )
        } else {
            isRemote = true
            modeTitle = "MAC · \(activeNode?.name ?? "MAC")"
            let ms = macActiveJob?.startedAtMs ?? UInt64(Date().timeIntervalSince1970 * 1000)
            startedAt = Date(timeIntervalSince1970: Double(ms) / 1000.0)
            contentState = WrecActivityAttributes.ContentState(
                isPaused: macActiveJob?.status == .paused,
                outputBytes: macMetrics?.outputBytes ?? 0,
                bitrateMbps: macMetrics?.estimatedBitrateMbps ?? 0,
                droppedFrames: macMetrics?.droppedFrames ?? 0,
                rssMb: nil,
                statusLabel: macActiveJob?.status == .paused ? "PAUSED" : "REC"
            )
        }

        let preset = settings.presetSummary
        Task {
            if let existing = Activity<WrecActivityAttributes>.activities.first {
                await existing.update(ActivityContent(state: contentState, staleDate: nil))
            } else if ActivityAuthorizationInfo().areActivitiesEnabled {
                let attrs = WrecActivityAttributes(
                    mode: modeTitle,
                    presetLabel: preset,
                    startedAt: startedAt,
                    isRemoteMac: isRemote
                )
                _ = try? Activity.request(
                    attributes: attrs,
                    content: ActivityContent(state: contentState, staleDate: nil),
                    pushType: nil
                )
            }
        }
    }

    // MARK: - Toast

    func showToast(_ message: String) {
        toast = message
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(for: .seconds(3.5))
            if !Task.isCancelled {
                self.toast = nil
            }
        }
    }
}
