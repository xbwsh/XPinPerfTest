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

    // The Dock receives the raw replacement image without the sidebar's SwiftUI clip.
    private static let darkDock = dark.map { dockIcon($0) }

    static func dockIcon(_ artwork: NSImage) -> NSImage {
        let size = NSSize(width: 1024, height: 1024)
        return NSImage(size: size, flipped: false) { bounds in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let tile = bounds.insetBy(dx: 100, dy: 100)
            let shape = RoundedRectangle(cornerRadius: tile.width * 8 / 36, style: .continuous)
            context.saveGState()
            defer { context.restoreGState() }
            context.addPath(shape.path(in: tile).cgPath)
            context.clip()
            artwork.draw(in: tile)
            return true
        }
    }

    static func updateDock(_ scheme: ColorScheme) {
        NSApp.applicationIconImage = scheme == .dark ? darkDock : nil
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
let wirelessReadyColor = adaptive(0x087554, 0x5BDDB1)
let destructiveFill = XPin.danger
let cpuColor = adaptive(0x007D83, 0x49D5D7)
let lowColor = adaptive(0x7344BA, 0xBFA3FF)
let powerColor = adaptive(0x996000, 0xFAC973)
