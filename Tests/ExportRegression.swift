import Foundation

extension Regression {
    struct Workbook {
        var cells = [String: String]()
        var styles = [String: String]()

        init(_ path: URL) async throws {
            let unzip = URL(fileURLWithPath: "/usr/bin/unzip")
            _ = try await Subprocess.run(unzip, ["-tqq", path.path], timeout: 5)
            let entries = try await Subprocess.run(unzip, ["-Z1", path.path], timeout: 5)
            for part in entries.split(separator: "\n").map(String.init) where !part.hasSuffix("/") {
                // Excel packages include a literal [Content_Types].xml.
                let file = part.replacingOccurrences(of: "[", with: "\\[")
                let text = try await Subprocess.run(unzip, ["-p", path.path, file], timeout: 5)
                let xml = try XMLDocument(xmlString: text, options: .nodeLoadExternalEntitiesNever)
                if part != "xl/worksheets/sheet1.xml" { continue }
                for case let cell as XMLElement in try xml.nodes(forXPath: "//*[local-name()='c']") {
                    if let key = cell.attribute(forName: "r")?.stringValue {
                        cells[key] = cell.stringValue
                        styles[key] = cell.attribute(forName: "s")?.stringValue
                    }
                }
            }
        }

        func number(_ ref: String) -> Double? { cells[ref].flatMap(Double.init) }
    }

    static func workbooks(_ work: URL) async throws {
        let raw = try await Workbook(work.appendingPathComponent("report.xlsx"))
        try require(
            raw.cells["B1"] == "A&B 游戏" && raw.cells["G1"]?.hasPrefix("XPinPerfTest") == true
                && raw.cells["D1"] == "com.example.my-game", "Excel metadata and escaping")
        try require(raw.number("C13") == 1_700_000_000_000 && raw.number("B14") == 1000, "Excel clocks")
        try require(raw.number("AX13") == 2300 && raw.cells["AX14"] == nil, "Excel power units and gaps")
        try require(
            ["J9", "I13", "I14"].allSatisfy { raw.number($0) == 48 } && raw.cells["G14"] == nil
                && raw.number("Q14") == 16, "Excel missing FPS and cumulative Low")
        try require(raw.number("A9") == 60 && raw.number("G13") == 60 && raw.cells["A16"] == "Summary", "Excel summary")
        let edited = try await Workbook(work.appendingPathComponent("edited.xlsx"))
        try require(
            edited.cells["F13"] == "双电芯 ×2 · 已删除 2 条采样" && edited.cells["F15"] == "剪辑接点"
                && edited.cells["AX13"] == "2468.00", "Excel edited annotations")
        try require(["AX13", "AG9", "AX19", "AX20"].allSatisfy { edited.styles[$0] == "2" }, "Excel power precision")
        try require(
            edited.number("A15") == 3 && edited.number("B15") == 2000 && edited.number("C15") == 1_700_000_004_000,
            "Excel splice times")
        try require(
            ["A9", "J9", "I15"].allSatisfy { edited.number($0) == 60 } && edited.cells["I14"] == nil, "Excel edited FPS"
        )
        try require(
            ["AG9", "AX13", "AX20"].allSatisfy { edited.number($0) == 2468 } && edited.cells["AX16"] == nil
                && edited.cells["A18"] == "Summary" && edited.number("Q19") == 24, "Excel edited power")
        let harmony = try await Workbook(work.appendingPathComponent("harmony.xlsx"))
        try require(
            harmony.cells["B1"] == "示例游戏" && harmony.cells["C1"] == "1.2.3"
                && harmony.cells["D1"] == "com.example.game.hw", "Harmony Excel app")
        try require(
            harmony.cells["A5"] == "华为 测试机" && harmony.cells["B5"] == "DEV-01"
                && harmony.cells["C5"]?.contains("HarmonyOS 7.0.0") == true, "Harmony Excel device")
        try require(
            harmony.cells["G13"] == nil && harmony.cells["Q13"] == nil
                && ["G14", "A9", "J9"].allSatisfy { harmony.number($0) == 120 }, "Harmony Excel FPS")
        try require(
            harmony.number("Q14") == 40 && harmony.number("AX13") == 4400 && harmony.number("AG9") == 4400,
            "Harmony Excel power")
        print("PASS: Excel app metadata, clocks, actual frames, 1% Low, CPU, discharge, edit and precision")
    }
}
