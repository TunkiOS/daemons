import Foundation
import Bluetooth
import BluetoothGATT

/// Service instance discovered in a peer's attribute database.
public struct RemoteGATTService: Codable, Equatable, Sendable {
    public let uuid: BluetoothUUID
    public let handle: UInt16
    public let endHandle: UInt16
    public let primary: Bool
    public init(uuid: BluetoothUUID, handle: UInt16, endHandle: UInt16, primary: Bool) {
        self.uuid = uuid; self.handle = handle; self.endHandle = endHandle; self.primary = primary
    }
}

/// Characteristic instance. The value handle is distinct from its declaration.
public struct RemoteGATTCharacteristic: Codable, Equatable, Sendable {
    public let uuid: BluetoothUUID
    public let declarationHandle: UInt16
    public let valueHandle: UInt16
    public let endHandle: UInt16
    public let properties: UInt8
    public init(uuid: BluetoothUUID, declarationHandle: UInt16, valueHandle: UInt16, endHandle: UInt16, properties: UInt8) {
        self.uuid = uuid; self.declarationHandle = declarationHandle; self.valueHandle = valueHandle; self.endHandle = endHandle; self.properties = properties
    }
}

/// Descriptor instance discovered in a characteristic's handle range.
public struct RemoteGATTDescriptor: Codable, Equatable, Sendable {
    public let uuid: BluetoothUUID
    public let handle: UInt16
}

/// A value read using an attribute-type query.
public struct RemoteGATTValue: Codable, Equatable, Sendable {
    public let handle: UInt16
    public let value: Data
}

/// A prepared write to a remote attribute, optionally beginning at an offset.
public struct RemoteGATTWrite: Sendable {
    public let handle: UInt16
    public let offset: UInt16
    public let value: Data

    public init(handle: UInt16, offset: UInt16 = 0, value: Data) {
        self.handle = handle
        self.offset = offset
        self.value = value
    }
}

/// Complete handle-based client procedures over a bidirectional ATT bearer.
public actor HostGATTClient {
    public let bearer: ATTBearer
    private var reliableWriteActive = false
    private var transactionOwner: UUID?
    private var transactionBusy = false
    private var transactionAborted = false

    public init(bearer: ATTBearer) { self.bearer = bearer }

    /// Discover primary and secondary service instances.
    public func services(primary: Bool = true) async throws -> [RemoteGATTService] {
        var result: [RemoteGATTService] = []
        var start: UInt16 = 1
        let type = BluetoothUUID.bit16(primary ? 0x2800 : 0x2801)
        while true {
            do {
                let response = try await bearer.request(ATTReadByGroupTypeRequest(startHandle: start, endHandle: UInt16.max, type: type), expecting: ATTReadByGroupTypeResponse<Data>.self)
                guard !response.attributeData.isEmpty else { throw BluetoothHostError.invalidPacket }
                var next = start
                for entry in response.attributeData {
                    guard entry.attributeHandle >= next, entry.endGroupHandle >= entry.attributeHandle,
                          let uuid = BluetoothUUID(data: entry.value)?.littleEndian else { throw BluetoothHostError.invalidPacket }
                    result.append(RemoteGATTService(uuid: uuid, handle: entry.attributeHandle, endHandle: entry.endGroupHandle, primary: primary))
                    next = entry.endGroupHandle == UInt16.max ? UInt16.max : entry.endGroupHandle + 1
                }
                if result.last?.endHandle == UInt16.max { break }
                start = next
            } catch let error as ATTErrorResponse where error.error == .attributeNotFound { break }
        }
        return result
    }

    /// Discover service declarations of a specific UUID.
    public func services(uuid: BluetoothUUID, primary: Bool = true) async throws -> [RemoteGATTService] {
        // A complete discovery also preserves instances and canonical UUIDs
        // on peers whose service UUID encoding differs from the query.
        try await services(primary: primary).filter { $0.uuid.bit128 == uuid.bit128 }
    }

    /// Discover included service declarations within a service range.
    public func includedServices(in service: RemoteGATTService) async throws -> [RemoteGATTService] {
        let entries = try await readByType(uuid: .bit16(0x2802), start: service.handle, end: service.endHandle)
        var result: [RemoteGATTService] = []
        for entry in entries {
            guard entry.value.count == 4 || entry.value.count == 6 else { throw BluetoothHostError.invalidPacket }
            let handle = entry.value.uint16(at: 0)
            let end = entry.value.uint16(at: 2)
            guard handle > 0, handle <= end else { throw BluetoothHostError.invalidPacket }
            let uuidData: Data
            if entry.value.count == 6 { uuidData = Data(entry.value.dropFirst(4)) }
            else { uuidData = try await read(handle: handle) }
            guard let uuid = BluetoothUUID(data: uuidData)?.littleEndian else { throw BluetoothHostError.invalidPacket }
            result.append(RemoteGATTService(uuid: uuid, handle: handle, endHandle: end, primary: false))
        }
        return result
    }

    /// Discover characteristic declarations and infer descriptor ranges.
    public func characteristics(in service: RemoteGATTService) async throws -> [RemoteGATTCharacteristic] {
        let entries = try await readByType(uuid: .bit16(0x2803), start: service.handle, end: service.endHandle)
        return try entries.enumerated().map { index, entry in
            guard entry.value.count == 5 || entry.value.count == 19 else { throw BluetoothHostError.invalidPacket }
            let valueHandle = entry.value.uint16(at: 1)
            let end = index + 1 < entries.count ? entries[index + 1].handle - 1 : service.endHandle
            guard valueHandle > entry.handle, valueHandle <= end,
                  let uuid = BluetoothUUID(data: Data(entry.value.dropFirst(3)))?.littleEndian else { throw BluetoothHostError.invalidPacket }
            return RemoteGATTCharacteristic(uuid: uuid, declarationHandle: entry.handle, valueHandle: valueHandle, endHandle: end, properties: entry.value[0])
        }
    }

    /// Discover all descriptor instances after the characteristic's value handle.
    public func descriptors(in characteristic: RemoteGATTCharacteristic) async throws -> [RemoteGATTDescriptor] {
        guard characteristic.valueHandle < characteristic.endHandle else { return [] }
        var start = characteristic.valueHandle + 1
        let end = characteristic.endHandle
        var result: [RemoteGATTDescriptor] = []
        while start <= end {
            do {
                let response = try await bearer.request(ATTFindInformationRequest(startHandle: start, endHandle: end), expecting: ATTFindInformationResponse.self)
                let entries: [RemoteGATTDescriptor]
                switch response.attributeData {
                case .bit16(let values): entries = values.map { .init(uuid: .bit16($0.uuid), handle: $0.handle) }
                case .bit128(let values): entries = values.map { .init(uuid: .bit128($0.uuid), handle: $0.handle) }
                }
                guard !entries.isEmpty else { throw BluetoothHostError.invalidPacket }
                var previous: UInt16 = start - 1
                for entry in entries {
                    guard entry.handle > previous, entry.handle <= end else { throw BluetoothHostError.invalidPacket }
                    result.append(entry)
                    previous = entry.handle
                }
                if previous == end { break }
                start = previous + 1
            } catch let error as ATTErrorResponse where error.error == .attributeNotFound { break }
        }
        return result
    }

    /// Read attributes matching the specified type using an inclusive handle range.
    public func readByType(uuid: BluetoothUUID, start: UInt16, end: UInt16) async throws -> [RemoteGATTValue] {
        guard start > 0, start <= end else { throw BluetoothHostError.invalidParameter }
        var result: [RemoteGATTValue] = []
        var next = start
        while next <= end {
            do {
                let response = try await bearer.request(ATTReadByTypeRequest(startHandle: next, endHandle: end, attributeType: uuid), expecting: ATTReadByTypeResponse<Data>.self)
                guard !response.attributeData.isEmpty else { throw BluetoothHostError.invalidPacket }
                var previous = next - 1
                for entry in response.attributeData {
                    guard entry.handle > previous, entry.handle <= end else { throw BluetoothHostError.invalidPacket }
                    result.append(RemoteGATTValue(handle: entry.handle, value: entry.value))
                    previous = entry.handle
                }
                if previous == end { break }
                next = previous + 1
            } catch let error as ATTErrorResponse where error.error == .attributeNotFound { break }
        }
        return result
    }

    /// Read a complete attribute, issuing Read Blob requests as necessary.
    public func read(handle: UInt16, offset: UInt16 = 0, maximumLength: Int = 512) async throws -> Data {
        guard handle != 0, maximumLength > 0, maximumLength <= Int(UInt16.max), Int(offset) <= maximumLength else { throw BluetoothHostError.invalidParameter }
        let chunkSize = Int(await bearer.mtu) - 1
        var value: Data
        if offset == 0 {
            value = try await bearer.request(ATTReadRequest(handle: handle), expecting: ATTReadResponse<Data>.self).attributeValue
        } else {
            value = try await bearer.request(ATTReadBlobRequest(handle: handle, offset: offset), expecting: ATTReadBlobResponse<Data>.self).partAttributeValue
        }
        var lastLength = value.count
        while lastLength == chunkSize, Int(offset) + value.count < maximumLength {
            do {
                let response = try await bearer.request(ATTReadBlobRequest(handle: handle, offset: offset + UInt16(value.count)), expecting: ATTReadBlobResponse<Data>.self)
                guard Int(offset) + value.count + response.partAttributeValue.count <= maximumLength else { throw BluetoothHostError.invalidPacket }
                value += response.partAttributeValue
                lastLength = response.partAttributeValue.count
            } catch let error as ATTErrorResponse where error.error == .attributeNotLong || error.error == .invalidOffset { break }
        }
        guard value.count + Int(offset) <= maximumLength else { throw BluetoothHostError.invalidPacket }
        return value
    }

    public func readMultiple(handles: [UInt16], variableLength: Bool = false) async throws -> Data {
        let mtu = Int(await bearer.mtu)
        guard handles.count >= 2, handles.count * 2 + 1 <= mtu, handles.allSatisfy({ $0 != 0 }) else { throw BluetoothHostError.invalidParameter }
        var request = Data([variableLength ? ATTOpcode.readMultipleVariableLengthRequest.rawValue : ATTOpcode.readMultipleRequest.rawValue])
        for handle in handles { request += Data(littleEndian: handle) }
        return Data(try await bearer.requestRaw(request).dropFirst())
    }

    /// Write a short attribute or use Prepare/Execute Write for long values.
    public func write(handle: UInt16, value: Data, withResponse: Bool = true, offset: UInt16 = 0) async throws {
        guard !reliableWriteActive else { throw BluetoothHostError.busy }
        guard handle != 0, value.count + Int(offset) <= 512 else { throw BluetoothHostError.invalidParameter }
        let mtu = Int(await bearer.mtu)
        guard !reliableWriteActive else { throw BluetoothHostError.busy }
        if !withResponse {
            guard offset == 0, value.count <= mtu - 3 else { throw BluetoothHostError.invalidParameter }
            try await bearer.writeCommand(handle: handle, value: value)
        } else if offset == 0, value.count <= mtu - 3 {
            _ = try await bearer.requestRaw(Data(ATTWriteRequest(handle: handle, value: value)))
        } else { try await reliableWrite([RemoteGATTWrite(handle: handle, offset: offset, value: value)]) }
    }

    public func signedWrite(handle: UInt16, value: Data) async throws {
        guard !reliableWriteActive else { throw BluetoothHostError.busy }
        try await bearer.signedWrite(handle: handle, value: value)
    }

    /// Execute a set of reliable writes as a single ATT transaction.
    public func reliableWrite(_ writes: [RemoteGATTWrite]) async throws {
        guard !reliableWriteActive, !writes.isEmpty else { throw BluetoothHostError.busy }
        guard writes.allSatisfy(Self.validWrite) else { throw BluetoothHostError.invalidParameter }
        reliableWriteActive = true
        defer { reliableWriteActive = false }
        do {
            for write in writes { try await prepare(write) }
            _ = try await bearer.requestRaw(Data(ATTExecuteWriteRequest.write))
        } catch {
            await cancelPreparedWrites()
            throw error
        }
    }

    /// Reserve this ATT bearer for one client's multi-request reliable write.
    public func beginReliableWrite(owner: UUID) throws {
        guard !reliableWriteActive else { throw BluetoothHostError.busy }
        reliableWriteActive = true
        transactionOwner = owner
    }

    /// Prepare a value remotely and verify every echoed fragment.
    public func prepareReliableWrite(owner: UUID, write: RemoteGATTWrite) async throws {
        guard transactionOwner == owner else { throw BluetoothHostError.unauthorized }
        guard !transactionBusy else { throw BluetoothHostError.busy }
        guard Self.validWrite(write) else { throw BluetoothHostError.invalidParameter }
        transactionBusy = true
        do {
            try await prepare(write)
            guard !transactionAborted else { throw CancellationError() }
            transactionBusy = false
        } catch {
            await cancelPreparedWrites()
            clearTransaction()
            throw error
        }
    }

    /// Commit or discard the fragments prepared by this client.
    public func endReliableWrite(owner: UUID, execute: Bool) async throws {
        guard transactionOwner == owner else { throw BluetoothHostError.unauthorized }
        guard !transactionBusy else { throw BluetoothHostError.busy }
        transactionBusy = true
        defer { clearTransaction() }
        do { _ = try await bearer.requestRaw(Data(execute ? ATTExecuteWriteRequest.write : ATTExecuteWriteRequest.cancel)) }
        catch { await cancelPreparedWrites(); throw error }
    }

    /// Cancel a released client's queue, including a prepare currently in flight.
    public func abandonReliableWrite(owner: UUID) async {
        guard transactionOwner == owner else { return }
        transactionAborted = true
        if transactionBusy { return }
        transactionBusy = true
        await cancelPreparedWrites()
        clearTransaction()
    }

    private func clearTransaction() {
        transactionOwner = nil
        transactionBusy = false
        transactionAborted = false
        reliableWriteActive = false
    }

    private static func validWrite(_ write: RemoteGATTWrite) -> Bool {
        write.handle != 0 && Int(write.offset) + write.value.count <= 512
    }

    private func prepare(_ write: RemoteGATTWrite) async throws {
        let chunkSize = Int(await bearer.mtu) - 5
        for index in stride(from: 0, to: max(1, write.value.count), by: chunkSize) {
            let chunk = Data(write.value[index..<min(index + chunkSize, write.value.count)])
            let offset = write.offset + UInt16(index)
            let response = try await bearer.request(ATTPrepareWriteRequest(handle: write.handle, offset: offset, partValue: chunk), expecting: ATTPrepareWriteResponse<Data>.self)
            guard response.handle == write.handle, response.offset == offset, response.partValue == chunk else { throw BluetoothHostError.invalidPacket }
        }
    }

    private func cancelPreparedWrites() async {
        // Cleanup must run even when the application canceled its original request.
        let bearer = self.bearer
        await Task { _ = try? await bearer.requestRaw(Data(ATTExecuteWriteRequest.cancel)) }.value
    }

    /// Subscribe to notifications or indications by their CCCD handle.
    public func subscribe(descriptor: UInt16, notifications: Bool, indications: Bool) async throws {
        let configuration: UInt16 = (notifications ? 1 : 0) | (indications ? 2 : 0)
        try await write(handle: descriptor, value: Data(littleEndian: configuration))
    }
}
