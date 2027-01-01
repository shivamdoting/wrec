// wrec's own visual identity: stark 1984 Classic Macintosh paper & ink —
// zero rounded-card nesting, crisp 1px rules, hard 2px shadows, Departure Mono
// pixel voice everywhere, warm graphite dark mode (never harsh AMOLED black),
// and Wrec red reserved strictly for REC / live / destructive actions.

import AppKit
import CoreText
import SwiftUI

enum WrecTokens {
    // Classic Macintosh System 1 Paper & Ink (Light)
    static let bgLight: UInt32 = 0xF2F1EA
    static let faceLight: UInt32 = 0xFFFFFF
    static let wellLight: UInt32 = 0xE5E3D9
    static let inkLight: UInt32 = 0x111111
    static let dimLight: UInt32 = 0x525049
    static let faintLight: UInt32 = 0x828077
    static let recLight: UInt32 = 0xC62828

    // Warm Classic Graphite (Dark — intentionally non-AMOLED)
    static let bgDark: UInt32 = 0x242321
    static let faceDark: UInt32 = 0x2E2D2A
    static let wellDark: UInt32 = 0x1D1C1A
    static let inkDark: UInt32 = 0xECEAE2
    static let dimDark: UInt32 = 0xA8A69E
    static let faintDark: UInt32 = 0x7A7871
    static let recDark: UInt32 = 0xD93636
}

enum Theme {
    static let bg = Color(light: WrecTokens.bgLight, dark: WrecTokens.bgDark)
    static let face = Color(light: WrecTokens.faceLight, dark: WrecTokens.faceDark)
    static let well = Color(light: WrecTokens.wellLight, dark: WrecTokens.wellDark)
    static let ink = Color(light: WrecTokens.inkLight, dark: WrecTokens.inkDark)
    static let dim = Color(light: WrecTokens.dimLight, dark: WrecTokens.dimDark)
    static let faint = Color(light: WrecTokens.faintLight, dark: WrecTokens.faintDark)
    static let rec = Color(light: WrecTokens.recLight, dark: WrecTokens.recDark)

    /// Solid structural 1px classic Mac divider.
    static let rule = Color(
        light: WrecTokens.inkLight,
        dark: WrecTokens.inkDark,
        lightAlpha: 0.88,
        darkAlpha: 0.44
    )
    /// Quiet 1px row separator.
    static let hairline = Color(
        light: WrecTokens.inkLight,
        dark: WrecTokens.inkDark,
        lightAlpha: 0.16,
        darkAlpha: 0.14
    )
    /// Classic Mac title-bar horizontal pinstripes.
    static let stripe = Color(
        light: WrecTokens.inkLight,
        dark: WrecTokens.inkDark,
        lightAlpha: 0.34,
        darkAlpha: 0.28
    )
    static let hover = Color(
        light: WrecTokens.inkLight,
        dark: WrecTokens.inkDark,
        lightAlpha: 0.06,
        darkAlpha: 0.07
    )
    static let shadow = Color(
        light: WrecTokens.inkLight,
        dark: 0x0E0E0D,
        lightAlpha: 0.85,
        darkAlpha: 0.88
    )

    static let rowHeight: CGFloat = 32
    static let padX: CGFloat = 12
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
