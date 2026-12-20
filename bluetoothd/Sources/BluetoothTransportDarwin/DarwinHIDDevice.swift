import Foundation
import CoreFoundation
import IOKit
import CDarwinHCI
import BluetoothHost

private final class HIDOutput: Sendable {
    let handler: @Sendable (UInt8, UInt8, Data) async throws -> Void
    init(_ handler: @escaping @Sendable (UInt8, UInt8, Data) async throws -> Void) { self.handler = handler }
}

private func reportOutput(context: UnsafeMutableRawPointer?, type: UInt8, reportID: UInt8,
                          bytes: UnsafePointer<UInt8>?, length: Int) -> IOReturn {
    guard let context, length >= 0, length <= 513, length == 0 || bytes != nil else { return BluetoothIOReturnBadArgument }
    let output = Unmanaged<HIDOutput>.fromOpaque(context).takeUnretainedValue()
    let value = bytes.map { Data(bytes: $0, count: length) } ?? Data()
    Task { try? await output.handler(type, reportID, value) }
    return kIOReturnSuccess
}

private func reportRelease(context: UnsafeMutableRawPointer?) {
    if let context { Unmanaged<HIDOutput>.fromOpaque(context).release() }
}

/// A virtual system HID device driven by an authenticated HOGP connection.
public actor DarwinHIDDevice: HIDDevice {
    private var device: OpaquePointer?

    public init(definition: HIDDeviceDefinition, output: @escaping @Sendable (UInt8, UInt8, Data) async throws -> Void) throws {
        let properties: [String: Any] = [
            "ReportDescriptor": definition.reportMap,
            "VendorID": definition.vendor,
            "ProductID": definition.product,
            "VersionNumber": definition.version,
            "Product": definition.name,
            "Transport": "Bluetooth Low Energy",
            "PhysicalDeviceUniqueID": definition.peer.description,
            "IsBuiltIn": false
        ]
        let context = Unmanaged.passRetained(HIDOutput(output)).toOpaque()
        guard let created = BluetoothHIDCreate(properties as CFDictionary, context, reportOutput, reportRelease) else {
            Unmanaged<HIDOutput>.fromOpaque(context).release()
            throw BluetoothHostError.unavailable
        }
        device = created
    }

    public func input(report: Data) async throws {
        guard let device else { throw BluetoothHostError.disconnected }
        let result = report.withUnsafeBytes { buffer in
            BluetoothHIDInput(device, buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count)
        }
        guard result == kIOReturnSuccess else { throw BluetoothHostError.unavailable }
    }

    public func close() async {
        if let device { BluetoothHIDClose(device); self.device = nil }
    }
}
