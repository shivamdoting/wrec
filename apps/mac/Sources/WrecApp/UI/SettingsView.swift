// Inline Prefs view inside the menu bar panel: holds the rare knobs (SIZE,
// FMT/FPS, LOOK, DIR, flags, permissions, tools, iPhone companion, updates,
// QUIT) so REC stays brutally minimal.

import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

struct SettingsView: View {
    @Bindable var model: RecorderModel
    @AppStorage("wrec.appearance") private var appearance = Appearance.system
    @State private var cliStatus = Platform.cliInstallStatus()
    @State private var skillStatus = Platform.skillInstallStatus()
    @State private var copiedCli = false
    @State private var updates = UpdateModel()
    @State private var remote = RemoteCompanionModel()

    var body: some View {
        let allowedResolutions = Resolution.allCases.filter(model.settings.resolutionAllowed)
        let allowedFps = FrameRate.allCases.filter(model.settings.fpsAllowed)

        MacRow("SIZE") {
            MacSegment(
                allowedResolutions,
                selection: Binding(
                    get: { model.settings.resolution },
                    set: { value in model.update { $0.resolution = value } }
                ),
                label: {
                    switch $0 {
                    case .native: "ORIG"
                    case .r720p: "720"
                    case .r1080p: "1080"
                    case .r2k: "2K"
                    case .r4k: "4K"
                    }
                }
            )
        }

        MacRow("FMT") {
            HStack(spacing: 6) {
                MacSegment(
                    Codec.allCases,
                    selection: Binding(
                        get: { model.settings.codec },
                        set: { value in model.update { $0.codec = value } }
                    ),
                    label: { $0 == .hevc ? "HEVC" : "H264" }
                )

                MacSegment(
                    allowedFps,
                    selection: Binding(
                        get: { model.settings.fps },
                        set: { value in model.update { $0.fps = value } }
                    ),
                    label: { $0.rawValue }
                )
            }
        }

        MacRow("LOOK") {
            MacSegment(Appearance.allCases, selection: $appearance, label: \.shortLabel)
        }

        MacRow("DIR") {
            HStack(spacing: 6) {
                Text(WrecFormat.shortPath(model.settings.outputDir))
                    .font(Theme.mono(10.5))
                    .foregroundStyle(Theme.dim)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 160, alignment: .trailing)
                    .help(model.settings.outputDir)

                MacButton(title: "...", compact: true) {
                    Task {
                        if let url = await Platform.chooseFolder() {
                            model.update { $0.outputDir = url.path }
                            await model.refreshRecs()
                        }
                    }
                }
            }
        }

        HStack(spacing: 0) {
            MacCheck(
                label: "CURSOR",
                isOn: Binding(
                    get: { model.settings.includeCursor },
                    set: { value in model.update { $0.includeCursor = value } }
                )
            )
            .frame(maxWidth: .infinity, alignment: .leading)

            MacCheck(
                label: "HIDE",
                isOn: Binding(
                    get: { model.settings.hideWrec },
                    set: { value in model.update { $0.hideWrec = value } }
                )
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, Theme.padX)
        .frame(height: Theme.rowHeight)
        .overlay(alignment: .bottom) { MacRule() }

        HStack(spacing: 0) {
            MacCheck(
                label: "STATS",
                isOn: Binding(
                    get: { model.showNerdLogs },
                    set: { model.setShowNerdLogs($0) }
                )
            )
            .frame(maxWidth: .infinity, alignment: .leading)

            MacCheck(
                label: "OPEN DIR",
                isOn: Binding(
                    get: { model.autoOpenAfterRecording },
                    set: { model.setAutoOpenAfterRecording($0) }
                )
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, Theme.padX)
        .frame(height: Theme.rowHeight)
        .overlay(alignment: .bottom) { MacRule(strong: true) }

        MacRow("PERM") {
            HStack(spacing: 8) {
                if model.screenPermission.isGranted {
                    Text("SCR OK")
                        .font(Theme.pixel(9.5))
                        .foregroundStyle(Theme.ink)
                } else {
                    MacButton(title: "SCR", compact: true) {
                        Task { await model.refreshScreenPermission(requestIfNeeded: true) }
                    }
                }

                if model.micPermission.isGranted {
                    Text("MIC OK")
                        .font(Theme.pixel(9.5))
                        .foregroundStyle(Theme.ink)
                } else {
                    MacButton(title: "MIC", compact: true) {
                        Task { await model.requestMicPermission() }
                    }
                }
            }
        }

        MacRow("TOOLS") {
            HStack(spacing: 6) {
                if cliStatus == .installed {
                    Text("CLI OK")
                        .font(Theme.pixel(9.5))
                        .foregroundStyle(Theme.ink)
                } else {
                    MacButton(title: copiedCli ? "COPIED" : "CLI", compact: true) {
                        Platform.copyToClipboard(Platform.cliInstallCommand())
                        copiedCli = true
                        model.show(toast: "copied cli cmd")
                    }
                }

                if skillStatus == .installed {
                    Text("SKILL OK")
                        .font(Theme.pixel(9.5))
                        .foregroundStyle(Theme.ink)
                } else {
                    MacButton(title: "SKILL", compact: true) {
                        try? Platform.installSkill()
                        skillStatus = Platform.skillInstallStatus()
                        if skillStatus == .installed {
                            model.show(toast: "skill installed")
                        }
                    }
                }
            }
        }

        MacRow("IOS") {
            HStack(spacing: 6) {
                let enabled = remote.status?.enabled ?? false
                MacButton(
                    title: enabled ? "ON" : "OFF",
                    disabled: remote.busy,
                    compact: true
                ) {
                    Task { await remote.setEnabled(!enabled) }
                }

                if enabled {
                    MacButton(
                        title: remote.pairing == nil ? "PAIR" : "NEW QR",
                        disabled: remote.busy,
                        compact: true
                    ) {
                        Task { await remote.beginPair() }
                    }
                }
            }
        }

        if let pairing = remote.pairing, let qr = remote.qrImage {
            HStack(alignment: .center, spacing: 10) {
                Image(nsImage: qr)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 84, height: 84)
                    .overlay(Rectangle().stroke(Theme.ink, lineWidth: 1))

                VStack(alignment: .leading, spacing: 4) {
                    Text("CODE \(pairing.code)")
                        .font(Theme.pixel(10))
                        .foregroundStyle(Theme.ink)
                    if let host = remote.status?.lanIp ?? remote.status?.tailscaleIp {
                        Text("\(host):\(pairing.port)")
                            .font(Theme.mono(9.5))
                            .foregroundStyle(Theme.dim)
                            .lineLimit(1)
                    }
                    MacButton(title: "COPY URI", compact: true) {
                        Platform.copyToClipboard(pairing.pairUri)
                        model.show(toast: "copied pair uri")
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.padX)
            .padding(.vertical, 8)
            .overlay(alignment: .bottom) { MacRule() }
        }

        if let devices = remote.status?.pairedDevices, !devices.isEmpty {
            ForEach(devices) { dev in
                MacRow("PAIR") {
                    HStack(spacing: 6) {
                        Text(dev.name.uppercased())
                            .font(Theme.pixel(9.5))
                            .foregroundStyle(Theme.dim)
                            .lineLimit(1)
                        MacButton(title: "REVOKE", compact: true) {
                            Task { await remote.revoke(dev.id) }
                        }
                    }
                }
            }
        }

        MacRow("WREC", divider: hasUpdateError) {
            HStack(spacing: 6) {
                Text(versionText)
                    .font(Theme.pixel(9.5))
                    .foregroundStyle(Theme.dim)

                if updates.state != .ineligible {
                    MacButton(
                        title: updateLabel,
                        disabled: updates.state.buttonDisabled,
                        compact: true
                    ) {
                        updates.act(onError: { model.show(toast: $0, isError: true) })
                    }
                }

                MacButton(title: "QUIT", accent: Theme.rec, compact: true) {
                    model.quit()
                }
            }
        }
        .onAppear {
            cliStatus = Platform.cliInstallStatus()
            skillStatus = Platform.skillInstallStatus()
            Task { await remote.refresh() }
        }

        if case .failed(let message) = updates.state {
            Text(message.uppercased())
                .font(Theme.pixel(9))
                .foregroundStyle(Theme.rec)
                .lineLimit(2)
                .padding(.horizontal, Theme.padX)
                .padding(.vertical, 6)
        }
    }

    private var hasUpdateError: Bool {
        if case .failed = updates.state { return true }
        return false
    }

    private var versionText: String {
        WrecBuild.artifactVersion.isEmpty ? "DEV" : WrecBuild.artifactVersion.uppercased()
    }

    private var updateLabel: String {
        switch updates.state {
        case .idle: "UPD"
        case .upToDate: "OK"
        case .failed: "RETRY"
        case .checking: "..."
        case .available: "GET"
        case .updating: "..."
        case .ineligible: "UPD"
        }
    }
}

@MainActor
@Observable
private final class RemoteCompanionModel {
    private(set) var status: RemoteStatus?
    private(set) var pairing: PairingInfo?
    private(set) var qrImage: NSImage?
    private(set) var busy = false
    @ObservationIgnored private let daemon = DaemonClient()

    func refresh() async {
        do {
            try await daemon.ensure()
            status = try await daemon.remoteStatus()
        } catch {
            // Leave dormant if daemon is not reachable yet.
        }
    }

    func setEnabled(_ enabled: Bool) async {
        busy = true
        defer { busy = false }
        do {
            try await daemon.ensure()
            status = enabled ? try await daemon.remoteEnable() : try await daemon.remoteDisable()
            if !enabled {
                pairing = nil
                qrImage = nil
            }
        } catch {
            // Ignore transient IPC error; user can retry.
        }
    }

    func beginPair() async {
        busy = true
        defer { busy = false }
        do {
            try await daemon.ensure()
            let info = try await daemon.remotePair()
            pairing = info
            qrImage = Self.makeQRCode(from: info.pairUri)
            status = try await daemon.remoteStatus()
        } catch {
            // Ignore transient IPC error; user can retry.
        }
    }

    func revoke(_ deviceId: String) async {
        if let updated = try? await daemon.remoteRevoke(deviceId) {
            status = updated
        }
    }

    private static func makeQRCode(from text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 7, y: 7))
        let ctx = CIContext()
        guard let cg = ctx.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: 120, height: 120))
    }
}

@MainActor
@Observable
private final class UpdateModel {
    private(set) var state: UpdateState
    @ObservationIgnored private var pending: Updater.Release?
    @ObservationIgnored private let daemon = DaemonClient()

    init() {
        state = Updater.eligibleBundle() == nil ? .ineligible : .idle
    }

    func act(onError: @escaping @MainActor (String) -> Void) {
        if case .available = state { install(onError: onError) } else { check(onError: onError) }
    }

    private func check(onError: @escaping @MainActor (String) -> Void) {
        state = .checking
        Task {
            do {
                if let release = try await Updater.check() {
                    pending = release
                    state = .available(release.version)
                } else {
                    state = .upToDate
                }
            } catch {
                let message = "\(error)"
                state = .failed(message)
                onError(message)
            }
        }
    }

    private func install(onError: @escaping @MainActor (String) -> Void) {
        guard let release = pending else { return }
        state = .updating(release.version)
        Task {
            do {
                let ready = try await Updater.downloadAndApply(release, daemon: daemon)
                ConfigStore.flush()
                Updater.relaunchAndCleanup(ready)
                NSApp.terminate(nil)
            } catch {
                let message = "\(error)"
                state = .failed(message)
                onError(message)
            }
        }
    }
}
