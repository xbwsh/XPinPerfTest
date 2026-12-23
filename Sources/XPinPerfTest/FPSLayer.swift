import Foundation

struct FPSLayer: Identifiable {
    enum Role: String, CaseIterable {
        case surface = "独立画面"
        case window = "应用窗口"
        case auxiliary = "辅助图层"
    }

    let id: String
    let role: Role
    let title: String
    let available: Bool

    static func describe(_ layers: [String], package: String, including missing: [String] = []) -> [FPSLayer] {
        let available = Set(layers)
        var seen = available
        let names = layers + missing.filter { seen.insert($0).inserted }
        let baseNames = names.map { $0.replacingOccurrences(of: #"#[0-9]+$"#, with: "", options: .regularExpression) }
        let surfacesWithBuffers = Set(baseNames.filter { $0.hasSuffix("(BLAST)") }.map { String($0.dropLast(7)) })
        let labels = baseNames.map { classify($0, package: package, surfacesWithBuffers: surfacesWithBuffers) }
        let totals = Dictionary(grouping: labels, by: \.title).mapValues(\.count)
        var counts: [String: Int] = [:]

        return zip(names, labels).map { name, label in
            counts[label.title, default: 0] += 1
            let suffix = totals[label.title, default: 0] > 1 ? " \(counts[label.title, default: 0])" : ""
            return FPSLayer(id: name, role: label.role, title: label.title + suffix, available: available.contains(name))
        }
    }

    private static func classify(_ name: String, package: String, surfacesWithBuffers: Set<String>)
        -> (role: Role, title: String) {
        if name.contains("ActivityRecordInputSink") { return (.auxiliary, "触摸拦截层") }
        if name.hasPrefix("Background for ") { return (.auxiliary, "背景层") }
        if name.hasPrefix("Bounds for ") { return (.auxiliary, "裁剪边界") }
        if name.hasPrefix("ActivityRecord{") { return (.auxiliary, "页面容器") }
        if name.localizedCaseInsensitiveContains("leash") { return (.auxiliary, "过渡动画层") }

        if name.contains("SurfaceView") {
            if name.hasSuffix("(BLAST)") { return (.surface, "画面渲染层") }
            if surfacesWithBuffers.contains(name) { return (.auxiliary, "画面容器") }
            return (.surface, "独立渲染层")
        }
        if name.hasPrefix("VRI-") { return (.window, "界面绘制层") }
        if !package.isEmpty, name.contains("\(package)/") { return (.window, "窗口图层") }
        return (.auxiliary, "其他图层")
    }
}
