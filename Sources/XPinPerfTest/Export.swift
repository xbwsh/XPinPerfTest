import Foundation
import XPinCore

struct RecordingMetadata: Sendable, Codable {
    var platform = ""
    var device = ""
    var deviceModel = ""
    var osVersion = ""
    var application = ""
    var appVersion = ""
    var bundleID = ""
    var startedAt = Date()
    var referenceDevice: String?
    var thermalRegionNames: [String]?
    var thermalDeviceName: String?
}

struct SampleRecording: Sendable {
    let platform: String
    let device: String
    let deviceModel: String
    let osVersion: String
    let application: String
    let appVersion: String
    let bundleID: String
    let startedAt: Date
    let samples: [Sample]
    var dualCell = false
    var removedCount = 0
    var originals: [Sample] = []
    var thermalRegionNames: [String]?
    var thermalRecord: ThermalRecord?

    var temperatureColumns: [String] {
        (thermalRegionNames ?? thermalRecord?.regionNames ?? []).map { "温枪 · \($0) 最高温[℃]" }
    }

    // Before per-second peaks were checkpointed with the phone, the original
    // region table was the only source. Join it by original ID across edits.
    func legacyPeaks() throws -> [Int: [Double]] {
        guard thermalRegionNames == nil, let thermalRecord else { return [:] }
        let raw = originals.isEmpty ? samples : originals
        guard let first = raw.first else { return [:] }
        let anchor = (first.capturedAt ?? startedAt).addingTimeInterval(-first.seconds)
        let ends = raw.map { $0.capturedAt ?? anchor.addingTimeInterval($0.seconds) }
        let peaks = try thermalRecord.peakTemperatures(at: ends)
        var byID: [Int: [Double]] = [:]
        for (sample, values) in zip(raw, peaks) { byID[sample.id] = values }
        return byID
    }
}

extension Array where Element == Sample {
    /// A gap can blank the final reading. Never borrow a cumulative value from
    /// a different layer, process or trace segment.
    var cumulativeLow: Reading? {
        guard let end = last else { return nil }
        for sample in reversed() {
            guard sample.sameFrameSegment(as: end), sample.fps.layer == end.fps.layer else { break }
            if sample.lowFPS.value?.isFinite == true { return sample.lowFPS }
        }
        return end.lowFPS
    }
}

struct RecordingSummary: Sendable {
    let averageFPS: Double?
    let maxFPS: Double?
    let minFPS: Double?
    let medianFPS: Double?
    let stdFPS: Double?
    let varianceFPS: Double?
    let lowFPS: Double?
    let averageCPU: Double?
    let maxCPU: Double?
    let averagePower: Double?
    let maxPower: Double?

    init(samples: [Sample]) {
        let fps = samples.compactMap { $0.fps.value }.filter(\.isFinite)
        let cpu = samples.compactMap { $0.cpu.value }.filter(\.isFinite)
        let power = samples.compactMap { $0.power.value }.filter(\.isFinite)
        averageFPS = Self.mean(fps)
        maxFPS = fps.max()
        minFPS = fps.min()
        medianFPS = Self.median(fps)
        let std = Self.standardDeviation(fps)
        stdFPS = std
        varianceFPS = std.map { $0 * $0 }
        lowFPS = samples.cumulativeLow?.value
        averageCPU = Self.mean(cpu)
        maxCPU = cpu.max()
        averagePower = Self.mean(power)
        maxPower = power.max()
    }

    private static func mean(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }

    private static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        if sorted.count % 2 == 1 { return sorted[middle] }
        return (sorted[middle - 1] + sorted[middle]) / 2
    }

    private static func standardDeviation(_ values: [Double]) -> Double? {
        guard let mean = mean(values) else { return nil }
        let variance = values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)
        return variance.squareRoot()
    }
}

func elapsedTimeText(_ seconds: Double) -> String {
    let total = max(0, Int(seconds.rounded()))
    let hours = total / 3600
    let minutes = (total % 3600) / 60
    let remainder = total % 60
    if hours > 0 {
        return String(format: "%d:%02d:%02d", hours, minutes, remainder)
    }
    return String(format: "%02d:%02d", minutes, remainder)
}

enum SampleExcelExporter {
    enum Cell {
        case text(String)
        case number(String)
    }

    static func suggestedFilename(for recording: SampleRecording, format: FrameExport = .report) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        func component(_ value: String) -> String? {
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
                .components(separatedBy: forbidden).filter { !$0.isEmpty }.joined(separator: "-")
            return text.isEmpty ? nil : text
        }

        let platform = component(recording.platform)
        func deviceField(_ value: String) -> String? {
            guard let text = component(value), text != platform, text.lowercased() != "unknown" else { return nil }
            return text
        }

        var parts: [String] = []
        if let platform { parts.append(platform) }
        if format != .csv {
            let code = deviceField(recording.deviceModel)
            if platform == DevicePlatform.iPhone.rawValue, let code {
                // Resolve the recorded product type using the sidebar's Apple model catalog.
                let apple = TestDevice(id: "", state: "offline", model: code, platform: .iPhone)
                if let name = deviceField(apple.modelName) { parts.append(name) }
            } else if let name = deviceField(recording.device) ?? code {
                parts.append(name)
            }
            if let system = deviceField(recording.osVersion) { parts.append(system) }
        }
        parts.append(component(recording.application) ?? component(recording.bundleID) ?? "记录")
        let suffix = "\(formatter.string(from: recording.startedAt)).\(format.fileExtension)"
        var filename: String { "XPinPerfTest-\(parts.joined(separator: "-"))-\(suffix)" }
        // Long vendor build strings can push a filename past 255 bytes. Keep the timestamp intact.
        var excess = filename.utf8.count - 255
        while excess > 0, let i = parts.indices.max(by: { parts[$0].utf8.count < parts[$1].utf8.count }) {
            excess -= parts[i].removeLast().utf8.count
        }
        return filename
    }

    static func numeric(_ value: Double?, digits: Int) -> Cell? {
        guard let value, value.isFinite else { return nil }
        let locale = Locale(identifier: "en_US_POSIX")
        return .number(String(format: "%.\(digits)f", locale: locale, value))
    }

    static func columnName(_ index: Int) -> String {
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        var value = index + 1
        var name = ""
        while value > 0 {
            let remainder = (value - 1) % 26
            name = String(letters[remainder]) + name
            value = (value - 1) / 26
        }
        return name
    }

    static func xmlEscape(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count + 16)
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 38: result += "&amp;"
            case 60: result += "&lt;"
            case 62: result += "&gt;"
            case 34: result += "&quot;"
            case 39: result += "&apos;"
            case 0..<32 where scalar.value != 9 && scalar.value != 10 && scalar.value != 13:
                continue
            default:
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    static func worksheet(_ rows: [[Cell?]], widths: [Double], boldRows: Set<Int>) -> String {
        var xml = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
        <sheetViews><sheetView workbookViewId="0"/></sheetViews>
        """
        if !widths.isEmpty {
            xml += "\n<cols>"
            for (index, width) in widths.enumerated() {
                xml += "<col min=\"\(index + 1)\" max=\"\(index + 1)\" width=\"\(width)\" customWidth=\"1\"/>"
            }
            xml += "</cols>"
        }
        xml += "\n<sheetData>"
        for (rowIndex, row) in rows.enumerated() {
            let rowNumber = rowIndex + 1
            xml += "\n<row r=\"\(rowNumber)\">"
            for (columnIndex, cell) in row.enumerated() {
                guard let cell else { continue }
                let reference = "\(columnName(columnIndex))\(rowNumber)"
                let style = boldRows.contains(rowNumber) ? " s=\"1\"" : ""
                switch cell {
                case .text(let text):
                    guard !text.isEmpty else { continue }
                    xml += "<c r=\"\(reference)\" t=\"inlineStr\"\(style)><is><t xml:space=\"preserve\">\(xmlEscape(text))</t></is></c>"
                case .number(let number):
                    xml += "<c r=\"\(reference)\"\(style)><v>\(number)</v></c>"
                }
            }
            xml += "</row>"
        }
        xml += "\n</sheetData>\n</worksheet>"
        return xml
    }

    static let contentTypes = """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
    <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
    <Default Extension="xml" ContentType="application/xml"/>
    <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
    <Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
    <Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>
    </Types>
    """

    static let rootRelationships = """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
    <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
    </Relationships>
    """

    static let workbook = """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
    <sheets>
    <sheet name="\(PerformanceReport.overview)" sheetId="1" r:id="rId1"/>
    </sheets>
    </workbook>
    """

    static let workbookRelationships = """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
    <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>
    <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>
    </Relationships>
    """
}
