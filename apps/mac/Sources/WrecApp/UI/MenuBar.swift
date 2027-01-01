// wrec's place in the menu bar: a crisp vector mark, live elapsed time while
// recording, and the NSPopover that IS the entire app (no dock icon, no
// separate settings window). Modeled directly on Kiki's AppKit menu bar shell.

import AppKit
import Observation
import SwiftUI

@MainActor
final class MenuBar: NSObject, NSPopoverDelegate {
    private let model: RecorderModel
    private let place = WrecPlace()
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    /// When the popover last closed. Clicking the icon closes it first and
    /// must not immediately bounce it open again.
    private var closedAt = Date.distantPast

    init(model: RecorderModel) {
        self.model = model
        super.init()

        let dismiss: @MainActor () -> Void = { [weak self] in
            self?.popover.performClose(nil)
        }
        let host = NSHostingController(
            rootView: PopoverView(model: model, place: place, dismiss: dismiss)
        )
        host.sizingOptions = []
        popover.contentViewController = host
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self

        if let button = item.button {
            button.imagePosition = .imageLeading
            button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
            button.target = self
            button.action = #selector(toggle)
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
            button.setAccessibilityLabel(WrecChannel.current.appName)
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

    /// Keeps the popover sized to the active page, clamped to the screen's room.
    private func followHeight() {
        withObservationTracking {
            fit()
        } onChange: { [weak self] in
            Task { @MainActor in self?.followHeight() }
        }
    }

    private func fit() {
        let height = place.height.map { $0 + PopoverView.chrome(for: place) }
        let room = ((item.button?.window?.screen ?? .main)?.visibleFrame.height ?? .infinity) - 32
        let targetHeight = min(height ?? max(popover.contentSize.height, 260), room)
        let size = NSSize(width: PopoverView.width, height: targetHeight)
        if popover.contentSize != size {
            popover.contentSize = size
        }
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
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        guard Date.now.timeIntervalSince(closedAt) > 0.2 else { return }
        show()
    }

    func showSettings() {
        if place.page != .settings {
            place.toggleSettings()
        }
        show()
    }

    func show() {
        guard !popover.isShown, let button = item.button else { return }
        place.popoverVisible = true
        fit()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()

        Task {
            await model.refreshMicPermission()
            if !model.screenPermission.isGranted {
                await model.refreshScreenPermission(requestIfNeeded: false)
            }
            await model.refreshTargetsIfStale()
            await model.adoptRunningJob()
            if place.page == .tab(.clips) {
                await model.refreshClips()
            }
        }
    }

    func popoverDidClose(_ notification: Notification) {
        closedAt = .now
        place.popoverVisible = popover.isShown
    }
}

/// Crisp menu bar vector marks: a clean rounded square template at idle,
/// a solid crimson dot when live, and a warm amber pause mark when paused.
enum WrecMark {
    @MainActor static let idleImage: NSImage = {
        let image = NSImage(size: NSSize(width: 14, height: 14), flipped: false) { rect in
            let inset = rect.insetBy(dx: 1, dy: 1)
            NSColor.black.setFill()
            NSBezierPath(roundedRect: inset, xRadius: 3, yRadius: 3).fill()
            return true
        }
        image.isTemplate = true
        return image
    }()

    @MainActor static let recordingImage: NSImage = {
        let image = NSImage(size: NSSize(width: 14, height: 14), flipped: false) { rect in
            let outer = rect.insetBy(dx: 1, dy: 1)
            NSColor(srgbRed: 0xE5 / 255.0, green: 0x39 / 255.0, blue: 0x35 / 255.0, alpha: 0.28)
                .setFill()
            NSBezierPath(ovalIn: outer).fill()

            let dot = rect.insetBy(dx: 3.2, dy: 3.2)
            NSColor(srgbRed: 0xE5 / 255.0, green: 0x39 / 255.0, blue: 0x35 / 255.0, alpha: 1.0)
                .setFill()
            NSBezierPath(ovalIn: dot).fill()
            return true
        }
        image.isTemplate = false
        return image
    }()

    @MainActor static let pausedImage: NSImage = {
        let image = NSImage(size: NSSize(width: 14, height: 14), flipped: false) { rect in
            NSColor(srgbRed: 0xFB / 255.0, green: 0x92 / 255.0, blue: 0x3C / 255.0, alpha: 1.0)
                .setFill()
            NSBezierPath(roundedRect: NSRect(x: 3, y: 2.5, width: 3, height: 9), xRadius: 1, yRadius: 1)
                .fill()
            NSBezierPath(roundedRect: NSRect(x: 8, y: 2.5, width: 3, height: 9), xRadius: 1, yRadius: 1)
                .fill()
            return true
        }
        image.isTemplate = false
        return image
    }()
}
