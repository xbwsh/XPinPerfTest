import SwiftUI
import AppKit
import XPinCore

typealias AppAppearance = XPinAppearance

extension AppAppearance {
    var title: String { label }
    var symbol: String { icon }
}

@MainActor
enum AppArtwork {
    static let light = NSImage(named: "SidebarIcon")
    static let dark = NSImage(named: "AppIcon-Dark")

    static func updateDock(_ scheme: ColorScheme) {
        NSApp.applicationIconImage = scheme == .dark ? dark : nil
    }
}

// Resolve against the drawing environment, including popovers and chart canvases.
private func adaptive(_ light: Int, _ dark: Int) -> Color {
    Color(nsColor: NSColor(name: nil) { appearance in
        let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        return NSColor(srgbRed: CGFloat(rgb >> 16) / 255,
                       green: CGFloat((rgb >> 8) & 255) / 255,
                       blue: CGFloat(rgb & 255) / 255, alpha: 1)
    })
}

let canvas = XPin.background
let panel = XPin.surface
let sidebar = XPin.rail
let accent = XPin.brand
let muted = XPin.muted
let hairline = XPin.line
let warningColor = XPin.warning
let destructiveFill = XPin.danger
let cpuColor = adaptive(0x007D83, 0x49D5D7)
let lowColor = adaptive(0x7344BA, 0xBFA3FF)
let powerColor = adaptive(0x996000, 0xFAC973)
