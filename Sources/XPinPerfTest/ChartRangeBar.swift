import AppKit
import SwiftUI

struct ChartRangeBar: View {
    let color: Color
    let duration: Double
    @Binding var viewport: ChartViewport

    private struct DragStart {
        let range: ClosedRange<Double>
        let mode: ChartViewport.Drag
        let secondsPerPoint: Double
    }
    @ViewState private var origin: DragStart?
    @ViewState private var hovered = false

    var body: some View {
        let range = viewport.visible(duration: duration)
        let enabled = duration > ChartViewport.minimumSpan
        GeometryReader { geometry in
            let track = max(1, geometry.size.width)
            let thumb = ChartThumb(track: track, visible: range, duration: duration)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.10)).frame(height: 5)
                HStack(spacing: 0) {
                    grip
                    Spacer(minLength: 0)
                    grip
                }
                .frame(width: thumb.width, height: 12)
                .background(color.opacity(hovered || origin != nil ? 0.35 : 0.16), in: Capsule())
                .offset(x: thumb.left)
            }
            .frame(height: geometry.size.height)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { value in
                    if origin == nil {
                        let mode = thumb.drag(at: value.startLocation.x)
                        let scale = mode == .pan ? thumb.secondsPerPoint : duration / track
                        origin = DragStart(range: range, mode: mode, secondsPerPoint: scale)
                    }
                    guard let origin else { return }
                    var next = viewport
                    next.drag(origin.mode, from: origin.range,
                              by: value.translation.width * origin.secondsPerPoint, duration: duration)
                    if next != viewport { viewport = next }
                }
                .onEnded { _ in origin = nil })
            .onTapGesture(count: 2) { viewport = ChartViewport() }
            .onTapGesture { location in
                guard location.x < thumb.left || location.x > thumb.left + thumb.width else { return }
                viewport.show(start: duration * location.x / track - range.span / 2, length: range.span, duration: duration)
            }
            .onHover { hovered = $0 }
        }
        .opacity(enabled ? 1 : 0.35)
        .disabled(!enabled)
        .help("滚轮缩放时间轴，拖动两端调整范围，拖动中间平移，双击恢复全程。触控板可捏合缩放。")
        .accessibilityElement()
        .accessibilityLabel("时间范围")
        .accessibilityValue("\(elapsedTimeText(range.lowerBound)) 至 \(elapsedTimeText(range.upperBound))")
        .accessibilityAdjustableAction { direction in
            viewport.zoom(factor: direction == .increment ? 1.25 : 0.8, anchor: 0.5, duration: duration)
        }
        .accessibilityAction(named: "恢复全程") { viewport = ChartViewport() }
    }

    private var grip: some View {
        RoundedRectangle(cornerRadius: 3)
            .fill(color.opacity(hovered || origin != nil ? 1 : 0.8))
            .frame(width: 7, height: 12)
    }
}

/// Keep trackpad page scrolling and the native context menu. Only consume
/// wheel/pinch events in this chart's visible portion of the current window.
struct ChartZoomSurface: NSViewRepresentable {
    let duration: Double
    @Binding var viewport: ChartViewport

    func makeNSView(context: Context) -> WheelView { WheelView() }

    func updateNSView(_ view: WheelView, context: Context) {
        view.zoom = { factor, anchor in
            var next = viewport
            next.zoom(factor: factor, anchor: anchor, duration: duration)
            guard next != viewport else { return false }
            viewport = next
            return true
        }
    }

    static func dismantleNSView(_ view: WheelView, coordinator: ()) {
        view.stop()
    }

    final class WheelView: NSView {
        var zoom: ((Double, Double) -> Bool)?
        private var events: Any?

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            events = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { [weak self] event in
                self?.handle(event) == true ? nil : event
            }
        }

        func stop() {
            if let events { NSEvent.removeMonitor(events) }
            events = nil
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard let window, window === event.window, !isHiddenOrHasHiddenAncestor,
                  window.attachedSheet == nil, bounds.width > 0 else { return false }
            let point = convert(event.locationInWindow, from: nil)
            // An unclipped SwiftUI background can report the entire scroll
            // viewport as visible, even outside this particular chart.
            guard bounds.contains(point), visibleRect.contains(point) else { return false }
            let factor: Double
            if event.type == .magnify {
                factor = 1 + event.magnification
            } else {
                let precise = event.hasPreciseScrollingDeltas
                let overSlider = point.y >= bounds.height - 16
                guard !event.modifierFlags.contains(.shift),
                      !precise || overSlider || event.modifierFlags.contains(.option),
                      abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) else { return false }
                let direction = event.isDirectionInvertedFromDevice ? -1.0 : 1.0
                let delta = direction * event.scrollingDeltaY * (precise ? 0.012 : 0.22)
                factor = exp(min(1, max(-1, delta)))
            }
            return zoom?(factor, point.x / bounds.width) == true
        }
    }
}
