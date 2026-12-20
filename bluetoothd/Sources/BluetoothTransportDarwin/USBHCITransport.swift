import Foundation
import IOKit
import CDarwinHCI
import Darwin
import BluetoothHost
import SystemPackage
import Socket

/// Darwin user client for the PDUSBBluetooth kernel transport.
public actor USBHCITransport: HCITransport {
    private static let serviceClass = "PDUSBBluetooth"
    private static let packetLimit = 4096
    private let registryID: UInt64?
    private var connection: io_connect_t = 0
    private var memoryAddress: mach_vm_address_t = 0
    private var memorySize: mach_vm_size_t = 0
    private var notificationPort: MachMessagePort?
    private var generation = UUID()
    private var connectedRegistryID: UInt64?
    private var nextPresenceCheck = ContinuousClock.now

    public init(registryID: UInt64? = nil) { self.registryID = registryID }

    /// Enumerate current USB HCI controllers by their I/O Registry IDs.
    public static func controllers() -> [UInt64] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(serviceClass), &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var identifiers: [UInt64] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            var identifier: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(service, &identifier) == KERN_SUCCESS { identifiers.append(identifier) }
            IOObjectRelease(service)
        }
        return identifiers.sorted()
    }

    public func open() async throws -> HCITransportInfo {
        guard connection == 0 else { throw BluetoothHostError.busy }
        let matching = registryID.map(IORegistryEntryIDMatching) ?? IOServiceMatching(Self.serviceClass)
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { throw BluetoothHostError.unavailable }
        defer { IOObjectRelease(service) }
        var identifier: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(service, &identifier) == KERN_SUCCESS,
              IOServiceOpen(service, BluetoothTaskSelf(), 0, &connection) == KERN_SUCCESS else {
            connection = 0
            throw BluetoothHostError.unavailable
        }
        do {
            guard IOConnectMapMemory64(connection, 0, BluetoothTaskSelf(), &memoryAddress, &memorySize, IOOptionBits(kIOMapAnywhere)) == KERN_SUCCESS,
                  memoryAddress != 0, memorySize >= MemoryLayout<IODataQueueMemory>.size else {
                throw BluetoothHostError.unavailable
            }
            notificationPort = try Self.makeNotificationPort(connection: connection)
            // pdbt_info is a 16-byte native structure with hardware identifiers
            // in the first six bytes. The kernel's ABI is little-endian Darwin.
            var info = [UInt8](repeating: 0, count: 16)
            var length = info.count
            let result = info.withUnsafeMutableBytes { buffer in
                IOConnectCallStructMethod(connection, 2, nil, 0, buffer.baseAddress, &length)
            }
            guard result == KERN_SUCCESS, length == info.count else { throw BluetoothHostError.invalidPacket }
            generation = UUID()
            connectedRegistryID = identifier
            nextPresenceCheck = ContinuousClock.now.advanced(by: .seconds(1))
            return HCITransportInfo(identifier: identifier, vendor: word(info, 0), product: word(info, 2), release: word(info, 4))
        } catch {
            await closeConnection()
            throw error
        }
    }

    private static func makeNotificationPort(connection: io_connect_t) throws -> MachMessagePort {
        let name = IODataQueueAllocateNotificationPort()
        guard name != 0 else { throw BluetoothHostError.unavailable }
        let port = Mach.Port<Mach.ReceiveRight>(name: name)
        guard port.withBorrowedName(body: { IOConnectSetNotificationPort(connection, 0, $0, 0) }) == KERN_SUCCESS else {
            throw BluetoothHostError.unavailable
        }
        return MachMessagePort(receiveRight: consume port)
    }

    public func receive() async throws -> HCIPacket {
        let current = generation
        while connection != 0, current == generation {
            try Task.checkCancellation()
            if ContinuousClock.now >= nextPresenceCheck, let id = connectedRegistryID {
                nextPresenceCheck = ContinuousClock.now.advanced(by: .seconds(1))
                let service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(id))
                guard service != 0 else { throw BluetoothHostError.disconnected }
                IOObjectRelease(service)
            }
            guard let queue = UnsafeMutablePointer<IODataQueueMemory>(bitPattern: UInt(memoryAddress)) else {
                throw BluetoothHostError.disconnected
            }
            if IODataQueueDataAvailable(queue) {
                var storage = [UInt8](repeating: 0, count: Self.packetLimit)
                var size = UInt32(storage.count)
                let result = storage.withUnsafeMutableBytes { buffer in
                    IODataQueueDequeue(queue, buffer.baseAddress, &size)
                }
                guard result == KERN_SUCCESS, size > 0, size <= Self.packetLimit else {
                    throw BluetoothHostError.invalidPacket
                }
                return try HCIPacket(h4: Data(storage.prefix(Int(size))))
            }
            // The kernel sends a simple Mach notification when the queue becomes
            // readable. Periodically recheck controller presence even when idle.
            guard let port = notificationPort else { throw BluetoothHostError.disconnected }
            do {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { _ = try await port.receive(maximumPayloadSize: 64) }
                    group.addTask { try await Task.sleep(for: .seconds(1)) }
                    defer { group.cancelAll() }
                    try await group.next()
                }
            } catch is CancellationError { throw CancellationError() }
            catch { throw BluetoothHostError.disconnected }
        }
        throw BluetoothHostError.disconnected
    }

    public func send(_ packet: HCIPacket) async throws {
        guard connection != 0 else { throw BluetoothHostError.disconnected }
        let method: UInt32
        let bytes: Data
        switch packet {
        case .command(let data): method = 0; bytes = data
        case .acl(let data): method = 1; bytes = data
        default: throw BluetoothHostError.invalidParameter
        }
        guard !bytes.isEmpty, bytes.count < Self.packetLimit else { throw BluetoothHostError.invalidParameter }
        let result = bytes.withUnsafeBytes { buffer in
            IOConnectCallStructMethod(connection, method, buffer.baseAddress, buffer.count, nil, nil)
        }
        guard result == KERN_SUCCESS else { throw BluetoothHostError.disconnected }
    }

    public func close() async { await closeConnection() }

    private func closeConnection() async {
        let port = notificationPort
        notificationPort = nil
        generation = UUID()
        connectedRegistryID = nil
        if memoryAddress != 0 {
            IOConnectUnmapMemory64(connection, 0, BluetoothTaskSelf(), memoryAddress)
            memoryAddress = 0
            memorySize = 0
        }
        if connection != 0 {
            IOServiceClose(connection)
            connection = 0
        }
        await port?.close()
    }

    private func word(_ bytes: [UInt8], _ index: Int) -> UInt16 {
        UInt16(bytes[index]) | (UInt16(bytes[index + 1]) << 8)
    }
}
