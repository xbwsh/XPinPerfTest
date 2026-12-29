import Foundation

/// Pixel sizes in Harmony samples, imported traces and older recordings.
enum GameResolution {
    struct Pixels: Hashable, Codable, Sendable {
        let width: Int
        let height: Int

        init?(_ x: Substring, _ y: Substring) {
            func dimension(_ raw: Substring) -> Int? {
                let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
                guard raw.utf8.count <= 16, parts.count == 1 ||
                        (parts.count == 2 && !parts[1].isEmpty && parts[1].allSatisfy({ $0 == "0" })),
                      let number = Int(parts[0]) else { return nil }
                return number
            }
            guard let width = dimension(x), let height = dimension(y) else { return nil }
            self.init(width: width, height: height)
        }

        init?(width: Int, height: Int) {
            guard (1...16384).contains(width), (1...16384).contains(height) else { return nil }
            self.width = width
            self.height = height
        }

        var label: String { "\(width) × \(height)" }
    }
}
