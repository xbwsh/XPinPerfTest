import XPinCore
import Foundation

typealias WirelessPeer = XPinCore.WirelessPeer
typealias RetrySchedule = XPinCore.RetrySchedule
typealias LinkProbe = XPinCore.LinkProbe
typealias LinkAvailability = XPinCore.LinkAvailability

extension TestDevice: NamedDevice, ListedTransport {}

extension WirelessPeer {
    var device: TestDevice {
        TestDevice(id: address, state: "device", model: name, transport: "Wi-Fi",
                   platform: platform, hardwareSerial: platform == .iPhone ? nil : serial, modelCode: displayModelCode)
    }
}

extension DeviceCenter {
    enum WirelessStatus: String {
        case ready = "可重连"
        case checking = "检测中"
        case notFound = "未发现"

        var help: String {
            switch self {
            case .ready: return "已检测到无线通道，重连时会核实设备身份。"
            case .checking: return "正在检测无线通道，可以直接尝试重连。"
            case .notFound: return "本次未发现可用的无线通道。唤醒手机后仍可点「无线重连」。"
            }
        }
    }

    // Only show the result of a search. Startup preferences and a local
    // disconnect do not describe the phone's current wireless availability.
    func wirelessStatus(for peer: WirelessPeer, pending: TestDevice?) -> WirelessStatus? {
        let last = availability[peer.id]
        guard !peer.address.isEmpty, hasSearched || last != nil,
              last != .detached, last != .connecting, last != .failed,
              last != .authorization, pending?.state != "unauthorized" else { return nil }
        let status = availabilityFor(peer)
        switch status {
        case .checking: return .checking
        case .changed: return nil // The action and its warning explain the conflict.
        case .unverified: return .notFound
        default: break
        }
        if peer.platform == .android && refreshing { return .checking }
        if let row = discoveredWirelessRow(for: peer, pending: pending) {
            return checkingLinks.contains(row) ? .checking : .ready
        }
        // Core also reports a reachable route as detached while startup is paused.
        if status == .reachable || status == .detached { return .ready }
        if last == .unavailable || last == .waiting || last == .unknown || pending?.transport == "USB" { return .notFound }
        let missing = missingLinks.contains { $0.isWireless && ConnectionHistory.sidebarIdentity($0) == peer.id }
        return missing ? .notFound : nil
    }

    enum WirelessShortcut: String {
        case reconnect = "无线重连"
        case connect = "无线连接"
        case transfer = "转无线"
        case setup = "设置无线"
        case retry = "重试"
        case find = "重新查找"
        case connecting = "连接中"
    }

    // An unprobed address is still a valid hint. Only a verified connection
    // establishes identity, so don't require a separate successful TCP probe.
    func shortcut(for peer: WirelessPeer) -> WirelessShortcut {
        let status = availabilityFor(peer)
        if status == .connecting { return .connecting }
        if peer.address.isEmpty {
            guard let row = sidebarDiscovery.known[peer.id], row.state == "device" else { return .setup }
            if row.isWireless { return .connect }
            return row.transport == "USB" ? .transfer : .setup
        }
        if status == .changed && availability[peer.id] != .reachable {
            return reconnectErrors[peer.id] == nil ? .find : .setup
        }
        return reconnectErrors[peer.id] == nil ? .reconnect : .retry
    }

    func reconnectHint(for peer: WirelessPeer) -> String? {
        let status = availabilityFor(peer)
        if status == .changed && availability[peer.id] != .reachable {
            return reconnectErrors[peer.id] == nil ? "地址已被其他设备使用，请重新查找。" : "地址已变更，请重新设置无线。"
        }
        if status == .authorization { return "请解锁手机并允许调试。" }
        guard let message = reconnectErrors[peer.id] else { return nil }
        if peer.platform == .harmonyOS {
            if message.contains("超时") || message.contains("未响应") || message.contains("未返回有效的设备标识") {
                return "HDC 无线通道未响应，请检查 Wi-Fi 或改用有线连接。"
            }
            if message.contains("已离线") { return "设备已离线，请检查 Wi-Fi 或改用有线连接。" }
        }
        if message.contains("身份") || message.contains("占用") {
            return "未能核实设备，请检查无线地址。"
        }
        if message.contains("授权") { return "请解锁手机并确认调试授权。" }
        if message.contains("采集") { return "请先停止这台设备的采集。" }
        if peer.platform == .iPhone { return "请唤醒手机，检查 Wi-Fi 和信任设置。" }
        if message.contains("端口未开放") { return "请开启手机的无线调试后重试。" }
        if message.contains("不可用") || message.contains("找不到") { return message }
        return "请确认手机与 Mac 在同一网络，并已开启无线调试。"
    }
}
