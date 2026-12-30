import Foundation
import CoreGraphics

@main @MainActor
struct Regression {
    struct Failed: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static func require(_ value: Bool, _ message: String) throws {
        if !value { throw Failed(message) }
    }

    static func main() async {
        do {
            let work = URL(fileURLWithPath: CommandLine.arguments[1])
            if CommandLine.arguments.count == 4, CommandLine.arguments[2] == "--shared-adb",
               let version = Int(CommandLine.arguments[3]) {
                try await sharedADB(work, version: version)
                return
            }
            let mock = ADB(executable: work.appendingPathComponent("adb"))
            let ios = IOSBridge(executable: work.appendingPathComponent("bridge"))
            if CommandLine.arguments.contains("--interrupt-store") {
                let center = DeviceCenter(adb: nil, ios: ios, catalog: nil)
                center.enableRecovery(at: work.appendingPathComponent("interrupted"))
                center.reconcile(.init(devices: [TestDevice(id:"phone", state:"device", model:"Phone", transport:"USB", platform:.iPhone)]))
                let live = center.connected[0]
                live.package = "com.example.my-game"
                center.start(live)
                for _ in 0..<80 where live.history.count < 2 { try await Task.sleep(for: .milliseconds(50)) }
                try require(live.history.count == 2 && center.canKeepRecords(), "checkpoint missing")
                _exit(73) // Skip all normal app cleanup.
            }
            try readings()
            try deliveryChecks()
            try await selectedApplication(mock, work)
            try await automaticApplication(mock)
            try await harmonyAutomaticForeground(work)
            try await iphoneOutput(ios)
            try await redmiGraphics(mock)
            try await verificationChecks()
            try await graphicsSessionChecks(mock)
            try measurementChecks()
            try await metricOptions(work)
            try hardwareChecks()
            try await frameAnalytics(work)
            try correctedPower()
            try reviewRegressions(mock)
            try await poolChecks(work)
            try await androidPortTests(work)
            try await sidebarDiscovery(work)
            try await sidebarDeviceGroups()
            try await wirelessSearchResults(work)
            try await androidWirelessSearch(work)
            try await historyLinks(work)
            try await wirelessShortcuts(work)
            try await iphoneRediscovery(work)
            try await recovery(ios, work)
            try androidWindows()
            try intervalStatistics()
            try updateCleanup(work)
            print("PASS: historical power correction, frame coverage, independent selection Low and update cleanup")
            try edits(work)
            try selectionLabels()
            try chartGaps()
            try hoverReadings()
            try chartEdgeEdits()
            try chartScalesAndViewport()
            try liveMetricIndex()
            try threeRounds()
            try await connections(mock, ios, work)
            try await wirelessControls(mock, ios, work)
            try recoverSharedLink(mock)
            try await recoverPrivateLink(mock, work)
            try await wirelessOwnership(mock, work)
            try await appleDisconnect(ios, work)
            try harmonyReadings()
            try bundledHDC(work)
            try await harmonyFrameLookup(work)
            try await harmonyConnections(mock, ios, work)
            try await harmonyWireless(work)
            try await harmonyIdleHealth(work)
            try await harmonyStalledWireless(work)
            try await harmonyShutdown(work)
            try await harmonyMove(work)
            try configurationLookup(work)
            try releases()
            try await rollback(work)
            try await workbooks(work)
            print("Swift regression checks passed.")
        } catch {
            print("FAILED: \(error)")
            exit(1)
        }
    }

    static func androidWindows() throws {
        var batch = AndroidFrameBatch()
        let step: Int64 = 8_300_000
        let start: Int64 = 1_000_000_000
        let stall: Int64 = 706_000_000
        let fresh = (0...61).map { start + stall + Int64($0) * step }
        batch.add([start], layer: "weibo")
        batch.add([start - step] + fresh, layer: "weibo")
        let gap = batch.take()
        try require(gap.intervals == Array(repeating: step, count: 61) &&
                    gap.fps.detail.contains("不连续") && abs((gap.fps.value ?? 0) - 1e9 / Double(step)) < 0.001,
                    "stale prefix cannot bridge a lost buffer")
        batch.reset()
        batch.add([start], layer: "weibo")
        batch.add([start] + fresh, layer: "weibo")
        let real = batch.take()
        try require(real.intervals == [stall] + gap.intervals && abs((real.fps.value ?? 0) - 51.14) < 0.1,
                    "real 706 ms stall must lower FPS")
        batch.add(fresh, layer: "weibo")
        let idle = batch.take()
        try require(idle.fps.value == 0 && idle.intervals.isEmpty, "duplicate window")
        try require(batch.take().fps.value == nil, "no new poll is not zero FPS")
        let times = (0...120).map { fresh.last! + Int64($0) * step }
        for end in stride(from: 24, through: 120, by: 24) {
            batch.add(Array(times[0...end].suffix(62)), layer: "weibo")
        }
        let high = batch.take()
        try require(high.intervals == Array(repeating: step, count: 120), "overlapping 62-frame buffers")
        batch.add([times.last!, times.last! + 4_000_000_000], layer: "weibo")
        let freeze = batch.take()
        try require(freeze.fps.value == 0.25, "confirmed freeze over three seconds")
        var timeline = RecordingTimeline()
        for (i, value) in [high, real, freeze].enumerated() {
            timeline.append(Sample(id: i, seconds: Double(i), fps: value.fps, fpsRevision: 0,
                                   cpu: Reading(detail: ""), frameIntervalsNS: value.intervals,
                                   continuousAndroidIntervals: true))
        }
        try require(timeline.visible.last?.lowFPS.value == timeline.selectionLow(timeline.visible[...]) &&
                    (timeline.visible.last?.lowFPS.value ?? 10) < 0.5, "both stalls in full and selected Low")
        let beforeGap = timeline.visible.last?.lowFPS.value
        let missing = Reading(detail: "offline")
        timeline.append(Sample(id: 3, seconds: 3, fps: missing, fpsRevision: 0, cpu: missing, wirelessGap: true))
        try require(timeline.visible.last?.lowFPS.value == nil, "cumulative Low bridged wireless gap")
        timeline.append(Sample(id: 4, seconds: 4, fps: missing, fpsRevision: 1, cpu: missing, frameIntervalsNS: []))
        try require(timeline.visible.last?.lowFPS.value == beforeGap, "wireless gap erased slow frames")
        batch.add([1,2], layer: "other")
        try require(batch.take().intervals.isEmpty, "layer change resets baseline")
    }

    static func intervalStatistics() throws {
        var frames = FrameWindow()
        _ = frames.add([0], layer: "game")
        let times = (1...240).map { Int64($0) * 4_166_667 }
        try require(frames.add(Array(times.suffix(128)), layer: "game").count == 127 && frames.lostOverlap,
                    "rolled window must not create a synthetic interval")
        try require(frames.add(times, layer: "game").isEmpty && !frames.lostOverlap, "overlap recovered")
        var timeline = RecordingTimeline()
        for i in 0..<12 {
            let none = Reading(detail: "")
            let batch = [Int64](repeating: i < 10 ? 100_000_000 : 8_333_333, count: i < 10 ? 10 : 120)
            timeline.append(Sample(id: i, seconds: Double(i), fps: none, fpsRevision: 0, cpu: none, frameIntervalsNS: batch))
        }
        let isolated = timeline.selectionLow(timeline.visible.suffix(2))
        try require(abs((isolated ?? 0) - 120) < 0.01 && timeline.visible.last?.lowFPS.value == 10 &&
                    timeline.selectionLow(timeline.visible.prefix(9)) == nil, "independent selection Low")
        timeline.apply(.delete(0...9))
        try require(timeline.visible.last?.lowFPS.value == isolated, "same Low after cutting slow prefix")
    }

    static func metricOptions(_ work: URL) async throws {
        let dir = work.appendingPathComponent("optional-metrics")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let binary = dir.appendingPathComponent("adb")
        try FileManager.default.copyItem(at: work.appendingPathComponent("adb"), to: binary)
        let adb = ADB(executable: binary)
        let device = TestDevice(id: "serial2", state: "device", model: "test")
        let monitor = Monitor(device: device, adb: adb, ios: nil)
        let sampler = Sampler(adb: adb, device: device.id, package: "org.test.app")
        func log() throws -> String { try String(contentsOf: dir.appendingPathComponent("calls"), encoding: .utf8) }
        let initial = await sampler.readings(layer: nil, revision: 0, metrics: monitor.optionalMetrics)
        let before = try log()
        try require(monitor.optionalMetrics.isEmpty && !before.contains("/proc/stat") &&
                    initial.cpu.value == nil && initial.power.temperatureC == nil && initial.power.value == 2,
                    "default readings must exclude CPU and temperature")
        monitor.optionalMetrics = [.cpu, .temperature]
        let extra = await sampler.readings(layer: nil, revision: 0, metrics: monitor.optionalMetrics)
        let after = try log()
        try require(after.contains("/proc/stat") && extra.power.temperatureC == 32.8, "enable device metrics")
        let expanded = await sampler.readings(layer: nil, revision: 0, metrics: [.hardware])
        try require(expanded.frames.hardware?.gpuUsage == 36 && expanded.frames.hardware?.rssMiB == 512 &&
                    expanded.frames.hardware?.coreMHz[2] == 1800 && expanded.power.value == 2,
                    "direct Android probe must run only with the hardware option")
        let pending = try log()
        monitor.optionalMetrics = []
        let off = await sampler.readings(layer: nil, revision: 0, metrics: monitor.optionalMetrics)
        let last = try log()
        try require(!last.dropFirst(pending.count).contains("/proc/stat") && off.power.temperatureC == nil &&
                    off.frames.hardware == nil,
                    "disabled sources still polled")
        var timeline = RecordingTimeline()
        let v = Reading(value: 60, detail: "")
        timeline.append(Sample(id: 0,seconds: 0,fps: v,fpsRevision: 0,cpu: .disabled,
                               frameIntervalsNS: Array(repeating: 10_000_000, count: 999) + [150_000_000]))
        try require(timeline.visible[0].extraValues == nil, "optional chart data computed by default")
        timeline.configure([.lowTail,.p95,.jank,.bigJank,.stutter])
        let row = timeline.visible[0]
        try require(row[.p95].value == 10 && row[.jank].value == 1 && row[.bigJank].value == 1 &&
                    (row[.stutter].value ?? 0) > 1 && abs((row[.lowTail].value ?? 0) - 1000.0/150) < 0.001,
                    "derived metric reconstruction")
        timeline.configure([])
        try require(timeline.visible[0].extraValues == nil && timeline.visible[0].lowFPS.value != nil,
                    "restore defaults keeps baseline")
        var disabled = timeline.originals[0]
        disabled.cpuRequested = false
        disabled.temperatureRequested = false
        var enabled = Sample(id: 1, seconds: 1, fps: v, fpsRevision: 0, cpu: v)
        enabled.cpuRequested = true
        enabled.temperatureRequested = false
        let snapshot = SampleRecording(platform: "Android", device: "", deviceModel: "", osVersion: "",
            application: "", appVersion: "", bundleID: "", startedAt: Date(), samples: [disabled, enabled])
        let q = FrameStatistics(snapshot).quality
        try require(q[.cpu]?.total == 1 && q[.cpu]?.valid == 1 && q[.temperature] == nil,
                    "disabled time must not count as a failed observation")
        let pipe = Pipe()
        let control = IOSSampleControl()
        control.setCPU(true)
        control.attach(input: pipe.fileHandleForWriting)
        control.setCPU(false)
        control.requestReset(42)
        control.detach()
        try pipe.fileHandleForWriting.close()
        let commands = try pipe.fileHandleForReading.readToEnd() ?? Data()
        try require(String(decoding: commands, as: UTF8.self) == "cpu on\ncpu off\nreset 42\n", "CPU control must preserve reset protocol")
        print("PASS three default metrics, selective CPU and temperature, optional frame analysis")
    }

    static func readings() throws {
        var window = FrameWindow()
        let first = (1...120).map { Int64($0) * 16_666_667 } + [2_300_000_040]
        try require(window.add(first, layer: "A").isEmpty, "pre-session frames")
        let original = window.segment
        var now = first.last!
        var tracked = SlowFrames()
        for i in 1...100 {
            let durations = window.add([now, now + 16_666_667], layer: "A")
            now += 16_666_667
            try require(durations == [16_666_667], "wrong interval batch")
            for duration in durations { tracked.add(duration) }
            if i == 99 { try require(tracked.lowFPS == nil, "too few intervals") }
        }
        try require(abs((tracked.lowFPS ?? 0) - 60) < 0.001, "steady 60 Hz")
        try require(window.add([now, now + 4_000_000_000], layer: "A").isEmpty, "long pause")
        try require(window.add(first, layer: "B").isEmpty && window.segment != original, "new layer baseline")
        let second = window.segment
        window.reset()
        try require(window.add(first, layer: "B").isEmpty && window.segment != second, "reset baseline")
        var slow = SlowFrames()
        var values: [Int64] = []
        for i in 1...5_001 {
            let ns = Int64((i * 107) % 991) * 10_000 + 8_000_000
            values.append(ns)
            slow.add(ns)
            if i >= 100 && (i % 100 == 0 || i % 100 == 1) {
                let k = (i + 99) / 100
                let reference = Double(k) * 1e9 / Double(values.sorted(by: >).prefix(k).reduce(0, +))
                try require(slow.lowFPS == reference, "incremental 1% Low at \(i)")
            }
        }
        var units = BatteryUnits()
        func watts(_ raw: Int, _ status: Int = 3) -> Double {
            Sampler.batteryReading("voltage: 4000\nstatus: \(status)\nXPIN_CURRENT=\(raw)", units: &units).value ?? -1
        }
        try require(abs(watts(-10000) - watts(-10001)) < 0.00001 && watts(-10000) == 0.04, "µA boundary")
        try require(watts(-500000) == 2 && watts(-500000, 2) == -1, "charge state")
        var oppo = BatteryUnits()
        let dump = "voltage: 3\nXPIN_VOLTAGE=3875\nBattery current : 347\n"
        let idle = Sampler.batteryReading(dump + "status: 3\nXPIN_CURRENT=238", units: &oppo)
        try require(abs((idle.value ?? 0) - 0.92225) < 1e-8 && idle.currentScale?.microamps == false,
                    "vendor sysfs incorrectly scaled")
        let plugged = Sampler.batteryReading("voltage: 4\nXPIN_VOLTAGE=4100\nstatus: 2\nXPIN_CURRENT=-2000", units: &oppo)
        try require(plugged.value == nil && plugged.batteryFlowWatts == 8.2, "OPPO charging flow")
        let standard = Sampler.batteryReading(dump + "status: 3\nXPIN_CURRENT=238000", units: &oppo)
        try require(abs((standard.value ?? 0) - 0.92225) < 1e-8, "OPPO standard microamp fallback")
        var other = BatteryUnits()
        let tiny = Sampler.batteryReading("status: 3\nvoltage: 3\nXPIN_VOLTAGE=3875\nXPIN_CURRENT=238", units: &other)
        try require(abs((tiny.value ?? 0) - 0.00092225) < 1e-12, "unrelated device incorrectly treated as mA")
        let zero = Sampler.batteryReading("voltage: 3\nXPIN_VOLTAGE=3875\nstatus: 3\nXPIN_CURRENT=0", units: &oppo)
        try require(zero.value == nil, "OPPO missing current filled")
        try require(BatteryUnits.volts(3.875) == 3.875 && BatteryUnits.volts(3875) == 3.875 &&
                    BatteryUnits.volts(3875000) == 3.875 && BatteryUnits.volts(3) == nil, "voltage scales")
        var inferred = BatteryUnits()
        var evidence = RecordingTimeline()
        for t in 0...16 {
            let input = "status: 3\nXPIN_VOLTAGE=4000\nXPIN_CURRENT=900\ncharge counter: \(4_000_000 - t * 250)"
            let power = Sampler.batteryReading(input, units: &inferred, timestamp: Double(t))
            if t < 15 { try require(power.value == nil, "unconfirmed mV/mA readings") }
            let empty = Reading(detail: "")
            evidence.append(Sample(id: t, seconds: Double(t), fps: empty, fpsRevision: 0, cpu: empty, power: power))
        }
        try require(evidence.originals.count == 17 && evidence.originals.allSatisfy { $0.power.value == 3.6 },
                    "charge-counter evidence must resolve only actual samples")
        var mixed = BatteryUnits()
        let cross = Sampler.batteryReading("voltage: 4000000\nstatus: 3\nXPIN_CURRENT=450\nBattery current : 450000", units: &mixed)
        try require(cross.value == 1.8, "cross-source current units")
        let invalid = Sampler.batteryReading("voltage: 0\nXPIN_VOLTAGE=99999999\nstatus: 3\nXPIN_CURRENT=450", units: &mixed)
        try require(invalid.value == nil, "invalid voltages must stay missing")
        try require(units.convert(-2100, from: .service) == -2.1, "vendor mA")
        try require(units.convert(-10001, from: .service) == -10.001, "stable per-source unit")
        try require(units.convert(-500000, from: .service) == -0.5 &&
                    units.convert(-2100, from: .service) == -0.0021, "idle first reading pinned the wrong unit")
        try require(units.convert(-10000, from: .dump) == nil, "ambiguous first reading")
        let low = Reading(value: 48, detail: "")
        let missing = Reading(detail: "")
        let firstSample = Sample(id: 0, seconds: 0, fps: low, fpsRevision: 0, cpu: missing, lowFPS: low)
        let newSegment = Sample(id: 1, seconds: 1, fps: missing, fpsRevision: 1, cpu: missing)
        try require(RecordingSummary(samples: [firstSample, newSegment]).lowFPS == nil, "no cross-segment carry")
        print("PASS: baselines, incremental statistics, power units, segment boundaries")
    }

    static func updateCleanup(_ work: URL) throws {
        let fm = FileManager.default
        let root = work.appendingPathComponent("cleanup")
        func cache(_ pid: Int32) throws -> URL {
            let dir = root.appendingPathComponent(UUID().uuidString)
            try fm.createDirectory(at: dir.appendingPathComponent("staging"), withIntermediateDirectories: true)
            try Data().write(to: dir.appendingPathComponent("update.zip"))
            try String(pid).write(to: dir.appendingPathComponent("owner.pid"), atomically: true, encoding: .utf8)
            return dir
        }
        let active = try cache(getpid()), expired = try cache(Int32.max), backup = try cache(Int32.max)
        try Data().write(to: backup.appendingPathComponent("backup"))
        UpdateInstaller.pruneDownloads(in: root)
        try require(fm.fileExists(atPath: active.path) && fm.fileExists(atPath: backup.path) &&
                    !fm.fileExists(atPath: expired.path), "cleanup ownership")
    }

    static func correctedPower() throws {
        for harmony in [true, false] {
            var units = BatteryUnits()
            var data = RecordingTimeline()
            let none = Reading(detail: "")
            for (id, raw) in [-1000, -1000000, -1000].enumerated() {
                let watts = harmony
                    ? HarmonySampler.power("chargingStatus: 0\npluggedType: 0\nvoltage: 4000\nnowCurrent: \(raw)", units: &units)
                    : Sampler.batteryReading("status: 3\nvoltage: 4000\nXPIN_CURRENT_NOW=\(raw)", units: &units)
                data.append(Sample(id: id, seconds: Double(id), fps: none, fpsRevision: 0, cpu: none, power: watts))
                if id == 0 { data.apply(.delete(0...0)) }
            }
            data.apply(.undo)
            try require(data.visible.compactMap { $0.power.value } == [0.004, 4, 0.004], "revised units in undo")
            data.setDualCell(true)
            try require(abs((data.metrics.all.power.average ?? 0) - 2.672) < 1e-9, "corrected dual cell")
            data.setDualCell(false)
            try require(data.visible.first?.power.value == 0.004, "unit correction lost after toggle")
        }
    }

    static func reviewRegressions(_ adb: ADB) throws {
        try require(UpdateService.isNewer("0.0.5", than: "0.0.5-dev") &&
                    !UpdateService.isNewer("0.0.5-dev", than: "0.0.5") &&
                    !UpdateService.isNewer("0.0.4", than: "0.0.5-dev"), "dev channel ordering")
        let usb = TestDevice(id: "A", state: "device", transport: "USB", hardwareSerial: "A", transportID: 1)
        var wifi = TestDevice(id: "192.0.2.4:5555", state: "device", transport: "Wi-Fi",
                              hardwareSerial: "A", transportID: 2)
        let other = TestDevice(id: "B", state: "device", transport: "USB", hardwareSerial: "B", transportID: 3)
        let center = DeviceCenter(adb: adb, ios: nil, catalog: nil)
        let discovery = DeviceCenter(adb: adb, ios: nil, catalog: nil)
        discovery.reconcile(.init(), admitNew: false)
        try require(discovery.deviceMessage.isEmpty, "empty discovery generated a connection warning")
        let issue = "Android · ADB 服务未就绪，请检查设备连接诊断。"
        let phone = TestDevice(id: "phone", state: "device", transport: "USB", platform: .iPhone)
        discovery.reconcile(.init(issues: [issue], androidComplete: false), admitNew: false)
        try require(discovery.deviceMessage == issue, "empty discovery hid ADB failure")
        discovery.reconcile(.init(devices: [phone], issues: [issue], androidComplete: false), admitNew: false)
        try require(discovery.deviceMessage == issue && discovery.pendingDevices == [phone], "pending phone hid ADB failure")
        discovery.reconcile(.init(devices: [phone]), only: .iPhone, onlyAddress: phone.id)
        try require(discovery.deviceMessage == issue, "unrelated connection cleared ADB failure")
        discovery.reconcile(.init(devices: [usb,wifi,other]))
        try require(discovery.deviceMessage.isEmpty, "successful scan retained stale ADB failure")
        discovery.stopAll()
        center.reconcile(.init(devices: [usb,wifi,other]))
        let m = center.connected[0]
        m.package = "org.example.app"
        center.start(m)
        defer { center.stopAll() }
        wifi.hardwareSerial = nil
        center.reconcile(.init(devices: [usb,wifi,other]))
        let same = center.connected[1]
        try require(same.device.hardwareSerial == "A" && center.otherRecording(on: same) === m,
                    "transient Android identity lost")
        wifi.transportID = 4
        center.reconcile(.init(devices: [usb,wifi,other]))
        let unknown = center.connected.first { $0.device.isWireless }!
        unknown.package = "org.example.app"
        center.select(unknown)
        center.start(unknown)
        try require(unknown.device.hardwareSerial == nil && center.selected !== unknown &&
                    center.monitoring.count == 1 && center.connectionLock(for: other) == nil,
                    "unknown transport bypassed capture lock or blocked verified phone")
        wifi.hardwareSerial = "B"
        center.reconcile(.init(devices: [usb,wifi,other]))
        try require(center.otherRecording(on: unknown) == nil, "verified different phone still locked")

        let empty = Reading(detail: "")
        for harmony in [false,true] {
            var units = BatteryUnits()
            var timeline = RecordingTimeline()
            for (i,raw) in [-1000,-80000,-150000].enumerated() {
                let power = harmony
                    ? HarmonySampler.power("chargingStatus: 0\npluggedType: 0\nvoltage: 4000\nnowCurrent: \(raw)", units: &units)
                    : Sampler.batteryReading("status: 3\nvoltage: 4000\nXPIN_CURRENT_NOW=\(raw)", units: &units)
                timeline.append(Sample(id:i, seconds:Double(i), fps:empty, fpsRevision:i, cpu:empty, power:power,
                                       frameIntervalsNS: i == 2 ? [] : Array(repeating:i == 0 ? 50_000_000 : 10_000_000,count:100)))
                if i == 1 { timeline.apply(.delete(1...1)) }
            }
            timeline.apply(.undo)
            let summary = RecordingSummary(samples: timeline.visible)
            try require(timeline.visible.compactMap { $0.power.value } == [0.004,0.32,0.6] &&
                        abs((summary.averagePower ?? 0) - 0.308) < 0.00001, "clipped current not restored")
            try require(summary.lowFPS == 20 && timeline.selectionLow(timeline.visible[...]) == 20 &&
                        timeline.selectionLow(timeline.visible.suffix(2)) == 100, "mixed segment low")
        }
        print("PASS: Android capture locks, raw power recovery, cross-segment Low, development channel")
    }

    actor ProbeMeter {
        var count = 0, live = 0, peak = 0
        func probe() async -> Bool {
            count += 1
            live += 1
            peak = max(peak, live)
            try? await Task.sleep(for: .milliseconds(2))
            live -= 1
            return false
        }
    }

    static func poolChecks(_ work: URL) async throws {
        try require(try SharedADBCheck.version(Array("OKAY00040029".utf8)) == 41, "server protocol")
        try require((try? SharedADBCheck.version(Array("FAIL00040029".utf8))) == nil, "invalid ADB response")
        try SharedADBCheck.check(server: 41, client: 41)
        do {
            try SharedADBCheck.check(server: 40, client: 41)
            throw Failed("incompatible shared server accepted")
        } catch is CommandError {}
        var retry = RetrySchedule()
        for delay in [30.0, 60, 300, 300] {
            let now = retry.next
            retry.update(now: now, reachable: false)
            try require(retry.next == now + delay, "retry delay")
        }
        let suite = "XPinPerfTest.test." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let peers = (1...220).compactMap { i in
            WirelessPeer(TestDevice(id: "192.168.1.\(i):5555", state: "device", model: "Lab \(i)",
                                    transport: "Wi-Fi", hardwareSerial: "test-\(i)"))
        }
        prefs.set(try JSONEncoder().encode(peers), forKey: "wirelessPeers.v1")
        let tool = work.appendingPathComponent("pool-adb")
        let services = peers.map { "adb-\($0.serial)-mdns _adb-tls-connect._tcp \($0.address)" }.joined(separator: "\n")
        try "#!/bin/bash\n[[ \"$*\" == 'mdns services' ]] || exit 1\ncat <<'END'\n\(services)\nEND\n"
            .write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let center = DeviceCenter(adb: ADB(executable: tool), ios: nil, catalog: nil)
        center.loadHistory(prefs)
        let meter = ProbeMeter()
        center.linkProbe = { _ in await meter.probe() }
        try require(center.offlinePeers.count == 220 && peers.filter { $0.matches("lab 219") }.count == 1, "pool search")
        await center.checkHistory(now: 0)
        await center.checkHistory(now: 29)
        try require(await meter.count == 5, "recent probes or backoff")
        await center.checkHistory(now: 30)
        try require(await meter.count == 10, "missing retry")
        center.visibleHistory = Set(peers.map(\.id))
        await center.checkHistory(now: 31)
        try require(await meter.count == 225, "visible probes")
        try require(await meter.peak <= 4, "probe concurrency")
        print("PASS: 220 device history, search, bounded probes and backoff")
    }

    static func selectedApplication(_ adb: ADB, _ work: URL) async throws {
        let phone = TestDevice(id:"lookup-one",state:"device",transport:"USB")
        let m = Monitor(device:phone, adb:adb, ios:nil, catalog:adb.executable)
        let lookup = Task { await m.refreshForegroundApp(select: true) }
        for _ in 0..<20 where !m.choosingForeground { try await Task.sleep(for:.milliseconds(10)) }
        try require(m.applicationProgress?.contains("前台") == true, "missing foreground progress")
        let found = await lookup.value
        try require(found && m.package == "org.new.app" && m.canStart && m.applicationProgress?.contains("图标") == true,
                    "package hidden or blocked until icon arrived")
        for _ in 0..<100 where m.applicationProgress != nil { try await Task.sleep(for:.milliseconds(20)) }
        try require(m.activeApp?.name == "游戏" && m.activeApp?.icon == Data("icon".utf8) &&
                    m.foregroundApp?.id == m.activeApp?.id && m.packages.isEmpty && m.applicationProgress == nil,
                    "target icon fetch or full catalog separation")
        m.package = "org.other.app"
        try require(m.applicationProgress != nil && m.activeApp == nil, "new package showed old icon")
        m.package = "org.new.app"
        try require(m.applicationProgress == nil && m.activeApp?.name == "游戏", "cached target flickered")
        m.package = "org.other.app"
        m.start()
        for _ in 0..<100 where m.applicationProgress != nil { try await Task.sleep(for:.milliseconds(20)) }
        try require(m.running && m.recordedBundleID == "org.other.app" && m.recordedApp == "其他" &&
                    m.activeApp?.icon == Data("new".utf8), "starting before icon detached pending metadata")
        m.stop()
        let log = try String(contentsOf:work.appendingPathComponent("calls"), encoding:.utf8)
        let calls = log.split(separator:"\n").filter { $0.contains("lookup-one") }
        try require(!calls.contains { $0.contains("pm list packages") } &&
                    log.components(separatedBy:"XPinAppCatalog").count == 3, "target lookup loaded catalog or repeated")
        print("PASS: immediate foreground feedback, single-app icon, cached reselect, rapid change and early start")
    }

    static func automaticApplication(_ adb: ADB) async throws {
        let device = TestDevice(id: "serial77", state: "device", transport: "USB", hardwareSerial: "serial77", transportID: 77)
        let monitor = Monitor(device: device, adb: adb, ios: nil, catalog: nil)
        guard let probe = monitor.graphicsProbe else { throw Failed("no foreground probe for a generic Android") }
        let first = try await probe.observe(previous: nil)
        monitor.observePanel(first, for: probe.target)
        try require(monitor.followsForeground && monitor.package == "org.test.app" && monitor.canStart &&
                    monitor.foregroundApp?.id == monitor.package && first?.snapshot == nil && !monitor.hasRecording,
                    "app without enhancement or SurfaceView was not selected")
        typealias Observation = AndroidGraphicsProbe.Observation
        let raw = "serial=serial77\nfocus=mCurrentFocus=Window{abc u10 org.test.app/.Main}\n"
        try require(Observation.foreground(in: raw, serial: "serial77") == "org.test.app" &&
                    Observation.foreground(in: raw, serial: "other") == nil &&
                    Observation.foreground(in: raw + "focus=unknown", serial: "serial77") == nil &&
                    Observation.foreground(in: raw + "serial=serial77", serial: "serial77") == nil,
                    "untrusted or ambiguous focus response")
        let next = Observation(foreground: "org.second.app", snapshot: nil)
        let current = monitor.graphicsProbe!.target
        monitor.observePanel(next, for: current)
        monitor.observePanel(first, for: current)
        try require(monitor.package == "org.second.app" && monitor.followsForeground, "late focus displaced newer app")
        let pinned = monitor.graphicsProbe!.target
        monitor.package = "org.second.app"
        monitor.observePanel(first, for: pinned)
        try require(!monitor.followsForeground && monitor.package == "org.second.app" && monitor.graphicsProbe == nil,
                    "manual pin ignored or unsupported Android kept polling a hidden surface")
        let delayed = Task { await monitor.refreshForegroundApp(select: true) }
        for _ in 0..<20 where !monitor.choosingForeground { try await Task.sleep(for: .milliseconds(10)) }
        monitor.package = "org.second.app"
        let changed = await delayed.value
        try require(!changed && !monitor.followsForeground && monitor.package == "org.second.app",
                    "in-flight lookup undid an explicit pin of the same application")
        _ = await monitor.refreshForegroundApp()
        try require(monitor.package == "org.second.app" && monitor.foregroundApp?.id == "org.new.app",
                    "opening picker undid manual target")
        _ = await monitor.refreshForegroundApp(select: true)
        try require(monitor.followsForeground && monitor.package == "org.new.app", "foreground button did not resume following")
        monitor.observePanel(first, for: monitor.graphicsProbe!.target)
        let old = monitor.graphicsProbe!.target
        monitor.start()
        defer { monitor.stop() }
        monitor.observePanel(next, for: old)
        try require(monitor.running && !monitor.followsForeground && monitor.package == "org.test.app", "capture followed focus")
        for _ in 0..<80 where !monitor.hasRecording { try await Task.sleep(for: .milliseconds(50)) }
        monitor.stop()
        monitor.observePanel(next, for: old)
        _ = await monitor.refreshForegroundApp()
        try require(monitor.hasRecording && !monitor.followsForeground && monitor.package == "org.test.app",
                    "passive focus replaced a stopped recording")
        monitor.resetRecording()
        try require(monitor.followsForeground, "cleared recording did not release target")
        monitor.disconnect()
        monitor.observePanel(next, for: old)
        try require(!monitor.followsForeground && monitor.package == "org.test.app", "disconnect accepted stale focus")
        for platform in [DevicePlatform.iPhone, .harmonyOS] {
            var phone = device
            phone.platform = platform
            let other = Monitor(device: phone, adb: adb, ios: nil, catalog: nil)
            other.observePanel(first, for: probe.target)
            try require(!other.followsForeground && other.package.isEmpty && other.graphicsProbe == nil, "other platform followed Android focus")
        }
        let usb = Monitor(device: TestDevice(id: "basic", state: "device", transport: "USB"), adb: adb, ios: nil, catalog: nil)
        guard let basic = usb.graphicsProbe else { throw Failed("missing basic focus probe") }
        usb.observePanel(try await basic.observe(previous: nil), for: basic.target)
        try require(usb.package == "org.new.app" && usb.graphicsReading == nil, "USB focus required graphics metadata")
        usb.package = "org.manual.app"
        try require(usb.graphicsProbe == nil, "kept looking up focus for a pinned target with no graphics metadata")
        print("PASS Android automatic foreground, manual pin, stale responses, capture and platform isolation")
    }

    static func iphoneOutput(_ ios: IOSBridge) async throws {
        let size = GameResolution.Pixels(width: 2122, height: 976)!
        let json = #"{"pid":52,"gameOutputWidth":2122,"gameOutputHeight":976}"#
        let decoder = JSONDecoder()
        func reading(_ data: String) throws -> GameResolution.Pixels? {
            try decoder.decode(IOSBridge.Event.self, from: Data(data.utf8)).gameOutput
        }
        try require(try reading(json) == size, "valid iPhone output dropped")
        for item in ["{}", #"{"gameOutputWidth":2122,"gameOutputHeight":976}"#, #"{"pid":52,"gameOutputHeight":976}"#,
                     json.replacingOccurrences(of: "2122", with: "0"), json.replacingOccurrences(of: "976", with: "65535"),
                     json.dropLast() + #","traceLosses":1}"#, json.dropLast() + #","recovering":true}"#] {
            try require(try reading(String(item)) == nil, "invalid or incomplete iPhone size")
        }
        let key = "iosMeasureGameOutput"
        let old = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(old, forKey: key) }
        for enabled in [false, true] {
            UserDefaults.standard.set(enabled, forKey: key)
            let phone = TestDevice(id: "iphone-output", state: "device", transport: "USB", platform: .iPhone)
            let monitor = Monitor(device: phone, adb: nil, ios: ios, catalog: nil)
            monitor.package = "com.example.output"
            monitor.start()
            defer { monitor.stop() }
            for _ in 0..<80 where monitor.history.isEmpty { try await Task.sleep(for: .milliseconds(25)) }
            guard let sample = monitor.history.last else { throw Failed("missing iOS sample") }
            try require(sample.gameOutput == nil && sample.fps.value == 120,
                        "iPhone recorded hidden output data or lost FPS")
            var legacy = sample
            legacy.gameOutput = size
            let saved = try decoder.decode(Sample.self, from: JSONEncoder().encode(legacy))
            try require(saved.gameOutput == size, "existing recording lost its measured dimensions")
            monitor.resetRecording()
            for _ in 0..<80 where monitor.history.isEmpty { try await Task.sleep(for: .milliseconds(25)) }
            try require(monitor.history.last?.applicationPID == 53 && monitor.history.last?.gameOutput == nil,
                        "stale size after resetting iPhone capture")
        }
        print("PASS iPhone FPS without an output trace, reset and compatibility with saved dimensions")
    }

    static func harmonyHistory(_ work: URL, tool: URL) async throws {
        for mode in ["usb", "shared", "port", "auth", "changed", "occupied", "wireless", "busy"] {
            let dir = work.appendingPathComponent("history-harmony-" + mode)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("hdc")
            try FileManager.default.copyItem(at: tool, to: url)
            func mark(_ name: String) throws { try Data().write(to: dir.appendingPathComponent(name)) }
            let center = DeviceCenter(adb: nil, ios: nil, hdc: HDC(executable: url), catalog: nil)
            let id = String(repeating: "a", count: 64)
            let old = ["wireless", "occupied"].contains(mode) ? "192.0.2.4:5555" : "192.0.2.99:5555"
            let original = TestDevice(id: old, state: "device", model: "Test", transport: "Wi-Fi",
                                      platform: .harmonyOS, hardwareSerial: id)
            center.reconcile(.init(devices: [original]))
            if ["shared", "wireless", "occupied"].contains(mode) { try mark("no-usb") }
            if mode == "port" { try mark("needs-port") }
            if mode == "auth" { try mark("auth-failed") }
            if mode == "changed" { try mark("usb-changed") }
            if mode == "occupied" { try mark("wifi"); try mark("replacement") }
            await center.refreshDevices()
            await center.connectFixtures()
            if mode == "shared" { try mark("wifi") }
            guard let peer = center.remembered.first(where: { $0.serial == id }) else { throw Failed("lost history") }
            if mode == "busy", let usb = center.connected.first {
                usb.package = "com.example.game.hw"
                center.start(usb)
                try require(usb.running, "missing active capture")
            }
            await center.reconnect(peer)
            let success = ["usb", "shared", "wireless"].contains(mode)
            try require(center.wirelessSuccess == success, "Harmony \(mode): \(center.wirelessMessage)")
            if success {
                try require(center.selected?.device.id == "192.0.2.4:5555" &&
                            center.selected?.device.hdcOwned == (mode != "shared") &&
                            center.remembered.first?.address == "192.0.2.4:5555" &&
                            center.remembered.count == 1, "incorrect Harmony history \(mode)")
            }
            if mode == "usb" { try require(center.connected.count == 2, "USB disappeared") }
            if mode == "port" { try require(center.wirelessMessage.contains("无线调试"), "no port help") }
            if mode == "auth" { try require(center.wirelessMessage.contains("授权"), "no auth help") }
            if mode == "busy" { try require(center.running, "capture interrupted") }
            await center.beginShutdown().value
            let calls = try String(contentsOf: dir.appendingPathComponent("hdc-calls"), encoding: .utf8)
            try require(!calls.contains("tmode") && !calls.contains("kill") && !calls.contains("192.0.2.99"),
                        "disruptive command or stale IP: \(mode)")
            if ["shared", "occupied", "changed", "busy"].contains(mode) {
                try require(!calls.contains("tconn"), "modified shared or busy transport: \(mode)")
            }
        }
        print("PASS: Harmony history IP recovery, shared links, USB identity, auth, closed port and capture locks")
    }

    static func androidPortTests(_ work: URL) async throws {
        for mode in ["open", "closed", "history", "shared", "pending-open", "pending-closed"] {
            let dir = work.appendingPathComponent("android-ports-" + mode)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let tool = dir.appendingPathComponent("adb")
            try FileManager.default.copyItem(at: work.appendingPathComponent("adb"), to: tool)
            let center = DeviceCenter(adb: ADB(executable: tool), ios: nil, catalog: nil)
            func mark(_ name: String) throws { try Data().write(to: dir.appendingPathComponent(name)) }
            func calls() throws -> String { try String(contentsOf: dir.appendingPathComponent("calls"), encoding: .utf8) }
            try mark("usb")
            if mode.hasSuffix("closed") { try mark("port-closed") }
            if mode.hasSuffix("closed") || mode.hasSuffix("open") { try mark("default-port") }
            if mode == "shared" { try mark("shared-target") }
            if mode == "history" {
                center.reconcile(.init(devices: [TestDevice(id:"192.168.2.99:44444", state:"device",
                    transport:"Wi-Fi", hardwareSerial:"serial9")]))
            }
            center.linkProbe = { _ in false }
            await center.refreshDevices()
            if mode.hasPrefix("pending-") {
                guard let row = center.pendingDevices.first(where: { !$0.isWireless }) else { throw Failed("USB row missing") }
                let prompt = await center.switchPendingToWireless(row)
                try require(try !calls().contains("tcpip"), "USB conversion restarted without consent")
                if mode == "pending-closed" {
                    guard let prompt else { throw Failed("missing restart confirmation") }
                    try require(center.devices.isEmpty && center.pendingDevices.contains(row), "silent USB fallback")
                    var wrong = prompt
                    wrong.hardwareSerial = "changed"
                    _ = await center.switchPendingToWireless(row, confirmed: wrong)
                    try require(try !calls().contains("tcpip"), "stale confirmation accepted")
                    _ = await center.switchPendingToWireless(row, confirmed: prompt)
                }
                try require(center.devices.count == 1 && center.devices.first?.isWireless == true &&
                            !center.pendingDevices.contains(row), "USB monitor leaked after Wi-Fi conversion")
            } else {
                await center.connectFixtures()
            }
            if mode == "history" {
                try require(!center.offlinePeers.contains { $0.serial == "serial9" }, "USB duplicated in history")
                await center.reconnect(center.remembered.first { $0.serial == "serial9" }!)
                try require(try !calls().contains("connect 192.168.2.99"), "used stale address")
            } else if !mode.hasPrefix("pending-") {
                guard let usb = center.devices.first(where: { !$0.isWireless }) else { throw Failed("USB missing") }
                let confirm = await center.enableWireless(from: usb)
                try require(confirm == (mode == "closed"), "wrong restart prompt \(mode)")
                try require(try !calls().contains("tcpip"), "unconfirmed port change")
                if confirm { await center.enableWireless(from: usb, allowPortRestart: true) }
            }
            try require(center.wirelessSuccess && center.selected?.device.hardwareSerial == "serial9"
                && center.selected?.device.isWireless == true, "Wi-Fi \(mode): \(center.wirelessMessage)")
            await center.beginShutdown().value
            let log = try calls()
            try require(log.split(separator: "\n").filter { $0.contains("tcpip") }.count == (mode.hasSuffix("closed") ? 1 : 0),
                        "unnecessary restart")
            if mode == "shared" { try require(!log.contains("private-start"), "shared link replaced") }
        }
        print("PASS: Android USB IP recovery, shared transport, open port, explicit restart only")
    }

    static func sidebarDiscovery(_ work: URL) async throws {
        let dir = work.appendingPathComponent("sidebar")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tool = dir.appendingPathComponent("adb")
        let script = """
        #!/bin/bash
        cd "$(dirname "$0")" || exit 1
        if [[ "$1" == devices ]]; then
            echo '192.168.2.3:5555 device product:myron model:25102RKBEC transport_id:12'
        elif [[ "$1 $2 $3" == "-t 12 shell" ]]; then
            if [[ ! -e ready ]]; then echo 'error: closed' >&2; exit 1; fi
            echo "XPIN_SERIAL=redmi"
        else
            echo "$*" >> unexpected
            exit 1
        fi
        """
        try script.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let suite = "XPinPerfTest.test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let phone = TestDevice(id: "192.168.2.3:5555", state: "device", model: "REDMI K90 Pro Max",
                               transport: "Wi-Fi", hardwareSerial: "redmi", modelCode: "25102RKBEC")
        let peer = WirelessPeer(phone)!
        defaults.set(try JSONEncoder().encode([peer]), forKey: "wirelessPeers.v1")
        let center = DeviceCenter(adb: ADB(executable: tool), ios: nil, catalog: nil)
        center.loadHistory(defaults)
        await center.refreshDevices()
        guard let closed = center.pendingDevices.first else { throw Failed("lost listing") }
        try require(closed.hardwareSerial == nil && closed.name == "25102RKBEC" &&
                    center.sidebarPending.isEmpty && center.sidebarPeers == [peer] &&
                    center.wirelessStatus(for: peer, pending: nil) == .notFound &&
                    center.availabilityFor(peer) == .unverified && center.devices.isEmpty,
                    "an unreadable Wi-Fi shell duplicated the saved REDMI or inherited its identity")
        await center.connectPending(closed)
        try require(center.devices.isEmpty && center.remembered == [peer], "unverified listing accepted")
        let forgotten = DeviceCenter(adb: nil, ios: nil, hdc: nil, catalog: nil)
        forgotten.loadHistory(defaults)
        forgotten.reconcile(.init(devices: [closed]), admitNew: false)
        forgotten.forget(peer)
        try require(forgotten.sidebarPending.isEmpty && forgotten.sidebarPeers.isEmpty, "forgotten listing reappeared")
        forgotten.reconcile(.init(devices: [closed]), admitNew: false)
        try require(forgotten.sidebarPending == [closed], "new explicit search did not restore a listing")
        await forgotten.beginShutdown().value
        try Data().write(to: dir.appendingPathComponent("ready"))
        await center.refreshDevices()
        try require(center.discoveredDevices.map(\.name) == [phone.name] &&
                    center.sidebarPending.isEmpty && center.sidebarPeers == [peer],
                    "verified serial with only an ADB model code missed its saved name")
        let usb = TestDevice(id: "redmi", state: "device", model: phone.model, transport: "USB", hardwareSerial: "redmi")
        center.reconcile(.init(devices: [usb, phone]), admitNew: false)
        try require(center.pendingDevices.count == 2 && center.discoveredDevices == [phone] &&
                    center.sidebarPending.isEmpty && center.sidebarPeers == [peer], "USB and Wi-Fi aliases")
        center.reconcile(.init(devices: [phone]), only: .android, onlyAddress: phone.id)
        try require(center.sidebarMonitors.count == 1 && center.sidebarPending.isEmpty && center.sidebarPeers.isEmpty,
                    "USB alias of an active Wi-Fi phone")
        let apple = TestDevice(id: "one", state: "device", model: "iPhone19,7", transport: "USB",
                               platform: .iPhone, modelCode: "iPhone19,7")
        let wifi = TestDevice(id: "wifi:one", state: "device", model: "iPhone", transport: "Wi-Fi", platform: .iPhone)
        var other = TestDevice(id: "wifi:two", state: "device", model: "iPhone", transport: "Wi-Fi", platform: .iPhone)
        other.modelCode = "iPhone19,2"
        center.reconcile(.init(devices: [apple, wifi, other]), admitNew: false)
        try require(center.sidebarPending.map(\.id) == [wifi.id, other.id] &&
                    center.sidebarPending.map(\.modelCode) == [apple.modelCode, other.modelCode],
                    "USB model dropped when merging the same iPhone's Wi-Fi row")
        try require(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("unexpected").path),
                    "discovery changed the transport")
        await center.beginShutdown().value
        print("PASS: closed Wi-Fi shell, verified name recovery, USB and Wi-Fi sidebar deduplication")
    }

    static func historyLinks(_ work: URL) async throws {
        let suite = "XPinPerfTest.test." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let dir = work.appendingPathComponent("history-links")
        let tool = try wirelessADBFixture(work, in: dir)
        func center() -> DeviceCenter {
            let result = DeviceCenter(adb: ADB(executable: tool), ios: nil, catalog: nil)
            result.loadHistory(prefs)
            result.linkProbe = { _ in true }
            return result
        }
        prefs.set(true, forKey: "autoReconnect")
        let first = center()
        let phone = TestDevice(id:"192.168.2.3:44444", state:"device", model:"Test", transport:"Wi-Fi", hardwareSerial:"serial9")
        var unknown = phone
        unknown.hardwareSerial = nil
        let row = WirelessPeer(phone)!
        try require(prefs.object(forKey: "autoReconnect") == nil && WirelessPeer(unknown) == nil, "unsafe defaults")
        let mdns = "adb-serial91-a _adb-tls-connect._tcp 192.168.1.2:40500\nadb-serial9-b _adb-tls-connect._tcp 192.168.1.3:40501"
        try require(row.endpoint(services: mdns) == "192.168.1.3:40501" &&
                    !WirelessPeer.isLAN("8.8.8.8:5555") && !WirelessPeer.isLAN("127.0.0.1:5000"), "endpoint selection")
        let classic = "adb-serial9-x _adb._tcp 192.168.2.99:44444"
        try require(row.endpoint(services: classic) == "192.168.2.99:44444" &&
                    row.endpoint(services: classic + "\n" + mdns) == "192.168.1.3:40501" &&
                    row.endpoint(services: classic.replacingOccurrences(of: "44444", with: "5555")) == phone.id &&
                    ADB.mdnsWirelessAddresses(classic) == ["192.168.2.99:44444"] &&
                    ADB.mdnsWirelessAddresses(classic, requireTLS: true).isEmpty &&
                    ADB.mdnsWirelessAddresses("adb-a-x _adb._tcp 8.8.8.8:5555").isEmpty, "classic adb rediscovery and TLS isolation")
        first.reconcile(.init(devices:[phone, phone]))
        try require(first.remembered.count == 1 && first.offlinePeers.isEmpty, "duplicate online history")
        first.forget(row)
        try require(first.remembered.contains(row), "forgot attached peer")
        let second = center()
        await second.discoverAtLaunch()
        let calls = dir.appendingPathComponent("calls")
        let passive = (try? String(contentsOf: calls, encoding: .utf8)) ?? ""
        try require(!passive.contains("connect ") && second.availability[row.id] == nil && !second.hasSearched, "passive startup connected")
        second.linkProbe = { _ in false }
        await second.checkHistory(force: true)
        try require(second.availability[row.id] == .unknown, "missing Android advertisement")
        await second.historyAction(row, action: .recheck)
        let checked = try String(contentsOf: calls, encoding: .utf8)
        try require(!checked.contains("connect ") && !checked.contains("kill-server") &&
                    !checked.contains("tcpip"), "history recheck altered transports")
        prefs.set(true, forKey: "autoReconnect")
        let third = center()
        await third.discoverAtLaunch()
        try require(!third.devices.contains(where: { $0.id == phone.id }), "legacy preference reconnected")
        try Data().write(to: dir.appendingPathComponent("fresh-advert"))
        let stale = TestDevice(id: "192.168.2.99:5555", state: "device", model: "Test", transport: "Wi-Fi", hardwareSerial: "serial9")
        let mdnsClient = ADB(executable: tool)
        let fresh = try await mdnsClient.resolveWireless(serial: row.serial, usb: nil, stored: stale.id)
        await mdnsClient.closeWirelessSession()
        try require(fresh.id == row.address, "fresh mDNS address or port ignored")
        try FileManager.default.removeItem(at: dir.appendingPathComponent("fresh-advert"))
        await third.reconnect(row)
        guard let wifi = third.devices.first(where: { $0.id == phone.id }) else { throw Failed("opt-in reconnect") }
        try require(!third.running, "auto capture started")
        await third.refreshDevices(userInitiated: false)
        try require(third.devices.contains(wifi), "maintenance detached a selected device")
        await third.disconnect(wifi)
        try require(!third.devices.contains(wifi), "explicit disconnect failed")
        await third.beginShutdown().value
        let fourth = center()
        await fourth.discoverAtLaunch()
        guard let paused = fourth.offlinePeers.first(where: { $0.id == row.id }), paused.paused else {
            throw Failed("explicit disconnect did not persist")
        }
        await fourth.reconnect(paused)
        try require(fourth.wirelessSuccess && fourth.devices.contains(where: { $0.id == phone.id }), "manual retry failed")
        let actions = try String(contentsOf: calls, encoding: .utf8)
        try require(!actions.contains("kill-server") && !actions.contains("tcpip") &&
                    actions.split(separator:"\n").filter { $0.hasPrefix("connect ") }.count == 3, "disruptive reconnect")
        await fourth.beginShutdown().value
        let fifth = center()
        unknown.hardwareSerial = "new-phone"
        fifth.reconcile(.init(devices:[unknown]))
        await fifth.checkHistory()
        try require(fifth.availability[row.id] == .changed, "address reuse")
        fifth.forget(row)
        try require(!center().remembered.contains(where: { $0.id == row.id }), "forgotten peer restored")
        let hdcURL = dir.appendingPathComponent("hdc")
        let bridgeURL = dir.appendingPathComponent("bridge")
        for to in [hdcURL, bridgeURL] {
            try FileManager.default.copyItem(at: work.appendingPathComponent(to.lastPathComponent), to: to)
        }
        try await harmonyHistory(work, tool: hdcURL)
        let harmony = DeviceCenter(adb: nil, ios: nil, hdc: HDC(executable: hdcURL), catalog: nil)
        let key = "192.0.2.4:5555"
        await harmony.connectHarmonyWireless(address: key)
        guard let link = harmony.devices.first(where: { $0.isWireless }) else { throw Failed("HDC link") }
        await harmony.disconnect(link)
        try require(harmony.deviceMessage.isEmpty, "manual disconnect replaced the empty device description")
        guard let old = harmony.remembered.first(where: { $0.address == key }) else { throw Failed("missing Harmony history") }
        let replacement = dir.appendingPathComponent("replacement")
        try Data().write(to: replacement)
        await harmony.reconnect(old)
        try require(!harmony.wirelessSuccess && !harmony.devices.contains(where: { $0.isWireless }),
                    "reassigned HDC address accepted")
        try FileManager.default.removeItem(at: replacement)
        await harmony.reconnect(old)
        let transcript = try String(contentsOf: dir.appendingPathComponent("hdc-calls"), encoding: .utf8)
        try require(harmony.wirelessSuccess && !transcript.contains("tmode"), "HDC history restarted debug service")
        await harmony.beginShutdown().value

        let apple = DeviceCenter(adb: nil, ios: IOSBridge(executable: bridgeURL), catalog: nil)
        try Data().write(to: dir.appendingPathComponent("apple-wifi"))
        prefs.removePersistentDomain(forName: suite)
        apple.linkProbe = { _ in false }
        apple.loadHistory(prefs)
        await apple.discoverAtLaunch()
        try require(apple.devices.isEmpty && !apple.hasSearched, "unexpected launch scan")
        await apple.refreshDevices()
        let discoveryArgs = try String(contentsOf: dir.appendingPathComponent("apple-args"), encoding: .utf8)
        try require(discoveryArgs == "--list-only --models" && apple.connected.isEmpty &&
                    apple.sidebarPending.count == 2 && apple.sidebarPending.allSatisfy(\.isWireless),
                    "iPhone discovery opened a session or duplicated a transport")
        _ = try await IOSBridge(executable: bridgeURL).devices(inspect: [])
        let passiveArgs = try String(contentsOf: dir.appendingPathComponent("apple-args"), encoding: .utf8)
        try require(passiveArgs == "--list-only", "passive watch requested iPhone models")
        let conversion = DeviceCenter(adb: nil, ios: IOSBridge(executable: bridgeURL), catalog: nil)
        await conversion.refreshDevices()
        guard let cable = conversion.pendingDevices.first(where: { !$0.isWireless }) else { throw Failed("missing Apple USB") }
        _ = await conversion.switchPendingToWireless(cable)
        try require(conversion.devices.map(\.id) == ["wifi:phone"] && !conversion.pendingDevices.contains(cable),
                    "USB iPhone selected wrong transport or handset")
        await conversion.beginShutdown().value
        await apple.connectFixtures()
        guard let pairedPhone = apple.devices.first(where: { $0.id == "wifi:phone" }) else { throw Failed("iPhone discovery") }
        await apple.disconnect(pairedPhone)
        await apple.refreshDevices(userInitiated: false)
        try require(!apple.offlinePeers.contains { $0.serial == "phone" }, "connected USB iPhone shown in history")
        guard let detached = apple.remembered.first(where: { $0.address == pairedPhone.id && $0.paused }) else { throw Failed("iPhone detach") }
        let reopened = DeviceCenter(adb: nil, ios: IOSBridge(executable: bridgeURL), catalog: nil)
        reopened.loadHistory(prefs)
        reopened.linkProbe = { _ in false }
        await reopened.discoverAtLaunch()
        try require(!reopened.devices.contains(where: { $0.id == pairedPhone.id }), "detached iPhone returned on startup")
        await apple.reconnect(detached)
        let targetArgs = try String(contentsOf: dir.appendingPathComponent("apple-args"), encoding: .utf8)
        try require(targetArgs == "--only wifi:phone", "iPhone retry queried unrelated devices")
        try require(apple.wirelessSuccess && apple.selected?.device.id == pairedPhone.id && apple.offlinePeers.isEmpty,
                    "iPhone rediscovery")
        guard let otherPhone = apple.devices.first(where: { $0.id == "wifi:other" }) else { throw Failed("second iPhone") }
        apple.reconcile(.init(devices: [otherPhone]), background: true)
        let pendingPhones = apple.sidebarMonitors.filter { $0.device.samePhone(as: pairedPhone) }
        try require(apple.sidebarMonitors.count == 2 && pendingPhones.count == 1 &&
                    pendingPhones.first?.connection == .checking && apple.sidebarPeers.isEmpty &&
                    apple.deviceMessage.isEmpty, "checking iPhone duplicated in history")
        apple.reconcile(.init(devices: [pairedPhone, otherPhone]), background: true)
        try require(apple.sidebarMonitors.count == 2 && apple.sidebarPeers.isEmpty &&
                    apple.sidebarMonitors.allSatisfy { $0.connection == .online }, "iPhone recovery duplicated")
        apple.reconcile(.init(devices: []), background: true)
        apple.reconcile(.init(devices: []), background: true)
        try require(apple.sidebarMonitors.isEmpty && apple.sidebarPeers.contains { $0.serial == "phone" },
                    "confirmed disconnect did not return iPhone to history")
        print("PASS: Harmony history identity, no tmode, iPhone detach and rediscovery")
        print("PASS: passive discovery, pairing identity, reachability, opt-in, disconnect, retry and forget")
    }

    static func recovery(_ ios: IOSBridge, _ work: URL) async throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = [work.path, "--interrupt-store"]
        try child.run()
        child.waitUntilExit()
        try require(child.terminationStatus == 73, "interrupted process did not checkpoint")
        let interrupted = DeviceCenter(adb: nil, ios: nil, catalog: nil)
        let directory = work.appendingPathComponent("interrupted")
        interrupted.enableRecovery(at: directory)
        guard let saved = interrupted.selected else { throw Failed("lost interrupted session") }
        for _ in 0..<80 where saved.unloaded != nil { try await Task.sleep(for: .milliseconds(10)) }
        try require(saved.history.count == 2 && !saved.running && saved.hasUnexportedChanges, "interrupted samples")
        await interrupted.beginShutdown().value
        let kept = try interrupted.store?.headers()
        try require(kept?.count == 1, "keep on exit")
        let reopened = DeviceCenter(adb: nil, ios: nil, catalog: nil)
        reopened.enableRecovery(at: directory)
        try require(reopened.unexported.count == 1 && reopened.canKeepRecords(), "missing saved record on restart")
        await reopened.beginShutdown().value
        let retained = try reopened.store?.headers()
        try require(retained?.count == 1, "second exit lost unexported record")
        print("PASS: interrupted process and repeated save on exit")
        let folder = work.appendingPathComponent("records")
        let center = DeviceCenter(adb: nil, ios: ios, catalog: nil)
        center.enableRecovery(at: folder)
        center.reconcile(.init(devices: [TestDevice(id:"phone", state:"device", model:"Phone", transport:"USB", platform:.iPhone)]))
        let live = center.connected[0]
        live.package = "com.example.my-game"
        center.start(live)
        for _ in 0..<80 where live.history.count < 2 { try await Task.sleep(for: .milliseconds(50)) }
        try require(live.recordStatus == .capturing && center.records.isEmpty, "active record in history")
        live.stop()
        try require(live.history.count == 2 && center.records.first === live && live.recordStatus == .pending,
                    "stopped record not visible immediately")
        await live.export(to: work.appendingPathComponent("saved.xlsx"))
        try require(live.recordStatus == .exported, "missing export badge")
        live.dualCell = true
        try require(live.recordStatus == .modified, "stale export after changing power")
        live.selectedRange = 1...1
        await live.deleteSelection()
        live.package = "com.example.other"
        try require(center.canKeepRecords(), "journal did not flush")
        let archived = center.records[0]
        for _ in 0..<40 where archived.unloaded == nil { try await Task.sleep(for: .milliseconds(10)) }
        try require(archived.recordStatus == .modified && archived.unloaded != nil && archived.history.isEmpty && archived.sampleCount == 1,
                    "inactive archive retained samples")
        let selection = center.selection
        var previewCount = 0
        await archived.export { preview in
            previewCount = preview.samples.count
            return nil
        }
        try require(previewCount == 1 && center.selection == selection && archived.unloaded != nil &&
                    !archived.exporting && archived.recordStatus == .modified, "sidebar export changed record on cancel")
        // Reopen independently without calling shutdown, as after an interrupted run.
        let restored = DeviceCenter(adb: nil, ios: nil, catalog: nil)
        restored.enableRecovery(at: folder)
        guard let opened = restored.selected else { throw Failed("missing recovered sidebar record") }
        for _ in 0..<80 where opened.unloaded != nil { try await Task.sleep(for: .milliseconds(10)) }
        try require(opened.isArchived && opened.history.count == 1 && opened.canUndoDeletion &&
                    opened.dualCell && opened.history.first?.power.value == 4.6 &&
                    opened.recordedBundleID == "com.example.my-game" && restored.unexported.count == 1,
                    "record recovery incomplete")
        await opened.undoDeletion()
        opened.dualCell = false
        try require(opened.history.count == 2 && !opened.hasUnexportedChanges &&
                    abs((opened.summaryLowFPS?.value ?? 0) - 48) < 0.001, "restored export or frame state")
        try require(opened.recordStatus == .exported && restored.canKeepRecords(), "export state after undo")
        await restored.beginShutdown().value
        let history = DeviceCenter(adb: nil, ios: ios, catalog: nil)
        history.enableRecovery(at: folder)
        guard let previous = history.records.first else { throw Failed("exported record lost at exit") }
        try require(previous.recordStatus == .exported, "export status lost at restart")
        for _ in 0..<80 where previous.unloaded != nil { try await Task.sleep(for: .milliseconds(10)) }
        previous.selectedRange = 1...1
        await previous.deleteSelection()
        try require(previous.recordStatus == .modified, "cut did not invalidate export")
        await previous.undoDeletion()
        try require(previous.recordStatus == .exported, "undo did not restore badge")
        history.deleteRecord(previous, id: UUID())
        try require(previous.hasRecording, "stale confirmation deleted wrong record")
        history.deleteRecord(previous, id: previous.recordID)
        let remaining = try history.store?.headers()
        try require(remaining?.isEmpty == true, "removed archive resurrected")
        history.reconcile(.init(devices: [live.device]))
        let repeated = history.connected[0]
        repeated.package = "com.example.my-game"
        for _ in 0..<2 {
            history.start(repeated)
            for _ in 0..<80 where repeated.history.count < 2 { try await Task.sleep(for: .milliseconds(50)) }
            repeated.stop()
        }
        let ids = Set(history.records.map(\.recordID))
        try require(ids.count == 2 && history.canKeepRecords(), "same app rerun lost a record")
        if let inactive = history.records.first(where: { $0 !== repeated }) {
            let selection = history.selection
            let target = work.appendingPathComponent("sidebar.xlsx")
            await inactive.export(to: target)
            try require(FileManager.default.fileExists(atPath: target.path) && history.selection == selection &&
                        inactive.recordStatus == .exported, "background sidebar export")
            history.deleteRecord(inactive, id: inactive.recordID)
            try require(history.records.count == 1 && history.records.first === repeated &&
                        history.selection == selection, "sidebar delete changed active record")
        }
        try history.store?.remove(repeated.recordID)
        try require(!history.canKeepRecords(), "missing checkpoint should prevent exit")
        print("PASS: status badges, exported history retained, repeat capture, missing checkpoint")
        print("PASS: autosave, lazy archive, crash recovery, edits, export state, deletion")
    }

    static func selectionLabels() throws {
        let reading = Reading(value: 60, detail: "")
        let samples = (0...552).map { index in
            Sample(id: index, seconds: Double(index) * 680 / 552, fps: reading, fpsRevision: 0, cpu: reading)
        }
        let selected = samples.chartSelection(from: 277.9, to: 104.4)
        try require(selected == samples.chartSelection(from: 104.4, to: 277.9), "backwards selection")
        try require(selected == samples[85].seconds...samples[225].seconds &&
                    samples.samples(in: selected).count == 141, "markers must match the selected samples")
        try require(samples.chartSelection(from: 0.1, to: 0.9) == 0.1...0.9, "empty gap selected a neighbor")
        let single = samples.chartSelection(from: 1, to: 2)
        try require(single.lowerBound == samples[1].seconds && single.lowerBound == single.upperBound, "single point")

        func axis(_ range: ClosedRange<Double>?, width: CGFloat = 300, end: Double = 680) throws -> [ChartTimeLabel] {
            let labels = ChartTimeLabel.layout(width: width, duration: end,
                                               ticks: [0, 300, 600, 900], selection: range) {
                CGFloat($0 / max(end, 1)) * width
            }.sorted { $0.center < $1.center }
            let total = elapsedTimeText(end)
            guard let last = labels.last else { throw Failed("missing duration") }
            try require(last.text.hasSuffix(total) && last.kind != .tick &&
                        abs(last.center + last.width / 2 - width) < 0.001, "duration not at right edge")
            try require(labels.filter { $0.text.hasSuffix(total) }.count == 1, "repeated end timestamp")
            for label in labels {
                try require(label.center >= label.width / 2 && label.center + label.width / 2 <= width,
                            "time label outside plot")
            }
            for (left, right) in zip(labels, labels.dropFirst()) {
                try require(left.center + left.width / 2 < right.center - right.width / 2, "overlapping times")
            }
            return labels
        }
        func badges(_ range: ClosedRange<Double>, width: CGFloat = 300, end: Double = 680) throws -> [String] {
            try axis(range, width: width, end: end).filter { $0.kind == .selection }.map(\.text)
        }
        try require(try axis(nil, width: 1_360, end: 756).map(\.text) == ["00:00", "05:00", "10:00", "12:36"],
                    "non-tick duration")
        try require(try axis(nil, end: 0).map(\.text) == ["00:00"], "empty chart showed a fabricated second")
        try require(try axis(nil, end: 600).map(\.text) == ["00:00", "05:00", "10:00"], "exact final tick")
        try require(try axis(nil, end: 601).map(\.text) == ["00:00", "05:00", "10:01"], "tick too near end")
        try require(try axis(750...755, width: 260, end: 756).map(\.text).suffix(2) == ["12:30–12:35", "12:36"],
                    "near-end selection hid duration")
        try require(try axis(750...755.9, width: 260, end: 756).last?.text == "12:30–12:36",
                    "selection and duration sharing a rounded second")
        try require(try badges(selected) == ["01:45", "04:37"], "selected times")
        try require(try badges(0...680) == ["00:00", "11:20"], "full range")
        try require(try badges(single) == ["00:01"], "duplicate single marker")
        try require(try badges(0...2) == ["00:00–00:02"], "short selection at left edge")
        try require(try badges(17_995...18_000, end: 18_000) == ["4:59:55–5:00:00"], "long time at right edge")
        try require(try badges(17_995...17_999, width: 250, end: 18_000) == ["4:59:55–4:59:59"],
                    "long times colliding with duration")
        try require(try badges(0...3_600, width: 1_600, end: 3_600) == ["00:00", "1:00:00"], "hour boundary")
        print("PASS: right-aligned recording duration, selected sample times, reverse drag and tick collisions")
    }

    static func chartEdgeEdits() throws {
        var timeline = RecordingTimeline()
        timeline.configure([.lowTail])
        let full = 0.0...118.0
        let reading = Reading(value: 60, detail: "")
        for id in 0...118 {
            let count = id == 0 ? 0 : (id == 1 ? 61 : 59)
            var row = Sample(id: id, seconds: Double(id), fps: id == 0 ? Reading(detail: "无帧") : reading,
                             fpsRevision: 0, cpu: .disabled, power: Reading(value: 1.4, detail: ""),
                             frameIntervalsNS: Array(repeating: 16_666_667, count: count))
            if id == 1 { row.frameIntervalsNS?[0] = 50_000_000 }
            row.thermalPeaks = [41 + Double(id) * 0.1]
            timeline.append(row)
        }
        let rows = timeline.visible
        try require(rows.chartSample(at: 0.15, in: full)?.id == 0 &&
                    rows[0].missingMetricLabel(for: \.fps) == "缺测", "missing first value can't be selected")
        try require(rows.chartSelection(from: 0.15, to: 2.1, in: full, width: 540) == 0...2 &&
                    rows.chartSelection(from: 2.1, to: 0.15, in: full, width: 540) == 0...2 &&
                    rows.chartSelection(from: 117.85, to: 116, in: full, width: 540) == 116...118,
                    "first or last sample dropped near the edge")
        try require(rows.chartSelection(from: 0.9, to: 2.2, in: full, width: 300) == 1...2 &&
                    rows.chartSelection(from: 0.1, to: 1.9, in: 0.1...3.1, width: 300) == 1...1 &&
                    rows.chartSelection(from: 1.1, to: 1.9, in: full, width: 540) == 1.1...1.9,
                    "edge selection pulled in a neighbor, unseen row or empty gap")
        let tick = ChartTimeLabel.layout(width: 540, duration: full.upperBound, ticks: [0, 30, 60, 90],
                                         selection: nil) { full.fraction(at: $0) * 540 }
        try require(tick.first(where: { $0.kind == .tick })?.tickTime == 0, "zero label lost its time")
        try require(timeline.apply(.delete(0...0)) == 1, "single missing timestamp survived deletion")
        let first = timeline.visible[0]
        for key: KeyPath<Sample, Reading> in [\.lowFPS, \Sample.[OptionalMetric.lowTail]] {
            let point = timeline.visible.chartPoints(for: key).first
            try require(rows[0].chartValue(for: key) == nil && point?.seconds == 0 && point?.value == 20 &&
                        first.chartPreview(for: key) == 20, "Low preview must start at the first retained frame batch")
        }
        try require(timeline.selectionLow(timeline.visible[0...0]) == nil &&
                    timeline.visible[1].lowPreview == nil, "preview leaked into official Low")
        try require(first.id == 1 && first.seconds == 0 && first.originalSeconds == 1 &&
                    first.fps.value == 60 && first.power.value == 1.4 &&
                    first.thermalPeaks == rows[1].thermalPeaks && first.lowFPS.value == nil &&
                    first.missingMetricLabel(for: \.lowFPS) == "累计 61/100" &&
                    first.missingMetricLabel(for: \Sample.[OptionalMetric.lowTail]) == "累计 61/1000" &&
                    timeline.visible[1].lowFPS.value != nil, "Low warmup or associated readings wrong after cut")
        try require(timeline.apply(.delete(0...0)) == 1 && timeline.visible.first?.id == 2 &&
                    timeline.visible[0].pendingLowIntervals == 59 && timeline.visible[0].originalSeconds == 2,
                    "second cut failed to restart Low or preserve original time")
        try require(abs((timeline.visible[0].lowPreview ?? 0) - 60) < 0.001 &&
                    timeline.visible[0].tailPreview == timeline.visible[0].lowPreview, "removed slow frame leaked into preview")
        try require(timeline.apply(.undo) == 1 && timeline.apply(.undo) == 1 &&
                    timeline.visible.map(\.id) == rows.map(\.id) && timeline.visible[0].fps.value == nil &&
                    timeline.visible.map(\.thermalPeaks) == rows.map(\.thermalPeaks) &&
                    timeline.visible.allSatisfy { $0.originalSeconds == nil }, "undo lost a row")
        let gap = [rows[0], rows[3]]
        try require(gap.chartSample(at: 0.8, in: full) == nil && gap.chartSample(at: 2.1, in: full) == nil,
                    "click picked a sample where hover showed no reading")
        var offline = first
        offline.wirelessGap = true
        try require(offline.missingMetricLabel(for: \.lowFPS) == "断开", "warmup masked wireless loss")
        print("PASS: exact 00:00 click, both drag directions, gaps, retained thermal rows and Low warmup after undo")
    }

    static func hoverReadings() throws {
        func sample(_ id: Int, _ time: Double, fps: Double? = 120) -> Sample {
            Sample(id: id, seconds: time, fps: Reading(value: fps, detail: ""), fpsRevision: 0,
                   cpu: Reading(value: Double(id % 100), detail: ""),
                   power: Reading(value: 4.325, detail: ""))
        }
        var timeline = RecordingTimeline()
        try require(timeline.visible.hoverSample(at: 0, in: 0...0) == nil, "empty chart returned a reading")
        timeline.append(sample(0, 0))
        try require(timeline.visible.hoverSample(at: 0, in: 0...0)?.id == 0, "first and only sample")
        timeline.append(sample(1, 1.25, fps: nil))
        timeline.append(sample(2, 2.75))
        timeline.append(sample(3, 12.5))
        let data = timeline.visible
        try require(data.hoverSample(at: 0.6, in: 0...12.5)?.id == 0 &&
                    data.hoverSample(at: 0.7, in: 0...12.5)?.id == 1 &&
                    data.hoverSample(at: 2, in: 0...12.5)?.id == 1 &&
                    data.hoverSample(at: 12.5, in: 0...12.5)?.id == 3, "nearest timestamp or tie breaking")
        let interaction = ChartInteraction()
        let cursor = interaction.cursor
        let fps = UUID(), cpu = UUID()
        cursor.move(CGPoint(x: 100, y: 25), in: CGSize(width: 1000, height: 100), from: fps)
        let synced = cursor.sample(in: data, visible: 0...12.5)
        try require(synced?.seconds == 1.25 && synced?.fps.value == nil && synced?.cpu.value == 1 &&
                    synced?.power.value == 4.325 && synced?.lowFPS.value == nil, "hover did not share one timestamp")
        try require(ChartInteraction().cursor.position == nil, "hover leaked between devices")
        cursor.move(CGPoint(x: 50, y: 50), in: CGSize(width: 500, height: 200), from: cpu)
        cursor.leave(fps)
        try require(cursor.sample(in: data, visible: 0...12.5)?.id == synced?.id &&
                    cursor.sample(in: data, visible: 2.5...5)?.id == 2, "late exit or zoom lost hover")
        interaction.selection = 1...3
        try require(cursor.position == nil, "selection did not clear hover")
        interaction.selection = nil
        cursor.move(.zero, in: CGSize(width: 100, height: 100), from: fps)
        cursor.leave(fps)
        try require(cursor.position == nil, "pointer exit did not clear hover")
        cursor.move(.zero, in: CGSize(width: 100, height: 100), from: cpu)
        interaction.reset()
        try require(cursor.position == nil, "reset did not clear hover")
        let partial = data.hoverSample(at: 1.8, in: 1.1...3)
        try require(partial?.fps.value == nil && partial?.cpu.value == 1, "borrowed a neighboring FPS value")
        try require(data.hoverSample(at: 0.6, in: 0.4...2)?.id == 1 &&
                    data.hoverSample(at: 1.5, in: 1.6...3) == nil &&
                    data.hoverSample(at: 1.5, in: 1.4...1.6) == nil &&
                    data.hoverSample(at: 6, in: 0...12.5) == nil, "hover escaped the viewport or crossed a gap")
        timeline.apply(.delete(1.25...1.25))
        timeline.setDualCell(true)
        let edited = timeline.visible.hoverSample(at: 1.5, in: 0...2)
        try require(edited?.id == 2 && edited?.seconds == 1.5 && edited?.power.value == 8.65, "stale hover after edit")
        timeline.apply(.undo)
        try require(timeline.visible.hoverSample(at: 1.5, in: 0...2)?.id == 1, "stale hover after undo")
        let long = (0..<3_600).map { sample($0, Double($0)) }
        let window: ClosedRange<Double> = 0...3_599
        let rendered = long.chartPoints(for: \.fps, visible: window)
        try require(!rendered.contains { $0.id == 429 } &&
                    long.hoverSample(at: window.time(at: 429.0 / 3599), in: window)?.id == 429,
                    "tooltip read decimated plot points instead of original samples")
        print("PASS: hover uses raw timestamps, missing readings, zoom bounds, dual cell, edits and undo")
    }

    static func chartScalesAndViewport() throws {
        for tier: Double in [30, 45, 60, 90, 120, 144, 165, 185, 240] {
            let axis = MetricAxis.frames(peak: tier + 0.2)
            try require(axis.ticks.first == 0 && axis.ticks.last == tier && axis.upper > tier + 0.2 &&
                        axis.ticks == axis.ticks.sorted() && (4...5).contains(axis.ticks.count),
                        "incorrect FPS tier or headroom at \(tier)")
        }
        try require(MetricAxis.frames(peak: 120.2).ticks == [0, 30, 60, 90, 120] &&
                    MetricAxis.frames(peak: 123).ticks.last == 144 &&
                    MetricAxis.frames(peak: 251).ticks.last == 270, "FPS jitter or extra-high refresh rate")
        for value in [0.1, 0.4, 1.22, 3, 4.32, 6.1, 10.4, 12.05, 23, 32.25, 110] {
            let axis = MetricAxis.power(peak: value)
            try require(axis.upper > value && axis.ticks.last! >= value &&
                        (4...6).contains(axis.ticks.count) && axis.ticks.first == 0, "power scale at \(value)")
        }
        try require(MetricAxis.power(peak: 4.3).ticks.last == 5 && MetricAxis.power(peak: 10.4).ticks.last == 12.5,
                    "adaptive power axis")
        var view = ChartViewport()
        view.zoom(factor: 2, anchor: 0.25, duration: 120)
        try require(view.visible(duration: 120) == 15...75, "zoom did not preserve pointer time")
        view.drag(.pan, from: 15...75, by: -40, duration: 120)
        try require(view.visible(duration: 130) == 0...60, "panning past start or latest-follow behavior")
        view.drag(.end, from: 0...60, by: -90, duration: 120)
        try require(view.visible(duration: 120) == 0...3, "right grip crossed the left grip")
        view.drag(.start, from: 0...60, by: 80, duration: 120)
        try require(view.visible(duration: 120) == 57...60, "left grip crossed the right grip")
        view.drag(.pan, from: 57...60, by: 500, duration: 120)
        try require(view.visible(duration: 123) == 120...123, "pinned view did not follow new samples")
        let thumb = ChartThumb(track: 240, visible: 3_597...3_600, duration: 3_600)
        try require(thumb.left + thumb.width == 240 && thumb.width >= 26 &&
                    thumb.drag(at: thumb.left + 1) == .start && thumb.drag(at: 239) == .end &&
                    thumb.drag(at: thumb.left + thumb.width / 2) == .pan &&
                    abs(thumb.left * thumb.secondsPerPoint - 3_597) < 0.0001, "tiny slider not operable")
        view.zoom(factor: 0.01, anchor: 0.5, duration: 120)
        try require(view == ChartViewport() && view.visible(duration: 0) == 0...0, "zoom out to full view")
        let visible: ClosedRange<Double> = 90...120
        for (range, expected) in [(0.0...100.0, ["01:40"]), (100...180, ["01:40"]), (0...180, []), (0...50, [])] {
            let labels = ChartTimeLabel.layout(width: 300, duration: visible.upperBound,
                                               ticks: ChartViewport.ticks(in: visible), selection: range) {
                visible.contains($0) ? visible.fraction(at: $0) * 300 : nil
            }
            try require(labels.filter { $0.kind == .selection }.map(\.text) == expected, "false clipped endpoint")
        }
        print("PASS: game modes, power scale, zoom anchor, range grips, panning and clipped endpoints")
    }

    static func liveMetricIndex() throws {
        func reading(_ n: Double?) -> Reading { Reading(value: n, detail: "") }
        var timeline = RecordingTimeline()
        for i in 0..<2_048 {
            let sample = Sample(id: i, seconds: Double(i), fps: reading(i % 7 == 4 ? nil : 120.2),
                                fpsRevision: 0, cpu: reading(Double(i % 100)), lowFPS: reading(i % 3 == 0 ? nil : 80),
                                power: reading(i == 1_007 ? 10.4 : (i % 11 == 0 ? nil : 4.32)))
            timeline.append(sample)
            try require(timeline.metrics.all.fps.total == i + 1, "full statistics did not advance with recording")
        }
        func validate(_ timeline: RecordingTimeline) throws {
            let data = timeline.visible
            let idx = timeline.metrics
            for slice in [data[...], data[17..<17], data[34..<35], data[64..<128], data[10..<1_704], data[123...]] {
                let summary = idx.summary(slice)
                let checks: [(MetricSummary, KeyPath<Sample, Reading>)] = [
                    (summary.fps, \.fps), (summary.lowFPS, \.lowFPS), (summary.power, \.power), (summary.cpu, \.cpu)
                ]
                for (result, field) in checks {
                    let direct = MetricSummary(slice, metric: field)
                    try require(result.count == direct.count && result.total == direct.total &&
                                result.minimum == direct.minimum && result.maximum == direct.maximum &&
                                abs((result.average ?? -1) - (direct.average ?? -1)) < 1e-8, "indexed and raw summaries differ")
                }
            }
        }
        try validate(timeline)
        try require(timeline.visible.chartSelection(from: 1_620.0.nextDown, to: 540.0.nextUp) == 540...1_620,
                    "panning round-off excluded a boundary sample")
        let points = timeline.visible.chartPoints(for: \.power, visible: 1_005.4...1_009.6)
        try require(points.first?.seconds == 1_005 && points.last?.seconds == 1_010 &&
                    points.contains { $0.value == 10.4 }, "zoom lost adjacent data or peak")
        try require(timeline.metrics.frameAxis == .frames(peak: 120.2) &&
                    timeline.metrics.powerAxis == .power(peak: 10.4), "scale differs from measured maxima")
        timeline.setDualCell(true)
        try validate(timeline)
        try require(timeline.metrics.powerAxis == .power(peak: 20.8), "dual cell axis")
        timeline.apply(.delete(1_000...1_028))
        try validate(timeline)
        try require(timeline.metrics.powerAxis == .power(peak: 8.64), "stale deleted peak")
        timeline.apply(.undo)
        timeline.setDualCell(false)
        try validate(timeline)
        try require(timeline.metrics.powerAxis == .power(peak: 10.4), "lost peak after undo")
        timeline.clear()
        try require(timeline.metrics.all.power.average == nil && timeline.metrics.all.cpu.total == 0, "stale totals after reset")
        print("PASS: live and selected summaries match raw values across gaps, edits, dual cell and reset")
    }

    static func chartGaps() throws {
        func reading(_ value: Double?) -> Reading { Reading(value: value, detail: "") }
        func sample(_ i: Int, _ fps: Double?, revision: Int = 0, segment: Int = 0) -> Sample {
            Sample(id: i, seconds: Double(i), fps: reading(fps), fpsRevision: revision,
                   cpu: reading(35), power: reading(4.2), frameIntervalsNS: fps == nil ? [] :
                    Array(repeating: Int64(8_333_333), count: 120), frameSegment: segment)
        }
        let metrics: [KeyPath<Sample, Reading>] = [\.fps, \.lowFPS, \.power, \.cpu]
        var timeline = RecordingTimeline()
        for i in 0..<15 { timeline.append(sample(i, i == 8 ? nil : 120)) }
        let original = timeline.visible
        let stats = MetricSummary(original[...], metric: \.fps)
        try require(stats.count == 14 && stats.total == 15 && stats.average == 120 &&
                    stats.minimum == 120 && stats.maximum == 120, "missing FPS was counted as zero or filled in")
        let missing = MetricSummary(original[8...8], metric: \.fps)
        try require(missing.count == 0 && missing.average == nil && missing.minimum == nil && missing.maximum == nil,
                    "missing-only selection showed measurements")
        for metric in metrics {
            let points = original.chartPoints(for: metric)
            let starts = points.filter(\.startsSegment).map(\.id)
            try require(starts == (metric == \Sample.fps ? [0, 9] : [0]), "wrong metric interrupted by missing FPS")
            try require(points.count == (metric == \Sample.fps ? 14 : 15), "sample missing from another metric")
        }
        try require(timeline.apply(.delete(8...8)) == 1, "delete just the missing FPS row")
        for metric in metrics {
            let points = timeline.visible.chartPoints(for: metric)
            try require(points.count == 14 && points[8].id == 9 && points[8].seconds == 8 &&
                        points.allSatisfy { $0.segment == 1 }, "valid readings not connected after cut")
        }
        timeline.apply(.undo)
        try require(timeline.visible.chartPoints(for: \.fps).filter(\.startsSegment).count == 2, "undo hid missing FPS")
        let changes = [sample(0, 60), sample(1, 60, revision: 1), sample(2, 60, revision: 1, segment: 1),
                       sample(5, 60, revision: 1, segment: 1), sample(6, .nan, revision: 1, segment: 1)]
        try require(changes.chartPoints(for: \.fps).map(\.segment) == [1, 2, 3, 4] &&
                    changes.chartPoints(for: \.cpu).map(\.segment) == [1, 1, 1, 2, 2],
                    "frame source change, invalid reading or real time gap")
        print("PASS: per-metric missing values, selection counts, splice, undo and source changes")
    }

    static func edits(_ work: URL) throws {
        var session = RecordingTimeline()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        func tick(_ i: Int, segment: Int = 0) -> Sample {
            let lobby = (2...3).contains(i)
            let count = i == 0 ? 0 : lobby ? 5 : 60
            let intervals = Array(repeating: Int64(lobby ? 200_000_000 : 16_666_667), count: count)
            return Sample(id: i, seconds: Double(i),
                          fps: Reading(value: i == 0 ? nil : lobby ? 5 : 60, detail: ""),
                          fpsRevision: 0, cpu: Reading(value: lobby ? 95 : 24, detail: ""),
                          power: i == 5 ? Reading(detail: "外接供电", batteryFlowWatts: 1.234)
                              : Reading(value: lobby ? 7 : 1.234, detail: ""),
                          frameIntervalsNS: intervals, frameSegment: segment,
                          capturedAt: start.addingTimeInterval(Double(i)))
        }
        for i in 0...5 { session.append(tick(i)) }
        try require(!session.dualCell && session.visible[1].power.value == 1.234, "dual-cell default")
        try require(session.visible.last?.lowFPS.value == 5, "fixture failed to show lobby stutter")
        session.setDualCell(true)
        session.setDualCell(true)
        try require(session.visible[1].power.value == 2.468, "rounding before multiplication or compounded scale")
        try require(session.visible[5].power.value == nil && session.visible[5].power.batteryFlowWatts == 2.468,
                    "external power must be excluded from averages")
        let preview = session.visible.samples(in: 1.2...3.6)
        try require(preview.map(\.id) == [2, 3] && session.visible.durationAfterDeleting(preview) == 3,
                    "selection preview mismatch")
        try require(session.apply(.delete(2...3)) == 2, "cut range")
        let kept = session.visible
        try require(kept.map(\.id) == [0, 1, 4, 5] && kept.map(\.seconds) == [0, 1, 2, 3] &&
                    kept.recordingDuration == 3 && kept.last?.power.value == nil, "compacted time with missing power")
        try require(kept.chartSelection(from: 0.8, to: 2.3) == 1...2, "markers ignored compacted time")
        try require(kept[2].followsCut && !kept[3].followsCut && kept[2].capturedAt == start.addingTimeInterval(4),
                    "lost wall time or gap marker")
        let stats = RecordingSummary(samples: kept)
        try require(stats.averageFPS == 60 && stats.minFPS == 60 && stats.varianceFPS == 0 &&
                    stats.averageCPU == 24 && abs((stats.averagePower ?? 0) - 2.468) < 1e-9,
                    "lobby leaked into summary")
        try require(kept[1].lowFPS.value == nil && abs((stats.lowFPS ?? 0) - 60) < 0.001,
                    "low not rebuilt from retained frame intervals")
        let report = SampleRecording(platform: "Android", device: "Phone", deviceModel: "", osVersion: "",
                                     application: "Game", appVersion: "", bundleID: "org.test.app",
                                     startedAt: start, samples: kept, dualCell: session.dualCell, removedCount: session.removedCount)
        try FrameExport.report.write(report, to: work.appendingPathComponent("edited.xlsx"))
        var live = session
        live.append(tick(6))
        session.apply(.delete(1...2)) // Crosses the earlier splice.
        session.catchUp(with: live)
        try require(session.visible.map(\.id) == [0, 5, 6] && session.visible.last?.seconds == 2 &&
                    session.visible[1].lowFPS.value == nil && session.visible.last?.power.value == 2.468,
                    "live samples during a rebuild or nested cuts")
        session.apply(.undo)
        try require(session.visible.map(\.id) == [0, 1, 4, 5, 6], "undo resurrected previous cuts")
        session.setDualCell(false)
        session.apply(.undo)
        try require(!session.canUndo && session.visible.count == 7 && session.visible.recordingDuration == 6 &&
                    session.visible[4].power.value == 1.234 &&
                    session.visible.last?.lowFPS.value == 5, "undo failed to restore original statistics")
        let front = session.visible.samples(in: 0...3)
        try require(session.visible.durationAfterDeleting(front) == 2, "trimmed beginning preview")
        session.apply(.delete(0...3))
        try require(session.visible.first?.seconds == 0 && session.visible.first?.capturedAt ==
                    start.addingTimeInterval(4), "trimmed beginning")
        session.apply(.delete(1...2))
        session.append(tick(7))
        try require(session.visible.map(\.seconds) == [0, 1] && session.visible.last?.followsCut == true, "trimmed end")
        session.apply(.delete(0...1))
        try require(session.hasRecording && session.visible.isEmpty && session.canUndo, "all removed")
        session.append(tick(8))
        try require(session.visible.count == 1 && session.visible[0].seconds == 0, "first point after cutting all")
        session.apply(.undo)
        session.append(tick(9, segment: 1))
        try require(session.visible.last?.lowFPS.value == session.selectionLow(session.visible[...]),
                    "new segment lost retained intervals")
        try require(session.apply(.delete(0.2...0.3)) == 0, "empty edit")
        session.setDualCell(true)
        session.clear()
        try require(session.dualCell && !session.hasRecording && !session.canUndo, "reset retained deleted samples")
        print("PASS: precision, lobby removal, raw-frame rebuild, repeated cuts, undo, live catch-up and time")
    }

    static func threeRounds() throws {
        // Three ten-minute rounds with 75 s and 45 s in the lobby.
        var recording = RecordingTimeline()
        let game = Array(repeating: Int64(16_666_667), count: 60)
        let waiting = Array(repeating: Int64(100_000_000), count: 10)
        for i in 0...1920 {
            let lobby = (601...675).contains(i) || (1276...1320).contains(i)
            recording.append(Sample(id: i, seconds: Double(i), fps: Reading(value: lobby ? 10 : 60, detail: ""),
                                    fpsRevision: 0, cpu: Reading(value: lobby ? 10 : 56, detail: ""),
                                    power: Reading(value: lobby ? 1 : 2.45, detail: ""),
                                    frameIntervalsNS: i == 0 ? [] : lobby ? waiting : game))
        }
        try require(recording.visible.last?.lowFPS.value == 10, "lobby test data")
        recording.setDualCell(true)
        recording.apply(.delete(601...675))
        recording.apply(.delete(1201...1245))
        let stats = RecordingSummary(samples: recording.visible)
        try require(recording.visible.last?.seconds == 1800 && recording.removedCount == 120 &&
                    recording.visible.count == 1801 && recording.visible.filter(\.followsCut).count == 2,
                    "three matches duration")
        let points = recording.visible.chartPoints(for: \.fps)
        try require(points.count < recording.visible.count && points.allSatisfy { $0.segment == 1 } &&
                    [600, 676, 1275, 1321].allSatisfy { id in points.contains { $0.id == id } },
                    "long chart lost the endpoints of a splice or broke a valid line")
        try require(stats.averageFPS == 60 && abs((stats.lowFPS ?? 0) - 60) < 0.001 &&
                    stats.averageCPU == 56 && abs((stats.averagePower ?? 0) - 4.9) < 1e-8,
                    "three matches still include lobby readings")
        print("PASS: 3 × 10 min gameplay + 2 lobbies → 30:00, 60 FPS, 1% Low 60, CPU 56%, 4.90 W")
    }

    static func connections(_ adb: ADB, _ ios: IOSBridge, _ work: URL) async throws {
        let center = DeviceCenter(adb: adb, ios: ios, catalog: nil)
        defer { center.stopAll() }
        await center.refreshDevices()
        try require(center.connected.isEmpty && center.pendingDevices.count == 2, "search connected without consent")
        await center.connectFixtures()
        center.select(center.connected[0])
        try require(center.connected.count == 2 && !center.running, "two discovered devices")
        let android = center.connected[0], apple = center.connected[1]
        try require(apple.device.name == "iPhone18promax" && apple.device.modelCode == "iPhone19,7" &&
                    apple.device.label == "iPhone18promax · iOS 27.3 · USB", "Apple device name, model or OS mixed up")
        let recovering = Monitor(device: apple.device, adb: nil, ios: ios, catalog: nil)
        recovering.package = "com.example.recovery"
        recovering.start()
        for _ in 0..<40 where recovering.sessionMessage != "恢复通道" {
            try await Task.sleep(for: .milliseconds(50))
        }
        for _ in 0..<10 { recovering.missedScan(complete: true, background: true) }
        try require(recovering.running && recovering.sessionMessage == "恢复通道" && recovering.history.isEmpty,
                    "recovery status became a fake sample or discovery interrupted recovery")
        try Data().write(to: work.appendingPathComponent("resume-ios"))
        for _ in 0..<40 where recovering.history.count < 2 {
            try await Task.sleep(for: .milliseconds(50))
        }
        let recoveredRows = recovering.history
        let selectedLow = await recovering.selectionLow(recoveredRows[...])
        try require(recoveredRows.compactMap { $0.delivery?.disconnected } == [true, false],
                    "only a real connection recovery should interrupt iOS charts and exports")
        try require(recoveredRows.map(\.seconds) == [0, 4] && recoveredRows.last?.fps.value == nil &&
                    selectedLow == recovering.summaryLowFPS?.value && (selectedLow ?? 1) < 0.5,
                    "iPhone live trace lost a confirmed four-second stall, or filled missing FPS")
        recovering.verifyFrames { _, _, _, _, _ in
            try await Task.sleep(for: .seconds(3))
            throw Failed("unexpected late check")
        }
        try require(recovering.verifyingFrames && !recovering.canVerifyFrames, "concurrent verification allowed")
        recovering.stop()
        await Task.yield()
        try require(!recovering.verifyingFrames && recovering.frameVerification == nil &&
                    recovering.verificationMessage.isEmpty && recovering.history.count == recoveredRows.count,
                    "stopping must cancel verification without touching the timeline")
        try require(android.device.hardwareSerial == "serial2", "initial identity")
        await center.pairAndroidWireless(address: "192.0.2.3:40001", code: "123456")
        try require(!center.wirelessSuccess && center.selected === android, "pairing must not pick a bystander")
        try Data().write(to: work.appendingPathComponent("target-present"))
        await center.pairAndroidWireless(address: "192.0.2.3:40001", code: "123456")
        try require(center.wirelessSuccess && center.selected?.selectedDevice == "192.0.2.3:44444",
                    "paired target did not win over existing device")
        await center.disconnectAndroidWireless(center.selected!.device)
        try require(center.wirelessSuccess && center.connected.contains { $0 === android },
                    "disconnect affected another handset")
        await center.refreshDevices()
        let calls = try String(contentsOf: work.appendingPathComponent("calls"), encoding: .utf8)
        try require(calls.split(separator: "\n").filter { $0 == "connect 192.0.2.3:44444" }.count == 1,
                    "manual disconnect was undone by discovery")
        _ = try? await adb.disconnect(android.device)
        _ = try? await adb.connect(address: android.selectedDevice)
        let log = try String(contentsOf: work.appendingPathComponent("calls"), encoding: .utf8)
        try require(!log.contains("kill-server") && !log.contains("start-server") &&
                    !log.split(separator: "\n").contains("disconnect"), "unexpected global ADB operation")
        let list = try await adb.applications(device: android.selectedDevice, catalog: adb.executable)
        try require(!list.complete && list.apps.count == 1, "silent catalog failure")

        await apple.loadPackages(for: apple.selectedDevice)
        apple.package = ""
        try require(center.startBlocker(for: apple) != nil, "performance capture must require a target app")
        apple.package = "com.apple.Preferences"
        try require(apple.canStart && apple.activeApp?.name == "设置" &&
                    apple.activeApp?.matchesSearch("Settings") == true, "iPhone Settings missing")
        apple.package = "com.apple.mobileslideshow"
        try require(apple.canStart && apple.activeApp?.name == "照片" && apple.activeApp?.version == "1.0" &&
                    apple.activeApp?.matchesSearch("相册") == true && apple.activeApp?.matchesSearch("photos") == true,
                    "iPhone Photos selection or search aliases missing")
        apple.package = "com.example.my-game"
        try require(apple.canStart && apple.packages.count == 3 && apple.applicationProgress?.contains("图标") == true &&
                    apple.activeApp?.name == "A&B 游戏", "iPhone lost the name or blocked start during icon loading")
        for _ in 0..<100 where apple.applicationProgress != nil { try await Task.sleep(for: .milliseconds(20)) }
        try require(apple.activeApp?.icon == Data("com.example.my-game".utf8) && apple.applicationProgress == nil,
                    "late iPhone icon overwrote the selected game")
        apple.package = "com.apple.Preferences"
        apple.package = "com.example.my-game"
        try require(apple.applicationProgress == nil && apple.activeApp?.icon == Data(apple.package.utf8),
                    "cached iPhone icon was lost on reselection")
        android.package = "org.test.app"
        try require(center.startBlocker(for: android) == nil && center.startBlocker(for: apple) == nil,
                    "performance capture must accept valid targets")
        let delayed = Task { await android.refreshForegroundApp(select: true) }
        try await Task.sleep(for: .milliseconds(80))
        center.start(android)
        center.select(apple)
        apple.optionalMetrics.insert(.cpu)
        center.start(apple)
        try require(center.monitoring.count == 2 && center.selected === apple, "concurrent recording")
        let samePhone = TestDevice(id: "serial2", state: "device", model: "USB", transport: "USB")
        let appleWifi = TestDevice(id: "wifi:phone", state: "device", model: "iPhone",
                                   transport: "Wi-Fi", platform: .iPhone)
        center.reconcile(.init(devices: [android.device, apple.device, samePhone, appleWifi]))
        let usb = center.connected[2]
        center.select(usb)
        try require(center.selected === apple && center.notice?.message.contains("Wi-Fi") == true,
                    "Android transport switch via another phone did not warn")
        center.notice = nil
        center.select(center.connected[3])
        try require(center.selected === apple && center.notice?.message.contains("USB") == true,
                    "iOS USB to Wi-Fi switch did not warn")
        center.notice = nil
        center.select(android)
        center.select(android)
        try require(center.selected === android && center.notice == nil && center.monitoring.count == 2,
                    "unrelated or current row locked")
        usb.package = "org.test.app"
        try require(center.startBlocker(for: usb) != nil, "capture must respect a recording on another transport")
        center.start(usb)
        try require(!usb.running && center.otherRecording(on: usb) === android, "USB/wireless duplicate")
        let found = await delayed.value
        try require(!found && android.package == "org.test.app" &&
                    android.exportRecording.bundleID == android.package, "late foreground rewrite")
        android.package = "org.other.app"
        try require(android.package == "org.test.app", "immutable target")

        for _ in 0..<60 where apple.history.count < 2 || android.history.isEmpty {
            try await Task.sleep(for: .milliseconds(50))
        }
        try require(apple.history.map(\.seconds) == [0, 1], "status included in history")
        try require(apple.exportRecording.startedAt.timeIntervalSince1970 == 1700000000, "first sample anchor")
        try require(abs((apple.summaryLowFPS?.value ?? 0) - 48) < 0.001, "missing tail Low")
        try require(android.history.first?.lowFPS.value == nil && android.history.first?.power.value == 2,
                    "independent Android samples")
        apple.selectedRange = 0...1
        center.select(android)
        try require(android.selectedRange == nil && apple.selectedRange == 0...1, "selection leaked")
        try require(center.unexported.count == 2, "missing concurrent unexported records")
        await apple.export(to: work)
        try require(apple.hasUnexportedChanges && apple.exportMessage.hasPrefix("导出失败"),
                    "failed write marked as exported")
        await apple.export(format: .report) { _ in work.appendingPathComponent("report.xlsx") }
        try require(apple.exportMessage.hasPrefix("已导出") && !apple.hasUnexportedChanges &&
                    center.unexported.first === android, "async export")
        apple.dualCell = true
        try require(apple.hasUnexportedChanges, "changed power multiplier lost on exit")
        apple.dualCell = false
        try require(!apple.hasUnexportedChanges, "reverting power multiplier left a false warning")
        android.dualCell = true
        try require(android.history.first?.power.value == 4 && !apple.dualCell &&
                    apple.history.first?.power.value == 2.3, "power scale leaked to another device")
        apple.selectedRange = 0...0.5
        await apple.deleteSelection()
        try require(apple.recordedAt.timeIntervalSince1970 == 1700000001 && apple.history.count == 1 &&
                    apple.recordingDuration == 0 && apple.summaryLowFPS?.value == nil && apple.canUndoDeletion &&
                    apple.hasUnexportedChanges,
                    "trimmed timeline did not refresh a running monitor")
        await apple.undoDeletion()
        try require(apple.history.count == 2 && apple.recordingDuration == 1 && apple.running &&
                    !apple.hasUnexportedChanges,
                    "live undo failed")
        center.reset(apple)
        center.reset(apple)
        try require(!apple.hasUnexportedChanges, "empty record prompted at exit")
        for _ in 0..<40 where apple.history.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        try require(apple.history.count == 1 && apple.history.first?.cpu.value == 17 &&
                    apple.history.first?.power.value == nil && apple.history.first?.seconds == 0,
                    "stale reset acknowledgement or old sample")
        try require(apple.selectedRange == nil && !android.history.isEmpty && apple.hasUnexportedChanges,
                    "reset affected another device or new samples marked exported")
        center.reconcile(.init(devices: [android.device], usbComplete: false, wifiComplete: false))
        try require(apple.running && android.running, "transient iPhone scan")
        let androidHistory = android.history.count
        apple.stop()
        try require(center.monitoring.count == 1 && android.running, "stop affected another session")
        let oldBundle = apple.recordedBundleID
        apple.package = " \(oldBundle) "
        try require(center.records.count == 1 && center.records.first === apple && apple.hasRecording, "stopped app missing or duplicated")
        apple.selectedRange = 0...0
        apple.package = "com.example.next"
        apple.package = "com.example.nextgame"
        try require(center.records.count == 1 && !apple.hasRecording && apple.selectedRange == nil &&
                    apple.recordedBundleID.isEmpty && apple.canStart && android.running, "game switch did not isolate samples")
        let archived = center.records[0]
        center.select(archived)
        try require(center.selected === archived && archived.isArchived && !archived.canStart &&
                    archived.exportRecording.bundleID == oldBundle && archived.history.first?.cpu.value == 17 &&
                    archived.selectedRange == 0...0 && center.unexported.contains { $0 === archived },
                    "lost original recording on game switch")
        await archived.export(to: work.appendingPathComponent("archived.xlsx"))
        try require(!archived.hasUnexportedChanges && apple.history.isEmpty, "archived export affected live device")
        center.reset(archived)
        try require(center.records.isEmpty && center.selected !== archived && android.running, "archive reset leaked")
        center.select(android)
        center.reconcile(.init(devices: [apple.device], androidComplete: false))
        try require(android.running, "transient ADB scan")
        for _ in 0..<6 { center.reconcile(.init(devices: [apple.device])) }
        try require(!android.running && center.records.contains(where: { $0 === android }) &&
                    android.history.count >= androidHistory && center.unexported.contains { $0 === android },
                    "lost offline recording or missing export warning")
        try Data().write(to: work.appendingPathComponent("changed"))
        let replacement = try await adb.devices().first
        try require(replacement?.hardwareSerial == "serial7" && replacement?.name == "phone7",
                    "stale identity at reused IP")
        center.reconcile(.init(devices: [replacement!, apple.device]))
        try require(center.connected.count == 2 && center.records.count == 1,
                    "new device inherited old recording")
        center.reset(android)
        try require(center.records.isEmpty && center.selected !== android, "stale offline selection")
        let named = TestDevice(id: "C", state: "device", model: "HUAWEI · 典藏版", transport: "USB", platform: .harmonyOS)
        let phone = TestDevice(id: "D", state: "device", model: "iPhone19,7 · iOS 27.3", transport: "Wi-Fi", platform: .iPhone)
        try require(named.name == "HUAWEI · 典藏版" && named.label == "HUAWEI · 典藏版 · USB" &&
                    named.systemLabel == "Harmony" && phone.name == "iPhone19,7" && phone.systemLabel == "iOS 27.3",
                    "device name truncated at a separator or mixed with its operating system")
        let one = TestDevice(id: "A", state: "device", model: "Same", transport: "USB")
        let two = TestDevice(id: "B", state: "device", model: "Same", transport: "USB", hardwareSerial: "B")
        let wifi = TestDevice(id: "192.0.2.2:5555", state: "device", model: "Same",
                              transport: "Wi-Fi", hardwareSerial: "B")
        center.reconcile(.init(devices: [one, two, wifi]))
        center.reconcile(.init(devices: [wifi, two, one]))
        try require(center.displayName(for: one) == "Same #1" &&
                    center.displayLabel(for: two) == "Same #2 · USB" &&
                    center.displayLabel(for: wifi) == "Same #2 · Wi-Fi", "unstable device labels")
        let idle = center.connected.first { $0.device.id == "A" }!
        idle.package = "org.example.app"
        center.reconcile(.init(devices: [two, wifi]), background: true)
        try require(idle.connection == .checking && !idle.canStart, "idle transient removal")
        center.reconcile(.init(devices: [one, two, wifi]), background: true)
        try require(idle.connection == .online && idle.targetPackage == "org.example.app", "lost idle selection")
        center.reconcile(.init(devices: [two, wifi]), background: true)
        center.reconcile(.init(devices: [two, wifi]), background: true)
        try require(idle.connection == .offline && center.connected.count == 2, "idle unplug not detected")
        center.select(center.connected.first { $0.device == two }!)
        center.reconcile(.init(devices: [wifi]), background: true)
        try require(center.selected?.device == wifi && center.monitors.allSatisfy { $0.connection != .checking },
                    "verified USB handoff left ghost row")
        await center.beginShutdown().value
        print("PASS: simultaneous Android/iPhone, identity, discovery failures, resets, stopped records, export")
    }

    static func appleDisconnect(_ ios: IOSBridge, _ work: URL) async throws {
        let fm = FileManager.default
        let dir = work.appendingPathComponent("ios-disconnect")
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        let script = dir.appendingPathComponent("bridge")
        try fm.copyItem(at: ios.executable, to: script)
        try Data().write(to: dir.appendingPathComponent("apple-wifi"))
        let center = DeviceCenter(adb: nil, ios: IOSBridge(executable: script), catalog: nil)
        await center.refreshDevices()
        await center.connectFixtures()
        guard center.connected.count == 3 else { throw Failed("missing iPhone fixtures") }
        let usb = center.connected[0], wifi = center.connected[1], other = center.connected[2]
        center.select(wifi)
        wifi.package = "com.example.my-game"
        other.package = "com.example.my-game"
        center.start(wifi)
        center.start(other)
        defer { center.stopAll() }
        await center.disconnect(usb.device)
        try require(!center.wirelessSuccess && usb.connection == .online && center.wirelessMessage.contains("停止"),
                    "USB disconnect ignored a running iPhone Wi-Fi recording")
        await center.disconnect(wifi.device)
        try require(!center.wirelessSuccess && wifi.running, "active iPhone disconnect")
        for _ in 0..<80 where wifi.history.count < 2 || other.history.count < 2 {
            try await Task.sleep(for: .milliseconds(50))
        }
        try require(wifi.history.count == 2 && other.history.count == 2,
                    "simultaneous iPhone reads stalled before disconnect (\(wifi.history.count), \(other.history.count)) \(wifi.sessionMessage) \(other.sessionMessage)")
        wifi.stop()
        await center.disconnect(wifi.device)
        try require(center.wirelessSuccess && center.records.first === wifi,
                    "stale iPhone connection after disconnect \(center.wirelessMessage)")
        try require(wifi.hasUnexportedChanges && wifi.history.count == 2, "iPhone detach lost samples")
        try require(usb.connection == .online, "iPhone Wi-Fi detach removed its USB")
        try require(other.running, "iPhone detach stopped another sampler \(other.sessionMessage)")
        await center.refreshDevices(userInitiated: false)
        let args = try String(contentsOf: dir.appendingPathComponent("apple-args"), encoding: .utf8)
        try require(args.hasSuffix("--exclude wifi:phone") && args.contains("--inspect wifi:other") && center.connected.count == 2 &&
                    center.connected.contains(where: { $0 === usb }), "iPhone reappeared on background scan")
        center.reconcile(.init(devices: [usb.device, wifi.device, other.device]), background: true)
        try require(center.connected.count == 2 && other.running, "late iPhone scan undid explicit disconnect")
        await center.refreshDevices()
        try require(center.connected.count == 2 && center.pendingDevices.contains { $0.id == wifi.device.id }, "search undid disconnect")
        await center.connectFixtures()
        try require(center.connected.count == 3 && center.records.first === wifi && wifi.history.count == 2 &&
                    center.connected.last?.hasRecording == false, "iPhone did not reconnect independently of its recording")
        await center.disconnect(usb.device)
        await center.refreshDevices(userInitiated: false)
        try require(usb.connection == .offline && center.connected.count == 2 && center.connected.allSatisfy { $0.device.isWireless },
                    "iPhone USB detach interfered with Wi-Fi")
        print("PASS: iPhone per-transport detach, capture locks, history, background suppression and manual rediscovery")
    }

    static func wirelessControls(_ mock: ADB, _ ios: IOSBridge, _ work: URL) async throws {
        let dir = work.appendingPathComponent("wireless")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let path = dir.appendingPathComponent("adb")
        try FileManager.default.copyItem(at: mock.executable, to: path)
        let adb = ADB(executable: path)
        let center = DeviceCenter(adb: adb, ios: ios, catalog: nil)
        defer { center.stopAll() }
        func flag(_ name: String) throws { try Data().write(to: dir.appendingPathComponent(name)) }
        func calls() throws -> [Substring] {
            try String(contentsOf: dir.appendingPathComponent("calls"), encoding: .utf8).split(separator: "\n")
        }
        try flag("usb")
        await center.refreshDevices()
        await center.connectFixtures()
        let usb = center.connected[0], other = center.connected[1]
        try require(usb.device.hardwareSerial == "serial9" && !usb.device.isWireless, "wrong USB fixture")
        await center.connectAndroidWireless(address: "192.0.2.7")
        guard let failed = center.wirelessRetry else { throw Failed("unreachable stderr not recognized") }
        try require(failed.address == "192.0.2.7:5555", "did not preserve normalized retry address")
        try flag("no-route")
        try flag("target-present")
        let mdns = "target _adb-tls-connect._tcp 192.0.2.3:44444"
        try require(ADB.mdnsWirelessAddresses(mdns, excluding: ["target._adb-tls-connect._tcp"]).isEmpty,
                    "mDNS name reconnected a suppressed phone")
        try require(try await adb.connectDiscoveredWireless(host: "192.0.2.99") == nil, "connected another host")
        await center.pairAndroidWireless(address: "192.0.2.3:40001", code: "123456")
        try require(center.wirelessRetry?.address == "192.0.2.3:44444",
                    "pairing retry did not use the discovered connection port")
        await center.enableWireless(from: usb.device)
        guard let retry = center.wirelessRetry else { throw Failed("unreachable stdout not recognized") }
        try require(!center.wirelessSuccess && center.wirelessMessage.contains("No route to host")
                    && retry.address == "192.0.2.3:5555" && retry.hardware == "serial9",
                    "USB retry lost the target")
        await center.restartADBAndReconnect(failed)
        other.package = "org.test.app"
        center.start(other)
        await center.restartADBAndReconnect(retry)
        try require(!center.wirelessSuccess && center.wirelessMessage.contains("停止") && other.running,
                    "restart while recording")
        try require(try !calls().contains("private-stop"), "automatic, stale or unsafe restart")
        other.stop()
        await center.restartADBAndReconnect(retry)
        await center.restartADBAndReconnect(retry)
        guard let wifi = center.selected, center.wirelessSuccess, center.wirelessRetry == nil,
              wifi.device.isWireless, wifi.device.hardwareSerial == "serial9" else {
            throw Failed("confirmed reconnect did not choose the expected phone")
        }
        let commands = try calls()
        try require(commands.filter { $0.hasPrefix("private-") } == ["private-start", "private-stop", "private-start"]
                    && !commands.contains("kill-server") && !commands.contains("start-server")
                    && !commands.contains { $0.contains("tcpip") }, "unsafe restart or repeated USB action")

        center.select(usb)
        usb.package = "org.test.app"
        center.start(usb)
        center.select(wifi)
        try require(center.selected === usb && center.notice?.message.contains("USB") == true && usb.running,
                    "USB to Wi-Fi switch did not keep the recording selected")
        center.notice = nil
        await center.connectAndroidWireless(address: "192.0.2.3")
        try require(!center.wirelessSuccess && center.wirelessMessage.contains("停止"), "direct connect bypassed lock")
        await center.disconnectAndroidWireless(wifi.device)
        try require(!center.wirelessSuccess && center.wirelessMessage.contains("停止"), "alternate link disconnect")
        usb.stop()
        center.select(wifi)
        wifi.package = "org.test.app"
        center.start(wifi)
        center.select(usb)
        try require(center.selected === wifi && center.notice?.message.contains("Wi-Fi") == true && wifi.running,
                    "Wi-Fi to USB switch did not warn")
        await center.enableWireless(from: usb.device)
        try require(!center.wirelessSuccess && center.wirelessMessage.contains("停止"), "USB conversion bypassed lock")
        await center.disconnectAndroidWireless(wifi.device)
        try require(!center.wirelessSuccess && center.wirelessMessage.contains("停止"), "disconnect bypassed lock")
        let whileLocked = try calls().dropFirst(commands.count)
        try require(!whileLocked.contains { $0.hasPrefix("disconnect") || $0.hasPrefix("connect ")
                || $0.contains("tcpip") || $0.hasSuffix("-server") }, "locked action reached ADB")
        for _ in 0..<50 where wifi.history.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        try require(!wifi.history.isEmpty, "no wireless sample after blocked actions")
        wifi.stop()
        try flag("extra-ports")
        await center.refreshDevices()
        guard let bystander = center.pendingDevices.first(where: { $0.transportID == 11 }) else {
            throw Failed("search hid another handset at the same IP")
        }
        await center.connectPending(bystander)
        center.select(other)
        center.start(other)
        // A bystander at the same host stops returning its serial on recheck.
        try flag("unreadable-serial")
        try flag("hold-disconnect")
        let pending = Task { await center.disconnect(wifi.device) }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: dir.appendingPathComponent("disconnecting").path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        try require(center.isDisconnecting(wifi.device) && !center.isDisconnecting(usb.device) &&
                    !center.isDisconnecting(other.device),
                    "Android disconnect marked the wrong row")
        try FileManager.default.removeItem(at: dir.appendingPathComponent("hold-disconnect"))
        await pending.value
        try require(center.wirelessSuccess && !center.wirelessBusy && center.selected === other && other.running &&
                    center.records.contains { $0 === wifi } && !wifi.history.isEmpty &&
                    usb.connection == .online && center.devices.contains { $0.hardwareSerial == "serial11" },
                    "targeted disconnect affected recording, USB or another phone")
        other.stop()
        try flag("reused")
        await center.disconnectAndroidWireless(other.device)
        try require(!center.wirelessSuccess && center.wirelessMessage.contains("变化") &&
                    !center.devices.contains { $0.hardwareSerial == "replacement" }, "unexpected admission of replacement")
        await center.refreshDevices()
        await center.connectFixtures()
        guard let replacement = center.connected.first(where: { $0.device.hardwareSerial == "replacement" }) else {
            throw Failed("stale identity cache on a recycled transport")
        }
        try flag("changed")
        await center.disconnectAndroidWireless(replacement.device)
        let targeted = try calls().filter { $0.hasPrefix("disconnect") }
        try require(!center.wirelessSuccess && center.wirelessMessage.contains("变化") &&
                    targeted == ["disconnect 192.0.2.3:44444", "disconnect 192.0.2.3:5555"],
                    "wrong transport disconnected after an address change")
        await center.beginShutdown().value
        print("PASS: USB/Wi-Fi recording locks, targeted disconnect, stale actions, confirmed ADB recovery")
    }

    static func recoverSharedLink(_ mock: ADB) throws {
        let center = DeviceCenter(adb: mock, ios: nil, catalog: nil)
        var phone = TestDevice(id: "192.0.2.89:5555", state: "device", model: "Shared", transport: "Wi-Fi",
                               hardwareSerial: "fixture", transportID: 4)
        center.reconcile(.init(devices: [phone]))
        guard let monitor = center.connected.first else { throw Failed("shared device missing") }
        monitor.package = "com.example.test"
        center.start(monitor)
        defer { monitor.stop() }
        center.reconcile(.init(devices: []), background: true, admitNew: false)
        phone.transportID = 5
        center.reconcile(.init(devices: [phone]), background: true, admitNew: false)
        try require(monitor.running && monitor.connection == .online && monitor.device.transportID == 5,
                    "shared rebind stopped capture")
        phone.hardwareSerial = "replacement"
        center.reconcile(.init(devices: [phone]), background: true, admitNew: false)
        try require(!monitor.running && monitor.connection == .offline, "shared replacement resumed")
    }

    static func recoverPrivateLink(_ mock: ADB, _ work: URL) async throws {
        let dir = work.appendingPathComponent("private-recovery")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let exe = dir.appendingPathComponent("adb")
        try FileManager.default.copyItem(at: mock.executable, to: exe)
        let adb = ADB(executable: exe)
        let center = DeviceCenter(adb: adb, ios: nil, catalog: nil)
        let endpoint = "192.0.2.3:44444"
        await center.connectAndroidWireless(address: endpoint)
        guard let live = center.connected.first(where: { $0.device.adbSessionID != nil }) else {
            throw Failed("missing private Wi-Fi monitor")
        }
        center.select(live)
        live.package = "org.test.app"
        center.start(live)
        try await Task.sleep(for: .milliseconds(1200))
        let before = live.history.count
        try Data().write(to: dir.appendingPathComponent("target-disconnected"))
        try Data().write(to: dir.appendingPathComponent("recovery-transport"))
        await center.refreshDevices(userInitiated: false)
        try require(live.running && live.connection == .checking, "gap ended recording or trusted connect reply")
        try await Task.sleep(for: .milliseconds(1300))
        try require(live.history.count > before && live.history.last?.fps.value == nil &&
                    live.history.last?.cpu.value == nil && live.history.last?.power.value == nil, "fake gap data")
        await center.refreshDevices(userInitiated: false)
        try require(center.monitoring.first === live && live.connection == .online &&
                    live.device.transportID == 19 && live.device.hardwareSerial == "serial9", "resume verified handset")
        try await Task.sleep(for: .milliseconds(1600))
        let calls = try String(contentsOf: dir.appendingPathComponent("routes"), encoding: .utf8)
        try require(calls.components(separatedBy: "private connect " + endpoint).count == 3 &&
                    calls.contains("private -t 19 shell dumpsys SurfaceFlinger") &&
                    !calls.contains("shared connect") && !calls.contains("disconnect") &&
                    !calls.contains("kill-server"), "retry was not scoped and repinned")
        var replacement = live.device
        replacement.hardwareSerial = "other"
        replacement.transportID = 20
        center.reconcile(.init(devices: [replacement]), background: true)
        try require(!live.running && live.connection == .offline, "resumed different handset")
        await center.beginShutdown().value
        print("PASS: private reconnect, missing samples, pinned transport and replacement refusal")
    }

    static func wirelessOwnership(_ mock: ADB, _ work: URL) async throws {
        let fm = FileManager.default
        let address = "192.0.2.3:44444"
        for mode in ["existing", "manual", "discovered", "pending"] {
            let dir = work.appendingPathComponent(mode)
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
            let path = dir.appendingPathComponent("adb")
            try fm.copyItem(at: mock.executable, to: path)
            let adb = ADB(executable: path)
            let center = DeviceCenter(adb: adb, ios: nil, catalog: nil)
            func mark(_ name: String) throws { try Data().write(to: dir.appendingPathComponent(name)) }
            func lines(_ file: String) throws -> [Substring] {
                try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8).split(separator: "\n")
            }
            var pending: Task<Void, Never>?
            switch mode {
            case "existing":
                try mark("shared-target")
                await center.connectAndroidWireless(address: address)
                try require(center.wirelessSuccess && center.selected?.device.adbSessionID == nil,
                            "shared transport unexpectedly claimed")
                guard let shared = center.selected else { throw Failed("missing shared device") }
                await center.refreshDevices(userInitiated: false)
                try require(shared.connection == .online, "shared idle release")
                await center.disconnect(shared.device)
                try require(!center.connected.contains(where: { $0 === shared }), "shared local detach")
            case "pending":
                try mark("delayed-connect")
                pending = Task { await center.connectAndroidWireless(address: address) }
                let marker = dir.appendingPathComponent("connecting")
                for _ in 0..<100 where !fm.fileExists(atPath: marker.path) {
                    try await Task.sleep(for: .milliseconds(30))
                }
                try require(fm.fileExists(atPath: marker.path), "did not start pending connection")
            default:
                if mode == "discovered" {
                    try mark("target-present")
                    await center.refreshDevices()
                    try require(!center.devices.contains(where: { $0.adbSessionID != nil }), "automatic mDNS connection")
                }
                await center.connectAndroidWireless(address: address)
                guard let privateLink = center.connected.first(where: { $0.device.adbSessionID != nil }) else {
                    throw Failed("new wireless connection not isolated")
                }
                center.select(privateLink)
                privateLink.package = "org.test.app"
                center.start(privateLink)
                await center.refreshDevices(userInitiated: false)
                try require(privateLink.running && privateLink.connection == .online, "released active link")
                try mark("shared-target")
                await center.refreshDevices()
                try require(center.monitoring.first === privateLink && center.connected.count == 1 &&
                            center.selected === privateLink, "parallel shared connection took over active handset")
            }
            let start = Date()
            await center.beginShutdown().value
            await center.beginShutdown().value
            await pending?.value
            try require(!center.running && Date().timeIntervalSince(start) < 4, "unbounded shutdown")
            await center.connectAndroidWireless(address: address)
            await center.refreshDevices()
            let calls = try lines("calls")
            let servers = calls.filter { $0.hasPrefix("private-") }
            try require(servers == (mode == "existing" ? [] : ["private-start", "private-stop"]),
                        "unexpected server lifecycle \(mode)")
            let routes = try lines("routes")
            try require(!routes.contains { $0.hasPrefix("shared connect") || $0.contains("disconnect") ||
                $0.contains("kill-server") || $0.contains("start-server") }, "shared ADB changed during \(mode)")
            if mode == "manual" || mode == "discovered" {
                try require(routes.contains { $0.hasPrefix("private -t 9 ") }, "wrong session for pinned transport")
            }
        }
        print("PASS: export warnings, private ADB, shared endpoint reuse, cancellation during shutdown")
    }

    static func configurationLookup(_ work: URL) throws {
        let fm = FileManager.default
        let settings = AppSettings(environment: ["XPIN_HDC": "current"], home: work)
        let helper = work.appendingPathComponent("Contents/Helpers/XPinPerfTestIOS")
        try fm.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try require(IOSBridge.locate(bundleURL: work) == nil, "missing native helper accepted")
        try fm.createSymbolicLink(atPath: helper.path, withDestinationPath: "/usr/bin/true")
        try require(IOSBridge.locate(bundleURL: work) == nil, "external helper symlink accepted")
        try fm.removeItem(at: helper)
        try fm.copyItem(at: work.appendingPathComponent("bridge"), to: helper)
        try require(IOSBridge.locate(bundleURL: work)?.executable == helper, "bundled iPhone helper missing")
        try require(settings["HDC"] == "current" && settings["ADB"] == nil, "environment lookup")
        for file in ["update-mirrors.txt"] {
            let path = work.appendingPathComponent("Library/Application Support/XPinPerfTest/" + file)
            try require(settings.existingFiles(file).isEmpty, "missing file returned")
            try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: path)
            try require(settings.existingFiles(file) == [path], "incorrect configuration lookup")
        }
    }

    static func releases() throws {
        for flag in ["draft", "prerelease"] {
            let data = try JSONSerialization.data(withJSONObject: ["tag_name": "v0.2.19", flag: true])
            for gitee in [false, true] {
                try require((try? UpdateService.parseRelease(data, gitee: gitee)) == nil, "non-public release accepted")
            }
        }
        func release(_ site: String, _ version: String, complete: Bool) throws -> UpdateRelease {
            let base = "XPinPerfTest-\(version)-arm64.zip"
            let names = complete ? [base, base + ".sig", base + ".sha256"] : [base]
            let data = try JSONSerialization.data(withJSONObject: ["tag_name": "v" + version, "assets":
                names.map { ["name": $0, "browser_download_url": "https://\(site)/\(version)/\($0)"] }])
            let wrong = try UpdateService.parseRelease(data, gitee: site == "gitee.com", architecture: "x86_64")
            try require(!wrong.supportsInAppUpdate, "foreign architecture")
            return try UpdateService.parseRelease(data, gitee: site == "gitee.com", architecture: "arm64")
        }
        let gh = try release("github.com", "0.2.19", complete: true)
        let partial = try release("gitee.com", "0.2.19", complete: false)
        let full = try release("gitee.com", "0.2.19", complete: true)
        let merged = UpdateService.preferred(gitee: full, github: gh)
        try require(gh.pageURL.path == "/xbwsh/XPinPerfTest/releases/tag/v0.2.19" &&
                    full.pageURL.path == gh.pageURL.path, "release pages point to the old project")
        try require(merged?.sources.count == 2 && merged?.archiveURL?.host == "gitee.com", "channel priority")
        let groups = UpdateService.downloads(for: merged!)
        try require(groups.count >= 2 && groups.allSatisfy {
            $0.signature.absoluteString == $0.archive.absoluteString + ".sig" &&
            $0.checksum?.absoluteString == $0.archive.absoluteString + ".sha256"
        }, "a source inherited unrelated checksum or signature URLs")
        try require(UpdateService.preferred(gitee: partial, github: gh)?.archiveURL?.host == "github.com",
                    "incomplete preferred channel")
        let next = try release("github.com", "0.2.20", complete: true)
        try require(UpdateService.preferred(gitee: full, github: next)?.version == "0.2.20", "highest version")
        let digest = String(repeating: "ab", count: 32)
        try require(UpdateService.parseDigest("<html>") == nil &&
                    UpdateService.parseDigest("sha256:" + digest) == digest, "digest format")
        print("PASS: complete update assets, versions, architectures, SHA-256 format")
    }

    static func rollback(_ work: URL) async throws {
        let fm = FileManager.default
        let current = work.appendingPathComponent("mock-current.app", isDirectory: true)
        let ready = work.appendingPathComponent("mock-next.app", isDirectory: true)
        try fm.createDirectory(at: current, withIntermediateDirectories: false)
        try Data().write(to: current.appendingPathComponent("original"))
        func original(_ app: URL) -> Bool { fm.fileExists(atPath: app.appendingPathComponent("original").path) }
        do {
            try await UpdateTransaction.replace(target: current, staged: ready) { _ in }
            throw Failed("missing staging accepted")
        } catch is POSIXError {}
        try require(original(current), "failed first exchange lost current")
        try fm.createDirectory(at: ready, withIntermediateDirectories: false)
        do {
            try await UpdateTransaction.replace(target: current, staged: ready) { _ in throw Failed("mock launch") }
            throw Failed("failed launch accepted")
        } catch UpdateTransaction.Failure.startup {}
        try require(original(current) && !original(ready), "rollback did not restore original")
        try await UpdateTransaction.replace(target: current, staged: ready) { target in
            try require(original(ready) && !original(target), "backup missing during launch")
        }
        try require(!fm.fileExists(atPath: ready.path), "confirmed launch did not clean up")
        try fm.createDirectory(at: ready, withIntermediateDirectories: false)
        try Data().write(to: current.appendingPathComponent("original"))
        do {
            try await UpdateTransaction.replace(target: current, staged: ready) { target in
                try fm.moveItem(at: target, to: work.appendingPathComponent("unavailable"))
                throw Failed("mock rollback failure")
            }
            throw Failed("rollback failure was ignored")
        } catch UpdateTransaction.Failure.restore(let backup) {
            try require(original(backup), "backup lost after failed rollback")
        }
        let built = URL(fileURLWithPath: "dist/XPinPerfTest.app")
        if fm.fileExists(atPath: built.path) {
            _ = try UpdateTransaction.validate(built)
        }
        print("PASS: real same-volume exchange, failed staging, launch rollback, backup preservation")
    }
}
extension DeviceCenter {
    func connectFixtures() async {
        for row in pendingDevices { await connectPending(row) }
    }
}
