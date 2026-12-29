import SwiftUI

/// Each visible Android device checks its own foreground app and switches.
struct GraphicsEnhancementPane: View {
    @ObservedObject var monitor: Monitor
    var compact = false

    var body: some View {
        let probe = monitor.graphicsProbe
        GraphicsEnhancementValues(reading: monitor.graphicsReading ?? GraphicsEnhancement(),
                                  phase: phase, compact: compact)
            .task(id: probe?.target) {
                guard let probe else { return }
                var previous = monitor.graphicsBaseline(for: probe.target)
                if let previous {
                    do { try await Task.sleep(until: previous.readAt + .milliseconds(1400), clock: .continuous) }
                    catch { return }
                } else if probe.target.preview {
                    do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                }
                while !Task.isCancelled {
                    let deadline = ContinuousClock.now + .seconds(probe.target.preview ? 3 : 2)
                    let observation = try? await probe.observe(previous: previous)
                    guard !Task.isCancelled, monitor.graphicsProbe?.target == probe.target else { return }
                    monitor.observePanel(observation, for: probe.target)
                    previous = observation?.snapshot
                    guard monitor.graphicsProbe?.target == probe.target else { return }
                    do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                }
            }
    }

    private var phase: String? {
        if !monitor.running && monitor.hasRecording { return "停止时" }
        if monitor.connection != .online { return "连接中" }
        if monitor.running { return nil }
        if monitor.graphicsProbe != nil { return "前台预览" }
        return monitor.validPackage ? nil : "待选应用"
    }
}

struct GraphicsEnhancementValues: View {
    let reading: GraphicsEnhancement
    let phase: String?
    var compact = false

    private var heading: some View {
        HStack(spacing: 6) {
            Image(systemName: "square.3.layers.3d").foregroundStyle(accent)
            Text("图形增强").fontWeight(.semibold)
            if let phase { Text(phase).font(.callout).foregroundStyle(muted) }
        }
        .fixedSize()
    }

    private func status(_ label: String, _ value: GraphicsEnhancement.Status) -> some View {
        HStack(spacing: 6) {
            Text(label).foregroundStyle(muted)
            Text(value.rawValue).fontWeight(.semibold)
                .foregroundStyle(value == .on ? accent : muted)
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
        .help(value == .unknown ? "暂时无法确认当前游戏的\(label)状态。" : "当前游戏的\(label)\(value.rawValue)。")
    }

    private var switches: some View {
        HStack(spacing: compact ? 12 : 20) {
            status("插帧", reading.interpolation)
            Divider().frame(height: 14)
            status("超分", reading.superResolution)
        }
        .fixedSize()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !compact { Divider() }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 20) {
                    heading
                    if compact { Spacer(minLength: 0) }
                    switches
                }
                VStack(alignment: .leading, spacing: 8) {
                    heading
                    switches
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.system(size: compact ? 13 : 14))
        .transaction { $0.animation = nil }
    }
}
