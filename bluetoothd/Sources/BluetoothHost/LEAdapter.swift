import Foundation
import Bluetooth
import BluetoothGAP
import BluetoothHCI

/// Identity and address type of a Bluetooth LE peer.
public struct BluetoothPeer: Hashable, Codable, Sendable, CustomStringConvertible {
    public let address: BluetoothAddress
    public let type: UInt8

    public init(address: BluetoothAddress, type: UInt8) throws {
        guard type <= 3 else { throw BluetoothHostError.invalidParameter }
        self.address = address
        self.type = type
    }

    public init(_ identifier: String) throws {
        let components = identifier.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(components.count), let address = BluetoothAddress(String(components[0])) else {
            throw BluetoothHostError.invalidParameter
        }
        let type: UInt8
        if components.count == 1 || components[1] == "public" { type = 0 }
        else if components[1] == "random" { type = 1 }
        else if components[1] == "public-identity" { type = 2 }
        else if components[1] == "random-identity" { type = 3 }
        else { throw BluetoothHostError.invalidParameter }
        try self.init(address: address, type: type)
    }

    public var description: String {
        let suffix = ["public", "random", "public-identity", "random-identity"][Int(type)]
        return "\(address)/\(suffix)"
    }
}

/// One decoded advertising data element, preserving unknown AD types.
public struct AdvertisementElement: Equatable, Sendable {
    public let type: UInt8
    public let value: Data

    public init(type: UInt8, value: Data) throws {
        guard value.count <= 254 else { throw BluetoothHostError.invalidParameter }
        self.type = type
        self.value = value
    }

    public var data: Data { Data([UInt8(value.count + 1), type]) + value }

    public static func decode(_ bytes: Data) throws -> [Self] {
        var elements: [Self] = []
        var index = bytes.startIndex
        while index < bytes.endIndex {
            let length = Int(bytes[index])
            if length == 0 { break }
            guard length < bytes.endIndex - index else { throw BluetoothHostError.invalidPacket }
            elements.append(try Self(type: bytes[index + 1], value: Data(bytes[(index + 2)..<(index + 1 + length)])))
            index += 1 + length
        }
        return elements
    }
}

/// LE advertising report from the controller.
public struct Advertisement: Sendable, Equatable {
    public let peer: BluetoothPeer
    public let eventType: UInt16
    public let rssi: Int8?
    public let data: Data
    public let sid: UInt8?
    public let extended: Bool

    public init(peer: BluetoothPeer, eventType: UInt16, rssi: Int8?, data: Data, sid: UInt8? = nil, extended: Bool = false) {
        self.peer = peer; self.eventType = eventType; self.rssi = rssi; self.data = data; self.sid = sid; self.extended = extended
    }

    public var scanResponse: Bool { extended ? eventType & 8 != 0 : eventType == 4 }

    public var localName: String? { AdvertisementElement.localName(in: data) }

    public var serviceUUIDs: [BluetoothUUID] { AdvertisementElement.serviceUUIDs(in: data) }
}

extension AdvertisementElement {
    /// The complete name in the data, or else a shortened one.
    static func localName(in data: Data) -> String? {
        guard let elements = try? AdvertisementElement.decode(data) else { return nil }
        let name = elements.first(where: { $0.type == 0x09 }) ?? elements.first(where: { $0.type == 0x08 })
        return name.flatMap { String(data: $0.value, encoding: .utf8) }
    }

    static func serviceUUIDs(in data: Data) -> [BluetoothUUID] {
        guard let elements = try? AdvertisementElement.decode(data) else { return [] }
        return elements.flatMap { element -> [BluetoothUUID] in
            let length: Int
            switch element.type {
            case 0x02, 0x03, 0x14: length = 2
            case 0x04, 0x05, 0x1f: length = 4
            case 0x06, 0x07, 0x15: length = 16
            case 0x16, 0x20, 0x21:
                length = element.type == 0x16 ? 2 : element.type == 0x20 ? 4 : 16
                guard element.value.count >= length else { return [] }
                return BluetoothUUID(data: Data(element.value.prefix(length))).map { [$0.littleEndian] } ?? []
            default: return []
            }
            guard element.value.count % length == 0 else { return [] }
            return stride(from: 0, to: element.value.count, by: length).compactMap {
                BluetoothUUID(data: Data(element.value[$0..<($0 + length)]))?.littleEndian
            }
        }
    }
}

/// Current controller capabilities negotiated during initialization.
public struct LEControllerInfo: Sendable, Equatable {
    public let transport: HCITransportInfo
    public let address: BluetoothAddress
    public let hciVersion: UInt8
    public let features: UInt64
    public let supportedStates: UInt64?
    public let aclLength: Int
    public let aclCount: Int
    public let advertisingSets: UInt8
    public let maximumAdvertisingDataLength: UInt16

    /// Roles requiring the concurrent LE controller states exposed by Floss.
    public var supportedRoles: [String]? {
        guard let states = supportedStates else { return nil }
        var roles: [String] = []
        if states & (1 << 35) != 0 { roles.append("central") }
        if states & (1 << 38) != 0 { roles.append("peripheral") }
        if states & (1 << 28) != 0 { roles.append("centralPeripheral") }
        return roles
    }

    public var extendedAdvertising: Bool { features & (1 << 12) != 0 }
    public var periodicAdvertising: Bool { features & (1 << 13) != 0 }
    public var dataLengthExtension: Bool { features & (1 << 5) != 0 }
    public var phy2M: Bool { features & (1 << 8) != 0 }
    public var codedPHY: Bool { features & (1 << 11) != 0 }
}

/// An LE connection and its controller-assigned handle.
public struct LELink: Sendable, Equatable {
    public let identifier: UUID
    public let handle: UInt16
    public let peer: BluetoothPeer
    public let central: Bool
    public let interval: UInt16
    public let latency: UInt16
    public let supervisionTimeout: UInt16
    public let localAddress: BluetoothPeer?
    public let onAirPeer: BluetoothPeer?

    public init(identifier: UUID, handle: UInt16, peer: BluetoothPeer, central: Bool, interval: UInt16, latency: UInt16, supervisionTimeout: UInt16, localAddress: BluetoothPeer? = nil, onAirPeer: BluetoothPeer? = nil) {
        self.identifier = identifier; self.handle = handle; self.peer = peer; self.central = central
        self.interval = interval; self.latency = latency; self.supervisionTimeout = supervisionTimeout
        self.localAddress = localAddress; self.onAirPeer = onAirPeer
    }
}

/// Controller-reported changes to the current LE connection.
public enum LELinkUpdate: Sendable, Equatable {
    case parameters(status: UInt8, interval: UInt16, latency: UInt16, timeout: UInt16)
    case phy(status: UInt8, tx: UInt8, rx: UInt8)
    case dataLength(txOctets: UInt16, txTime: UInt16, rxOctets: UInt16, rxTime: UInt16)
    case subrate(status: UInt8, factor: UInt16, latency: UInt16, continuation: UInt16, timeout: UInt16)

    static func decode(_ event: HCIEvent) -> (handle: UInt16, update: LELinkUpdate)? {
        guard event.code == 0x3e, let subevent = event.parameters.first else { return nil }
        let data = event.parameters
        switch subevent {
        case 0x03 where data.count == 10:
            return (data.uint16(at: 2) & 0x0fff, .parameters(status: data[1], interval: data.uint16(at: 4),
                        latency: data.uint16(at: 6), timeout: data.uint16(at: 8)))
        case 0x0c where data.count == 6:
            return (data.uint16(at: 2) & 0x0fff, .phy(status: data[1], tx: data[4], rx: data[5]))
        case 0x07 where data.count == 11:
            return (data.uint16(at: 1) & 0x0fff, .dataLength(txOctets: data.uint16(at: 3), txTime: data.uint16(at: 5),
                        rxOctets: data.uint16(at: 7), rxTime: data.uint16(at: 9)))
        case 0x23 where data.count == 12:
            return (data.uint16(at: 2) & 0x0fff, .subrate(status: data[1], factor: data.uint16(at: 4),
                        latency: data.uint16(at: 6), continuation: data.uint16(at: 8), timeout: data.uint16(at: 10)))
        default: return nil
        }
    }
}

/// Connection parameter and PHY updates, link events, and controller changes.
public enum LEAdapterEvent: Sendable {
    case ready(LEControllerInfo)
    case advertisement(Advertisement)
    case connected(LELink)
    case disconnected(LELink, reason: UInt8)
    case linkUpdated(LELink, LELinkUpdate)
    case l2cap(L2CAPPacket)
    case hci(HCIEvent)
    case unavailable(BluetoothHostError)
}

/// Controls one LE adapter and routes packets to the upper host protocols.
public actor LEAdapter {
    public let controller: HCIController
    public private(set) var info: LEControllerInfo?
    private var links: [UInt16: LELink] = [:]
    private var receiver: Task<Void, Never>?
    private var reassembler = L2CAPReassembler()
    private var listeners: [UUID: AsyncStream<LEAdapterEvent>.Continuation] = [:]
    private var connectionWaiter: (peer: BluetoothPeer, id: UUID, continuation: CheckedContinuation<LELink, any Error>)?
    private var connectionTimer: Task<Void, Never>?
    private var scanEnabled = false
    private var scanRequested = false
    private var scanActive = true
    private var scanDuplicates = false
    private var hardwareScanActive = true
    private var hardwareScanDuplicates = false
    private var scanOperation: (id: UUID, task: Task<Void, any Error>)?
    private var advertisingEnabled = false
    private var legacySet: UInt8?
    private var advertisingSets: [UInt8: LEAdvertisingParameters] = [:]
    private var advertisingAddressTypes: [UInt8: UInt8] = [:]
    private var advertisingActive: Set<UInt8> = []
    private var periodicActive: Set<UInt8> = []
    private var partialReports: [String: Data] = [:]
    private var ownAddressType: UInt8 = 0
    private var opening = false

    public init(controller: HCIController) { self.controller = controller }

    public func events() -> AsyncStream<LEAdapterEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: LEAdapterEvent.self, bufferingPolicy: .bufferingOldest(512))
        listeners[id] = continuation
        if let info { continuation.yield(.ready(info)) }
        continuation.onTermination = { [weak self] _ in Task { await self?.removeListener(id) } }
        return stream
    }

    /// HCI general event bits are event-code minus one. Command and
    /// completed-packet events are always reported by the controller.
    static let eventMask: UInt64 = [5, 8, 12, 16, 26, 48, 62].reduce(0) { $0 | (1 << ($1 - 1)) }

    private func removeListener(_ id: UUID) { listeners.removeValue(forKey: id) }
    private func emit(_ event: LEAdapterEvent) {
        for (id, continuation) in listeners {
            if case .dropped = continuation.yield(event) {
                continuation.finish()
                listeners.removeValue(forKey: id)
            }
        }
    }

    /// Start HCI, discover features and enable the LE event surface.
    public func open() async throws -> LEControllerInfo {
        guard !opening, info == nil else { throw BluetoothHostError.busy }
        opening = true
        defer { opening = false }
        receiver?.cancel()
        let stream = await controller.events()
        receiver = Task { [weak self] in
            for await event in stream { await self?.receive(event) }
            if !Task.isCancelled { await self?.close() }
        }
        do {
            let transport = try await controller.open()
            _ = try await controller.command(opcode: 0x0c03)
            let version = try await controller.command(opcode: 0x1001)
            let addressBytes = try await controller.command(opcode: 0x1009)
            let featuresBytes = try await controller.command(opcode: 0x2003)
            guard version.count == 8, let address = BluetoothAddress(data: addressBytes)?.littleEndian,
                  featuresBytes.count == 8 else { throw BluetoothHostError.invalidPacket }
            let features = UInt64(featuresBytes.uint32(at: 0)) | (UInt64(featuresBytes.uint32(at: 4)) << 32)
            let states = try? await controller.command(opcode: 0x201c)
            let supportedStates = states.flatMap { bytes -> UInt64? in
                guard bytes.count == 8 else { return nil }
                return UInt64(bytes.uint32(at: 0)) | (UInt64(bytes.uint32(at: 4)) << 32)
            }
            let leBuffer = try await controller.command(opcode: 0x2002)
            guard leBuffer.count == 3 else { throw BluetoothHostError.invalidPacket }
            var length = Int(leBuffer.uint16(at: 0))
            var count = Int(leBuffer[2])
            let dedicated = count != 0
            if !dedicated {
                let shared = try await controller.command(opcode: 0x1005)
                guard shared.count == 7 else { throw BluetoothHostError.invalidPacket }
                length = Int(shared.uint16(at: 0))
                count = Int(shared.uint16(at: 3))
            }
            try await controller.configureACL(length: length, count: count, dedicated: dedicated)
            _ = try await controller.command(opcode: 0x0c01, parameters: Data(littleEndian: Self.eventMask))
            var leMask: UInt64 = 0x1f
            if version[0] >= 7 { leMask |= 0x7e0 }
            if version[0] >= 9 { leMask |= 0x3f800 }
            if version[0] >= 12 { leMask |= 0x4_0000_0000 }
            _ = try await controller.command(opcode: 0x2001, parameters: Data(littleEndian: leMask))
            var setCount: UInt8 = 1
            var advertisingLength: UInt16 = 31
            if features & (1 << 12) != 0 {
                let maxData = try await controller.command(opcode: 0x203a)
                let sets = try await controller.command(opcode: 0x203b)
                guard maxData.count == 2, sets.count == 1, sets[0] > 0 else { throw BluetoothHostError.invalidPacket }
                setCount = sets[0]
                advertisingLength = maxData.uint16(at: 0)
            }
            let value = LEControllerInfo(transport: transport, address: address, hciVersion: version[0], features: features, supportedStates: supportedStates, aclLength: length, aclCount: count, advertisingSets: setCount, maximumAdvertisingDataLength: advertisingLength)
            info = value
            emit(.ready(value))
            return value
        } catch {
            await controller.close()
            receiver?.cancel()
            receiver = nil
            throw error
        }
    }

    /// Reset a present controller before releasing the user client, stopping its radio procedures.
    public func powerOff() async {
        if info != nil { _ = try? await controller.command(opcode: 0x0c03, timeout: .seconds(2)) }
        await close()
    }

    public func close() async {
        await controller.close()
        reset(.disconnected)
        receiver?.cancel()
        receiver = nil
    }

    public func connectedLinks() -> [LELink] { Array(links.values) }

    /// The internal extended set used for the legacy advertising interface.
    public func legacyAdvertisingHandle() -> UInt8? { legacySet }

    /// Whether the controller currently has a pending connection procedure.
    public func connecting() -> Bool { connectionWaiter != nil }

    /// The peer targeted by the pending connection procedure, if any.
    public func connectingPeer() -> BluetoothPeer? { connectionWaiter?.peer }

    /// Enable or disable active/passive legacy discovery; clients filter reports independently.
    public func setScan(enabled: Bool, active: Bool = true, filterDuplicates: Bool = false) async throws {
        guard info != nil else { throw BluetoothHostError.unavailable }
        scanRequested = enabled
        scanActive = active
        scanDuplicates = filterDuplicates
        try await reconcileScan()
    }

    private func reconcileScan() async throws {
        if let operation = scanOperation {
            try await operation.task.value
            if scanOperation?.id == operation.id { scanOperation = nil }
            if info != nil, scanEnabled != (scanRequested && connectionWaiter == nil) { try await reconcileScan() }
            return
        }
        let id = UUID()
        let operation = Task { try await self.applyScanState() }
        scanOperation = (id, operation)
        defer { if scanOperation?.id == id { scanOperation = nil } }
        try await operation.value
    }

    private func applyScanState() async throws {
        while info != nil {
            try Task.checkCancellation()
            let enabled = scanRequested && connectionWaiter == nil
            if enabled == scanEnabled && (!enabled || (hardwareScanActive == scanActive && hardwareScanDuplicates == scanDuplicates)) { return }
            if scanEnabled { try await setHardwareScan(enabled: false, active: hardwareScanActive, filterDuplicates: hardwareScanDuplicates) }
            else { try await setHardwareScan(enabled: enabled, active: scanActive, filterDuplicates: scanDuplicates) }
        }
    }

    private func setHardwareScan(enabled: Bool, active: Bool, filterDuplicates: Bool) async throws {
        if info?.extendedAdvertising == true {
            if enabled {
                var parameters = Data([ownAddressType, 0, 1, active ? 1 : 0])
                parameters += Data(littleEndian: UInt16(0x0060)) + Data(littleEndian: UInt16(0x0030))
                _ = try await controller.command(opcode: 0x2041, parameters: parameters)
            }
            _ = try await controller.command(opcode: 0x2042, parameters: Data([enabled ? 1 : 0, filterDuplicates ? 1 : 0, 0, 0, 0, 0]))
        } else {
            if enabled {
                var parameters = Data([active ? 1 : 0])
                parameters += Data(littleEndian: UInt16(0x0060))
                parameters += Data(littleEndian: UInt16(0x0030))
                parameters += Data([ownAddressType, 0])
                _ = try await controller.command(opcode: 0x200b, parameters: parameters)
            }
            _ = try await controller.command(opcode: 0x200c, parameters: Data([enabled ? 1 : 0, filterDuplicates ? 1 : 0]))
        }
        scanEnabled = enabled
        if enabled { hardwareScanActive = active; hardwareScanDuplicates = filterDuplicates }
    }

    /// Configure legacy advertising and its optional scan response.
    public func advertise(data: Data, scanResponse: Data = Data(), connectable: Bool = true) async throws {
        guard info != nil, data.count <= 31, scanResponse.count <= 31 else { throw BluetoothHostError.invalidParameter }
        if advertisingEnabled || legacySet != nil { try await stopAdvertising() }
        if info?.extendedAdvertising == true {
            let parameters = LEAdvertisingParameters(connectable: connectable, scannable: connectable || !scanResponse.isEmpty, legacy: true)
            let handle = try await createAdvertisingSet(parameters: parameters, data: data, scanResponse: scanResponse)
            legacySet = handle
            try await enableAdvertisingSet(handle, enabled: true)
            advertisingEnabled = true
            return
        }
        var parameters = Data(littleEndian: UInt16(0x00a0)) + Data(littleEndian: UInt16(0x00a0))
        parameters += Data([connectable ? 0 : (scanResponse.isEmpty ? 3 : 2), ownAddressType, 0] + Array(repeating: 0, count: 6) + [7, 0])
        _ = try await controller.command(opcode: 0x2006, parameters: parameters)
        _ = try await controller.command(opcode: 0x2008, parameters: Data([UInt8(data.count)]) + data + Data(repeating: 0, count: 31 - data.count))
        _ = try await controller.command(opcode: 0x2009, parameters: Data([UInt8(scanResponse.count)]) + scanResponse + Data(repeating: 0, count: 31 - scanResponse.count))
        _ = try await controller.command(opcode: 0x200a, parameters: Data([1]))
        advertisingEnabled = true
    }

    public func stopAdvertising() async throws {
        if let handle = legacySet {
            try await removeAdvertisingSet(handle)
            legacySet = nil
            advertisingEnabled = false
            return
        }
        if advertisingEnabled {
            _ = try await controller.command(opcode: 0x200a, parameters: Data([0]))
            advertisingEnabled = false
        }
    }

    /// Register an advertising set using extended controller commands.
    public func createAdvertisingSet(parameters: LEAdvertisingParameters, data: Data, scanResponse: Data = Data()) async throws -> UInt8 {
        guard let info, info.extendedAdvertising else { throw BluetoothHostError.unsupported }
        guard let handle = (UInt8(0)..<min(info.advertisingSets, 0xf0)).first(where: { advertisingSets[$0] == nil }) else { throw BluetoothHostError.insufficientResources }
        advertisingSets[handle] = parameters
        let addressType = ownAddressType
        do {
            _ = try await controller.command(opcode: 0x2036, parameters: parameters.command(handle: handle, addressType: addressType))
            advertisingAddressTypes[handle] = addressType
            try await setAdvertisingData(handle, data: data, scanResponse: false)
            try await setAdvertisingData(handle, data: scanResponse, scanResponse: true)
            return handle
        } catch {
            advertisingSets.removeValue(forKey: handle)
            advertisingAddressTypes.removeValue(forKey: handle)
            _ = try? await controller.command(opcode: 0x203c, parameters: Data([handle]))
            throw error
        }
    }

    public func setAdvertisingData(_ handle: UInt8, data: Data, scanResponse: Bool) async throws {
        guard let parameters = advertisingSets[handle], let info else { throw BluetoothHostError.invalidHandle }
        guard data.count <= (parameters.legacy ? 31 : Int(info.maximumAdvertisingDataLength)), !scanResponse || parameters.scannable || data.isEmpty else { throw BluetoothHostError.invalidParameter }
        if advertisingActive.contains(handle), data.count > 251 { throw BluetoothHostError.busy }
        let fragments = advertisingFragments(data, maximum: 251)
        for (index, fragment) in fragments.enumerated() {
            let operation: UInt8 = fragments.count == 1 ? 3 : (index == 0 ? 1 : (index == fragments.count - 1 ? 2 : 0))
            _ = try await controller.command(opcode: scanResponse ? 0x2038 : 0x2037, parameters: Data([handle, operation, 1, UInt8(fragment.count)]) + fragment)
        }
    }

    public func updateAdvertisingParameters(_ handle: UInt8, parameters: LEAdvertisingParameters) async throws {
        guard advertisingSets[handle] != nil, !advertisingActive.contains(handle), !periodicActive.contains(handle) else { throw BluetoothHostError.busy }
        let addressType = ownAddressType
        _ = try await controller.command(opcode: 0x2036, parameters: parameters.command(handle: handle, addressType: addressType))
        advertisingSets[handle] = parameters
        advertisingAddressTypes[handle] = addressType
    }

    /// The configured public address, or nil if the controller manages a private address.
    public func advertisingAddress(_ handle: UInt8) throws -> BluetoothPeer? {
        guard let info, let addressType = advertisingAddressTypes[handle] else { throw BluetoothHostError.invalidHandle }
        guard addressType == 0 else { return nil }
        return try BluetoothPeer(address: info.address, type: 0)
    }

    public func enableAdvertisingSet(_ handle: UInt8, enabled: Bool, duration: UInt16 = 0, maximumEvents: UInt8 = 0) async throws {
        guard advertisingSets[handle] != nil else { throw BluetoothHostError.invalidHandle }
        let data = Data([enabled ? 1 : 0, 1, handle]) + Data(littleEndian: duration) + Data([maximumEvents])
        _ = try await controller.command(opcode: 0x2039, parameters: data)
        if enabled { advertisingActive.insert(handle) } else { advertisingActive.remove(handle) }
    }

    public func setPeriodicAdvertising(_ handle: UInt8, parameters: LEPeriodicAdvertisingParameters, data: Data) async throws {
        guard let info, info.periodicAdvertising, let set = advertisingSets[handle], !set.legacy, !set.connectable, !set.scannable else { throw BluetoothHostError.unsupported }
        guard !periodicActive.contains(handle), data.count <= Int(info.maximumAdvertisingDataLength) else { throw BluetoothHostError.invalidParameter }
        _ = try await controller.command(opcode: 0x203e, parameters: parameters.command(handle: handle))
        let fragments = advertisingFragments(data, maximum: 252)
        for (index, fragment) in fragments.enumerated() {
            let operation: UInt8 = fragments.count == 1 ? 3 : (index == 0 ? 1 : (index == fragments.count - 1 ? 2 : 0))
            _ = try await controller.command(opcode: 0x203f, parameters: Data([handle, operation, UInt8(fragment.count)]) + fragment)
        }
    }

    public func enablePeriodicAdvertising(_ handle: UInt8, enabled: Bool) async throws {
        guard advertisingSets[handle] != nil, info?.periodicAdvertising == true else { throw BluetoothHostError.unsupported }
        _ = try await controller.command(opcode: 0x2040, parameters: Data([enabled ? 1 : 0, handle]))
        if enabled { periodicActive.insert(handle) } else { periodicActive.remove(handle) }
    }

    public func removeAdvertisingSet(_ handle: UInt8) async throws {
        guard advertisingSets[handle] != nil else { throw BluetoothHostError.invalidHandle }
        if periodicActive.contains(handle) { try await enablePeriodicAdvertising(handle, enabled: false) }
        if advertisingActive.contains(handle) { try await enableAdvertisingSet(handle, enabled: false) }
        _ = try await controller.command(opcode: 0x203c, parameters: Data([handle]))
        advertisingSets.removeValue(forKey: handle)
        advertisingAddressTypes.removeValue(forKey: handle)
    }

    private func advertisingFragments(_ data: Data, maximum: Int) -> [Data] {
        if data.isEmpty { return [Data()] }
        return stride(from: 0, to: data.count, by: maximum).map { Data(data[$0..<min($0 + maximum, data.count)]) }
    }

    /// Update the controller's privacy resolving list while radio procedures are stopped.
    public func configurePrivacy(enabled: Bool, bonds: [BluetoothBond], identityKey: Data) async throws {
        guard let info, info.features & (1 << 6) != 0, !scanEnabled, !advertisingEnabled, advertisingActive.isEmpty, connectionWaiter == nil else { throw BluetoothHostError.unsupported }
        guard identityKey.count == 16 else { throw BluetoothHostError.invalidParameter }
        _ = try await controller.command(opcode: 0x202d, parameters: Data([0]))
        ownAddressType = 0
        _ = try await controller.command(opcode: 0x2029)
        guard enabled else { return }
        let size = try await controller.command(opcode: 0x202a)
        guard size.count == 1 else { throw BluetoothHostError.invalidPacket }
        for bond in bonds.filter({ $0.peerIRK != nil }).prefix(Int(size[0])) {
            guard let irk = bond.peerIRK, irk.count == 16 else { continue }
            let data = Data([bond.peer.type & 1]) + Data(bond.peer.address.littleEndian) + irk + identityKey
            _ = try await controller.command(opcode: 0x2027, parameters: data)
        }
        _ = try await controller.command(opcode: 0x202e, parameters: Data(littleEndian: UInt16(900)))
        _ = try await controller.command(opcode: 0x202d, parameters: Data([1]))
        ownAddressType = 2
    }

    /// Update connection parameters, subject to controller and peer constraints.
    public func updateConnection(_ link: LELink, intervalMin: UInt16, intervalMax: UInt16, latency: UInt16, timeout: UInt16) async throws {
        guard links[link.handle]?.identifier == link.identifier, intervalMin >= 6, intervalMax <= 3200, intervalMin <= intervalMax, latency <= 499,
              (10...3200).contains(timeout), Int(timeout) * 4 > Int(intervalMax) * (Int(latency) + 1) else { throw BluetoothHostError.invalidParameter }
        var data = Data(littleEndian: link.handle)
        for value in [intervalMin, intervalMax, latency, timeout, 0, 0] { data += Data(littleEndian: value) }
        _ = try await controller.command(opcode: 0x2013, parameters: data)
    }

    public func readPHY(_ link: LELink) async throws -> [UInt8] {
        guard links[link.handle]?.identifier == link.identifier else { throw BluetoothHostError.disconnected }
        let data = try await controller.command(opcode: 0x2030, parameters: Data(littleEndian: link.handle))
        guard data.count == 4, data.uint16(at: 0) == link.handle else { throw BluetoothHostError.invalidPacket }
        return Array(data.suffix(2))
    }

    public func setPHY(_ link: LELink, tx: UInt8, rx: UInt8, options: UInt16 = 0) async throws {
        guard links[link.handle]?.identifier == link.identifier, tx & ~UInt8(7) == 0, rx & ~UInt8(7) == 0, options <= 2 else { throw BluetoothHostError.invalidParameter }
        let all: UInt8 = (tx == 0 ? 1 : 0) | (rx == 0 ? 2 : 0)
        _ = try await controller.command(opcode: 0x2032, parameters: Data(littleEndian: link.handle) + Data([all, tx, rx]) + Data(littleEndian: options))
    }

    public func setDataLength(_ link: LELink, octets: UInt16, time: UInt16) async throws {
        guard links[link.handle]?.identifier == link.identifier, (27...251).contains(octets), (328...17040).contains(time) else { throw BluetoothHostError.invalidParameter }
        _ = try await controller.command(opcode: 0x2022, parameters: Data(littleEndian: link.handle) + Data(littleEndian: octets) + Data(littleEndian: time))
    }

    /// Create an LE connection or acquire an already established physical link.
    public func connect(_ peer: BluetoothPeer, timeout: Duration = .seconds(30)) async throws -> LELink {
        guard info != nil else { throw BluetoothHostError.unavailable }
        if let link = links.values.first(where: { $0.peer == peer }) { return link }
        guard connectionWaiter == nil, timeout > .zero else { throw BluetoothHostError.busy }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                connectionWaiter = (peer, id, continuation)
                connectionTimer = Task { [weak self] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    await self?.cancelConnection(id, error: BluetoothHostError.timedOut)
                }
                Task { [weak self] in await self?.initiate(peer, id: id) }
            }
        } onCancel: {
            Task { await self.cancelConnection(id, error: CancellationError()) }
        }
    }

    private func initiate(_ peer: BluetoothPeer, id: UUID) async {
        guard connectionWaiter?.id == id else { return }
        do {
            // Controllers may require discovery to stop during initiation. Keep
            // the client scan lease and resume it after the procedure completes.
            try await reconcileScan()
            guard connectionWaiter?.id == id, let info else { return }
            let interval = Data(littleEndian: UInt16(0x0060)) + Data(littleEndian: UInt16(0x0030))
            var parameters: Data
            let opcode: UInt16
            if info.extendedAdvertising {
                opcode = 0x2043
                parameters = Data([0, ownAddressType, peer.type & 1]) + Data(peer.address.littleEndian) + Data([1]) + interval
            } else {
                opcode = 0x200d
                parameters = interval + Data([0, peer.type & 1]) + Data(peer.address.littleEndian) + Data([ownAddressType])
            }
            for value: UInt16 in [0x0006, 0x0028, 0, 0x01f4, 0, 0] { parameters += Data(littleEndian: value) }
            _ = try await controller.command(opcode: opcode, parameters: parameters)
        } catch { finishConnection(id, result: .failure(error)) }
    }

    private func finishConnection(_ id: UUID, result: Result<LELink, any Error>) {
        guard let waiter = connectionWaiter, waiter.id == id else { return }
        connectionWaiter = nil
        connectionTimer?.cancel()
        connectionTimer = nil
        waiter.continuation.resume(with: result)
        if info != nil { Task { try? await self.reconcileScan() } }
    }

    private func cancelConnection(_ id: UUID, error: any Error) async {
        guard connectionWaiter?.id == id else { return }
        do { _ = try await controller.command(opcode: 0x200e) }
        catch { /* Connection Complete may have raced cancellation. */ }
        finishConnection(id, result: .failure(error))
    }

    public func disconnect(_ link: LELink) async throws {
        guard links[link.handle]?.identifier == link.identifier else { throw BluetoothHostError.disconnected }
        _ = try await controller.command(opcode: 0x0406, parameters: Data(littleEndian: link.handle) + Data([0x13]))
    }

    public func send(_ link: LELink, channel: UInt16, payload: Data) async throws {
        guard links[link.handle]?.identifier == link.identifier else { throw BluetoothHostError.disconnected }
        try await controller.sendL2CAP(handle: link.handle, channel: channel, payload: payload)
    }

    public func readRSSI(_ link: LELink) async throws -> Int8? {
        guard links[link.handle]?.identifier == link.identifier else { throw BluetoothHostError.disconnected }
        let data = try await controller.command(opcode: 0x1405, parameters: Data(littleEndian: link.handle))
        guard data.count == 3, data.uint16(at: 0) == link.handle else { throw BluetoothHostError.invalidPacket }
        return data[2] == 127 ? nil : Int8(bitPattern: data[2])
    }

    private func receive(_ event: HCIControllerEvent) async {
        switch event {
        case .reset(let error): reset(error)
        case .acl(let fragment):
            guard let link = links[fragment.handle] else { return }
            do {
                if let packet = try reassembler.receive(fragment) { emit(.l2cap(packet)) }
            } catch { try? await disconnect(link) }
        case .event(let event):
            let data = event.parameters
            switch event.code {
            case 0x05:
                guard data.count == 4, data[0] == 0 else { return }
                let handle = data.uint16(at: 1) & 0x0fff
                if let link = links.removeValue(forKey: handle) {
                    reassembler.disconnect(handle)
                    await controller.disconnected(handle: handle)
                    emit(.disconnected(link, reason: data[3]))
                }
            case 0x3e: await receiveLE(data)
            default: emit(.hci(event))
            }
        }
    }

    private func receiveLE(_ data: Data) async {
        guard let subevent = data.first else { return }
        switch subevent {
        case 0x01, 0x0a:
            let enhanced = subevent == 0x0a
            guard data.count == (enhanced ? 31 : 19) else { return }
            if data[1] != 0 {
                if let pending = connectionWaiter { finishConnection(pending.id, result: .failure(BluetoothHostError.controllerStatus(data[1]))) }
                return
            }
            guard let address = BluetoothAddress(data: Data(data[6..<12]))?.littleEndian,
                  let peer = try? BluetoothPeer(address: address, type: data[5]) else { return }
            let handle = data.uint16(at: 2) & 0x0fff
            let offset = enhanced ? 24 : 12
            let localAddress: BluetoothPeer? = enhanced ? privateAddress(Data(data[12..<18])) : nil
            let onAirPeer: BluetoothPeer? = enhanced ? privateAddress(Data(data[18..<24])) : nil
            let link = LELink(identifier: UUID(), handle: handle, peer: peer, central: data[4] == 0,
                              interval: data.uint16(at: offset), latency: data.uint16(at: offset + 2), supervisionTimeout: data.uint16(at: offset + 4), localAddress: localAddress, onAirPeer: onAirPeer)
            links[handle] = link
            if !link.central, info?.extendedAdvertising != true { advertisingEnabled = false }
            emit(.connected(link))
            if let pending = connectionWaiter, link.central,
               (peer.address == pending.peer.address || peer.type >= 2) {
                finishConnection(pending.id, result: .success(link))
            }
        case 0x02: decodeLegacyReports(data)
        case 0x0d: decodeExtendedReports(data)
        case 0x12:
            if data.count == 6 {
                advertisingActive.remove(data[2])
                if legacySet == data[2] { advertisingEnabled = false }
            }
            if let event = try? HCIEvent(data: Data([0x3e, UInt8(data.count)]) + data) { emit(.hci(event)) }
        default:
            if let event = try? HCIEvent(data: Data([0x3e, UInt8(data.count)]) + data) {
                if let (handle, update) = LELinkUpdate.decode(event), var link = links[handle] {
                    if case .parameters(0, let interval, let latency, let timeout) = update {
                        link = LELink(identifier: link.identifier, handle: link.handle, peer: link.peer, central: link.central,
                                      interval: interval, latency: latency, supervisionTimeout: timeout,
                                      localAddress: link.localAddress, onAirPeer: link.onAirPeer)
                        links[handle] = link
                    }
                    emit(.linkUpdated(link, update))
                } else { emit(.hci(event)) }
            }
        }
    }

    private func privateAddress(_ data: Data) -> BluetoothPeer? {
        guard let address = BluetoothAddress(data: data)?.littleEndian, address != .zero else { return nil }
        return try? BluetoothPeer(address: address, type: 1)
    }

    private func decodeLegacyReports(_ data: Data) {
        guard data.count >= 2 else { return }
        var offset = 2
        for _ in 0..<Int(data[1]) {
            guard data.count - offset >= 10 else { return }
            let length = Int(data[offset + 8])
            guard data.count - offset >= 10 + length else { return }
            if let address = BluetoothAddress(data: Data(data[(offset + 2)..<(offset + 8)]))?.littleEndian,
               let peer = try? BluetoothPeer(address: address, type: data[offset + 1]) {
                let rssi = data[offset + 9 + length]
                let report = Advertisement(peer: peer, eventType: UInt16(data[offset]), rssi: rssi == 127 ? nil : Int8(bitPattern: rssi),
                                           data: Data(data[(offset + 9)..<(offset + 9 + length)]), sid: nil)
                emit(.advertisement(report))
            }
            offset += 10 + length
        }
    }

    private func decodeExtendedReports(_ data: Data) {
        guard data.count >= 2 else { return }
        var offset = 2
        for _ in 0..<Int(data[1]) {
            guard data.count - offset >= 24 else { return }
            let length = Int(data[offset + 23])
            guard data.count - offset >= 24 + length else { return }
            if let address = BluetoothAddress(data: Data(data[(offset + 3)..<(offset + 9)]))?.littleEndian,
               let peer = try? BluetoothPeer(address: address, type: data[offset + 2]) {
                let rssi = data[offset + 13]
                let sid = data[offset + 11]
                let type = data.uint16(at: offset)
                let status = (type >> 5) & 3
                let key = "\(peer):\(sid):\(type & 0x1f)"
                let fragment = Data(data[(offset + 24)..<(offset + 24 + length)])
                let assembled = (partialReports.removeValue(forKey: key) ?? Data()) + fragment
                if status == 1, assembled.count <= 1650, partialReports.count < 64 { partialReports[key] = assembled }
                else if status != 1, assembled.count <= 1650 {
                    let report = Advertisement(peer: peer, eventType: type, rssi: rssi == 127 ? nil : Int8(bitPattern: rssi), data: assembled, sid: sid == 255 ? nil : sid, extended: true)
                    emit(.advertisement(report))
                }
            }
            offset += 24 + length
        }
    }

    private func reset(_ error: BluetoothHostError) {
        info = nil
        scanOperation?.task.cancel()
        scanOperation = nil
        scanRequested = false
        scanEnabled = false
        advertisingEnabled = false
        legacySet = nil
        advertisingSets.removeAll(); advertisingAddressTypes.removeAll(); advertisingActive.removeAll(); periodicActive.removeAll(); partialReports.removeAll(); ownAddressType = 0
        reassembler.reset()
        if let pending = connectionWaiter { finishConnection(pending.id, result: .failure(error)) }
        for link in links.values { emit(.disconnected(link, reason: 0x16)) }
        links.removeAll()
        emit(.unavailable(error))
    }
}
