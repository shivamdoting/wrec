// Ultra-minimal 1984 Classic Macintosh menu-bar panel: pinstripe title bar,
// flat inverted REC | RECS strip, zero nested cards, zero idle footer bloat.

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
    static let width: CGFloat = 296
    private static let titleBarHeight: CGFloat = 28
    private static let tabBarHeight: CGFloat = 22
    private static let statusBarHeight: CGFloat = 24

    static func showsStatusBar(for place: WrecPlace, model: RecorderModel) -> Bool {
        switch place.page {
        case .tab(.recs), .targets:
            return true
        case .tab(.record):
            return model.phase.isActiveSession && model.showNerdLogs && !model.metricsText.isEmpty
        case .settings:
            return false
        }
    }

    static func chrome(for place: WrecPlace, model: RecorderModel) -> CGFloat {
        let tabs: CGFloat = place.showsTabStrip ? (tabBarHeight + 1) : 0
        let status: CGFloat = showsStatusBar(for: place, model: model) ? (statusBarHeight + 1) : 0
        return titleBarHeight + 1 + tabs + status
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

            if Self.showsStatusBar(for: place, model: model) {
                MacRule(strong: true)
                statusBar
            }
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
                        .fill(model.phase == .paused ? Theme.dim : Theme.rec)
                        .frame(width: 7, height: 7)
                    Text(model.elapsedText)
                        .font(Theme.pixel(9.5))
                        .foregroundStyle(Theme.ink)
                }
            } else {
                ZStack {
                    Rectangle()
                        .fill(model.phase.isActiveSession && model.phase != .paused ? Theme.rec : Theme.face)
                        .frame(width: 18, height: 18)
                        .overlay(Rectangle().strokeBorder(Theme.rule, lineWidth: 1))
                    if model.phase == .paused {
                        HStack(spacing: 2) {
                            Rectangle().fill(Theme.ink).frame(width: 2.5, height: 8)
                            Rectangle().fill(Theme.ink).frame(width: 2.5, height: 8)
                        }
                    } else if model.phase.isActiveSession {
                        Rectangle()
                            .fill(Color.white)
                            .frame(width: 6, height: 6)
                    } else {
                        Circle()
                            .fill(Theme.rec)
                            .frame(width: 8, height: 8)
                    }
                }
            }
        } trailing: {
            MacBoxButton(
                symbol: "gearshape",
                active: place.page == .settings,
                helpText: "Prefs (⌘,)"
            ) {
                place.toggleSettings()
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
                        .foregroundStyle(isSelected ? Theme.bg : Theme.dim)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(isSelected ? Theme.ink : Theme.bg)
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

    // MARK: - Contextual Status Strip (only shown on RECS, TARGETS, or live STATS)

    private var statusBar: some View {
        HStack(spacing: 6) {
            Text(statusText)
                .font(Theme.pixel(9.5))
                .foregroundStyle(Theme.dim)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 4)

            if place.page == .tab(.recs) {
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
            }

            if place.page == .tab(.recs) || place.page == .targets {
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
        }
        .padding(.horizontal, Theme.padX)
        .frame(height: Self.statusBarHeight)
        .background(Theme.well)
    }

    private var statusText: String {
        switch place.page {
        case .tab(.recs):
            let n = model.recentRecs.count
            return n == 0 ? "0 RECS" : "\(n) RECS · \(WrecFormat.bytes(model.totalRecsBytes))"
        case .targets:
            return "\(model.visibleTargets.count) FOUND"
        default:
            return model.metricsText.uppercased()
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
