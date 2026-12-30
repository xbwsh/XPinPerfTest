import Foundation

extension Regression {
    static func hardwareChecks() throws {
        try require(AndroidRecorder.flags([]) == "b" && AndroidRecorder.flags([.cpu, .temperature]) == "bct" &&
                    AndroidRecorder.flags([.hardware]) == "bch" && AndroidRecorder.flags([.temperature, .hardware]) == "bcth" &&
                    AndroidHardware.command(package: "bad;name") == nil, "opt-in recorder flags and target validation")
        var decoder = AndroidCounters()
        func sample(_ i: Int, birth: Int = 515) -> String {
            """
            status: 3
            voltage: 4000
            XPIN_CURRENT=-500000
            cpu \(i*50) 0 \(i*10) \(i*130) \(i*10) 0 0 0 5 0
            XPIN_CORE=0 \(i*40) 0 \(i*10) \(i*50) 0
            XPIN_CORE=2 1 0 2 \(i*100) 0
            XPIN_KHZ=2 2345600
            XPIN_PROC=321 \(birth) \(i*12) \(i*8)
            XPIN_RSS_KB=1048576
            XPIN_GPU_PERCENT=0 %
            XPIN_GPU_HZ=740000000
            XPIN_GPU_MC=45300
            XPIN_GPU_MC=52100
            """
        }
        let a = decoder.read(sample(1), details: true, time: 0)
        let b = decoder.read(sample(2), details: true, time: 1)
        try require(a.cpu.value == nil && a.hardware?.appCPU == nil && a.hardware?.coreUsage.isEmpty == true &&
                    abs((b.cpu.value ?? 0) - 30) < 0.0001 && b.hardware?.appCPU == 10 && b.hardware?.rssMiB == 1024 &&
                    b.hardware?.coreUsage == [0:50, 2:0] && b.hardware?.coreMHz[2] == 2345.6 &&
                    b.hardware?.gpuMHz == 740 && b.hardware?.gpuUsage == 0 && b.hardware?.gpuCelsius == 52.1,
                    "normalized main process, sparse cores, units and GPU readings")
        let changed = decoder.read(sample(3, birth: 999), details: true, time: 2)
        try require(changed.hardware?.appCPU == nil && changed.hardware?.coreUsage[0] == 50, "PID reuse crossed baselines")
        let missing = decoder.read("cpu 1 2 3 4 bad 6\nXPIN_GPU_HZ=600\nXPIN_GPU_MC=42\nXPIN_KHZ=0 NaN\nXPIN_GPU_PERCENT=102 %",
                                   details: true, time: 3)
        try require(missing.cpu.value == nil && missing.hardware?.coreMHz.isEmpty == true && missing.hardware?.gpuMHz == nil &&
                    missing.hardware?.gpuUsage == nil && missing.hardware?.gpuCelsius == nil, "invalid node units or denied reads")
        let restart = decoder.read(sample(5), details: true, time: 4)
        let stall = decoder.read(sample(10), details: true, time: 9)
        try require(restart.cpu.value == nil && restart.hardware?.coreUsage.isEmpty == true &&
                    stall.hardware?.appCPU == nil && stall.cpu.value == nil, "hardware gap invalidates delta readings")
        var ring = DeviceRing(token: "T", origin: 1_000_000_000)
        let packets = (0..<4).map { i -> String in
            let prefix = i == 2 ? "XPIN_RESUMED=1\n" : ""
            let bytes = Data((prefix + sample(i+1)).utf8).base64EncodedString()
            return "XP1|T|\(i)|\((1+i)*1_000_000_000)|bch|\(bytes)||end"
        }
        let rows = try ring.decode((["XPHEAD T 3"] + packets + ["XPEND"]).joined(separator: "\n"),
                                   revision: 0, offset: 0, latency: 0.3)
        try require(rows.map { $0.hardware?.appCPU } == [nil,10,nil,10] && rows[1].delivery?.recovered == true &&
                    rows[1].power.value == 2 && rows[1].cpuRequested == true, "Android ring lost counters, power or resume boundary")
        let restored = try JSONDecoder().decode(Sample.self, from: JSONEncoder().encode(rows[1]))
        try require(restored.hardware?.coreUsage[0] == 50 && restored.hardware?.gpuCelsius == 52.1, "hardware not archived")
        print("PASS opt-in Android CPU cores, process identity, GPU, RSS, invalid data, ring and Codable")
    }

    static func inboxChecks() throws {
        let inbox = SampleInbox<Int>()
        for i in 0...10 { inbox.send(i, acquired: Double(i), now: 10) }
        for i in 0...10 {
            let item = inbox.next(now: 10)
            try require(item?.sequence == i && item?.value == i && item?.lost == 0, "burst reordered")
        }
        for i in 0...124 { inbox.send(i, acquired: Double(i) + 20, now: Double(i) + 20) }
        let oldest = inbox.next(now: 144)
        try require(oldest?.value == 5 && oldest?.lost == 5 && inbox.next(now: 144)?.lost == 0,
                    "120 s expiry missed or counted twice")
        inbox.send(10, acquired: nil, reset: true, now: 145)
        inbox.send(99, acquired: 145, now: 145)
        try require(inbox.next(now: 145)?.value == 10 && inbox.next(now: 145)?.sequence == 0 &&
                    inbox.next(now: 145) == nil, "reset let an old batch through")
        for i in 0...120 { inbox.send(i, acquired: 200 + Double(i)/10, now: 212) }
        try require(inbox.next(now: 212)?.value == 1 && inbox.next(now: 332) == nil, "count/time limits")
        inbox.finish()
        try require(!inbox.send(20, acquired: 333, now: 333), "write after shutdown")
        print("PASS: 10s backlog, 120s expiry and row limit, ordered reset and shutdown")
    }

    static func deliveryChecks() throws {
        try inboxChecks()
        var tracker = IOSPowerTracker()
        func power(_ json: String, _ time: Double) throws -> Double? {
            let event = try JSONDecoder().decode(IOSBridge.Event.self, from: Data(json.utf8))
            return tracker.consume(event, elapsed: time).value
        }
        try require(try power(#"{"deviceWatts":2,"powerUpdatedAt":10}"#, 0) == 2 &&
                    power(#"{"deviceWatts":2,"powerUpdatedAt":10,"powerSequence":2}"#, 1) == nil &&
                    power(#"{"deviceWatts":3,"powerUpdatedAt":9}"#, 2) == nil &&
                    power(#"{"deviceWatts":2,"powerUpdatedAt":11}"#, 3) == 2,
                    "iOS battery snapshot freshness")
        tracker = IOSPowerTracker()
        try require(try power(#"{"deviceWatts":2}"#, 0) == 2 &&
                    power(#"{"deviceWatts":2}"#, 1) == nil &&
                    power(#"{"deviceWatts":3}"#, 2) == 3, "legacy battery snapshot fallback")
        let normal = Reading(value: 60, detail: "device", layer: "app")
        func make(_ time: Int, valid: Bool = true) -> Sample {
            let value = valid ? normal : Reading(detail: "缺测", layer: "app")
            return Sample(id: time, seconds: Double(time), fps: value, fpsRevision: 0,
                          cpu: value, power: value, batchInfo: FrameBatchInfo(source: "clock"),
                          delivery: DeliveryInfo(source: "HDC"))
        }
        var queue = DeliveryQueue()
        var report = TransportReport()
        var late = make(5)
        late.delivery?.missing = 5
        report.add(late, after: nil)
        try require(report.missing == 5, "initial backlog loss ignored")
        try require(queue.offer(make(25)).count == 1 && queue.offer(make(27)).isEmpty, "late window not held")
        let ordered = queue.offer(make(26))
        try require(ordered.map(\.id) == [26,27] && ordered.first?.delivery?.recovered == true,
                    "out of order data failed")
        try require(queue.offer(make(26)).isEmpty && queue.offer(make(29)).isEmpty &&
                    queue.release(force: true).map(\.id) == [29], "duplicate or synthetic 28")
        var prev = make(25)
        prev.batchInfo?.ends = [10_000_000_000]
        var batch = make(27)
        batch.batchInfo?.ends = (1...100).map { 10_000_000_000 + Int64($0) * 20_000_000 }
        batch.frameIntervalsNS = Array(repeating:20_000_000,count:100)
        let split = batch.splitFrames(after: prev)
        try require(split.map(\.seconds) == [26,27] && split.first?.fps.value == 50 &&
                    split.first?.power.value == nil && split.first?.cpu.value == nil &&
                    split.last?.power.value == 60 && split.flatMap { $0.frameIntervalsNS ?? [] } == batch.frameIntervalsNS,
                    "real frames only, never invent power or CPU")
        batch.batchInfo?.breakAt(20)
        try require(batch.splitFrames(after: prev).count == 1, "rebucketed broken window")
        batch.batchInfo = nil
        try require(batch.splitFrames(after: prev).count == 1, "legacy timestamps reconstructed")
        let gap = [make(25), make(26, valid:false), make(27)]
        let chart = gap.chartPoints(for: \.fps)
        try require(chart.count == 2 && chart.last?.dashedBefore == true && chart.last?.startsSegment == true,
                    "short gap bridge must not insert a point")
        var down = gap
        down[1].wirelessGap = true
        try require(down.chartPoints(for: \.fps).last?.dashedBefore == false &&
                    [make(25),make(29)].chartPoints(for: \.fps).last?.dashedBefore == false,
                    "bridged disconnect or long gap")
        let layer = Data("app".utf8).base64EncodedString()
        func packet(_ seq: Int) -> String {
            "XP1|T|\(seq)|\(1_000_000_000 + seq * 1_000_000_000)|b||\(layer),\(10 + seq),\(11 + seq)|end"
        }
        func reply(_ head: Int, _ seq: [Int]) -> String {
            (["XPHEAD T \(head)"] + seq.map(packet) + ["XPEND"]).joined(separator:"\n")
        }
        var retry = CacheRetry()
        for _ in 0..<6 {
            try require(retry.shouldWait(after: CommandError.failed("缓存通道中断")), "transport dropped ring")
        }
        let deadline = retry.deadline
        try require(!retry.shouldWait(after: URLError(.timedOut), now: deadline), "expired cursor")
        try require(retry.received(rows: 2), "recovery refused")
        for n in 1...3 {
            try require(retry.shouldWait(after: CacheReplyError.invalidRecord) == (n < 3), "malformed reply limit")
        }
        var ring = DeviceRing(token:"T",origin:1_000_000_000)
        do {
            _ = try ring.decode(reply(2,[0,2]),revision:0,offset:0,latency:1)
            throw Failed("acknowledged partial cache")
        } catch is CacheReplyError {}
        try require(ring.next == 0, "cursor advanced on incomplete reply")
        let r = try ring.decode(reply(2,[0,2,1,1]),revision:0,offset:0,latency:1)
        try require(r.map(\.seconds) == [0,1,2] && r[1].frameIntervalsNS == [1] && r[2].power.value == nil,
                    "unordered Android cache")
        let repeated = try ring.decode(reply(2,[0,1,2]),revision:0,offset:0,latency:1)
        try require(repeated.isEmpty, "duplicate ring reply")
        var afterSleep = ring
        let diagnostic = Data("XPIN_RESUMED=1\nXPIN_BATTERY_ERROR=timeout\n".utf8).base64EncodedString()
        let wake = "XPHEAD T 3\nXP1|T|3|24000000000|b|\(diagnostic)|\(layer),13,14|end\nXPEND"
        let resumed = try afterSleep.decode(wake, revision: 0, offset: 0, latency: 0.1)
        try require(resumed.count == 1 && resumed[0].seconds == 23 && resumed[0].frameIntervalsNS == [] &&
                    resumed[0].power.value == nil && resumed[0].power.detail.contains("超时") &&
                    resumed[0].delivery?.missing == 0, "resume must preserve elapsed time without synthetic rows or frame overlap")
        let expired = try ring.decode(reply(124,Array(5...124)),revision:0,offset:0,latency:2)
        try require(expired.count == 120 && expired.first?.delivery?.missing == 2 &&
                    expired.first?.frameIntervalsNS == [], "cache rollover failed")
        print("PASS transport jitter, ordering, gap rendering, validated frame buckets, Android retransmit and ring rollover")
    }
}
