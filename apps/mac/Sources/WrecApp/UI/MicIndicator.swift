// Always-on-top "Mic on" pill shown by Wrec.app whenever an active recording
// captures the microphone with `showMicIndicator == true` (e.g. CLI/agent runs).
// Lives in the SwiftUI shell instead of the daemon so the capture engine never
// loads AppKit.

import AppKit

@MainActor
final class MicIndicatorPanel {
    private var panel: NSPanel?

    private static let pillWidth: CGFloat = 96
    private static let pillHeight: CGFloat = 30
    private static let bottomMargin: CGFloat = 24

    func update(visible: Bool, displayId: UInt64?) {
        if !visible {
            hide()
            return
        }
        guard panel == nil else { return }
        guard let screen = screenFor(displayId: displayId) ?? NSScreen.main else { return }

        let frame = screen.visibleFrame
        let origin = NSPoint(
            x: frame.midX - Self.pillWidth / 2,
            y: frame.minY + Self.bottomMargin
        )
        let panel = NSPanel(
            contentRect: NSRect(
                origin: origin,
                size: NSSize(width: Self.pillWidth, height: Self.pillHeight)
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.sharingType = .none
        panel.contentView = Self.pillView()
        panel.orderFrontRegardless()
        self.panel = panel
    }

    func hide() {
        panel?.orderOut(nil)
        panel = nil
    }

    private func screenFor(displayId: UInt64?) -> NSScreen? {
        guard let displayId else { return nil }
        return NSScreen.screens.first { screen in
            let key = NSDeviceDescriptionKey("NSScreenNumber")
            return (screen.deviceDescription[key] as? NSNumber)?.uint64Value == displayId
        }
    }

    private static func pillView() -> NSView {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: pillWidth, height: pillHeight))
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor(white: 0.07, alpha: 0.9).cgColor
        view.layer?.cornerRadius = pillHeight / 2
        view.layer?.borderWidth = 1
        view.layer?.borderColor = NSColor(white: 1, alpha: 0.15).cgColor

        let icon = NSImageView(
            frame: NSRect(x: 12, y: (pillHeight - 16) / 2, width: 16, height: 16)
        )
        icon.image = NSImage(
            systemSymbolName: "waveform",
            accessibilityDescription: "Microphone recording"
        )
        icon.contentTintColor = NSColor(red: 0.9, green: 0.28, blue: 0.3, alpha: 1)
        view.addSubview(icon)

        let label = NSTextField(labelWithString: "Mic on")
        label.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        label.textColor = .white
        label.sizeToFit()
        label.frame.origin = NSPoint(x: 36, y: (pillHeight - label.frame.height) / 2)
        view.addSubview(label)

        return view
    }
}
