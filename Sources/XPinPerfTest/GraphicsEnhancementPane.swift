import SwiftUI

/// Each visible phone owns one probe. A preview has no frame sampler.
struct GraphicsEnhancementPane: View {
    @ObservedObject var monitor: Monitor
    var compact = false

    var body: some View {
        let probe = monitor.graphicsProbe
        let reading = monitor.graphicsReading
        GraphicsEnhancementValues(chip: AndroidGraphicsProbe.chipName(for: monitor.device),
                                  reading: reading ?? GraphicsEnhancement(note: placeholder),
                                  phase: phase,
                                  supportsGPU: OnePlusGraphics.supports(monitor.device),
                                  nativeCheck: monitor.measureNativeFPS,
                                  compact: compact)
            .task(id: probe?.target) {
                guard let probe else { return }
                let preview = probe.target.preview
                var previous = monitor.graphicsBaseline(for: probe.target)
                if let previous, preview || previous.surface != nil {
                    // A rapid view change must not create a sub-second FPS window.
                    do { try await Task.sleep(until: previous.readAt + .milliseconds(1400), clock: .continuous) }
                    catch { return }
                } else if preview {
                    // Debounce changes to the package picker before querying the phone.
                    do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                }
                while !Task.isCancelled {
                    let deadline = ContinuousClock.now + .seconds(preview ? 3 : 2)
                    let observation = try? await probe.observe(previous: previous)
                    guard !Task.isCancelled, monitor.graphicsProbe?.target == probe.target else { return }
                    monitor.observePanel(observation, after: previous, for: probe.target)
                    let current = observation?.snapshot
                    previous = current
                    guard monitor.graphicsProbe?.target == probe.target else { return }
                    if !preview, current?.onePlus != nil { await monitor.checkNativeFPS(probe) }
                    do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                }
            }
    }

    private var phase: GraphicsEnhancementValues.Phase {
        if !monitor.running && monitor.hasRecording { return .stopped }
        if monitor.connection != .online { return .disconnected }
        if monitor.running { return .live }
        if monitor.graphicsProbe != nil { return .preview }
        if !AndroidGraphicsProbe.canPreviewForeground(monitor.device) && !monitor.validPackage { return .pickGame }
        return .waiting
    }

    private var placeholder: String {
        if monitor.connection != .online { return "正在等待设备恢复连接。" }
        if !AndroidGraphicsProbe.canPreviewForeground(monitor.device) && !monitor.validPackage {
            return "若未自动识别前台游戏，请手动选择应用。"
        }
        return "请保持所选游戏在前台，正在核对图形增强状态。"
    }
}

struct GraphicsEnhancementValues: View {
    enum Phase: String {
        case live
        case waiting = "待采集"
        case preview = "前台预览"
        case stopped = "停止时"
        case pickGame = "待选应用"
        case disconnected = "连接中"

        var label: String? { self == .live ? nil : rawValue }
        var showsRates: Bool { self == .live || self == .stopped }
    }

    let chip: String?
    let reading: GraphicsEnhancement
    var phase: Phase = .live
    var supportsGPU = false
    var nativeCheck = true
    var compact = false
    private var showsSizes: Bool { reading.resolutionFields != nil }
    private var hasMeasurements: Bool { showsSizes || phase.showsRates }
    @State private var showsDetails = false

    private var heading: some View {
        HStack(spacing: 4) {
            Text("图形增强").font(.system(size: compact ? 13 : 14, weight: .semibold))
            Button { showsDetails.toggle() } label: {
                Image(systemName: "info.circle").foregroundStyle(muted)
                    .frame(width: 16, height: 16).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("图形增强说明")
            .help(showsSizes ? "查看插帧方式、超分方式和分辨率来源" : "查看插帧方式和超分方式")
            .popover(isPresented: $showsDetails) { details }
        }
        .fixedSize()
    }

    @ViewBuilder private var hardware: some View {
        if let chip {
            Text("设备独显 \(chip)")
                .font(.callout).foregroundStyle(muted)
                .help("手机配备的独显型号。当前游戏采用的插帧方式由系统运行状态单独判断。")
        }
    }

    private var title: some View {
        HStack(spacing: 10) {
            Image(systemName: chip != nil ? "cpu" : "square.3.layers.3d")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(accent)
                .frame(width: 34, height: 34)
                .background(accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                heading
                if chip != nil || phase.label != nil {
                    HStack(spacing: 4) {
                        hardware
                        if let label = phase.label {
                            if chip != nil { Text("·") }
                            Text(label)
                        }
                    }
                    .font(.callout).foregroundStyle(muted)
                }
            }
        }
        .fixedSize()
        .accessibilityElement(children: .contain)
    }

    private var nativeHint: String {
        if reading.interpolation == .on && reading.source == .gpu && !supportsGPU {
            return "游戏图层包含生成帧，系统的目标帧率不能用作原生实测。"
        }
        if supportsGPU, reading.interpolation == .on {
            if reading.nativeFPS != nil { return "最近一次短时追踪中，同一游戏图层的 Vulkan 实测提交速率。" }
            if !nativeCheck { return "在「采集指标」中开启「插帧时实测原生帧率」。" }
            return "等待同一图层中游戏渲染与 GPU 插帧的独立证据。"
        }
        return reading.nativeFPS == nil ? reading.note : "按当前游戏图层的提交计数和设备端经过时间计算。"
    }

    private var presentationHint: String {
        if chip == "D2", reading.source == .displayChip, reading.interpolatedFPS != nil {
            return "D2 输出端实测速率，可能包含重复帧。原生帧率按游戏图层提交计数独立计算。"
        }
        if reading.source == .gpu && !supportsGPU, reading.interpolatedFPS != nil {
            return "实测当前游戏图层的呈现速率，已包含生成帧。"
        }
        guard let ratio = reading.measuredRatio else { return reading.note }
        let value = ratio.formatted(.number.precision(.fractionLength(2)))
        return "当前图层呈现速率约为游戏提交速率的 \(value) 倍，随实测读数变化。"
    }

    private func field<Content: View>(_ name: String, inline: Bool = false, @ViewBuilder content: () -> Content) -> some View {
        let layout = inline ? AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 5))
            : AnyLayout(VStackLayout(spacing: compact ? 4 : 3))
        return layout {
            Text(name).font(compact ? .callout : .body).foregroundStyle(muted)
            content().frame(height: compact ? 20 : 24)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .padding(.horizontal, compact ? 5 : 3)
        .frame(minWidth: 0, maxWidth: .infinity)
        .frame(height: inline ? 20 : (compact ? 40 : 46))
        .accessibilityElement(children: .combine)
    }

    private func rate(_ label: String, _ value: Double?, color: Color, inactive: Bool = false, inline: Bool) -> some View {
        field(label, inline: inline) {
            if let value, !inactive {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(value.formatted(.number.precision(.fractionLength(1))))
                        .font(.system(size: compact ? 16 : 20, weight: .semibold, design: .rounded))
                        .monospacedDigit().foregroundStyle(color)
                    Text("FPS").font(.callout.weight(.medium)).foregroundStyle(muted)
                }
            } else {
                Text(inactive ? "未插帧" : "未知")
                    .font(.system(size: compact ? 13 : 15, weight: .medium)).foregroundStyle(muted)
            }
        }
    }

    private func status(_ name: String, _ value: String, active: Bool) -> some View {
        field(name) {
            HStack(spacing: 6) {
                if value != "未知" {
                    Circle().fill(active ? accent : muted.opacity(0.50)).frame(width: 6, height: 6)
                }
                Text(value).font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(active ? accent : muted)
            }
        }
    }

    private func method(_ title: String, _ route: GraphicsEnhancement.Method) -> some View {
        field(title) {
            Text(route.value)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(route.active ? Color.primary : muted)
        }
        .help(route.hint)
    }

    // Keep the centres of adjacent readings fixed when a divider becomes an arrow.
    private var divider: some View { Divider().frame(width: compact ? 18 : nil, height: compact ? 30 : 32) }

    @ViewBuilder private var overview: some View {
        title.padding(.trailing, 14).frame(minWidth: 132, alignment: .leading)
        divider
        HStack(spacing: 0) {
            status("插帧状态", reading.interpolationLabel, active: reading.interpolation == .on)
                .help(reading.interpolation == .on && reading.preset == .linked ? "当前插帧由超级分辨率联动控制，实际帧率可能低于侧栏所选帧率档位。" :
                      "根据当前游戏的运行状态确定插帧模式。")
            method("插帧方式", reading.interpolationMethod(chip: chip))
        }
        .frame(minWidth: 0, maxWidth: .infinity)
        divider
        HStack(spacing: 0) {
            status("超分状态", reading.superResolution.rawValue, active: reading.superResolution.enabled)
                .help("当前游戏的系统超分档位。游戏引擎内部的重建方式可能不同。")
            method("超分方式", reading.superResolutionMethod)
        }
        .frame(minWidth: 0, maxWidth: .infinity)
    }

    private func separator(connected: Bool, inline: Bool = false) -> some View {
        Group {
            if compact && !connected {
                Divider().frame(height: inline ? 15 : 30)
            } else {
                Image(systemName: "arrow.right").foregroundStyle(muted)
                    .opacity(connected ? 1 : 0).padding(.top, compact ? 0 : 18)
            }
        }
        .frame(width: 18).accessibilityHidden(true)
    }

    private func pixels(_ item: GraphicsEnhancement.ResolutionField) -> some View {
        field(item.label) {
            Text(item.value)
                .font(.system(size: item.pixels == nil ? (compact ? 13 : 15) : (compact ? 16 : 17),
                              weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1).allowsTightening(true).minimumScaleFactor(0.72)
                .foregroundStyle(item.pixels == nil ? muted : Color.primary)
        }
        .help(item.hint)
    }

    @ViewBuilder private var sizeFields: some View {
        if let fields = reading.resolutionFields {
            pixels(fields.input)
            separator(connected: fields.input.pixels != nil && fields.output.pixels != nil)
            pixels(fields.output)
        }
    }

    @ViewBuilder private func rateFields(inline: Bool = false) -> some View {
        rate(inline ? "原生" : "原生帧率", reading.nativeFPS, color: accent, inline: inline).help(nativeHint)
        separator(connected: reading.interpolation == .on, inline: inline)
        rate(inline ? "插帧后" : "插帧后帧率", reading.interpolatedFPS, color: lowColor,
             inactive: reading.interpolation == .off, inline: inline).help(presentationHint)
    }

    @ViewBuilder private var measurements: some View {
        if showsSizes {
            HStack(spacing: 0) { sizeFields }.frame(minWidth: 0, maxWidth: .infinity)
        }
        if phase.showsRates {
            if showsSizes { divider }
            HStack(spacing: 0) { rateFields() }.frame(minWidth: 0, maxWidth: .infinity)
        }
    }

    private func compactRoute(_ name: String, _ state: String, _ route: GraphicsEnhancement.Method,
                              active: Bool, inline: Bool, preferMethod: Bool = false) -> some View {
        let value = Text(state).font(.system(size: inline ? 13 : 14, weight: .medium))
            .foregroundStyle(active ? accent : muted)
        return field(name, inline: inline) {
            if active && route.active {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) {
                        value
                        Text(route.value).font(.caption).foregroundStyle(muted)
                    }.padding(.horizontal, inline ? 12 : 4).fixedSize()
                    if preferMethod {
                        Text(route.value).font(.system(size: 13, weight: .medium)).foregroundStyle(accent)
                            .accessibilityLabel("\(state) \(route.value)")
                    } else {
                        value
                    }
                }
            } else {
                value
            }
        }
        .help(route.hint)
    }

    @ViewBuilder private func compactStates(inline: Bool = false) -> some View {
        compactRoute("插帧", reading.interpolationLabel,
                     reading.interpolationMethod(chip: chip), active: reading.interpolation == .on, inline: inline,
                     preferMethod: reading.controller != nil && reading.preset == nil)
        separator(connected: false, inline: inline)
        compactRoute("超分", reading.superResolution.rawValue, reading.superResolutionMethod,
                     active: reading.superResolution.enabled, inline: inline)
    }

    private var compactOverview: some View {
        let rowWidth: CGFloat = showsSizes && phase.showsRates ? 744 : 464
        return VStack(spacing: 10) {
            HStack {
                heading
                hardware
                Spacer()
                if phase != .preview, let label = phase.label {
                    Text(label).font(.callout).foregroundStyle(muted)
                }
            }
            if !hasMeasurements {
                HStack(spacing: 0) { compactStates() }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 0) {
                        compactStates()
                        divider
                        if showsSizes { sizeFields }
                        if phase.showsRates {
                            if showsSizes { divider }
                            rateFields()
                        }
                    }
                    .frame(minWidth: rowWidth, idealWidth: rowWidth, maxWidth: .infinity)
                    VStack(spacing: 9) {
                        HStack(spacing: 0) { compactStates(inline: true) }
                        if showsSizes && phase.showsRates {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 0) { measurements }
                                    .frame(minWidth: 464, idealWidth: 464, maxWidth: .infinity)
                                VStack(spacing: 9) {
                                    HStack(spacing: 0) { sizeFields }
                                    HStack(spacing: 0) { rateFields(inline: true) }
                                }
                            }
                        } else {
                            HStack(spacing: 0) { measurements }
                        }
                    }
                }
            }
        }
    }

    private func detail(_ title: String, _ value: String, _ explanation: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).fontWeight(.semibold)
                Spacer()
                Text(value).monospacedDigit().fontWeight(.medium)
            }
            Text(explanation).foregroundStyle(muted).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var details: some View {
        let frames = reading.interpolationMethod(chip: chip)
        let upscale = reading.superResolutionMethod
        return VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("图形增强").font(.headline)
                Spacer()
                hardware
            }
            detail("当前插帧方式", frames.value, frames.hint)
            if chip == "D2", reading.source == .displayChip, reading.interpolatedFPS != nil {
                Text(presentationHint).foregroundStyle(muted).fixedSize(horizontal: false, vertical: true)
            }
            detail("超分方式", upscale.value, upscale.hint)
            if let fields = reading.resolutionFields {
                Divider()
                Text(reading.superResolution.enabled ? "超分分辨率" : "插帧分辨率").font(.headline)
                detail(fields.input.label, fields.input.value, fields.input.hint)
                detail(fields.output.label, fields.output.value, fields.output.hint)
            }
        }
        .frame(width: 322)
        .padding(18)
    }

    var body: some View {
        let wide: CGFloat = showsSizes && phase.showsRates ? 1072 : 832
        VStack(spacing: 10) {
            if compact {
                compactOverview
            } else {
                Divider()
                if hasMeasurements {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 0) {
                            overview
                            divider
                            measurements
                        }
                        .frame(minWidth: wide, idealWidth: wide, maxWidth: .infinity)
                        VStack(spacing: 9) {
                            HStack(spacing: 0) { overview }
                            Divider()
                            HStack(spacing: 0) { measurements }
                        }
                    }
                } else {
                    HStack(spacing: 0) { overview }
                }
            }
        }
        .font(.body)
        .transaction { $0.animation = nil }
    }
}
