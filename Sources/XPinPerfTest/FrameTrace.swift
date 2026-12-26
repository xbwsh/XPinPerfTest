import Foundation
import XPinCore

/// A single user-requested trace, never a source for the recording itself.
enum FrameTrace: Sendable {
    struct Counter: Codable, Sendable {
        let at: Double
        let fps: Double
    }
    case perfetto(Data, pid: Int)
    case hiTrace(String, pid: Int, smart: String? = nil)
    case coreAnimation([Counter])

    static func capture(_ device: TestDevice, bundle: String, adb: ADB?, hdc: HDC?, ios: IOSBridge?) async throws -> Self {
        switch device.platform {
        case .android:
            guard let adb, let serial = device.hardwareSerial, !serial.isEmpty, device.transportID != nil else {
                throw CommandError.failed("请先确认 Android 设备和传输通道")
            }
            let client = adb.pinned(to: device)
            let identity = "getprop ro.serialno\npidof " + ADB.quote(bundle)
            let check = { () async throws -> Int in
                let text = try await client.shell(device.id, identity)
                let parts = text.split(whereSeparator: \.isWhitespace)
                guard parts.count == 2, parts[0] == serial, let pid = Int(parts[1]), pid > 0 else {
                    throw CommandError.failed("无法确认 Android 设备或目标应用进程，请保持游戏在前台")
                }
                return pid
            }
            let pid = try await check()
            // The fixed duration also limits the producer if the client goes away.
            let config = """
            buffers { size_kb: 8192 fill_policy: RING_BUFFER }
            data_sources { config { name: "android.surfaceflinger.frametimeline" } }
            data_sources { config { name: "linux.ftrace" ftrace_config {
              ftrace_events: "ftrace/print" atrace_categories: "gfx"
            } } }
            duration_ms: 5000
            """
            let power = """

            data_sources { config { name: "android.power" android_power_config {
              battery_poll_ms: 500
              battery_counters: BATTERY_COUNTER_CURRENT
              battery_counters: BATTERY_COUNTER_VOLTAGE
            } } }
            """
            func record(_ text: String) async throws -> String {
                let command = "printf '%s' " + ADB.quote(text) + " | perfetto --txt -c - -o - 2>/dev/null | base64"
                let output = try await client.shell(device.id, command, timeout: 19)
                try Task.checkCancellation()
                guard try await check() == pid else { throw CommandError.failed("Android 应用进程已切换，已放弃核验") }
                return output
            }
            var output = try await record(config + power)
            // Old text-proto parsers reject BATTERY_COUNTER_VOLTAGE, producing
            // no bytes. Retry without that optional producer only in this case.
            if output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                output = try await record(config)
            }
            // Android base64 wraps long lines. Remove only line endings so an
            // error or banner from the remote shell cannot become trace data.
            guard output.utf8.count < 16 * 1024 * 1024,
                  let data = Data(base64Encoded: Data(output.utf8.filter { $0 != 10 && $0 != 13 })),
                  !data.isEmpty else {
                throw CommandError.failed("未获取 Perfetto 轨迹，请检查系统是否支持 FrameTimeline")
            }
            return .perfetto(data, pid: pid)
        case .harmonyOS:
            guard let hdc, HDC.validBundle(bundle), let serial = device.hardwareSerial else {
                throw CommandError.failed("请先确认鸿蒙设备和目标应用")
            }
            let check = { () async throws -> Int in
                let text = try await hdc.shell(device.id, "pidof \(bundle)\necho\nbm get -u")
                guard HDC.identity(from: text) == serial,
                      let first = text.split(whereSeparator: \.isNewline).first,
                      let pid = Int(first.trimmingCharacters(in: .whitespaces)), pid > 0 else {
                    throw CommandError.failed("无法确认鸿蒙设备或目标进程，请保持游戏在前台")
                }
                return pid
            }
            let pid = try await check()
            async let smart = smartPerf(hdc, device: device, bundle: bundle)
            let text = (try? await hdc.shell(device.id, "hitrace -t 5 -b 32768 --trace_clock mono graphic | grep -E 'GAS::ReceiveRSLayerInfo,|RsDebug surfaceHandler.*AcquireBuffer success|LOST [0-9]+ EVENTS|entries-in-buffer'", timeout: 26)) ?? ""
            let csv = await smart
            try Task.checkCancellation()
            guard try await check() == pid else { throw CommandError.failed("鸿蒙应用进程已切换，已放弃核验") }
            guard (!text.isEmpty || csv != nil), text.utf8.count <= 8 * 1024 * 1024 else {
                throw CommandError.failed("HiTrace 没有返回可分析的图形轨迹")
            }
            return .hiTrace(text, pid: pid, smart: csv)
        case .iPhone:
            guard let ios else { throw CommandError.failed("iPhone 诊断服务不可用") }
            let text = try await Subprocess.run(ios.executable, ["graphics-check", device.id], timeout: 21)
            struct Graphics: Decodable { let samples: [Counter] }
            let response = try JSONDecoder().decode(Graphics.self, from: Data(text.utf8))
            return .coreAnimation(response.samples)
        }
    }

    /// This short foreground invocation never touches a user's daemon session
    /// or default report. Use a private directory and only clean up our CSV.
    private static func smartPerf(_ hdc: HDC, device: TestDevice, bundle: String) async -> String? {
        // Some device shells do not pipe the CLI help reliably. Inspect
        // the response on the Mac, without starting a default collection.
        guard let help = try? await hdc.shell(device.id, "SP_daemon --help", timeout: 3),
              help.contains("-OUT"), help.contains("-PKG"), !Task.isCancelled else { return nil }
        let dir = "/data/local/tmp/xpin_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let command = """
        umask 077
        mkdir \(dir) || exit 1
        trap 'rm -f \(dir)/data.csv; rmdir \(dir)' EXIT
        SP_daemon -N 6 -PKG \(bundle) -f -p -OUT \(dir)/data.csv >/dev/null 2>&1
        cat \(dir)/data.csv
        """
        guard let s = try? await hdc.shell(device.id, command, timeout: 15), !s.isEmpty,
              s.utf8.count < 256 * 1024 else { return nil }
        return s
    }
}
