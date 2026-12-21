import Foundation

/// What the USB layer knows about a device that exposes a mux interface.
public struct USBDeviceInfo: Equatable, Sendable {
    /// USB product identifier.
    public var productID: UInt16
    /// Location identifier of the port the device is plugged into.
    public var locationID: UInt32
    /// Negotiated bus speed in bits per second.
    public var speed: UInt64
    /// Serial number string descriptor, as reported by the device.
    public var serialNumber: String

    /// Creates a description of an attached USB device.
    public init(productID: UInt16, locationID: UInt32, speed: UInt64, serialNumber: String) {
        self.productID = productID
        self.locationID = locationID
        self.speed = speed
        self.serialNumber = serialNumber
    }

    /// The identifier clients use for pair records.
    ///
    /// QUIRK: the macOS daemon, observed on macOS 26, reports the same device
    /// serial twice in its `Properties`: raw in `USBSerialNumber` and, for a
    /// 24-character serial, with a dash after the eighth character in
    /// `SerialNumber`. The recorded fixture in the tests pins this.
    public var udid: String {
        guard serialNumber.count == 24, !serialNumber.contains("-") else { return serialNumber }
        let split = serialNumber.index(serialNumber.startIndex, offsetBy: 8)
        return serialNumber[..<split] + "-" + serialNumber[split...]
    }
}

/// A device the daemon has finished negotiating with, as clients see it.
public struct AttachedDevice: Equatable, Sendable {
    /// Daemon-assigned identifier, unique for the lifetime of the process.
    public var id: Int
    /// Hardware description.
    public var info: USBDeviceInfo

    /// Creates a client-visible device record.
    public init(id: Int, info: USBDeviceInfo) {
        self.id = id
        self.info = info
    }

    /// The `Properties` dictionary sent in attach events and device lists.
    public var properties: [String: Any] {
        [
            "ConnectionType": "USB",
            "ConnectionSpeed": Int(info.speed),
            "DeviceID": id,
            "LocationID": Int(info.locationID),
            "ProductID": Int(info.productID),
            "SerialNumber": info.udid,
            "USBSerialNumber": info.serialNumber
        ]
    }
}
