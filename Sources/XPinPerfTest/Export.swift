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
        case power(String)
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

    static func workbookData(for recording: SampleRecording) throws -> Data {
        let dataCount = recording.samples.count
        let summaryRow = 14 + dataCount
        let entries: [(String, Data)] = [
            ("[Content_Types].xml", Data(contentTypes.utf8)),
            ("_rels/.rels", Data(rootRelationships.utf8)),
            ("xl/workbook.xml", Data(workbook.utf8)),
            ("xl/_rels/workbook.xml.rels", Data(workbookRelationships.utf8)),
            ("xl/styles.xml", Data(styles.utf8)),
            ("xl/worksheets/sheet1.xml", Data(worksheet(try sheetRows(for: recording),
                                                          widths: columnWidths(for: recording),
                                                          boldRows: [4, 7, 8, 11, 12, summaryRow]).utf8)),
        ]
        return ZipArchive.make(entries)
    }

    private static let deviceHeaders = [
        "Device Name", "Device Type", "OS", "CPU Type", "CPU Info", "CPU Arch",
        "CPU CoreNum", "CPU Freq", "CPU Cluster", "GPU Type", "OpenGL", "GPU Freq",
        "Ram Size", "Swap", "Root", "SerialNum", "Rom", "CollectMode",
    ]

    private static let statHeaders = [
        "Avg(FPS)", "FPS>=18[%]", "FPS>=25[%]", "Std(FPS)", "Var(FPS)", "Drop(FPS)[/h]",
        "Median(FPS)", "MedRange(FPS)[%]", "Smooth", "1%Low(FPS)", "TinyJank(/10min)",
        "SmallJank(/10min)", "Jank(/10min)", "BigJank(/10min)", "Stutter[%]", "Avg(InterFrame)",
        "Avg(FPS+InterFrame)", "FTime>=100[%]", "Delta(FTime)>100ms[/h]", "Avg(FTime)",
        "Std(FTime)", "Var(FTime)", "Avg(AppCPU)[%]", "AppCPU<=60%[%]", "AppCPU<=80%[%]",
        "Avg(AppCPU)[%] Normalized", "AppCPU<=60[%] Normalized", "AppCPU<=80[%] Normalized",
        "(Recv+Send)[KB/s]", "(Recv+Send)[KB/10min]", "Send[KB/10min]", "Recv[KB/10min]",
        "Avg(Power)[mW]", "Sum(Battery)[mWh]", "FPower[mW]",
    ]

    private static let dataHeaders = [
        "Num", "time", "absTime", "monoTime", "label", "Notes", "FPS", "Smooth", "1%Low(FPS)",
        "TinyJank", "SmallJank", "Jank", "BigJank", "Stutter[%]", "InterFrame", "AppCPU[%]",
        "TotalCPU[%]", "AppCPU[%] Normalized", "TotalCPU[%] Normalized", "Send[KB/s]", "Recv[KB/s]",
        "CPUClock0[MHz]", "CPUClock1[MHz]", "CPUClock2[MHz]", "CPUClock3[MHz]", "CPUClock4[MHz]",
        "CPUClock5[MHz]", "CPUClock6[MHz]", "CPUClock7[MHz]",
        "CPUUsage0[%]", "CPUUsage1[%]", "CPUUsage2[%]", "CPUUsage3[%]", "CPUUsage4[%]",
        "CPUUsage5[%]", "CPUUsage6[%]", "CPUUsage7[%]",
        "CPUUsage0[%] Normalized", "CPUUsage1[%] Normalized", "CPUUsage2[%] Normalized",
        "CPUUsage3[%] Normalized", "CPUUsage4[%] Normalized", "CPUUsage5[%] Normalized",
        "CPUUsage6[%] Normalized", "CPUUsage7[%] Normalized",
        "GUsage[%]", "BTemp[℃]", "GTemp[℃]", "Current[mA]", "Power[mW]", "Voltage[mV]",
        "FPower[mW]", "ScreenShot", "Current1[mA]", "Power1[mW]", "Voltage1[mV]",
    ]

    private static let baseWidths: [Double] =
        [6, 9, 15, 10, 8, 8, 8, 8, 10, 8, 8, 8, 8, 8, 9, 9, 9, 12, 12, 9, 9]
        + Array(repeating: 14, count: 8)
        + Array(repeating: 12, count: 8)
        + Array(repeating: 16, count: 8)
        + [9, 9, 9, 9, 10, 9, 10, 9, 10, 10, 10]

    static func columnWidths(for recording: SampleRecording) -> [Double] {
        baseWidths + recording.temperatureColumns.map { min(72, max(24, Double($0.count * 2 + 2))) }
    }

    static func sheetRows(for recording: SampleRecording) throws -> [[Cell?]] {
        let summary = RecordingSummary(samples: recording.samples)
        let fpsValues = recording.samples.compactMap { $0.fps.value }.filter(\.isFinite)
        func percent(_ predicate: (Double) -> Bool) -> Double? {
            guard !fpsValues.isEmpty else { return nil }
            return Double(fpsValues.filter(predicate).count) / Double(fpsValues.count) * 100
        }
        func textOrNil(_ value: String) -> Cell? {
            value.isEmpty ? nil : .text(value)
        }

        func power(_ watts: Double?) -> Cell? {
            guard let watts, watts.isFinite else { return nil }
            return .power(String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), watts * 1000))
        }

        var rows: [[Cell?]] = []
        // Row 1: recording metadata.
        let toolVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let toolName = toolVersion.isEmpty ? "XPinPerfTest" : "XPinPerfTest(\(toolVersion))"
        rows.append([
            .text(perfdogDateText(recording.startedAt)),
            textOrNil(recording.application),
            textOrNil(recording.appVersion),
            textOrNil(recording.bundleID),
            nil, nil,
            .text(toolName),
        ])
        rows.append([])
        rows.append([.text("DeviceInfo")])
        rows.append(deviceHeaders.map { .text($0) })
        var deviceRow = Array<Cell?>(repeating: nil, count: deviceHeaders.count)
        deviceRow[0] = textOrNil(recording.device)
        deviceRow[1] = textOrNil(recording.deviceModel)
        deviceRow[2] = textOrNil(recording.osVersion)
        rows.append(deviceRow)
        rows.append([])
        rows.append([.text("Stat")])
        rows.append(statHeaders.map { .text($0) })
        var statRow = Array<Cell?>(repeating: nil, count: statHeaders.count)
        statRow[0] = numeric(summary.averageFPS, digits: 3)
        statRow[1] = numeric(percent { $0 >= 18 }, digits: 2)
        statRow[2] = numeric(percent { $0 >= 25 }, digits: 2)
        statRow[3] = numeric(summary.stdFPS, digits: 3)
        statRow[4] = numeric(summary.varianceFPS, digits: 3)
        statRow[6] = numeric(summary.medianFPS, digits: 3)
        statRow[9] = numeric(summary.lowFPS, digits: 3)
        statRow[32] = power(summary.averagePower)
        rows.append(statRow)
        rows.append([])
        rows.append([.text("Data_v4")])
        // Append the same suffix to both Excel formats, including the summary.
        // Existing PerfDog-compatible fields retain their original indices.
        let temperatures = recording.temperatureColumns
        let headers = dataHeaders + temperatures
        let restored = try recording.legacyPeaks()
        var maxima = [Double?](repeating: nil, count: temperatures.count)
        rows.append(headers.map { .text($0) })

        let epochStart = recording.startedAt.timeIntervalSince1970
        for (index, sample) in recording.samples.enumerated() {
            var row = Array<Cell?>(repeating: nil, count: dataHeaders.count)
            row[0] = .number(String(index + 1))
            row[1] = .number(String(Int((sample.seconds * 1000).rounded())))
            let captured = sample.capturedAt?.timeIntervalSince1970 ?? (epochStart + sample.seconds)
            if sample.delivery?.frameOnly != true {
                row[2] = .number(String(Int((captured * 1000).rounded())))
            }
            var notes: [String] = []
            if index == 0 {
                if recording.dualCell { notes.append("双电芯 ×2") }
                if recording.removedCount > 0 { notes.append("已删除 \(recording.removedCount) 条采样") }
            }
            if sample.followsCut { notes.append("剪辑接点") }
            row[5] = textOrNil(notes.joined(separator: " · "))
            row[6] = numeric(sample.fps.value, digits: 3)
            row[8] = numeric(sample.lowFPS.value, digits: 3)
            row[16] = numeric(sample.cpu.value, digits: 2)
            row[49] = power(sample.power.value)
            let peaks = sample.thermalPeaks ?? restored[sample.id]
            for column in temperatures.indices {
                guard let peaks, peaks.count == temperatures.count, peaks[column].isFinite else {
                    row.append(nil)
                    continue
                }
                let high = peaks[column]
                row.append(numeric(high, digits: 2))
                maxima[column] = max(maxima[column] ?? high, high)
            }
            rows.append(row)
        }
        rows.append([])
        var summaryHeaderRow: [Cell?] = headers.map { .text($0) }
        summaryHeaderRow[0] = .text("Summary")
        rows.append(summaryHeaderRow)

        var avgRow = Array<Cell?>(repeating: nil, count: headers.count)
        avgRow[0] = .text("Avg")
        avgRow[6] = numeric(summary.averageFPS, digits: 3)
        avgRow[16] = numeric(summary.averageCPU, digits: 2)
        avgRow[49] = power(summary.averagePower)
        rows.append(avgRow)

        var maxRow = Array<Cell?>(repeating: nil, count: dataHeaders.count)
        maxRow[0] = .text("Max")
        maxRow[6] = numeric(summary.maxFPS, digits: 3)
        maxRow[16] = numeric(summary.maxCPU, digits: 2)
        maxRow[49] = power(summary.maxPower)
        maxRow += maxima.map { numeric($0, digits: 2) }
        rows.append(maxRow)
        return rows
    }

    static func numeric(_ value: Double?, digits: Int) -> Cell? {
        guard let value, value.isFinite else { return nil }
        let locale = Locale(identifier: "en_US_POSIX")
        return .number(String(format: "%.\(digits)f", locale: locale, value))
    }

    private static func perfdogDateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy/M/d HH:mm:ss"
        return formatter.string(from: date)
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
                case .power(let number):
                    xml += "<c r=\"\(reference)\" s=\"2\"><v>\(number)</v></c>"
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
    <sheet name="all" sheetId="1" r:id="rId1"/>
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

    static let styles = """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
    <fonts count="2">
    <font><sz val="11"/><name val="Calibri"/></font>
    <font><b/><sz val="11"/><name val="Calibri"/></font>
    </fonts>
    <fills count="2">
    <fill><patternFill patternType="none"/></fill>
    <fill><patternFill patternType="gray125"/></fill>
    </fills>
    <borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>
    <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
    <cellXfs count="3">
    <xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>
    <xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/>
    <xf numFmtId="2" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>
    </cellXfs>
    <cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>
    </styleSheet>
    """
}

private enum ZipArchive {
    private static let crcTable: [UInt32] = {
        (0..<256).map { value in
            var current = UInt32(value)
            for _ in 0..<8 {
                current = (current & 1) != 0 ? (0xEDB88320 ^ (current >> 1)) : (current >> 1)
            }
            return current
        }
    }()

    static func make(_ entries: [(String, Data)]) -> Data {
        var archive = Data()
        var directory = Data()
        let (dosTime, dosDate) = dosTimestamp(Date())

        for (name, content) in entries {
            let nameData = Data(name.utf8)
            let checksum = crc32(content)
            let size = UInt32(content.count)
            let offset = UInt32(archive.count)

            archive.appendLittleEndian(0x04034b50 as UInt32)
            archive.appendLittleEndian(UInt16(20))
            archive.appendLittleEndian(UInt16(0x0800))
            archive.appendLittleEndian(UInt16(0))
            archive.appendLittleEndian(dosTime)
            archive.appendLittleEndian(dosDate)
            archive.appendLittleEndian(checksum)
            archive.appendLittleEndian(size)
            archive.appendLittleEndian(size)
            archive.appendLittleEndian(UInt16(nameData.count))
            archive.appendLittleEndian(UInt16(0))
            archive.append(nameData)
            archive.append(content)

            directory.appendLittleEndian(0x02014b50 as UInt32)
            directory.appendLittleEndian(UInt16(20))
            directory.appendLittleEndian(UInt16(20))
            directory.appendLittleEndian(UInt16(0x0800))
            directory.appendLittleEndian(UInt16(0))
            directory.appendLittleEndian(dosTime)
            directory.appendLittleEndian(dosDate)
            directory.appendLittleEndian(checksum)
            directory.appendLittleEndian(size)
            directory.appendLittleEndian(size)
            directory.appendLittleEndian(UInt16(nameData.count))
            directory.appendLittleEndian(UInt16(0))
            directory.appendLittleEndian(UInt16(0))
            directory.appendLittleEndian(UInt16(0))
            directory.appendLittleEndian(UInt16(0))
            directory.appendLittleEndian(UInt32(0))
            directory.appendLittleEndian(offset)
            directory.append(nameData)
        }

        let directoryOffset = UInt32(archive.count)
        archive.append(directory)
        archive.appendLittleEndian(0x06054b50 as UInt32)
        archive.appendLittleEndian(UInt16(0))
        archive.appendLittleEndian(UInt16(0))
        archive.appendLittleEndian(UInt16(entries.count))
        archive.appendLittleEndian(UInt16(entries.count))
        archive.appendLittleEndian(UInt32(directory.count))
        archive.appendLittleEndian(directoryOffset)
        archive.appendLittleEndian(UInt16(0))
        return archive
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var checksum: UInt32 = 0xFFFFFFFF
        for byte in data {
            checksum = crcTable[Int((checksum ^ UInt32(byte)) & 0xFF)] ^ (checksum >> 8)
        }
        return checksum ^ 0xFFFFFFFF
    }

    private static func dosTimestamp(_ date: Date) -> (UInt16, UInt16) {
        let parts = Calendar(identifier: .gregorian)
            .dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = max(1980, parts.year ?? 1980)
        let month = max(1, parts.month ?? 1)
        let day = max(1, parts.day ?? 1)
        let hour = parts.hour ?? 0
        let minute = parts.minute ?? 0
        let second = (parts.second ?? 0) / 2
        let dosDate = UInt16(((year - 1980) << 9) | (month << 5) | day)
        let dosTime = UInt16((hour << 11) | (minute << 5) | second)
        return (dosTime, dosDate)
    }
}

private extension Data {
    mutating func appendLittleEndian(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
    }

    mutating func appendLittleEndian(_ value: UInt32) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 24) & 0xFF))
    }
}
