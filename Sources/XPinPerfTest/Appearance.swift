import SwiftUI
import AppKit

enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: Self { self }
    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色模式"
        case .dark: return "深色模式"
        }
    }

    var symbol: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max.fill"
        case .dark: return "moon.fill"
        }
    }

    @MainActor func apply() {
        switch self {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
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

let canvas = adaptive(0xF5F7FA, 0x0D1116)
let panel = adaptive(0xFFFFFF, 0x171D24)
let sidebar = adaptive(0xEDF1F5, 0x13171D)
let accent = adaptive(0x008F78, 0x52DEBF)
let muted = adaptive(0x546476, 0x9EB0BD)
let hairline = Color.primary.opacity(0.105)
let warningColor = adaptive(0x994C00, 0xFFAB42)
let destructiveFill = adaptive(0xB82C35, 0xFF8580)
let lowColor = adaptive(0x7344BA, 0xBFA3FF)
let powerColor = adaptive(0x996000, 0xFAC973)
let cpuColor = adaptive(0x1F66B8, 0x6BADFF)
