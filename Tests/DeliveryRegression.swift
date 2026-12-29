import Foundation

extension Regression {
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
