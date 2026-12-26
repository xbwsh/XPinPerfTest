import Foundation

/// Opt-in test. Only run against a connected, verified Android test device.
/// Arguments: adb, device, expected serial, running game package, worker dex.
@main struct LiveBuffer {
    static func main() async throws {
        setbuf(stdout, nil)
        let args = CommandLine.arguments
        guard args.count == 6 else { throw CommandError.failed("Expected adb device serial package catalog.zip") }
        let base = ADB(executable: URL(fileURLWithPath: args[1]))
        let server = base.diagnosticServer
        do {
            let session = try await server.start()
            let device = TestDevice(id: args[2], state:"device", transport:"Wi-Fi", adbSessionID:session)
            let adb = base.pinned(to: device)
            _ = try await adb.run(["connect",args[2]])
            if ProcessInfo.processInfo.environment["XPIN_TEST_DASHBOARD"] == "1" {
                try await dashboard(args, adb, device)
            } else {
                try await test(args, adb)
            }
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }

    @MainActor static func dashboard(_ args: [String], _ adb: ADB, _ device: TestDevice) async throws {
        let id = args[2]
        func verify() async throws {
            let serial = try await adb.shell(id,"getprop ro.serialno")
            guard serial.trimmingCharacters(in: .whitespacesAndNewlines) == args[3] else { throw CommandError.failed("Device mismatch") }
        }
        try await verify()
        func transport() async throws -> Int {
            let output = try await adb.run(["devices","-l"])
            for line in output.split(whereSeparator: \.isNewline) {
                let fields = line.split(whereSeparator: \.isWhitespace)
                if let first = fields.first, first == id, let field = fields.first(where: { $0.hasPrefix("transport_id:") }),
                   let n = Int(field.dropFirst("transport_id:".count)) { return n }
            }
            throw CommandError.failed("missing transport")
        }
        var target = device
        target.transportID = try await transport()
        target.hardwareSerial = args[3]
        let monitor = Monitor(device: target, adb: adb, ios: nil)
        monitor.recorderArchive = URL(fileURLWithPath: args[5])
        monitor.package = args[4]
        monitor.start()
        defer { monitor.stop() }
        for _ in 0..<100 where monitor.history.count < 3 { try await Task.sleep(for: .milliseconds(100)) }
        guard monitor.history.count >= 3, monitor.history.last?.delivery?.sequence != nil else {
            throw CommandError.failed("Recorder did not start " + monitor.sessionMessage)
        }
        let before = monitor.history.count
        _ = try await adb.run(["disconnect",id])
        for _ in 0..<7 { monitor.missedScan(complete: true, background: false) }
        guard monitor.running, monitor.connection == .checking else { throw CommandError.failed("early disconnect") }
        try await Task.sleep(for: .seconds(7))
        _ = try await adb.run(["connect",id])
        try await verify()
        target.transportID = try await transport()
        guard monitor.recovery?.accepts(target, session: target.adbSessionID, transport: target.transportID) == true else {
            throw CommandError.failed("pin check")
        }
        monitor.confirm(target, adb: adb)
        for _ in 0..<100 where monitor.history.count < before + 9 { try await Task.sleep(for: .milliseconds(100)) }
        monitor.stop()
        try await Task.sleep(for: .seconds(3))
        let recording = monitor.exportRecording
        let stats = FrameStatistics(recording)
        let samples = recording.samples
        let seq = samples.compactMap { $0.delivery?.sequence }
        let powers = samples.compactMap { $0.power.value }
        print("Dashboard", seq, "frames", stats.intervals.count, "power", powers.count, "distinct", Set(powers).count,
              "windows lost",stats.transport.lostWindows, "missing",stats.transport.missing)
        guard seq == Array(0..<samples.count), samples.count >= before + 8,
              !powers.isEmpty, !stats.intervals.isEmpty, stats.transport.missing == 0 else {
            throw CommandError.failed("invalid live dashboard result")
        }
        try FrameExport.full.write(recording, to: URL(fileURLWithPath: ".build/wifi-dashboard.xlsx"))
    }

    static func test(_ args: [String], _ adb: ADB) async throws {
        let id = args[2]
        let serial = try await adb.shell(id,"getprop ro.serialno")
        guard serial.trimmingCharacters(in: .whitespacesAndNewlines) == args[3] else { throw CommandError.failed("Device mismatch") }
        let worker = AndroidRecorder(package: args[4], layer: nil)
        do {
            let origin = try await worker.start(adb, id, archive: URL(fileURLWithPath: args[5]), metrics: [])
            var ring = DeviceRing(token: worker.token, origin: origin)
            var frames = 0, recovered = 0, power = 0, lost = 0
            let outage = ProcessInfo.processInfo.environment["XPIN_LONG_OUTAGE"] == "1" ? 115 : 7
            for pause in [2, 1, outage, 1, 1] {
                if pause == outage {
                    let files = try await adb.shell(id, "cd \(worker.path) && ls -A")
                    let names = Set(files.split(whereSeparator: \.isWhitespace).map(String.init))
                    guard names == ["ready", "worker.zip"] else {
                        throw CommandError.failed("unexpected on-device files: " + files)
                    }
                    _ = try await adb.run(["disconnect",id])
                    print("closed isolated test transport",Date(),ring.next)
                }
                try await Task.sleep(for: .seconds(pause), tolerance: .milliseconds(20))
                if pause == outage {
                    print("starting reconnect", Date())
                    _ = try await adb.run(["connect",id])
                    let identity = try await adb.shell(id,"getprop ro.serialno")
                    guard identity.trimmingCharacters(in:.whitespacesAndNewlines) == args[3] else {
                        throw CommandError.failed("Device changed during test")
                    }
                    print("reconnected verified transport",Date())
                }
                let sent = ProcessInfo.processInfo.systemUptime
                let payload = try await worker.pull(adb,id,from:ring.next,metrics:[])
                let delay = ProcessInfo.processInfo.systemUptime - sent
                let rows = try ring.decode(payload, revision: 0, offset: 0, latency: delay)
                let duplicates = try ring.decode(payload, revision: 0, offset: 0, latency: delay)
                guard duplicates.isEmpty else { throw CommandError.failed("duplicate") }
                print("pause",pause,"received",rows.count,"rtt",delay,Date())
                for row in rows {
                    let n = row.frameIntervalsNS?.count ?? 0
                    let gap = row.batchInfo?.lost ?? 0
                    frames += n
                    lost += gap
                    if row.delivery?.recovered == true { recovered += 1 }
                    if row.power.value != nil { power += 1 }
                    print(row.delivery?.sequence ?? -1,row.seconds,n,row.fps.value ?? -1,row.power.value ?? -1,gap)
                    guard row.cpu.value == nil, row.batteryCelsius == nil, row.delivery?.missing == 0 else {
                        throw CommandError.failed("optional source or missing packet at \(row.delivery?.sequence ?? -1), lost \(row.delivery?.missing ?? -1)")
                    }
                }
            }
            print("packets",ring.next,"frames",frames,"recovered",recovered,"power",power,"lost windows",lost)
            guard ring.next >= outage + 3, recovered >= outage - 2, frames > 0, power > 0 else { throw CommandError.failed("insufficient data") }
        } catch {
            await worker.stop(adb,id)
            throw error
        }
        await worker.stop(adb,id)
        try await Task.sleep(for:.seconds(3))
        let status = try await adb.shell(id,"[ -d \(worker.path) ] && echo EXISTS || echo CLEAN")
        print(status)
        guard status.contains("CLEAN") else { throw CommandError.failed("worker cleanup") }
    }
}
