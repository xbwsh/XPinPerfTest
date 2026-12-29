import SwiftUI
import UniformTypeIdentifiers
import XPinCore

struct FrameAnalysisPane: View {
    @ObservedObject var monitor: Monitor
    let range: ClosedRange<Double>?
    @Environment(\.dismiss) private var dismiss
    @AppStorage("frameTarget") private var target = 60
    @AppStorage("frameStrict") private var strict = false
    @ViewState private var result: FrameStatistics?
    @ViewState private var revision: UInt64?
    @ViewState private var refresh = 0
    @ViewState private var verificationExportError = ""

    private var traceName: String {
        switch monitor.selectedPlatform {
        case .android: "Perfetto"
        case .harmonyOS: "HiTrace + SmartPerf"
        case .iPhone: "Core Animation 辅助核对"
        }
    }

    private func saveVerification(_ report: FrameVerification) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "采集核验-\(report.bundle).json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(report).write(to: url, options: .atomic)
            verificationExportError = ""
        } catch {
            verificationExportError = error.localizedDescription
        }
    }

    private func selectInstruments() {
        let panel = NSOpenPanel()
        panel.title = "选择同一设备和游戏进程的 Instruments 轨迹"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.treatsFilePackagesAsDirectories = false
        if let type = UTType(filenameExtension: "trace") { panel.allowedContentTypes = [type] }
        if panel.runModal() == .OK { monitor.importInstruments(panel.urls) }
    }

    @ViewBuilder private func checkedMetrics(_ report: FrameVerification) -> some View {
        if report.scope != .partial {
            HStack(spacing: 14) {
                Text("帧率 · \(number(report.seconds)) 秒")
                Text("应用 \(number(report.appFPS)) FPS")
                Text("\(report.scope == .system ? "系统" : "参照") \(number(report.referenceFPS)) FPS")
                if let a = report.appEndsNS, let b = report.referenceEndsNS {
                    Text("帧数 \(a.count) / \(b.count)")
                }
                if let pairs = report.paired { Text("配对 \(pairs) 帧") }
            }.monospacedDigit()
        }
        Text(report.note).font(.caption).foregroundStyle(.secondary)
        if let low = report.low {
            Divider()
            if report.scope == .system {
                Text("1% Low · 应用 \(number(low.appFPS)) FPS（\(low.appIntervalsNS.count) 个间隔）")
            } else {
                Text("1% Low · 应用 \(number(low.appFPS)) FPS（\(low.appIntervalsNS.count) 个间隔）  \(low.method) \(number(low.referenceFPS)) FPS（\(low.referenceIntervalsNS.count) 个间隔）")
                    .monospacedDigit()
            }
            Text(low.note + " 每侧至少需要 100 个有效间隔。").font(.caption).foregroundStyle(.secondary)
        }
        if let power = report.power {
            Divider()
            if report.scope == .system {
                Text("整机功耗 · XPin \(number(power.appWatts)) W（核验期间新增 \(power.appCount) 个快照）")
            } else if let x = power.appWatts, let y = power.referenceWatts, y > 0 {
                let delta = String(format: "%+.2f%%", (x / y - 1) * 100)
                Text("整机功耗 · XPin \(number(x)) W（\(power.appCount) 次）  \(power.method) \(number(y)) W（\(power.referenceCount) 次）  相差 \(delta)")
                    .monospacedDigit()
            } else {
                Text("整机功耗 · \(power.method) 暂无可比数据")
            }
            Text(power.note).font(.caption).foregroundStyle(.secondary)
        }
        if let reports = report.instruments, !reports.isEmpty {
            Divider()
            Text("Instruments 独立录制 · 对照本次完整记录，采样时段不同").font(.subheadline.bold())
            ForEach(reports, id: \.kind) { item in
                if item.kind == .game {
                    Text("1% Low · XPin \(number(item.recordingLowFPS)) FPS（\(item.recordingCount ?? 0) 个间隔）  Game Performance \(number(item.lowFPS)) FPS（\(item.count) 个间隔）")
                    if let outputs = item.outputs {
                        let labels = outputs.prefix(3).map { "\($0.size.label)（\($0.frames) 帧）" }
                        let more = outputs.count > 3 ? "等 \(outputs.count) 种" : ""
                        Text("轨迹中的游戏输出分辨率 · \(labels.joined(separator: "、"))\(more)")
                    }
                } else {
                    Text("整机功耗 · XPin \(number(item.recordingWatts)) W（\(item.recordingCount ?? 0) 次）  Power Profiler \(number(item.percentPerHour)) %/h（\(number(item.coveredSeconds)) 秒）")
                    Text("功率与每小时耗电百分比单位不同，不计算瓦数差。").font(.caption).foregroundStyle(.secondary)
                }
                Text("录制于 \(item.started) · PID \(item.pid)").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var verification: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label("采集核验", systemImage: "checkmark.circle").font(.headline)
                Text(monitor.frameVerification?.method ?? traceName).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.tail)
                Spacer()
                if let report = monitor.frameVerification {
                    Button("导出核验结果") { saveVerification(report) }
                }
                if monitor.verifyingFrames {
                    ProgressView().controlSize(.small)
                    Text(monitor.running ? "短时追踪中…" : "导入中…")
                } else if monitor.running {
                    Button(monitor.frameVerification == nil ? "开始核验" : "重新核验") {
                        verificationExportError = ""
                        monitor.verifyFrames()
                    }.disabled(!monitor.canVerifyFrames)
                } else if monitor.canImportInstruments {
                    Button("导入 Instruments…") { selectInstruments() }
                }
            }
            if let report = monitor.frameVerification {
                checkedMetrics(report)
            } else if monitor.running {
                Text(monitor.selectedPlatform == .iPhone
                     ? "读取约 8 秒系统帧率，核对应用 1% Low 和新电池快照。请保持游戏前台，停止后可导入 Instruments。"
                     : "采集约 5 秒官方轨迹，核对帧率、1% Low 和电池放电功耗。可能增加负载，请保持游戏前台。")
                    .font(.caption).foregroundStyle(.secondary)
            } else if monitor.selectedPlatform == .iPhone {
                Text("可导入同一台 iPhone、同一进程单次录制的 Game Performance 或 Power Profiler 轨迹，需完整 Xcode。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !monitor.verificationMessage.isEmpty {
                Text(monitor.verificationMessage).font(.caption).foregroundStyle(.orange)
            }
            if !verificationExportError.isEmpty { Text(verificationExportError).foregroundStyle(.red) }
        }
        .padding(12).background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
    }

    private func number(_ x: Double?) -> String {
        x?.formatted(.number.precision(.fractionLength(0...2))) ?? "—"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(range == nil ? "全程流畅度" : "选区流畅度").font(.title2.bold())
                Spacer()
                if monitor.running {
                    Button("刷新快照") { refresh += 1 }.disabled(revision == monitor.sampleRevision)
                }
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            HStack {
                Picker("目标帧率", selection: $target) {
                    ForEach(MetricAxis.gameRates.map { Int($0) }, id: \.self) { Text("\($0) FPS").tag($0) }
                }.frame(width: 172)
                Picker("达标", selection: $strict) {
                    Text("95%").tag(false)
                    Text("100%").tag(true)
                }.pickerStyle(.segmented).frame(width: 165)
                Spacer()
                Text("图表请在「采集指标」中选择").font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            if let result {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if monitor.running || monitor.frameVerification != nil || monitor.selectedPlatform == .iPhone { verification }
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 8) {
                            ForEach(result.summary, id: \.0) { row in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(row.0).font(.caption).foregroundStyle(.secondary)
                                    Text(number(row.1)).font(.title3.bold()).monospacedDigit()
                                }
                                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                                .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
                            }
                        }
                        Text("统计 v1 · Jank 包含 BigJank。红线表示发生卡顿的采样点。1% 和 0.1% Low 分别需要至少 100 和 1,000 个有效间隔。")
                            .font(.caption).foregroundStyle(.secondary)
                        Divider()
                        Text("传输与补录").font(.headline)
                        Text(result.transport.sources.sorted().joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3)) {
                            ForEach(result.transport.metrics, id: \.0) { row in
                                HStack {
                                    Text(row.0).font(.caption)
                                    Spacer()
                                    Text(number(row.1)).monospacedDigit()
                                }.padding(6)
                            }
                        }
                        Text("虚线仅连接短缺口两端，不生成数据。时间轴缺秒为估计值，补录只使用设备返回的读数。请求耗时含设备处理时间。电池读数可能由系统缓存，读数次数不代表传感器刷新次数。")
                            .font(.caption).foregroundStyle(.secondary)
                        Text("采样质量").font(.headline)
                        Text(result.powerCadence.explanation)
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        if monitor.running {
                            ForEach(monitor.capabilities.profiles.keys.sorted(), id: \.self) { profile in
                                Text(profile).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 7) {
                            GridRow {
                                ForEach(["指标","有效 / 总数","有效读数","覆盖时长","覆盖率","最大缺口"], id: \.self) { Text($0) }
                            }.foregroundStyle(.secondary)
                            ForEach(CaptureMetric.allCases, id: \.self) { key in
                                if let q = result.quality[key] {
                                    GridRow {
                                        Text(key.rawValue)
                                        Text("\(q.valid) / \(q.total)")
                                        Text(q.unknown ? "未知" : String(q.updates))
                                        Text(number(q.covered) + " s")
                                        Text(q.percent == nil ? "—" : number(q.percent) + "%")
                                            .foregroundStyle(q.eligible ? Color.primary : .orange)
                                        Text(number(q.maxGap) + " s")
                                    }
                                    .help(q.reasons.keys.sorted().map { "\($0) × \(q.reasons[$0] ?? 0)" }.joined(separator: "  "))
                                }
                            }
                        }.monospacedDigit()
                        Text("覆盖按采样周期估算，单次最多计 1.5 秒。橙色表示覆盖不足 95% 或更新来源未知。")
                            .font(.caption).foregroundStyle(.secondary)
                        Divider()
                        Text("最慢帧 · 点击定位到对应采样点").font(.headline)
                        if result.slowest.isEmpty {
                            Text(monitor.history.last?.fps.detail ?? "没有可分析的逐帧数据").foregroundStyle(.secondary)
                        }
                        ForEach(Array(result.slowest.enumerated()), id: \.offset) { _, frame in
                            Button {
                                let interaction = monitor.chartInteraction
                                interaction.viewport.show(start: max(0, frame.sampleTime - 5), length: 10, duration: monitor.recordingDuration)
                                interaction.selection = frame.sampleTime...frame.sampleTime
                                dismiss()
                            } label: {
                                HStack {
                                    Text(elapsedTimeText(frame.sampleTime))
                                    Text("样本 \(frame.sample + 1) · 第 \(frame.index + 1) 帧").foregroundStyle(.secondary)
                                    Spacer()
                                    if frame.jank == true { Text(frame.big ? "BigJank" : "Jank").foregroundStyle(.red) }
                                    Text(number(frame.ms) + " ms").frame(width: 100, alignment: .trailing)
                                    Image(systemName: "scope")
                                }.contentShape(Rectangle()).monospacedDigit()
                            }.buttonStyle(.plain)
                        }
                    }.padding(.trailing, 10)
                }
            } else { ProgressView("计算中").frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .padding(22).frame(width: 740, height: 610)
        .task(id: "\(target)-\(strict)-\(refresh)-\(monitor.editRevision)") {
            result = nil
            let version = monitor.sampleRevision
            let snapshot = monitor.exportRecording
            let threshold = Double(target) * (strict ? 1.0 : 0.95)
            let work = Task.detached(priority: .userInitiated) {
                FrameStatistics(snapshot, range: range, target: threshold)
            }
            let stats = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
            if !Task.isCancelled { result = stats; revision = version }
        }
    }
}
