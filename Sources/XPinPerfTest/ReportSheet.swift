import Foundation
import XPinCore

/// OOXML for XPin's two native sheets. Values are stored at their original
/// precision; Excel applies display formats. Never treat input text as a formula.
struct ReportSheet {
    private typealias X = SampleExcelExporter

    enum Style: Int {
        case normal, header, decimal, title, subtitle, kpiLabel, kpi, section
        case label, integer, precise, note, metadata, kpiPower, timestamp
        case summaryDecimal, summaryInteger, summaryPrecise

        var summary: Style {
            switch self {
            case .integer: return .summaryInteger
            case .precise: return .summaryPrecise
            default: return .summaryDecimal
            }
        }
    }

    struct Cell {
        fileprivate var value: String?
        fileprivate let style: Style
        fileprivate let numeric: Bool
        fileprivate var width = 1

        static func text(_ text: String, _ style: Style = .normal) -> Cell {
            Cell(value: text.isEmpty ? nil : String(text.prefix(32_767)), style: style, numeric: false)
        }
        static func number(_ value: Double?, _ style: Style = .decimal) -> Cell {
            Cell(value: value.flatMap { $0.isFinite ? String($0) : nil }, style: style, numeric: true)
        }
        static func integer(_ value: Int) -> Cell {
            Cell(value: String(value), style: .integer, numeric: true)
        }
        func span(_ count: Int) -> Cell {
            var copy = self
            copy.width = count
            return copy
        }
    }

    private var buffer: String
    private var merges: [String] = []
    private(set) var rowNumber = 1
    private let names: [String]
    private let file: FileHandle

    init(url: URL, widths: [Double], freeze: Int = 0, groupFrom: Int? = nil) throws {
        guard (1...16_383).contains(widths.count) else { throw CommandError.failed("明细列数超出 Excel 上限") }
        try Data().write(to: url)
        file = try FileHandle(forWritingTo: url)
        names = (1...widths.count).map(X.columnName)
        let pane = freeze > 0 ? """
            <pane xSplit="2" ySplit="\(freeze)" topLeftCell="C\(freeze+1)" activePane="bottomRight" state="frozen"/>
            """ : ""
        buffer = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
        <sheetPr><outlinePr summaryRight="0"/><pageSetUpPr fitToPage="1"/></sheetPr>
        <sheetViews><sheetView showGridLines="0" workbookViewId="0">\(pane)</sheetView></sheetViews>
        <sheetFormatPr defaultRowHeight="17" outlineLevelCol="\(groupFrom == nil ? 0 : 1)"/>
        <cols><col min="1" max="1" width="2.83" customWidth="1"/>
        """
        for (i, width) in widths.enumerated() {
            var group = ""
            if let groupFrom {
                if i >= groupFrom { group = " outlineLevel=\"1\" hidden=\"1\"" }
                else if i == groupFrom - 1 { group = " collapsed=\"1\"" }
            }
            buffer += "<col min=\"\(i+2)\" max=\"\(i+2)\" width=\"\(width)\" customWidth=\"1\"\(group)/>"
        }
        buffer += "</cols><sheetData>"
    }

    mutating func row(_ cells: [Cell] = [], height: Int = 18) throws {
        rowNumber += 1
        guard rowNumber <= 1_048_576 else { throw CommandError.failed("明细超过 Excel 单表行数上限，请分段导出") }
        buffer += "<row r=\"\(rowNumber)\" ht=\"\(height)\" customHeight=\"1\">"
        var index = 0
        for cell in cells {
            let ref = names[index] + String(rowNumber)
            index += cell.width
            if cell.width > 1 { merges.append(ref + ":" + names[index-1] + String(rowNumber)) }
            guard let value = cell.value else { continue }
            let start = "<c r=\"\(ref)\" s=\"\(cell.style.rawValue)\""
            if cell.numeric {
                buffer += "\(start)><v>\(value)</v></c>"
            } else {
                buffer += "\(start) t=\"inlineStr\"><is><t xml:space=\"preserve\">\(X.xmlEscape(value))</t></is></c>"
            }
        }
        buffer += "</row>"
        if buffer.utf8.count > 262_144 { try flush() }
    }

    private mutating func flush() throws {
        try Task.checkCancellation()
        try file.write(contentsOf: Data(buffer.utf8))
        buffer.removeAll(keepingCapacity: true)
    }

    mutating func finish(filter: Int? = nil) throws {
        buffer += "</sheetData>"
        if let filter, let last = names.last {
            buffer += "<autoFilter ref=\"B\(filter):\(last)\(rowNumber)\"/>"
        }
        if !merges.isEmpty {
            buffer += "<mergeCells count=\"\(merges.count)\">"
            for ref in merges { buffer += "<mergeCell ref=\"\(ref)\"/>" }
            buffer += "</mergeCells>"
        }
        buffer += """
        <pageMargins left="0.32" right="0.32" top="0.5" bottom="0.5" header="0.2" footer="0.2"/>
        <pageSetup orientation="landscape" fitToWidth="1" fitToHeight="\(filter == nil ? 1 : 0)"/>
        </worksheet>
        """
        try flush()
        try file.close()
    }

    // The first three style IDs also support the streamed diagnostic sheets.
    static var styles: String {
        func font(_ color: String, _ size: Int = 10, bold: Bool = false) -> String {
            "<font>\(bold ? "<b/>" : "")<sz val=\"\(size)\"/><color rgb=\"FF\(color)\"/><name val=\"Helvetica Neue\"/></font>"
        }
        func fill(_ color: String) -> String {
            "<fill><patternFill patternType=\"solid\"><fgColor rgb=\"FF\(color)\"/><bgColor indexed=\"64\"/></patternFill></fill>"
        }
        func xf(_ font: Int = 0, _ fill: Int = 0, _ format: Int = 0, _ align: String = "left",
                border: Int = 0, wrap: Bool = false) -> String {
            """
            <xf numFmtId="\(format)" fontId="\(font)" fillId="\(fill)" borderId="\(border)" xfId="0" applyFont="1" applyFill="1" applyAlignment="1" applyBorder="1" applyNumberFormat="1"><alignment horizontal="\(align)" vertical="center" wrapText="\(wrap ? 1 : 0)" indent="\(align == "center" ? 0 : 1)"/></xf>
            """
        }
        let formats = [
            xf(), xf(1, 2, 0, "center", border: 2, wrap: true), xf(0, 0, 2, "right"),
            xf(2, border: 1), xf(3, wrap: true), xf(4, 3, 0, "center"), xf(5, 3, 2, "center"),
            xf(1, 4), xf(3, 5, wrap: true), xf(0, 0, 3, "right"), xf(0, 0, 164, "right"),
            xf(3, wrap: true), xf(0, wrap: true), xf(5, 3, 164, "center"), xf(0, 0, 165, "right"),
            xf(0, 0, 2, "center"), xf(0, 0, 3, "center"), xf(0, 0, 164, "center")
        ]
        return """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
        <numFmts count="2"><numFmt numFmtId="164" formatCode="#,##0.000"/><numFmt numFmtId="165" formatCode="hh:mm:ss.000"/></numFmts>
        <fonts count="6">\(font("233B50"))\(font("FFFFFF", bold: true))\(font("19364C", 15, bold: true))\(font("485E6C"))\(font("286580", bold: true))\(font("134F65", 19, bold: true))</fonts>
        <fills count="6"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill>\(fill("233B50"))\(fill("EAF3F6"))\(fill("336B87"))\(fill("F3F6F8"))</fills>
        <borders count="3"><border/><border><bottom style="thin"><color rgb="FF336B87"/></bottom></border><border><right style="thin"><color rgb="FFFFFFFF"/></right></border></borders>
        <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
        <cellXfs count="\(formats.count)">\(formats.joined())</cellXfs>
        <cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>
        </styleSheet>
        """
    }
}
