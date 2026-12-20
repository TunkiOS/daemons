import Foundation
import Bluetooth
import BluetoothGATT

/// Description of a characteristic descriptor published by a local client.
public struct GATTDescriptorDefinition: Codable, Sendable, Equatable {
    public var uuid: BluetoothUUID
    public var permissions: UInt8
    public var value: Data

    public init(uuid: BluetoothUUID, permissions: UInt8 = 1, value: Data = Data()) {
        self.uuid = uuid
        self.permissions = permissions
        self.value = value
    }
}

/// A characteristic declaration, its initial value, and its descriptors.
public struct GATTCharacteristicDefinition: Codable, Sendable, Equatable {
    public var uuid: BluetoothUUID
    public var properties: UInt8
    public var permissions: UInt8
    public var value: Data
    public var descriptors: [GATTDescriptorDefinition]

    public init(uuid: BluetoothUUID, properties: UInt8, permissions: UInt8, value: Data = Data(), descriptors: [GATTDescriptorDefinition] = []) {
        self.uuid = uuid
        self.properties = properties
        self.permissions = permissions
        self.value = value
        self.descriptors = descriptors
    }
}

/// A service to publish, with included service handles owned by the same client.
public struct GATTServiceDefinition: Codable, Sendable, Equatable {
    public var uuid: BluetoothUUID
    public var primary: Bool
    public var characteristics: [GATTCharacteristicDefinition]
    public var includedServices: [UInt16]

    public init(uuid: BluetoothUUID, primary: Bool = true, characteristics: [GATTCharacteristicDefinition], includedServices: [UInt16] = []) {
        self.uuid = uuid
        self.primary = primary
        self.characteristics = characteristics
        self.includedServices = includedServices
    }
}

/// Assigned handles for a registered service.
public struct GATTServiceRegistration: Codable, Sendable, Equatable {
    public let handle: UInt16
    public let endHandle: UInt16
    public let characteristics: [UInt16]
    public let descriptors: [[UInt16]]
    public let includedServices: [UInt16]
}

/// The security attributes of the current LE link.
public struct LinkSecurity: Codable, Sendable, Equatable {
    public var encrypted: Bool
    public var authenticated: Bool
    public var secureConnections: Bool
    public var keySize: UInt8
    public init(encrypted: Bool = false, authenticated: Bool = false, secureConnections: Bool = false, keySize: UInt8 = 0) {
        self.encrypted = encrypted
        self.authenticated = authenticated
        self.secureConnections = secureConnections
        self.keySize = keySize
    }
}

/// A write to a local attribute, including the resulting complete value.
public struct GATTAttributeWrite: Codable, Sendable, Equatable {
    public let handle: UInt16
    public let value: Data
}

/// Requests passed to an application that owns a dynamic GATT service.
public enum GATTServerRequest: Sendable {
    case read(peer: BluetoothPeer, handle: UInt16, offset: UInt16, maximumLength: Int)
    case write(peer: BluetoothPeer, writes: [GATTAttributeWrite], prepared: Bool)
    case subscription(peer: BluetoothPeer, handle: UInt16, configuration: UInt16)
}

/// Result of a dynamic application request. A nil read value uses the stored value.
public typealias GATTServerHandler = @Sendable (GATTServerRequest) async throws -> Data?

/// Attribute definitions and owner information shared by all ATT bearers.
public actor LocalGATTDatabase {
    private struct Service: Sendable {
        let owner: UUID
        let uuid: BluetoothUUID
        let registration: GATTServiceRegistration
        let handler: GATTServerHandler?
        let properties: [UInt16: UInt8]
        let cccd: [UInt16: UInt16]
        let included: [UInt16]
    }

    private var database = GATTDatabase<Data>()
    private var services: [UInt16: Service] = [:]
    private var lastHandle: UInt16 = 0
    private var revision: UInt64 = 0
    private var definitionRevision: UInt64 = 0
    private var systemHandles: (changed: UInt16, features: UInt16, hash: UInt16, supported: UInt16)?
    private let systemOwner = UUID()
    private var deviceNameHandle: UInt16?

    public init() {}

    /// Register a service and allocate distinct handles for duplicate UUIDs.
    public func register(owner: UUID, service: GATTServiceDefinition, handler: GATTServerHandler? = nil) throws -> GATTServiceRegistration {
        guard service.characteristics.count <= 1024, service.includedServices.count <= 1024 else { throw BluetoothHostError.insufficientResources }
        let includes = try service.includedServices.map { handle -> GATTAttribute<Data>.Include in
            guard let existing = services[handle], existing.owner == owner else { throw BluetoothHostError.invalidHandle }
            return .init(serviceHandle: handle, endGroupHandle: existing.registration.endHandle, serviceUUID: existing.uuid)
        }
        let characteristics = try service.characteristics.map { definition -> GATTAttribute<Data>.Characteristic in
            guard definition.value.count <= 512, definition.descriptors.count <= 1024 else { throw BluetoothHostError.invalidParameter }
            var descriptors = try definition.descriptors.map { definition -> GATTAttribute<Data>.Descriptor in
                guard definition.value.count <= 512 else { throw BluetoothHostError.invalidParameter }
                return .init(uuid: definition.uuid, value: definition.value, permissions: .init(rawValue: definition.permissions))
            }
            if definition.properties & 0x30 != 0 {
                let matches = descriptors.filter { $0.uuid == .bit16(0x2902) }
                guard matches.count <= 1 else { throw BluetoothHostError.invalidParameter }
                if matches.isEmpty { descriptors.append(.init(uuid: .bit16(0x2902), value: Data([0, 0]), permissions: [.read, .write])) }
                else if matches[0].value != Data([0, 0]) { throw BluetoothHostError.invalidParameter }
            } else if descriptors.contains(where: { $0.uuid == .bit16(0x2902) }) { throw BluetoothHostError.invalidParameter }
            return .init(uuid: definition.uuid, value: definition.value, permissions: .init(rawValue: definition.permissions), properties: .init(rawValue: definition.properties), descriptors: descriptors)
        }
        let count = 1 + includes.count + characteristics.reduce(0) { $0 + 2 + $1.descriptors.count }
        guard count <= Int(UInt16.max) - Int(lastHandle) else { throw BluetoothHostError.insufficientResources }
        var includedHandles: [UInt16] = [], declarations: [UInt16] = [], values: [UInt16] = [], descriptors: [[UInt16]] = []
        let handle = database.add(service: .init(uuid: service.uuid, isPrimary: service.primary, characteristics: characteristics, includedServices: includes), includedServicesHandles: &includedHandles, characteristicDeclarationHandles: &declarations, characteristicValueHandles: &values, descriptorHandles: &descriptors)
        lastHandle = handle + UInt16(count - 1)
        let registration = GATTServiceRegistration(handle: handle, endHandle: lastHandle, characteristics: values, descriptors: descriptors, includedServices: includedHandles)
        var properties: [UInt16: UInt8] = [:], cccd: [UInt16: UInt16] = [:]
        for (index, characteristic) in characteristics.enumerated() {
            properties[values[index]] = characteristic.properties.rawValue
            for (descriptorIndex, descriptor) in characteristic.descriptors.enumerated() where descriptor.uuid == .bit16(0x2902) {
                cccd[descriptors[index][descriptorIndex]] = values[index]
            }
        }
        services[handle] = Service(owner: owner, uuid: service.uuid, registration: registration, handler: handler, properties: properties, cccd: cccd, included: service.includedServices)
        revision &+= 1
        definitionRevision &+= 1
        return registration
    }

    public func remove(owner: UUID, handle: UInt16) throws {
        guard let service = services[handle], service.owner == owner else { throw BluetoothHostError.invalidHandle }
        guard !services.values.contains(where: { $0.included.contains(handle) }) else { throw BluetoothHostError.busy }
        services.removeValue(forKey: handle)
        database.remove(service: handle)
        revision &+= 1
        definitionRevision &+= 1
    }

    /// Remove all owned services, including their references, when a client exits.
    public func remove(owner: UUID) {
        let handles = services.values.filter { $0.owner == owner }.map { $0.registration.handle }
        for handle in handles.sorted(by: >) {
            services.removeValue(forKey: handle)
            database.remove(service: handle)
        }
        if !handles.isEmpty { revision &+= 1; definitionRevision &+= 1 }
    }

    /// Install mandatory GAP and GATT services before admitting applications.
    public func installSystemServices(name: String) throws {
        guard systemHandles == nil else { return }
        let gap = try register(owner: systemOwner, service: .init(uuid: .bit16(0x1800), characteristics: [
            .init(uuid: .bit16(0x2a00), properties: 2, permissions: 1, value: Data(name.utf8.prefix(248))),
            .init(uuid: .bit16(0x2a01), properties: 2, permissions: 1, value: Data([0, 0]))
        ]))
        deviceNameHandle = gap.characteristics[0]
        let gatt = try register(owner: systemOwner, service: .init(uuid: .bit16(0x1801), characteristics: [
            .init(uuid: .bit16(0x2a05), properties: 0x20, permissions: 0, value: Data([1, 0, 0xff, 0xff])),
            .init(uuid: .bit16(0x2b29), properties: 0x0a, permissions: 3, value: Data([0])),
            .init(uuid: .bit16(0x2b2a), properties: 2, permissions: 1, value: Data(repeating: 0, count: 16)),
            .init(uuid: .bit16(0x2b3a), properties: 2, permissions: 1, value: Data([1]))
        ]))
        systemHandles = (gatt.characteristics[0], gatt.characteristics[1], gatt.characteristics[2], gatt.characteristics[3])
    }

    public func setDeviceName(_ name: String) throws {
        guard let handle = deviceNameHandle else { throw BluetoothHostError.unavailable }
        try update(owner: systemOwner, handle: handle, value: Data(name.utf8))
    }

    public func serviceUUIDs() -> [BluetoothUUID] {
        Set(services.values.map { $0.uuid.bit128 }).sorted { $0.rawValue < $1.rawValue }
    }

    public func serviceChangedHandle() -> UInt16? { systemHandles?.changed }
    public func clientFeaturesHandle() -> UInt16? { systemHandles?.features }
    public func databaseHashHandle() -> UInt16? { systemHandles?.hash }
    public func currentRevision() -> UInt64 { definitionRevision }

    /// Compute the GATT Database Hash over structural attributes in handle order.
    public func databaseHash() throws -> Data {
        var message = Data()
        let withValue: Set<BluetoothUUID> = [.bit16(0x2800), .bit16(0x2801), .bit16(0x2802), .bit16(0x2803), .bit16(0x2900)]
        let withoutValue: Set<BluetoothUUID> = [.bit16(0x2901), .bit16(0x2902), .bit16(0x2903), .bit16(0x2904), .bit16(0x2905)]
        for attribute in database where withValue.contains(attribute.uuid) || withoutValue.contains(attribute.uuid) {
            message += Data(littleEndian: attribute.handle) + Data(attribute.uuid.littleEndian)
            if withValue.contains(attribute.uuid) { message += attribute.value }
        }
        return Data(try SMPAlgorithms.cmac(key: Data(repeating: 0, count: 16), message: message).reversed())
    }

    public func attributes(start: UInt16, end: UInt16) -> [GATTDatabase<Data>.Attribute] {
        guard start <= end else { return [] }
        return database.filter { (start...end).contains($0.handle) }
    }

    public func groupEnd(handle: UInt16) -> UInt16? { services[handle]?.registration.endHandle }

    private func service(for handle: UInt16) -> Service? {
        services.values.first { ($0.registration.handle...$0.registration.endHandle).contains(handle) }
    }

    public func attribute(_ handle: UInt16) throws -> GATTDatabase<Data>.Attribute {
        guard database.contains(handle: handle) else { throw ATTError.invalidHandle }
        return database[handle: handle]
    }

    public func configuration(for handle: UInt16) -> UInt16? { service(for: handle)?.cccd[handle] }
    public func descriptor(for characteristic: UInt16) -> UInt16? { service(for: characteristic)?.cccd.first(where: { $0.value == characteristic })?.key }
    public func properties(for handle: UInt16) -> UInt8? { service(for: handle)?.properties[handle] }

    public func validate(_ handle: UInt16, writing: Bool, security: LinkSecurity, signed: Bool = false) throws {
        let attribute = try attribute(handle)
        let permissions = attribute.permissions
        let allowed: ATTAttributePermissions = writing ? .write : .read
        let encrypted: ATTAttributePermissions = writing ? .writeEncrypt : .readEncrypt
        let authenticated: ATTAttributePermissions = writing ? .writeAuthentication : .readAuthentication
        guard permissions.contains(allowed) || permissions.contains(encrypted) || permissions.contains(authenticated) else {
            throw writing ? ATTError.writeNotPermitted : ATTError.readNotPermitted
        }
        if permissions.contains(authenticated), !security.authenticated { throw ATTError.insufficientAuthentication }
        if (permissions.contains(encrypted) || (permissions.contains(authenticated) && !signed)), !security.encrypted { throw ATTError.insufficientEncryption }
        if permissions.contains(.authorized), service(for: handle)?.handler == nil { throw ATTError.insufficientAuthorization }
    }

    public func read(peer: BluetoothPeer, handle: UInt16, offset: UInt16, maximumLength: Int, security: LinkSecurity) async throws -> Data {
        try validate(handle, writing: false, security: security)
        let attribute = try self.attribute(handle)
        if handle == systemHandles?.hash {
            let hash = try databaseHash()
            guard offset <= 16 else { throw ATTError.invalidOffset }
            return Data(hash.dropFirst(Int(offset)).prefix(maximumLength))
        }
        let service = service(for: handle)
        var value = attribute.value
        // Declaration attributes are always read directly from the database.
        if attribute.uuid != .bit16(0x2800), attribute.uuid != .bit16(0x2801), attribute.uuid != .bit16(0x2802), attribute.uuid != .bit16(0x2803),
           let handler = service?.handler {
            if let result = try await handler(.read(peer: peer, handle: handle, offset: offset, maximumLength: maximumLength)) {
                guard result.count <= 512 else { throw ATTError.invalidAttributeValueLength }
                value = result
            }
            guard database.contains(handle: handle), self.service(for: handle)?.owner == service?.owner else { throw ATTError.invalidHandle }
        }
        guard Int(offset) <= value.count else { throw ATTError.invalidOffset }
        return Data(value.dropFirst(Int(offset)).prefix(maximumLength))
    }

    /// Validate every write before changing any values in the shared database.
    public func write(peer: BluetoothPeer, writes: [GATTAttributeWrite], prepared: Bool, security: LinkSecurity, signed: Bool = false) async throws {
        var byService: [UInt16: [GATTAttributeWrite]] = [:]
        let startRevision = revision
        for write in writes {
            guard write.value.count <= 512 else { throw ATTError.invalidAttributeValueLength }
            try validate(write.handle, writing: true, security: security, signed: signed)
            guard let service = service(for: write.handle), service.cccd[write.handle] == nil else { throw ATTError.invalidHandle }
            byService[service.registration.handle, default: []].append(write)
        }
        for (handle, group) in byService {
            if let handler = services[handle]?.handler { _ = try await handler(.write(peer: peer, writes: group, prepared: prepared)) }
        }
        guard revision == startRevision else { throw ATTError.unlikelyError }
        for write in writes { database.write(write.value, forAttribute: write.handle) }
        revision &+= 1
    }

    public func subscription(peer: BluetoothPeer, characteristic: UInt16, configuration: UInt16) async throws {
        if let handler = service(for: characteristic)?.handler { _ = try await handler(.subscription(peer: peer, handle: characteristic, configuration: configuration)) }
    }

    /// Update a characteristic value on behalf of its registered owner.
    public func update(owner: UUID, handle: UInt16, value: Data) throws {
        guard let service = service(for: handle), service.owner == owner, service.properties[handle] != nil else { throw BluetoothHostError.invalidHandle }
        guard value.count <= 512 else { throw BluetoothHostError.invalidParameter }
        database.write(value, forAttribute: handle)
        revision &+= 1
    }
}
