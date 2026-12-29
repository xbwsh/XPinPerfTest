import Foundation

extension Regression {
    static func measurementChecks() throws {
        func sample(_ i: Int, _ w: Double? = nil) -> Sample {
            Sample(id: i, seconds: Double(i), fps: Reading(value: 60, detail: ""), fpsRevision: 1,
                   cpu: .disabled, power: Reading(value: w, detail: w == nil ? "电池未刷新" : "电池放电"),
                   capturedAt: Date(timeIntervalSince1970: 1000 + Double(i)))
        }
        func recording(_ rows: [Sample]) -> SampleRecording {
            SampleRecording(platform: "", device: "", deviceModel: "", osVersion: "", application: "",
                            appVersion: "", bundleID: "test.game", startedAt: Date(), samples: rows)
        }

        // A real iPhone update period can extend beyond an entire zoomed
        // viewport. A visual link must not add samples or change the mean.
        var bridge = (0...20).map { sample($0) }
        var tracker = IOSPowerTracker()
        for i in bridge.indices {
            let stamp = i < 20 ? 1000 : 1020
            let watts = i < 20 ? 1 : 3
            let json = #"{"deviceWatts":\#(watts),"powerUpdatedAt":\#(stamp),"powerSequence":\#(i + 1)}"#
            let event = try JSONDecoder().decode(IOSBridge.Event.self, from: Data(json.utf8))
            bridge[i].power = tracker.consume(event, elapsed: Double(i))
            bridge[i].powerUpdatedAt = event.powerUpdatedAt
            bridge[i].powerSequence = event.powerSequence
        }
        let points = bridge.chartPoints(for: \.power)
        let cropped = bridge.chartPoints(for: \.power, visible: 7...13)
        let measured = FrameStatistics(recording(bridge)).powerCadence
        try require(points.map(\.id) == [0, 20] && points.last?.dashedBefore == true &&
                    cropped.map(\.id) == [0, 20] && cropped.last?.dashedBefore == true &&
                    bridge[8].waitingForPowerRefresh && bridge[8].power.value == nil &&
                    measured.valid == 2 && measured.average == 2 && measured.refresh == 20,
                    "normal iPhone refresh failed to link or affected actual watts")
        let inside = FrameStatistics(recording(bridge), range: 7...13).powerCadence
        try require(inside.valid == 0 && inside.average == nil &&
                    Array(bridge.dropLast()).chartPoints(for: \.power).count == 1,
                    "estimated an unfinished or selected battery snapshot")
        var live = RecordingTimeline()
        for row in bridge.dropLast() {
            live.append(row)
            try require(live.metrics.displayedPower?.value == 1 && live.metrics.displayedPower?.detail == row.power.detail,
                        "iPhone watts or wait status lost before refresh")
        }
        try require(live.visible.last?.power.value == nil && live.metrics.all.power.count == 1 &&
                    live.metrics.summary(live.visible[1...]).power.average == nil,
                    "displayed watts leaked into recorded values or selection")
        live.setDualCell(true)
        try require(live.metrics.displayedPower?.value == 2, "held power ignored dual-cell scaling")
        live.setDualCell(false)
        _ = live.apply(.delete(0...0))
        try require(live.metrics.displayedPower?.value == nil, "held a deleted snapshot")
        _ = live.apply(.undo)
        try require(live.metrics.displayedPower?.value == 1, "undo lost held watts")
        live.append(bridge[20])
        try require(live.metrics.displayedPower?.value == 3 && live.metrics.all.power.average == 2 &&
                    live.metrics.powerCadence.valid == 2, "new snapshot did not replace held watts")
        live.clear()
        try require(live.metrics.displayedPower == nil, "held power survived reset")

        // Older iPhones can repeat a discharge value without an UpdateTime.
        // A repeated value is safe to display, but cannot date a chart point.
        var legacyTracker = IOSPowerTracker()
        for (i, watts) in [2.5, 2.5, 3.0].enumerated() {
            let json = #"{"deviceWatts":\#(watts)}"#
            let event = try JSONDecoder().decode(IOSBridge.Event.self, from: Data(json.utf8))
            var row = sample(i)
            row.power = legacyTracker.consume(event, elapsed: Double(i))
            live.append(row)
            try require(live.metrics.displayedPower?.value == watts && !row.waitingForPowerRefresh,
                        "legacy iPhone display or refresh status incorrect")
        }
        try require(live.visible[1].power.value == nil && live.metrics.all.power.count == 2 &&
                    live.metrics.powerCadence.refresh == nil, "duplicate legacy watts counted as a refresh")
        var oldData = bridge
        for i in 1..<20 { oldData[i].power.unchangedDischarge = nil }
        try require(oldData.chartPoints(for: \.power).last?.dashedBefore == true, "old snapshot record not linked")
        for fault in 0...12 {
            var interrupted = bridge
            switch fault {
            case 0: interrupted[12].wirelessGap = true
            case 1: interrupted[12].power = Reading(detail: "电池诊断暂不可用")
            case 2: interrupted[12].power = Reading(detail: "充电中", batteryFlowWatts: 1.5)
            case 3: interrupted[12].powerUpdatedAt = 999
            case 4: interrupted[12].followsCut = true
            case 5: interrupted[12].delivery = DeliveryInfo(source: "iOS", disconnected: true)
            case 6: interrupted[12].delivery = DeliveryInfo(source: "iOS", missing: 1)
            case 7: interrupted[12].applicationPID = 400
            case 8: interrupted[20].powerUpdatedAt = 1000
            case 9: interrupted[12].powerUpdatedAt = nil
            case 10: interrupted.removeSubrange(10...13)
            case 11: interrupted[12].power.unchangedDischarge = false
            default: interrupted[12].delivery = DeliveryInfo(source: "iOS", frameOnly: true)
            }
            try require(interrupted.chartPoints(for: \.power).last?.dashedBefore == false,
                        "bridged iPhone power discontinuity \(fault)")
            // A change of PID, a later endpoint or an array slice alone
            // doesn't invalidate an otherwise identical battery snapshot.
            let expectedWatts: Double? = [7, 8, 10].contains(fault) ? 1 : nil
            var index = MetricIndex()
            for row in interrupted.prefix(14) { index.append(row) }
            try require(index.displayedPower?.value == expectedWatts, "wrong power after interruption \(fault)")
        }
        var rows = (0...20).map { sample($0, $0.isMultiple(of: 20) ? 4 : nil) }
        for i in rows.indices {
            rows[i].powerUpdatedAt = i < 20 ? 1000 : 1020
            rows[i].powerSequence = UInt64(i)
        }
        rows[0].power.appleBattery = AppleBattery(currentMA: -1000, voltageMV: 4000, capacityMAH: nil)
        rows[1].power.value = 4 // Legacy helper with a repeated snapshot.
        var frameOnly = sample(21)
        frameOnly.delivery = .init(source: "only", frameOnly: true)
        rows.append(frameOnly)
        var timeline = RecordingTimeline()
        rows.forEach { timeline.append($0) }
        let cadence = timeline.metrics.powerCadence
        try require(cadence.valid == 2 && cadence.total == 21 && cadence.stale == 19 && cadence.refresh == 20 &&
                    cadence.readings == 2 && cadence.average == 4 && cadence.validPercent == 200.0 / 21,
                    "battery polling was mistaken for a refresh")
        let short = FrameStatistics(recording(rows), range: 1...19).powerCadence
        try require(short.refresh == nil && short.total == 19 && short.valid == 1, "selection leaked timestamps")
        let snapshots = PowerVerification.apple(recording(rows), from: 1000, to: 1021)
        try require(snapshots.appCount == 2 && snapshots.appWatts == 4 && snapshots.referenceWatts == nil &&
                    snapshots.conversionErrorWatts == 0, "iOS conversion or distinct updates incorrect")
        let noSnapshot = PowerVerification.apple(recording(rows), from: 1002, to: 1018)
        try require(noSnapshot.appWatts == nil && noSnapshot.appCount == 0, "borrowed stale iOS watts")
        _ = timeline.apply(.delete(8...12))
        try require(timeline.metrics.powerCadence.refresh == nil, "refresh crossed a cut")
        _ = timeline.apply(.undo)
        try require(timeline.metrics.powerCadence.refresh == 20, "undo lost real update timestamps")

        func battery(_ time: String, _ i: Int, plug: Int = 0) -> String {
            "Current time: 2026-12-26 11:01:\(time)\nchargingStatus: 0\npluggedType: \(plug)\nvoltage: 4000000\npresent: 1\nnowCurrent: \(i)\n"
        }
        var units = BatteryUnits()
        let a = battery("52.027", -500)
        let single = HarmonySampler.powerBatch("XPIN_ZONE=+0800\n" + a, units: &units)
        let next = HarmonySampler.powerBatch("XPIN_ZONE=+0800\n" + battery("53.027", -1500), units: &units)
        try require(single.value == 2 && next.value == 6 && single.batteryPolls?.count == 1 &&
                    next.batteryPolls?.count == 1 &&
                    (next.batteryPolls?.first?.at ?? 0) - (single.batteryPolls?.first?.at ?? 0) == 1,
                    "Harmony single reads lost device timestamps or averaged adjacent ticks")
        var harmonyCadence = PowerCadence()
        for (i, reading) in [single, next].enumerated() {
            var item = sample(i)
            item.power = reading
            harmonyCadence.add(item)
        }
        try require(harmonyCadence.readPeriod == 1 && harmonyCadence.readings == 2 && harmonyCadence.average == 4,
                    "Harmony card did not report one measured reading per second")
        let first = "XPIN_ZONE=+0800\n" + a + "XPIN_BATTERY_NEXT\n"
        let b = battery("52.448", -1500)
        let pair = HarmonySampler.powerBatch(first + b, units: &units)
        try require(pair.value == 4 && pair.batteryPolls?.map(\.watts) == [2,6], "Harmony measured pair lost")
        let duplicate = HarmonySampler.powerBatch(first + a, units: &units)
        let late = HarmonySampler.powerBatch(first + battery("54.100", -1500), units: &units)
        let external = HarmonySampler.powerBatch(first + battery("52.540", -1000, plug: 1), units: &units)
        let noClock = HarmonySampler.powerBatch(a, units: &units)
        let missing = HarmonySampler.powerBatch(first + battery("52.540", 0), units: &units)
        try require(duplicate.batteryPolls?.count == 1 && late.value == 6 && late.batteryPolls?.count == 1 &&
                    external.value == nil && external.batteryPolls == nil && noClock.value == 2 &&
                    noClock.batteryPolls == nil && missing.value == 2 && missing.batteryPolls?.count == 1,
                    "Harmony paired stale, external, invalid or unstamped measurements")
        var revised = pair.rawPower!.resolved(microamps: true)
        revised.retainPolls(from: pair, microamps: true)
        try require(revised.value == 0.004 && revised.batteryPolls?.map(\.watts) == [0.002,0.006],
                    "unit revision lost a Harmony observation")

        let header = "currentNow,fps,fpsJitters,refreshrate,timestamp,voltageNow,\n"
        let intervals = (0..<119).map { Int64(16_666_000 + $0) }
        func row(_ span: ArraySlice<Int64>, _ ms: Int64) -> String {
            let times = span.map(String.init).joined(separator: ";;")
            return "-1000,\(span.count + 1),\(times),60,\(ms),4000000,\n"
        }
        let sp = SmartPerf(header + row(intervals.prefix(59), 1_700_000_000_000) +
                            row(intervals.suffix(59), 1_700_000_001_000))
        var changed = intervals
        changed[21] = 100_000_000
        changed[59] = 500_000_000 // SmartPerf did not report this interval.
        let result = sp.pairedLow(changed)
        try require(result.appIntervalsNS.count == 118 && result.referenceIntervalsNS.count == 118 &&
                    result.appFPS != nil && result.appFPS != result.referenceFPS &&
                    !result.appIntervalsNS.contains(500_000_000) && sp.polls.count == 2,
                    "SmartPerf matched by value or filled a missing second boundary")
        try require(sp.pairedLow(intervals + intervals).referenceFPS == nil &&
                    SmartPerf(header + "-1000,61,1000;;1000,60,1700000000000,4000000,").batches.isEmpty &&
                    LowVerification.sortedLow(Array(intervals.prefix(99))) == nil,
                    "ambiguous SmartPerf group or too few intervals accepted")

        var local: [Sample] = [], ref: [BatteryPoll] = []
        for i in 0..<5 {
            var s = sample(i, 4)
            s.power.batteryPolls = [.init(clock: .harmonyEpoch, at: 1000 + Double(i), watts: 4)]
            local.append(s)
            ref.append(.init(clock: .harmonyEpoch, at: 1000.2 + Double(i), watts: 4.1))
        }
        func compare(_ r: [Sample], _ p: [BatteryPoll]) -> PowerVerification {
            PowerVerification.compare(recording(r), reference: p, clock: .harmonyEpoch)
        }
        let match = compare(local, ref)
        try require(match.appCount == 5 && match.appWatts == 4 && match.referenceWatts == 4.1 &&
                    abs((match.maxSkewMS ?? 0) - 200) < 0.001, "power matching missed or reused an observation")
        try require(compare(local, [ref[0], ref[0], ref[1]]).appWatts == nil &&
                    compare(local, ref.map { BatteryPoll(clock: .harmonyEpoch, at: $0.at + 0.25, watts: 4) }).appWatts == nil,
                    "stale or unsynchronized readings accepted")
        local[3].wirelessGap = true
        try require(compare(local, ref).referenceWatts == nil, "joined disconnected battery measurements")

        let legacy = Data(#"{"scope":"全系统图形计数器","method":"test","bundle":"game","seconds":2,"appFPS":30,"referenceFPS":60,"note":""}"#.utf8)
        let old = try JSONDecoder().decode(FrameVerification.self, from: legacy)
        try require(old.low == nil && old.power == nil && old.instruments == nil, "old checks must remain readable")
        try instrumentChecks(sample(0))
        print("PASS power cadence, measured Harmony polling, SmartPerf batch edges, sparse iOS data, Instruments import")
    }

    private static func instrumentChecks(_ sample: Sample) throws {
        var s = sample
        s.applicationPID = 42
        s.applicationExecutable = "Game"
        let target = try AppleReference.Target(fingerprint: AppleReference.fingerprint("wifi:ABC"), samples: [s])
        let toc = """
        <trace-toc><run number="1"><info><target><device platform="iOS" uuid="abc"/><process pid="42"/></target></info>
        <processes><process pid="42" path="/dir/Game.app/Game"/></processes>
        <data><table schema="SystemPowerUsageLevel"/></data></run></trace-toc>
        """
        func inspect(_ xml: String) throws -> AppleReference.Table {
            try AppleReference.inspect(Data(xml.utf8), target: target)
        }
        let table = try inspect(toc)
        try require((try? inspect(toc.replacingOccurrences(of: "abc", with: "other"))) == nil &&
                    (try? inspect(toc.replacingOccurrences(of: "42", with: "43"))) == nil &&
                    (try? inspect(toc.replacingOccurrences(of: "app/Game", with: "app/Other"))) == nil &&
                    (try? inspect("<!DOCTYPE anything>" + toc)) == nil,
                    "wrong phone, process or unsafe document accepted")
        let power = """
        <trace-query-result><node xpath="//trace-toc[1]/run[1]/data[1]/table[1]">
        <row><start-time>0</start-time><duration>1000000000</duration><percent-per-hour>10</percent-per-hour></row>
        <row><start-time>1000000000</start-time><duration>2000000000</duration><percent-per-hour>4</percent-per-hour></row>
        <row><start-time>3000000000</start-time><duration>2000000000</duration><percent-per-hour>0</percent-per-hour></row>
        </node></trace-query-result>
        """
        let report = try AppleReference.parse(Data(power.utf8), table: table, target: target)
        try require(report.count == 2 && report.excluded == 1 && report.coveredSeconds == 3 &&
                    report.percentPerHour == 6 && report.recordingWatts == nil, "energy units or duration weighting incorrect")
        var frames = "<trace-query-result><node xpath=\"//trace-toc[1]/run[1]/data[1]/table[1]\">"
        for i in 0...103 {
            let pid = i == 50 ? 41 : 42
            let duration = i == 0 ? "<duration id=\"1\">20000000</duration>" : "<duration ref=\"1\"/>"
            frames += "<row><start-time>\(i * 20_000_000)</start-time>\(duration)<narrative fmt=\"Surface 1, Game (\(pid)):Frame \(i)\"/><display-event-name>Display</display-event-name></row>"
        }
        frames += "</node></trace-query-result>"
        let game = try AppleReference.parse(Data(frames.utf8), table: .init(kind: .game, index: 1, started: ""), target: target)
        try require(game.lowFPS == 50 && game.count == 101 && game.outputs == nil, "foreign app surface became a long game frame")
        let gameTables = try inspect(toc.replacingOccurrences(of: #"<table schema="SystemPowerUsageLevel"/>"#,
            with: #"<table schema="displayed-surfaces-interval"/><table schema="metal-io-surface-access"/>"#))
        try require(gameTables.metalIndex == 2, "missing Metal table")
        func schema(_ name: String, _ columns: [String]) -> String {
            let body = columns.map { "<col><mnemonic>\($0)</mnemonic></col>" }.joined()
            return "<schema name=\"\(name)\">\(body)</schema>"
        }
        let end = "</node></trace-query-result>"
        var display = #"<trace-query-result><node xpath="//trace-toc[1]/run[1]/data[1]/table[1]">"#
        display += schema("displayed-surfaces-interval",
            ["start", "duration", "category", "event-label", "direct-to-display", "cpu-to-display-latency"])
        var metal = #"<trace-query-result><node xpath="//trace-toc[1]/run[1]/data[1]/table[2]">"#
        metal += schema("metal-io-surface-access", ["timestamp", "process", "pid", "surface-id", "width", "height", "access-type"])
        for n in 1...105 {
            let time = n * 20_000_000
            display += """
            <row><start-time>\(time)</start-time><duration>20000000</duration><display-event-name>Display</display-event-name>
            <narrative fmt="Direct to Display (Surface 70, Game (42):Frame \(n):Surface 11)"/>
            <boolean>\(n == 5 ? 0 : 1)</boolean><duration>10000000</duration></row>
            """
            guard n <= 15 else { continue }
            let entry = """
            <row><start-time>\(time - (n == 3 ? 11_000_000 : 1_000_000))</start-time>
            <process fmt="Game (42)"/><uint64>\(n == 1 ? 41 : 42)</uint64><uint64>\(n == 2 ? 70 : 11)</uint64>
            <uint32>\(n <= 12 ? 2122 : 1800)</uint32><uint32>976</uint32><uint32>\(n == 4 ? 0 : 1)</uint32></row>
            """
            metal += entry
            if n == 6 { metal += entry }
        }
        let input = Data((display + end).utf8)
        let reportWithSizes = try AppleReference.parse(input, table: gameTables, target: target, metal: Data((metal + end).utf8))
        try require(reportWithSizes.count == 104 && reportWithSizes.outputs?.map(\.frames) == [6, 3] &&
                    reportWithSizes.outputs?.map(\.size.width) == [2122, 1800], "incorrect display/Metal frame association")
        let malformed = try AppleReference.parse(input, table: gameTables, target: target, metal: Data("<invalid/>".utf8))
        try require(malformed.outputs == nil && malformed.lowFPS == 50, "optional Metal data invalidated frame comparison")
    }
}
