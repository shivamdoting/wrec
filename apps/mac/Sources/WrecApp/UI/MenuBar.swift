// wrec's place in the menu bar: a crisp 14×14 viewfinder mark, live elapsed
// time while recording, and a borderless 0px-corner Classic Macintosh NSPanel
// anchored right below the status item (no macOS rounded NSPopover mask).

import AppKit
import Observation
import SwiftUI

private final class WrecPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class MenuBar: NSObject {
    private static let shadowInset: CGFloat = 3

    private let model: RecorderModel
    private let place = WrecPlace()
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let panel: WrecPanel
    private var globalClickMonitor: Any?
    private var localKeyMonitor: Any?
    private var spaceObserver: Any?
    private var appActivateObserver: Any?
    private var closedAt = Date.distantPast

    init(model: RecorderModel) {
        self.model = model

        panel = WrecPanel(
            contentRect: NSRect(x: 0, y: 0, width: PopoverView.width + Self.shadowInset, height: 220),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()

        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        let dismiss: @MainActor () -> Void = { [weak self] in
            self?.close()
        }
        let root = PopoverView(model: model, place: place, dismiss: dismiss)
            .overlay(Rectangle().strokeBorder(Theme.rule, lineWidth: 1))
            .background(alignment: .topLeading) {
                Theme.shadow.offset(x: Self.shadowInset, y: Self.shadowInset)
            }
            .padding(.trailing, Self.shadowInset)
            .padding(.bottom, Self.shadowInset)

        let host = NSHostingView(rootView: root)
        panel.contentView = host

        if let button = item.button {
            button.imagePosition = .imageLeading
            button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
            button.target = self
            button.action = #selector(toggle)
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
            button.setAccessibilityLabel(WrecChannel.current.appName)
        }

        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }

        appActivateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                as? NSRunningApplication)?.processIdentifier
            let me = ProcessInfo.processInfo.processIdentifier
            guard pid != me else { return }
            MainActor.assumeIsolated { self?.close() }
        }

        followStatusItem()
        followHeight()
    }

    /// Redraws the status bar item only when phase or timer changes (0 idle work).
    private func followStatusItem() {
        withObservationTracking {
            draw()
        } onChange: { [weak self] in
            Task { @MainActor in self?.followStatusItem() }
        }
    }

    /// Keeps the borderless panel sized snugly to the active page, anchored at its top edge.
    private func followHeight() {
        withObservationTracking {
            fit()
        } onChange: { [weak self] in
            Task { @MainActor in self?.followHeight() }
        }
    }

    private func fit() {
        let contentH = place.height.map { $0 + PopoverView.chrome(for: place, model: model) }
        let screen = item.button?.window?.screen ?? NSScreen.main
        let room = (screen?.visibleFrame.height ?? 700) - 36
        let height = min(contentH ?? max(panel.frame.height - Self.shadowInset, 195), room)
        let size = NSSize(
            width: PopoverView.width + Self.shadowInset,
            height: height + Self.shadowInset
        )
        if panel.isVisible {
            var frame = panel.frame
            let top = frame.maxY
            frame.size = size
            frame.origin.y = top - size.height
            if panel.frame != frame {
                panel.setFrame(frame, display: true)
            }
        } else if panel.frame.size != size {
            panel.setContentSize(size)
        }
    }

    private func positionUnderStatusItem() {
        guard let button = item.button, let buttonWindow = button.window else { return }
        let buttonInScreen = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = buttonWindow.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let size = panel.frame.size
        let idealX = buttonInScreen.midX - PopoverView.width / 2
        let clampedX = min(
            max(idealX, visible.minX + 6),
            visible.maxX - size.width - 6
        )
        let originY = buttonInScreen.minY - size.height - 4
        panel.setFrameOrigin(NSPoint(x: clampedX.rounded(), y: originY.rounded()))
    }

    private func draw() {
        guard let button = item.button else { return }
        let phase = model.phase
        let text = model.menuBarText

        let mark: NSImage
        switch phase {
        case .recording, .starting, .resuming, .stopping:
            mark = WrecMark.recordingImage
        case .paused, .pausing:
            mark = WrecMark.pausedImage
        default:
            mark = WrecMark.idleImage
        }

        if button.image !== mark {
            button.image = mark
        }

        let title = text.isEmpty ? "" : " \(text)"
        if button.title != title {
            button.title = title
        }

        switch phase {
        case .recording:
            button.toolTip = "wrec · recording \(text)"
        case .paused:
            button.toolTip = "wrec · paused \(text)"
        default:
            button.toolTip = WrecChannel.current.appName
        }
    }

    @objc private func toggle() {
        if panel.isVisible {
            close()
            return
        }
        guard Date.now.timeIntervalSince(closedAt) > 0.15 else { return }
        show()
    }

    func showSettings() {
        if place.page != .settings {
            place.toggleSettings()
        }
        show()
    }

    func show() {
        if panel.isVisible {
            panel.makeKeyAndOrderFront(nil)
            return
        }
        place.popoverVisible = true
        fit()
        positionUnderStatusItem()
        panel.makeKeyAndOrderFront(nil)
        startDismissMonitors()

        Task {
            await model.refreshMicPermission()
            if !model.screenPermission.isGranted {
                await model.refreshScreenPermission(requestIfNeeded: false)
            }
            await model.refreshTargetsIfStale()
            await model.adoptRunningJob()
            if place.page == .tab(.recs) {
                await model.refreshRecs()
            }
        }
    }

    func close() {
        guard panel.isVisible else { return }
        stopDismissMonitors()
        panel.orderOut(nil)
        closedAt = .now
        place.popoverVisible = false
    }

    private func startDismissMonitors() {
        stopDismissMonitors()
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.panel.isVisible else { return }
                let mouse = NSEvent.mouseLocation
                if self.panel.frame.contains(mouse) { return }
                if let btn = self.item.button, let win = btn.window {
                    let btnRect = win.convertToScreen(btn.convert(btn.bounds, to: nil))
                    if btnRect.contains(mouse) { return }
                }
                self.close()
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
            [weak self] event in
            guard let self, self.panel.isVisible else { return event }
            if event.window !== self.panel && event.window !== self.item.button?.window {
                self.close()
            }
            return event
        }
    }

    private func stopDismissMonitors() {
        if let m = globalClickMonitor {
            NSEvent.removeMonitor(m)
            globalClickMonitor = nil
        }
        if let m = localKeyMonitor {
            NSEvent.removeMonitor(m)
            localKeyMonitor = nil
        }
    }
}

/// Pure black-and-white Cascade menu bar icon (`18×18`): rounded outer tile
/// with razor-sharp `0px` nested L-frames and focal square at idle, inverted
/// white tile + sharp `0px` black STOP square while recording, and black tile
/// + sharp `0px` white pause bars while paused.
enum WrecMark {
    private static func rgba(_ hex: UInt32, _ alpha: CGFloat = 1.0) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 255) / 255.0,
            green: CGFloat((hex >> 8) & 255) / 255.0,
            blue: CGFloat(hex & 255) / 255.0,
            alpha: alpha
        )
    }

    @MainActor static let idleImage: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { rect in
            let tileRect = rect.insetBy(dx: 0.5, dy: 0.5)
            let tile = NSBezierPath(roundedRect: tileRect, xRadius: 4.2, yRadius: 4.2)

            NSGraphicsContext.saveGraphicsState()
            tile.addClip()

            let o = tileRect.origin
            let s = tileRect.width

            // Pure white field
            rgba(0xF5F5F5).setFill()
            tileRect.fill()

            // Pure black razor-sharp 0px nested cascade steps
            rgba(0x0A0A0A).setFill()
            // Outer top-left L-frame
            NSRect(x: o.x, y: o.y, width: s, height: s * 0.21).fill()
            NSRect(x: o.x, y: o.y, width: s * 0.21, height: s).fill()
            // Middle nested L-frame
            NSRect(x: o.x + s * 0.35, y: o.y + s * 0.35, width: s * 0.51, height: s * 0.17).fill()
            NSRect(x: o.x + s * 0.35, y: o.y + s * 0.35, width: s * 0.17, height: s * 0.51).fill()
            // Inner sharp 0px focal square flush with middle L-frame
            NSRect(x: o.x + s * 0.64, y: o.y + s * 0.64, width: s * 0.22, height: s * 0.22).fill()

            NSGraphicsContext.restoreGraphicsState()

            rgba(0x404040, 0.9).setStroke()
            tile.lineWidth = 0.85
            tile.stroke()
            return true
        }
        image.isTemplate = false
        return image
    }()

    @MainActor static let recordingImage: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { rect in
            let tile = NSBezierPath(
                roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 4.2, yRadius: 4.2
            )
            rgba(0xF5F5F5).setFill()
            tile.fill()
            rgba(0x0A0A0A, 0.85).setStroke()
            tile.lineWidth = 0.85
            tile.stroke()

            rgba(0x0A0A0A).setFill()
            NSRect(x: 5.75, y: 5.75, width: 6.5, height: 6.5).fill()
            return true
        }
        image.isTemplate = false
        return image
    }()

    @MainActor static let pausedImage: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { rect in
            let tile = NSBezierPath(
                roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 4.2, yRadius: 4.2
            )
            rgba(0x0A0A0A).setFill()
            tile.fill()
            rgba(0x404040, 0.9).setStroke()
            tile.lineWidth = 0.85
            tile.stroke()

            rgba(0xF5F5F5).setFill()
            NSRect(x: 5.2, y: 4.8, width: 2.5, height: 8.4).fill()
            NSRect(x: 10.3, y: 4.8, width: 2.5, height: 8.4).fill()
            return true
        }
        image.isTemplate = false
        return image
    }()
}
