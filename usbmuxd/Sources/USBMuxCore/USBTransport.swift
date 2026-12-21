import Foundation

/// A bidirectional byte pipe to one device's mux interface (its bulk in and
/// bulk out endpoints). Implementations deliver data and closure on the
/// daemon's queue.
public protocol USBMuxLink: AnyObject {
    /// Called with each chunk read from the device.
    var onReceive: ((Data) -> Void)? { get set }
    /// Called once when the device is unplugged or the pipe fails.
    var onClose: (() -> Void)? { get set }
    /// Queues bytes for the device's bulk-out endpoint.
    func send(_ data: Data)
    /// Releases the interface.
    func close()
}

/// A device found by a provider together with its pipe.
public struct USBAttachedDevice {
    /// Hardware description.
    public var info: USBDeviceInfo
    /// Pipe to the mux interface.
    public var link: USBMuxLink

    /// Creates a discovered device.
    public init(info: USBDeviceInfo, link: USBMuxLink) {
        self.info = info
        self.link = link
    }
}

/// A source of USB devices with a mux interface.
public protocol USBDeviceProvider: AnyObject {
    /// Begins discovery, calling `onAttach` on the daemon's queue for every
    /// present and future device.
    func start(onAttach: @escaping (USBAttachedDevice) -> Void) throws
    /// Stops discovery and releases devices.
    func stop()
}
