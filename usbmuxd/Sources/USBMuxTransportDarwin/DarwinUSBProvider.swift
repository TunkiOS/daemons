import CDarwinUSB
import Dispatch
import Foundation
import USBMuxCore

/// ``USBDeviceProvider`` backed by IOKit's USB user client.
///
/// UNVERIFIED ON HARDWARE: this layer compiles and links, but it has never
/// been run against a device with a mux interface. It matches vendor 0x05ac
/// devices, selects the configuration holding a vendor-specific interface
/// (class 0xff, subclass 0xfe, protocol 2), and moves bytes over its bulk
/// pipes. Everything above it is covered by tests with an in-memory link.
public final class DarwinUSBProvider: USBDeviceProvider {
    private let queue: DispatchQueue
    private var monitor: OpaquePointer?
    private var onAttach: ((USBAttachedDevice) -> Void)?

    /// Creates a provider that delivers callbacks on `queue`.
    public init(queue: DispatchQueue) { self.queue = queue }

    deinit { stop() }

    /// Starts watching USB; throws when IOKit notifications cannot be set up.
    public func start(onAttach: @escaping (USBAttachedDevice) -> Void) throws {
        self.onAttach = onAttach
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let created = USBMuxMonitorCreate({ context, device, product, location, speed, serial in
            guard let context, let device else { return }
            let provider = Unmanaged<DarwinUSBProvider>.fromOpaque(context).takeUnretainedValue()
            provider.deviceFound(device, product: product, location: location, speed: speed,
                                 serial: serial.map { String(cString: $0) } ?? "")
        }, context) else { throw DarwinUSBError.monitorUnavailable }
        monitor = created
    }

    /// Stops watching. Devices already handed out stay usable until closed.
    public func stop() {
        if let monitor { USBMuxMonitorDestroy(monitor) }
        monitor = nil
    }

    private func deviceFound(_ device: OpaquePointer, product: UInt16, location: UInt32, speed: UInt64, serial: String) {
        let link = DarwinUSBLink(device: device, queue: queue)
        guard link.startReading() else { return }
        let info = USBDeviceInfo(productID: product, locationID: location, speed: speed, serialNumber: serial)
        queue.async { [weak self] in self?.onAttach?(USBAttachedDevice(info: info, link: link)) }
    }
}

/// Failures starting the Darwin provider.
public enum DarwinUSBError: Error {
    /// The IOKit notification port or its thread could not be created.
    case monitorUnavailable
}

/// A device's bulk pipes as a ``USBMuxLink``.
final class DarwinUSBLink: USBMuxLink {
    var onReceive: ((Data) -> Void)?
    var onClose: (() -> Void)?

    private let device: OpaquePointer
    private let queue: DispatchQueue
    private let writeQueue = DispatchQueue(label: "org.pureswift.usbmuxd.usb-write")
    private var retainedSelf: Unmanaged<DarwinUSBLink>?
    private var closed = false

    init(device: OpaquePointer, queue: DispatchQueue) {
        self.device = device
        self.queue = queue
    }

    func startReading() -> Bool {
        let retained = Unmanaged.passRetained(self)
        let started = USBMuxDeviceStart(device, { context, bytes, length in
            guard let context, let bytes else { return }
            let link = Unmanaged<DarwinUSBLink>.fromOpaque(context).takeUnretainedValue()
            let chunk = Data(bytes: bytes, count: length)
            link.queue.async { link.onReceive?(chunk) }
        }, { context in
            guard let context else { return }
            let link = Unmanaged<DarwinUSBLink>.fromOpaque(context).takeUnretainedValue()
            link.queue.async {
                link.onClose?()
                link.close()
            }
        }, retained.toOpaque()) == 0
        if started { retainedSelf = retained } else { retained.release() }
        return started
    }

    func send(_ data: Data) {
        writeQueue.async { [self] in
            let status = data.withUnsafeBytes { USBMuxDeviceWrite(device, $0.bindMemory(to: UInt8.self).baseAddress, data.count) }
            if status != 0 { queue.async { [self] in onClose?() } }
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        onReceive = nil
        onClose = nil
        let device = device
        let retained = retainedSelf
        retainedSelf = nil
        // Closing joins the reader thread, so keep it off the daemon queue.
        DispatchQueue.global().async {
            USBMuxDeviceClose(device)
            retained?.release()
        }
    }
}
