import XPinCore

typealias WirelessPeer = XPinCore.WirelessPeer
typealias RetrySchedule = XPinCore.RetrySchedule
typealias LinkProbe = XPinCore.LinkProbe
typealias LinkAvailability = XPinCore.LinkAvailability

extension TestDevice: LinkDevice {}

extension WirelessPeer {
    var device: TestDevice {
        TestDevice(id: address, state: "device", model: name, transport: "Wi-Fi",
                   platform: platform, hardwareSerial: platform == .iPhone ? nil : serial)
    }
}

extension TestDevice {
    var ownsWirelessLink: Bool {
        isWireless && hardwareSerial != nil &&
            ((platform == .android && adbSessionID != nil) || (platform == .harmonyOS && hdcOwned == true))
    }
}
