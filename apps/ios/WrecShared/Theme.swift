// Unified native iOS design tokens: system SF typography everywhere, native
// grouped surfaces, and wrec red (#C62828) reserved strictly for record/live.

import SwiftUI

enum WrecTheme {
    static let red = Color(red: 0xC6 / 255.0, green: 0x28 / 255.0, blue: 0x28 / 255.0)
    static let green = Color(red: 0x16 / 255.0, green: 0xA3 / 255.0, blue: 0x4A / 255.0)
    static let amber = Color(red: 0xD9 / 255.0, green: 0x77 / 255.0, blue: 0x06 / 255.0)

    static let appGroupID = "group.ing.shivam.wrec"
    static let broadcastExtensionBundleID = "ing.shivam.wrec.broadcast"
}
