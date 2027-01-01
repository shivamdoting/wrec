// wrec's visual identity: Classic Color Macintosh (1987 Macintosh II / System 7) —
// warm putty paper & 1-bit ink, zero rounded-card nesting, crisp 1px rules,
// hard 2px shadows, 6-color Apple rainbow header bar, and functional classic
// System 7 colors (Blue = active selection, Red = REC/live, Green = OK/ready,
// Amber = pause/warn, Purple = mic/prefs).

import AppKit
import CoreText
import SwiftUI

enum WrecTokens {
    // Classic Macintosh Color Platinum / Putty (Light)
    static let bgLight: UInt32 = 0xF3EFE4
    static let faceLight: UInt32 = 0xFFFDF8
    static let wellLight: UInt32 = 0xE6E0D0
    static let inkLight: UInt32 = 0x141412
    static let dimLight: UInt32 = 0x4E4B42
    static let faintLight: UInt32 = 0x827E73

    static let blueLight: UInt32 = 0x0B63CE
    static let recLight: UInt32 = 0xD92D2E
    static let okLight: UInt32 = 0x2B8A3E
    static let warnLight: UInt32 = 0xD97706
    static let purpleLight: UInt32 = 0x7E3AF2

    // Classic Phosphor Slate (Dark)
    static let bgDark: UInt32 = 0x15161A
    static let faceDark: UInt32 = 0x1F2127
    static let wellDark: UInt32 = 0x0E0F12
    static let inkDark: UInt32 = 0xF4F1E8
    static let dimDark: UInt32 = 0xA8A69E
    static let faintDark: UInt32 = 0x6E6E74

    static let blueDark: UInt32 = 0x2F81F7
    static let recDark: UInt32 = 0xE53935
    static let okDark: UInt32 = 0x34D399
    static let warnDark: UInt32 = 0xFBBF24
    static let purpleDark: UInt32 = 0xA855F7

    // 1977–1998 Classic 6-Color Macintosh Rainbow
    static let rainbow: [UInt32] = [
        0x61BB46,  // green
        0xFDB827,  // yellow
        0xF5821F,  // orange
        0xE03A3E,  // red
        0x963D97,  // purple
        0x009DDC,  // blue
    ]
}

enum Theme {
    static let bg = Color(light: WrecTokens.bgLight, dark: WrecTokens.bgDark)
    static let face = Color(light: WrecTokens.faceLight, dark: WrecTokens.faceDark)
    static let well = Color(light: WrecTokens.wellLight, dark: WrecTokens.wellDark)
    static let ink = Color(light: WrecTokens.inkLight, dark: WrecTokens.inkDark)
    static let dim = Color(light: WrecTokens.dimLight, dark: WrecTokens.dimDark)
    static let faint = Color(light: WrecTokens.faintLight, dark: WrecTokens.faintDark)

    static let blue = Color(light: WrecTokens.blueLight, dark: WrecTokens.blueDark)
    static let rec = Color(light: WrecTokens.recLight, dark: WrecTokens.recDark)
    static let ok = Color(light: WrecTokens.okLight, dark: WrecTokens.okDark)
    static let warn = Color(light: WrecTokens.warnLight, dark: WrecTokens.warnDark)
    static let purple = Color(light: WrecTokens.purpleLight, dark: WrecTokens.purpleDark)

    static let rainbow: [Color] = WrecTokens.rainbow.map {
        Color(
            red: Double(($0 >> 16) & 255) / 255.0,
            green: Double(($0 >> 8) & 255) / 255.0,
            blue: Double($0 & 255) / 255.0
        )
    }

    /// Solid structural 1px classic Mac divider.
    static let rule = Color(
        light: WrecTokens.inkLight,
        dark: WrecTokens.inkDark,
        lightAlpha: 0.88,
        darkAlpha: 0.5
    )
    /// Quiet 1px row separator.
    static let hairline = Color(
        light: WrecTokens.inkLight,
        dark: WrecTokens.inkDark,
        lightAlpha: 0.16,
        darkAlpha: 0.15
    )
    /// Classic Mac title-bar horizontal pinstripes.
    static let stripe = Color(
        light: WrecTokens.inkLight,
        dark: WrecTokens.inkDark,
        lightAlpha: 0.34,
        darkAlpha: 0.28
    )
    static let hover = Color(
        light: WrecTokens.blueLight,
        dark: WrecTokens.blueDark,
        lightAlpha: 0.08,
        darkAlpha: 0.12
    )
    static let shadow = Color(
        light: WrecTokens.inkLight,
        dark: 0x000000,
        lightAlpha: 0.85,
        darkAlpha: 0.95
    )

    static let rowHeight: CGFloat = 30
    static let padX: CGFloat = 10
    static let displayFontName = "DepartureMono-Regular"

    static func registerFonts() {
        guard
            let url = WrecResources.bundle.url(
                forResource: "DepartureMono-Regular", withExtension: "otf")
        else { return }
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
    }

    static func pixel(_ size: CGFloat) -> Font {
        .custom(displayFontName, size: size)
    }

    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

enum Appearance: String, CaseIterable {
    case system, light, dark

    var shortLabel: String {
        switch self {
        case .system: "SYS"
        case .light: "LT"
        case .dark: "DK"
        }
    }

    var native: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

extension Color {
    init(light: UInt32, dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let hex = isDark ? dark : light
            return NSColor(
                srgbRed: CGFloat(hex >> 16) / 255,
                green: CGFloat((hex >> 8) & 255) / 255,
                blue: CGFloat(hex & 255) / 255,
                alpha: isDark ? darkAlpha : lightAlpha
            )
        })
    }
}

enum WrecFormat {
    static func bytes(_ value: UInt64) -> String {
        let d = Double(value)
        if d >= 1_000_000_000 { return String(format: "%.1fG", d / 1_000_000_000) }
        if d >= 1_000_000 { return String(format: "%.1fM", d / 1_000_000) }
        if d >= 1_000 { return String(format: "%.0fK", d / 1_000) }
        return "\(value)B"
    }

    static func duration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, mins, secs)
        }
        return String(format: "%d:%02d", mins, secs)
    }

    static func ago(_ date: Date, now: Date = .now) -> String {
        let s = max(0, Int(now.timeIntervalSince(date)))
        if s < 60 { return "\(max(1, s))s" }
        if s < 3600 { return "\(s / 60)m" }
        if s < 86_400 { return "\(s / 3600)h" }
        return "\(s / 86_400)d"
    }

    static func shortPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~/" + path.dropFirst(home.count + 1)
        }
        return path
    }
}
