import SwiftUI
import XPinCore

/// Columns display the existing monitors. Selection only focuses a column,
/// never creates another recording or changes a phone's chosen transport.
struct DeviceWorkspace: View {
    @ObservedObject var center: DeviceCenter
    let selected: Monitor
    @AppStorage("multiDeviceView") private var parallel = true
    @State private var hidden = Set<UUID>()
    @State private var thermal: (device: UUID, replay: ThermalRecord?)?
    @State private var controlHeights = CompactControlHeights()
    @State private var chartHeight: CGFloat = 164
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Namespace private var boardSpace
    @State private var columnOffset: CGFloat = 0

    private var layoutAnimation: Animation? {
        reduced ? nil : .timingCurve(0.32, 0, 0.18, 1, duration: 0.4)
    }

    var body: some View {
        let devices = center.sidebarMonitors
        let available = devices.count > 1 && devices.contains { $0 === selected }
        let included = devices.filter { !hidden.contains($0.id) || $0 === selected }
        let visible = included.count < 2 ? devices : included
        GeometryReader { viewport in
            let width = viewport.size.width
            let toolbarHeight: CGFloat = 50
            let minimum: CGFloat = 354
            let capacity = max(1, Int(width / minimum))
            let count = max(1, min(visible.count, capacity))
            let column = max(minimum, width / CGFloat(count))
            let index = visible.firstIndex { $0 === selected } ?? 0
            // Remember the selected phone's place within the visible strip, even after scrolling.
            let offset = max(0, min(columnOffset, CGFloat(visible.count - count)))
            let position = CGFloat(index) - offset
            let slot = min(CGFloat(count - 1), max(0, position))
            // A partially scrolled column still opens from its actual leading edge.
            let origin = (position > -1 && position < CGFloat(count) ? position : slot) * column
            // A second phone can open the board without a tap on the mode switch.
            let collapsedWidth = available ? min(width, column) : width / 2
            ZStack(alignment: .topLeading) {
                if let thermal, thermal.device == selected.id {
                    if let file = thermal.replay {
                        ThermalReplayPage(file, backTitle: "返回性能", deviceName: selected.recordedThermalDeviceName) {
                            self.thermal = nil
                        }
                    } else {
                        DeviceThermalPage(center: center, monitor: selected) { self.thermal = nil }
                            .id(selected.id)
                    }
                } else if available, parallel {
                    columns(visible, capacity: capacity, width: column, slot: slot)
                        .padding(.top, toolbarHeight)
                        .transition(.opacity)
                    toolbar(devices, visible: visible)
                        .frame(height: toolbarHeight)
                        .overlay(alignment: .bottom) { Divider() }
                        .transition(.move(edge: .top).combined(with: .opacity))
                } else {
                    SessionPane(center: center, monitor: selected, openThermal: {
                        openThermal(selected, replay: $0)
                    }, showBoard: available ? {
                        if visible.count < 2 { hidden.removeAll() }
                        parallel = true
                    } : nil, columnWidth: width)
                    .id(selected.id)
                    .background(canvas)
                    .transition(.devicePane(from: origin, column: collapsedWidth, width: width, top: toolbarHeight))
                    .zIndex(1)
                }
            }
            .frame(width: width, height: viewport.size.height)
            .clipped()
            .animation(layoutAnimation, value: parallel && devices.count > 1)
        }
        .onChange(of: selected.id) { id in
            hidden.remove(id)
            if thermal?.device != id { thermal = nil }
        }
        .onChange(of: devices.map(\.id)) { ids in
            hidden.formIntersection(ids)
            if included.count < 2 { hidden.removeAll() }
        }
    }

    private func openThermal(_ monitor: Monitor, replay: ThermalRecord?) {
        center.select(monitor)
        guard center.selected === monitor else { return }
        thermal = (monitor.id, replay)
    }

    private func toolbar(_ devices: [Monitor], visible: [Monitor]) -> some View {
        HStack(spacing: 12) {
            Text("多机监控").font(.system(size: 19, weight: .semibold))
            Text("\(visible.count) 台设备 · \(visible.filter(\.running).count) 台采集中")
                .monospacedDigit().foregroundStyle(muted)
            Spacer()
            if devices.count > 2 {
                Menu {
                    ForEach(devices) { monitor in
                        let showing = visible.contains { $0 === monitor }
                        Toggle(center.displayName(for: monitor.device), isOn: Binding(
                            get: { showing },
                            set: { include in
                                if include {
                                    hidden.remove(monitor.id)
                                } else if visible.count > 2 {
                                    if selected === monitor, let next = visible.first(where: { $0 !== monitor }) {
                                        center.select(next)
                                    }
                                    hidden.insert(monitor.id)
                                }
                            }
                        )).disabled(showing && visible.count <= 2)
                    }
                    Divider()
                    Button("显示全部") { hidden.removeAll() }.disabled(hidden.isEmpty)
                } label: {
                    Label("显示设备", systemImage: "rectangle.split.3x1")
                }
                .fixedSize()
            }
            Button { expand(selected) } label: {
                Label("单机查看", systemImage: "rectangle")
            }
            .buttonStyle(MonitorButtonStyle())
            .help("单独查看当前选中的设备")
        }
        .padding(.horizontal, 18)
    }

    private func expand(_ monitor: Monitor) {
        center.select(monitor)
        if center.selected === monitor { parallel = false }
    }

    private func columns(_ devices: [Monitor], capacity: Int, width: CGFloat, slot: CGFloat) -> some View {
        let ids = devices.map(\.id)
        let overflows = devices.count > capacity
        let stripWidth = width * CGFloat(devices.count)
        return GeometryReader { space in
            let available = space.size.height - (overflows ? 14 : 0)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: overflows) {
                    HStack(spacing: 0) {
                        ForEach(devices) { monitor in
                            SessionPane(center: center, monitor: monitor, openThermal: {
                                openThermal(monitor, replay: $0)
                            }, expand: {
                                expand(monitor)
                            }, columnWidth: width,
                               controlHeights: controlHeights, chartHeight: chartHeight)
                            .animation(nil, value: width)
                            .background(canvas)
                            .overlay(alignment: .leading) {
                                if monitor !== devices.first {
                                    Rectangle().fill(hairline).frame(width: 1).allowsHitTesting(false)
                                }
                            }
                            .overlay(alignment: .top) {
                                if selected === monitor {
                                    Rectangle().fill(accent).frame(height: 2).allowsHitTesting(false)
                                }
                            }
                            .contentShape(Rectangle())
                            .simultaneousGesture(TapGesture().onEnded {
                                if selected !== monitor { center.select(monitor) }
                            })
                            .modifier(ColumnWidth(width: width))
                            .transition(.asymmetric(
                                insertion: .modifier(active: ColumnWidth(width: 0), identity: ColumnWidth(width: width))
                                    .combined(with: .opacity),
                                removal: .opacity
                            ))
                            .id(monitor.id)
                        }
                    }
                    .frame(height: max(0, available))
                    // Let the scroll view reach new columns immediately, but shrink its
                    // scroll range gradually so hiding the rightmost pane doesn't jump.
                    .modifier(ColumnWidth(width: stripWidth, minimum: stripWidth))
                    .animation(layoutAnimation, value: devices.count)
                    .id(boardSpace)
                    .onGeometryChange(for: CGFloat.self) { strip in
                        overflows ? -strip.frame(in: .named(boardSpace)).minX / width : 0
                    } action: { value in
                        // Ignore sub-point changes in the scroll position.
                        if abs(value - columnOffset) * width >= 1 { columnOffset = value }
                    }
                    .onPreferenceChange(CompactControlHeights.self) { controlHeights = $0 }
                    .onPreferenceChange(CompactChartHeight.self) { height in
                        if height.isFinite { chartHeight = height }
                    }
                }
                .coordinateSpace(name: boardSpace)
                .onAppear {
                    // A sidebar selection or a resize in single mode can change the target while offscreen.
                    let index = devices.firstIndex { $0 === selected } ?? 0
                    columnOffset = CGFloat(index) - slot
                    guard overflows else { return }
                    let anchor = UnitPoint(x: slot / CGFloat(max(1, capacity - 1)), y: 0.5)
                    withTransaction(Transaction(animation: nil)) {
                        proxy.scrollTo(selected.id, anchor: anchor)
                    }
                }
                .onChange(of: selected.id) { id in
                    // A hidden selection is handled by the insertion animation below.
                    if ids.contains(id) { proxy.scrollTo(id) }
                }
                .onChange(of: capacity) { _ in proxy.scrollTo(selected.id) }
                .onChange(of: ids) { [ids] updated in
                    guard updated.count > capacity, updated.count > ids.count,
                          let added = updated.firstIndex(where: { !ids.contains($0) }) else { return }
                    // The new pane starts at zero width. Scroll using the strip's final bounds.
                    let target = min(CGFloat(added), max(columnOffset, CGFloat(added + 1 - capacity)))
                    guard target != columnOffset else { return }
                    let anchor = UnitPoint(x: target / CGFloat(updated.count - capacity), y: 0.5)
                    withAnimation(layoutAnimation) { proxy.scrollTo(boardSpace, anchor: anchor) }
                }
            }
        }
    }
}

/// Keep the pane's controls and charts within the space its neighbors have released.
private struct ColumnWidth: ViewModifier, Animatable {
    var width: CGFloat
    var minimum: CGFloat = 0

    var animatableData: CGFloat {
        get { width }
        set { width = newValue }
    }

    func body(content: Content) -> some View {
        let pane = content.frame(width: max(minimum, width), alignment: .leading).clipped()
        if #available(macOS 14, *) {
            pane.geometryGroup()
        } else {
            pane
        }
    }
}

private extension AnyTransition {
    static func devicePane(from origin: CGFloat, column: CGFloat, width: CGFloat, top: CGFloat) -> AnyTransition {
        let collapsed = DevicePaneTransition(width: width, column: column, top: top, progress: 0)
        let expanded = DevicePaneTransition(width: width, column: column, top: top, progress: 1)
        // The opening edge tracks the tapped column. Returning always retracts to the left.
        return AnyTransition.modifier(active: collapsed, identity: expanded)
            .combined(with: .asymmetric(insertion: .offset(x: origin), removal: .identity))
    }
}

/// Lay out the selected pane at its animated width without stretching text or chart axes.
private struct DevicePaneTransition: ViewModifier, Animatable {
    let width: CGFloat
    let column: CGFloat
    let top: CGFloat
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let current = column + (width - column) * progress
        // Reveal the single-device toolbar at its minimum usable width until it fits.
        let layoutWidth = max(current, min(width, 720))
        content
            .frame(width: layoutWidth, alignment: .topLeading)
            .frame(width: current, alignment: .topLeading)
            .clipped()
            .opacity(min(1, progress * 14))
            .padding(.top, top * (1 - progress))
            .frame(width: width, alignment: .topLeading)
    }
}
