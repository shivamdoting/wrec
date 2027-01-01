// Inline Prefs view inside the menu bar panel: holds the rare knobs (SIZE,
// FMT/FPS, LOOK, DIR, flags, permissions, tools, updates, QUIT) so REC stays
// brutally minimal.

import SwiftUI

struct SettingsView: View {
    @Bindable var model: RecorderModel
    @AppStorage("wrec.appearance") private var appearance = Appearance.system
    @State private var cliStatus = Platform.cliInstallStatus()
    @State private var skillStatus = Platform.skillInstallStatus()
    @State private var copiedCli = false
    @State private var updates = UpdateModel()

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
