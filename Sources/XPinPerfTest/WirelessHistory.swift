import XPinCore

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
