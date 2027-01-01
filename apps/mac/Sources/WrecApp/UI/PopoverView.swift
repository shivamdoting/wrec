// 1984 Classic Macintosh desk-accessory menu bar popover:
// pinstripe title bar, flat inverted tab strip, zero nested cards, terse
// single-line controls, and a 24pt bottom status bar.

import AppKit
import SwiftUI

enum WrecTab: String, CaseIterable, Identifiable, Hashable {
    case record
    case recs

    var id: Self { self }

    var title: String {
        switch self {
        case .record: "REC"
        case .recs: "RECS"
        }
    }
}

enum WrecPage: Hashable {
    case tab(WrecTab)
    case targets
    case settings
}

@MainActor
@Observable
final class WrecPlace {
    private(set) var page: WrecPage = .tab(.record)
    private var lastTab: WrecTab = .record
    private var heights: [WrecPage: CGFloat] = [:]
    var popoverVisible: Bool = false

    var height: CGFloat? { heights[page] }

    var showsTabStrip: Bool {
        if case .tab = page { return true }
        return false
    }

    func measured(_ height: CGFloat, for page: WrecPage) {
        if heights[page] != height {
            heights[page] = height
        }
    }

    func show(_ tab: WrecTab) {
        lastTab = tab
        page = .tab(tab)
    }

    func openTargets() {
        page = .targets
    }

    func toggleSettings() {
        page = page == .settings ? .tab(lastTab) : .settings
    }

    @discardableResult
    func back() -> Bool {
        if page == .settings || page == .targets {
            page = .tab(lastTab)
            return true
        }
        return false
    }
}

struct PopoverView: View {
    static let width: CGFloat = 324
    private static let titleBarHeight: CGFloat = 30
    private static let tabBarHeight: CGFloat = 24
    private static let statusBarHeight: CGFloat = 24

    static func chrome(for place: WrecPlace) -> CGFloat {
        titleBarHeight + 1 + (place.showsTabStrip ? tabBarHeight + 1 : 0) + 1 + statusBarHeight
    }

    @Bindable var model: RecorderModel
    let place: WrecPlace
    let dismiss: @MainActor () -> Void

    @AppStorage("wrec.appearance") private var appearance = Appearance.system

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            MacRule(strong: true)

            if case .tab(let activeTab) = place.page {
                tabStrip(active: activeTab)
                MacRule(strong: true)
            }

            ZStack {
                mountedPage(.tab(.record)) {
                    RecordView(model: model, openTargets: { place.openTargets() })
                }
                mountedPage(.tab(.recs)) {
                    RecsView(model: model, dismiss: dismiss)
                }
                mountedPage(.targets) {
                    TargetPickerView(model: model, onDone: { place.back() })
                }
                mountedPage(.settings) {
                    SettingsView(model: model)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .overlay(alignment: .bottom) {
                if !model.toasts.isEmpty {
                    WrecNoticeOverlay(toasts: model.toasts) { id in
                        model.dismissToast(id)
                    }
                    .padding(8)
                }
            }

            MacRule(strong: true)
            statusBar
        }
        .frame(width: Self.width)
        .frame(maxHeight: .infinity)
        .background(Theme.bg)
        .background { shortcuts }
        .onChange(of: appearance, initial: true) { _, value in
            #if DEBUG
            if ProcessInfo.processInfo.environment["WREC_UI_APPEARANCE"] != nil { return }
            #endif
            NSApp.appearance = value.native
        }
        .onChange(of: place.page) { _, newPage in
            if newPage == .tab(.recs) {
                Task { await model.refreshRecs() }
            } else if newPage == .targets {
                Task { await model.refreshTargetsIfStale() }
            }
        }
    }

    private func mountedPage<Content: View>(
        _ page: WrecPage,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let active = place.page == page
        return PopoverScroll { content() }
            .environment(\.pageHeight, PageHeight { place.measured($0, for: page) })
            .opacity(active ? 1 : 0)
            .zIndex(active ? 1 : 0)
            .allowsHitTesting(active)
            .accessibilityHidden(!active)
    }

    // MARK: - Classic Mac Pinstripe Title Bar

    private var titleBar: some View {
        MacTitleBar(title: windowTitle) {
            if !place.showsTabStrip {
                MacBoxButton(symbol: "chevron.left", helpText: "Back (esc)") {
                    place.back()
                }
            } else if model.phase.isActiveSession, place.page != .tab(.record) {
                HStack(spacing: 4) {
                    Rectangle()
                        .fill(model.phase == .paused ? Theme.warn : Theme.rec)
                        .frame(width: 7, height: 7)
                    Text(model.elapsedText)
                        .font(Theme.pixel(9.5))
                        .foregroundStyle(Theme.ink)
                }
            } else {
                Rectangle()
                    .fill(model.phase.isActiveSession ? (model.phase == .paused ? Theme.warn : Theme.rec) : Theme.ink)
                    .frame(width: 10, height: 10)
            }
        } trailing: {
            HStack(spacing: 3) {
                MacBoxButton(
                    symbol: "gearshape",
                    active: place.page == .settings,
                    activeColor: Theme.purple,
                    helpText: "Prefs (⌘,)"
                ) {
                    place.toggleSettings()
                }
                MacBoxButton(symbol: "power", helpText: "Quit") {
                    model.quit()
                }
            }
        }
    }

    private var windowTitle: String {
        switch place.page {
        case .targets:
            return model.settings.source == .display ? "DISPLAY" : "WINDOW"
        case .settings:
            return "PREFS"
        case .tab:
            let badge = WrecChannel.current.badge
            return badge.isEmpty ? "WREC" : "WREC \(badge)"
        }
    }

    // MARK: - Flat Inverted Tab Strip

    private func tabStrip(active: WrecTab) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(WrecTab.allCases.enumerated()), id: \.element) { index, tab in
                let isSelected = tab == active
                Button {
                    place.show(tab)
                } label: {
                    Text(tab.title)
                        .font(Theme.pixel(10))
                        .foregroundStyle(isSelected ? Color.white : Theme.dim)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(isSelected ? Theme.blue : Theme.bg)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .overlay(alignment: .leading) {
                    if index > 0 {
                        Theme.rule.frame(width: 1)
                    }
                }
            }
        }
        .frame(height: Self.tabBarHeight)
    }

    // MARK: - Bottom Status Strip

    private var statusBar: some View {
        HStack(spacing: 6) {
            Rectangle()
                .fill(statusDotColor)
                .frame(width: 6, height: 6)

            Text(statusText)
                .font(Theme.pixel(9.5))
                .foregroundStyle(statusColor)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 4)

            Button {
                dismiss()
                Platform.openRecordingsFolder(model.settings.outputDir)
            } label: {
                Text("DIR")
                    .font(Theme.pixel(9))
                    .foregroundStyle(Theme.dim)
                    .padding(.horizontal, 4)
                    .frame(height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(FlatRowStyle())
            .help("Open folder")

            Button {
                Task { await model.refreshAll() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(model.refreshing ? Theme.ink : Theme.dim)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(FlatRowStyle())
            .help("Refresh (⌘R)")
        }
        .padding(.horizontal, Theme.padX)
        .frame(height: Self.statusBarHeight)
        .background(Theme.well)
    }

    private var statusText: String {
        switch model.phase {
        case .recording:
            return !model.showNerdLogs || model.metricsText.isEmpty
                ? "REC" : model.metricsText.uppercased()
        case .paused:
            return "PAUSED \(model.elapsedText)"
        case .starting:
            return "START..."
        case .stopping:
            return "SAVE..."
        case .pausing:
            return "PAUSE..."
        case .resuming:
            return "RESUME..."
        case .loadingTargets:
            return "SCAN..."
        case .failed:
            return "ERR"
        case .idle:
            if !model.screenPermission.isGranted {
                return "NO PERM"
            }
            if place.page == .tab(.recs) {
                let n = model.recentRecs.count
                if n == 0 { return "0 RECS" }
                return "\(n) RECS · \(WrecFormat.bytes(model.totalRecsBytes))"
            }
            if place.page == .targets {
                return "\(model.visibleTargets.count) FOUND"
            }
            return "READY"
        }
    }

    private var statusDotColor: Color {
        switch model.phase {
        case .recording: Theme.rec
        case .paused: Theme.warn
        case .failed: Theme.rec
        default: model.screenPermission.isGranted ? Theme.ok : Theme.warn
        }
    }

    private var statusColor: Color {
        switch model.phase {
        case .recording: Theme.ink
        case .paused: Theme.warn
        case .failed: Theme.rec
        default: model.screenPermission.isGranted ? Theme.dim : Theme.warn
        }
    }

    // MARK: - Keyboard shortcuts

    private var shortcuts: some View {
        Group {
            Button("") { place.show(.record) }.keyboardShortcut("1", modifiers: .command)
            Button("") { place.show(.recs) }.keyboardShortcut("2", modifiers: .command)
            Button("") { Task { await model.refreshAll() } }
                .keyboardShortcut("r", modifiers: .command)
            Button("") { place.toggleSettings() }.keyboardShortcut(",", modifiers: .command)
            Button("") {
                if !place.back() { dismiss() }
            }
            .keyboardShortcut(.escape, modifiers: [])
        }
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
