// Inline Prefs view inside the menu bar popover: flat 1px-ruled rows, classic
// square checkboxes, terse labels, zero nested cards.

import SwiftUI

struct SettingsView: View {
    @Bindable var model: RecorderModel
    @AppStorage("wrec.appearance") private var appearance = Appearance.system
    @State private var cliStatus = Platform.cliInstallStatus()
    @State private var skillStatus = Platform.skillInstallStatus()
    @State private var copiedCli = false
    @State private var updates = UpdateModel()

    var body: some View {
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
                    .frame(maxWidth: 175, alignment: .trailing)
                    .help(model.settings.outputDir)

                MacButton(title: "...", compact: true) {
                    Task {
                        if let url = await Platform.chooseFolder() {
                            model.update { $0.outputDir = url.path }
                            await model.refreshClips()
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
                label: "HIDE APP",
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
                        .foregroundStyle(Theme.ok)
                } else {
                    MacButton(title: "SCR", compact: true) {
                        Task { await model.refreshScreenPermission(requestIfNeeded: true) }
                    }
                }

                if model.micPermission.isGranted {
                    Text("MIC OK")
                        .font(Theme.pixel(9.5))
                        .foregroundStyle(Theme.ok)
                } else {
                    MacButton(title: "MIC", compact: true) {
                        Task { await model.requestMicPermission() }
                    }
                }
            }
        }

        MacRow("TOOLS") {
            HStack(spacing: 8) {
                if cliStatus == .installed {
                    Text("CLI OK")
                        .font(Theme.pixel(9.5))
                        .foregroundStyle(Theme.ok)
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
                        .foregroundStyle(Theme.ok)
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

        MacRow("VER", divider: false) {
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
                        updates.act()
                    }
                }

                MacButton(title: "GH", compact: true) {
                    Platform.open(Platform.githubURL)
                }
            }
        }
        .onAppear {
            cliStatus = Platform.cliInstallStatus()
            skillStatus = Platform.skillInstallStatus()
        }
    }

    private var versionText: String {
        let v = WrecBuild.artifactVersion.isEmpty ? "DEV" : WrecBuild.artifactVersion.uppercased()
        return v
    }

    private var updateLabel: String {
        switch updates.state {
        case .idle, .upToDate, .failed: "UPD"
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

    func act() {
        if case .available = state { install() } else { check() }
    }

    private func check() {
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
                state = .failed("\(error)")
            }
        }
    }

    private func install() {
        guard let release = pending else { return }
        state = .updating(release.version)
        Task {
            do {
                let ready = try await Updater.downloadAndApply(release, daemon: daemon)
                ConfigStore.flush()
                Updater.relaunchAndCleanup(ready)
                NSApp.terminate(nil)
            } catch {
                state = .failed("\(error)")
            }
        }
    }
}
