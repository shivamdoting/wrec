// Entry point. wrec lives entirely in the menu bar — a recorder belongs next
// to the clock, with zero dock icon and zero separate settings window.
// Everything (recording, recent clips, settings, updates) lives inside one
// transient Kiki-style NSPopover.
//
// Performance: zero timers, zero polls, zero animations at idle — 0.0% CPU.

import AppKit
import SwiftUI

@main
struct WrecApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        // AppKit owns the menu bar item and popover; this scene only binds ⌘,
        // so Settings opens inline inside the popover instead of a stray window.
        Settings { EmptyView() }
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button("Settings…") { delegate.menuBar?.showSettings() }
                        .keyboardShortcut(",", modifiers: .command)
                }
            }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var model: RecorderModel?
    private(set) var menuBar: MenuBar?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if UpdateSmoke.requested {
            Task { await UpdateSmoke.run() }
            return
        }
        if Smoke.requested {
            Task { await Smoke.run() }
            return
        }

        let isPreview: Bool = {
            #if DEBUG
            return ProcessInfo.processInfo.environment["WREC_UI_PREVIEW"] != nil
            #else
            return false
            #endif
        }()

        // Single-instance guard: manual relaunch or login item never spawns a
        // duplicate status item.
        if !isPreview, let bundleId = Bundle.main.bundleIdentifier {
            let me = ProcessInfo.processInfo.processIdentifier
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
                .filter { $0.processIdentifier != me }
            if !others.isEmpty {
                others.first?.activate()
                exit(0)
            }
        }

        Theme.registerFonts()
        let model = RecorderModel()
        self.model = model

        #if DEBUG
        if UIPreview.openIfRequested(model: model) {
            return
        }
        #endif

        menuBar = MenuBar(model: model)
    }

    /// Re-opening Wrec from Spotlight or Finder pops the menu bar popover open.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        Task {
            NSApp.deactivate()
            for _ in 0..<20 where NSApp.isActive {
                try? await Task.sleep(for: .milliseconds(30))
            }
            menuBar?.show()
        }
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        ConfigStore.flush()
        DaemonClient.stopDaemonOnExit()
    }
}

#if DEBUG
/// `WREC_UI_PREVIEW=record|recording|clips|settings`: hosts the exact popover
/// inside a plain window so automated verification can screenshot every page
/// in dark (`WREC_UI_APPEARANCE=dark`) or light (`light`) mode.
@MainActor
enum UIPreview {
    private static var window: NSWindow?

    @discardableResult
    static func openIfRequested(model: RecorderModel) -> Bool {
        guard let mode = ProcessInfo.processInfo.environment["WREC_UI_PREVIEW"],
            ["1", "record", "recording", "targets", "recs", "settings"].contains(mode)
        else { return false }

        let place = WrecPlace()
        place.popoverVisible = true
        model.applyPreviewState(recording: mode == "recording")

        switch mode {
        case "recs":
            place.show(.recs)
        case "targets":
            place.openTargets()
        case "settings":
            place.toggleSettings()
        default:
            place.show(.record)
        }

        let forcedAppearance = ProcessInfo.processInfo.environment["WREC_UI_APPEARANCE"]
        let nsAppearance: NSAppearance? = switch forcedAppearance {
        case "light": NSAppearance(named: .aqua)
        case "dark": NSAppearance(named: .darkAqua)
        default: NSAppearance(named: .darkAqua)
        }
        NSApp.appearance = nsAppearance

        DispatchQueue.main.async {
            let previewWindow = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: PopoverView.width, height: 520),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            previewWindow.appearance = nsAppearance
            previewWindow.isOpaque = false
            previewWindow.backgroundColor = .clear
            let root = PopoverView(model: model, place: place, dismiss: {})
                .overlay(Rectangle().strokeBorder(Theme.rule, lineWidth: 1))
            let host = NSHostingView(rootView: root)
            previewWindow.contentView = host
            previewWindow.level = .floating
            if let screen = NSScreen.main {
                previewWindow.setFrameTopLeftPoint(NSPoint(x: 60, y: screen.frame.maxY - 60))
            }
            window = previewWindow
            previewWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                let targetH = (place.height ?? 195) + PopoverView.chrome(for: place, model: model)
                previewWindow.setContentSize(NSSize(width: PopoverView.width, height: targetH))

                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    let frame = previewWindow.frame
                    print("WREC_PREVIEW_FRAME size=(\(frame.width)x\(frame.height))")
                    fflush(stdout)
                    if let path = ProcessInfo.processInfo.environment["WREC_UI_SNAPSHOT_PATH"],
                        let view = previewWindow.contentView,
                        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)
                    {
                        view.cacheDisplay(in: view.bounds, to: bitmap)
                        if let data = bitmap.representation(using: .png, properties: [:]) {
                            try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
                        }
                    }
                    if ProcessInfo.processInfo.environment["WREC_UI_SNAPSHOT_EXIT"] == "1" {
                        NSApp.terminate(nil)
                    }
                }
            }
        }
        return true
    }
}
#endif
