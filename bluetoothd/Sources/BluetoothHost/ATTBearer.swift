import Foundation
import Bluetooth
import BluetoothGATT

/// A value update received from the remote ATT server.
public struct GATTValueUpdate: Sendable, Equatable {
    public let handle: UInt16
    public let value: Data
    public let indication: Bool
}

/// Shared peer state across the fixed and enhanced ATT bearers.
public actor ATTClientState {
    private var subscriptions: [UInt16: UInt16] = [:]
    private var features: UInt8 = 0
    private var hash: Data?
    public init() {}
    func subscription(_ handle: UInt16) -> UInt16 { subscriptions[handle, default: 0] }
    func setSubscription(_ handle: UInt16, _ value: UInt16) { subscriptions[handle] = value }
    func clientFeatures() -> UInt8 { features }
    func setFeatures(_ value: UInt8) { features = value }
    func databaseHash() -> Data? { hash }
    func setHash(_ value: Data?) { hash = value }
}

/// One bidirectional ATT bearer. Local requests and peer requests maintain
/// independent transactions, so GAP role does not determine GATT role.
public actor ATTBearer {
    private struct Request {
        let id: UUID
        let opcode: ATTOpcode
        let bytes: Data
        let continuation: CheckedContinuation<Data, any Error>
    }
    private struct Fragment {
        let handle: UInt16
        let offset: UInt16
        let value: Data
    }

    public let peer: BluetoothPeer
    public let preferredMTU: UInt16
    public private(set) var mtu: UInt16 = 23
    private let database: LocalGATTDatabase
    private let transmit: @Sendable (Data) async throws -> Void
    private let terminate: @Sendable () async -> Void
    private let mtuChanged: @Sendable (UInt16) async -> Void
    private let bondStore: BondStore?
    private var requests: [Request] = []
    private var active: Request?
    private var timer: Task<Void, Never>?
    private var serverQueue: [Data] = []
    private var serverProcessing = false
    private var peerRequestPending = false
    private var prepared: [Fragment] = []
    private let sharedState: ATTClientState
    private let enhanced: Bool
    private var indication: (UUID, CheckedContinuation<Void, any Error>)?
    private var indicationTimer: Task<Void, Never>?
    private var listeners: [UUID: AsyncStream<GATTValueUpdate>.Continuation] = [:]
    private var closed = false
    private var exchangedMTU = false
    private var security = LinkSecurity()
    private var awarenessPending = false

    public init(peer: BluetoothPeer, database: LocalGATTDatabase, preferredMTU: UInt16 = 247,
                bondStore: BondStore? = nil, sharedState: ATTClientState = ATTClientState(), enhancedMTU: UInt16? = nil, transmit: @escaping @Sendable (Data) async throws -> Void,
                terminate: @escaping @Sendable () async -> Void,
                mtuChanged: @escaping @Sendable (UInt16) async -> Void = { _ in }) {
        self.peer = peer
        self.database = database
        self.bondStore = bondStore
        self.sharedState = sharedState
        self.enhanced = enhancedMTU != nil
        if let enhancedMTU { self.mtu = min(max(enhancedMTU, 64), 517); self.exchangedMTU = true }
        self.preferredMTU = min(max(preferredMTU, 23), 517)
        self.transmit = transmit
        self.terminate = terminate
        self.mtuChanged = mtuChanged
    }

    public func setSecurity(_ value: LinkSecurity) async {
        let wasEncrypted = security.encrypted
        security = value
        if !enhanced, value.encrypted, !wasEncrypted, let bondStore, let bond = await bondStore.bond(for: peer) {
            await sharedState.setFeatures(bond.clientFeatures ?? 0)
            await sharedState.setHash(bond.knownDatabaseHash)
            let current = try? await database.databaseHash()
            let changed = await database.serviceChangedHandle()
            for record in await bondStore.subscriptions(for: peer) {
                guard (record.databaseHash != nil && record.databaseHash == current) || record.characteristic == changed,
                      let descriptor = await database.descriptor(for: record.characteristic) else { continue }
                await sharedState.setSubscription(descriptor, record.configuration)
            }
            if bond.knownDatabaseHash != current { Task { [weak self] in await self?.databaseChanged() } }
        }
    }

    public func databaseChanged() async {
        guard let handle = await database.serviceChangedHandle() else { return }
        if let knownHash = await sharedState.databaseHash(), knownHash == (try? await database.databaseHash()) { return }
        if let descriptor = await database.descriptor(for: handle), await sharedState.subscription(descriptor) & 2 != 0 {
            do { try await notify(handle: handle, value: Data([1, 0, 0xff, 0xff]), confirm: true); try await markAware() }
            catch { /* A disconnected or unresponsive client remains change-unaware. */ }
        }
    }

    private func markAware() async throws {
        let hash = try await database.databaseHash()
        await sharedState.setHash(hash)
        awarenessPending = false
        if security.encrypted { try await bondStore?.saveClientState(peer: peer, hash: hash) }
    }

    private func guardCaching(_ opcode: ATTOpcode, _ bytes: Data) async throws -> Bool {
        guard await sharedState.clientFeatures() & 1 != 0 else { return true }
        if awarenessPending { try await markAware(); return true }
        let knownHash = await sharedState.databaseHash()
        guard let hash = try? await database.databaseHash(), hash != knownHash else { return true }
        if opcode == .maximumTransmissionUnitRequest || opcode == .findInformationRequest || opcode == .findByTypeRequest || opcode == .readByGroupTypeRequest { return true }
        if opcode == .readByTypeRequest, let request = ATTReadByTypeRequest(data: bytes),
           request.attributeType == .bit16(0x2802) || request.attributeType == .bit16(0x2803) || (request.startHandle == 1 && request.endHandle == UInt16.max) { return true }
        if opcode.type == .command { return false }
        awarenessPending = true
        throw ATTError(rawValue: 0x12)
    }

    public func updates() -> AsyncStream<GATTValueUpdate> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: GATTValueUpdate.self, bufferingPolicy: .bufferingOldest(128))
        listeners[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.removeListener(id) } }
        return stream
    }

    private func removeListener(_ id: UUID) { listeners.removeValue(forKey: id) }

    public func exchangeMTU() async throws -> UInt16 {
        if exchangedMTU { return mtu }
        let response = try await request(ATTMaximumTransmissionUnitRequest(clientMTU: preferredMTU), expecting: ATTMaximumTransmissionUnitResponse.self)
        guard (23...517).contains(response.serverMTU) else { throw BluetoothHostError.invalidPacket }
        mtu = min(preferredMTU, response.serverMTU)
        exchangedMTU = true
        await mtuChanged(mtu)
        return mtu
    }

    /// Submit a PureSwift request PDU and decode its typed response.
    public func request<T: ATTProtocolDataUnit, R: ATTProtocolDataUnit>(_ request: T, expecting: R.Type) async throws -> R {
        let response = try await requestRaw(Data(request))
        guard let value = R(data: response) else { throw BluetoothHostError.invalidPacket }
        return value
    }

    public func requestRaw(_ data: Data) async throws -> Data {
        guard !closed, data.count <= mtu, let first = data.first, let opcode = ATTOpcode(rawValue: first), opcode.type == .request else {
            throw BluetoothHostError.invalidParameter
        }
        guard requests.count < 256 else { throw BluetoothHostError.insufficientResources }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                requests.append(Request(id: id, opcode: opcode, bytes: data, continuation: continuation))
                startRequest()
            }
        } onCancel: {
            Task { await self.cancelRequest(id) }
        }
    }

    private func startRequest() {
        guard !closed, active == nil, !requests.isEmpty else { return }
        let request = requests.removeFirst()
        active = request
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            await self?.expireRequest(request.id)
        }
        Task { [weak self, transmit] in
            do { try await transmit(request.bytes) }
            catch { await self?.abort(error) }
        }
    }

    private func cancelRequest(_ id: UUID) async {
        if active?.id == id { await abort(CancellationError()) }
        else if let index = requests.firstIndex(where: { $0.id == id }) {
            requests.remove(at: index).continuation.resume(throwing: CancellationError())
        }
    }

    private func expireRequest(_ id: UUID) async {
        if active?.id == id { await abort(BluetoothHostError.timedOut) }
    }

    /// Send a write command without allocating a request transaction.
    public func writeCommand(handle: UInt16, value: Data) async throws {
        let data = Data(ATTWriteCommand(handle: handle, value: value))
        guard !closed, data.count <= mtu else { throw BluetoothHostError.invalidParameter }
        try await transmit(data)
    }

    public func signedWrite(handle: UInt16, value: Data) async throws {
        guard !closed, !security.encrypted, let bondStore, handle != 0, value.count <= Int(mtu) - 15 else { throw BluetoothHostError.invalidParameter }
        let message = Data([ATTOpcode.signedWriteCommand.rawValue]) + Data(littleEndian: handle) + value
        let signature = try await bondStore.sign(peer: peer, message: message)
        try await transmit(message + signature)
    }

    /// Receive one complete ATT PDU from the link's L2CAP channel.
    public func receive(_ bytes: Data) async {
        guard !closed, let first = bytes.first else { return }
        guard bytes.count <= mtu else { await abort(BluetoothHostError.invalidPacket); return }
        guard let opcode = ATTOpcode(rawValue: first) else {
            if first & 0x40 == 0 { try? await transmit(Data([0x01, first, 0, 0, ATTError.requestNotSupported.rawValue])) }
            return
        }
        switch opcode.type {
        case .response:
            guard let request = active else { return }
            if opcode == .errorResponse {
                guard let error = ATTErrorResponse(data: bytes), error.request == request.opcode else { await abort(BluetoothHostError.invalidPacket); return }
                finishRequest(.failure(error))
            } else {
                guard opcode == request.opcode.response else { await abort(BluetoothHostError.invalidPacket); return }
                finishRequest(.success(bytes))
            }
        case .notification, .indication:
            if opcode == .handleValueMultipleNotification {
                var offset = 1
                while offset < bytes.count {
                    guard bytes.count - offset >= 4 else { return }
                    let handle = bytes.uint16(at: offset)
                    let length = Int(bytes.uint16(at: offset + 2))
                    guard bytes.count - offset >= 4 + length else { return }
                    publish(GATTValueUpdate(handle: handle, value: Data(bytes[(offset + 4)..<(offset + 4 + length)]), indication: false))
                    offset += 4 + length
                }
            } else {
                guard bytes.count >= 3 else { return }
                let handle = bytes.uint16(at: 1)
                if opcode == .handleValueIndication {
                    do { try await transmit(Data([ATTOpcode.handleValueConfirmation.rawValue])) }
                    catch { await abort(error); return }
                }
                publish(GATTValueUpdate(handle: handle, value: Data(bytes.dropFirst(3)), indication: opcode == .handleValueIndication))
            }
        case .confirmation:
            if bytes.count == 1, let pending = indication {
                indication = nil
                indicationTimer?.cancel()
                pending.1.resume()
            }
        case .request, .command:
            if opcode.type == .request {
                guard !peerRequestPending else { await abort(BluetoothHostError.invalidPacket); return }
                peerRequestPending = true
            }
            guard serverQueue.count < 128 else { await abort(BluetoothHostError.insufficientResources); return }
            serverQueue.append(bytes)
            processServerQueue()
        }
    }

    private func publish(_ update: GATTValueUpdate) {
        for (id, continuation) in listeners {
            if case .dropped = continuation.yield(update) {
                continuation.finish()
                listeners.removeValue(forKey: id)
            }
        }
    }

    private func finishRequest(_ result: Result<Data, any Error>) {
        guard let request = active else { return }
        active = nil
        timer?.cancel()
        timer = nil
        request.continuation.resume(with: result)
        startRequest()
    }

    private func processServerQueue() {
        guard !closed, !serverProcessing, !serverQueue.isEmpty else { return }
        serverProcessing = true
        let bytes = serverQueue.removeFirst()
        Task { [weak self] in await self?.serverRequest(bytes) }
    }

    private func serverRequest(_ bytes: Data) async {
        guard !closed, let opcode = bytes.first.flatMap(ATTOpcode.init(rawValue:)) else { return }
        let response: Data?
        do { response = try await respond(opcode, bytes) }
        catch {
            let status = (error as? ATTError) ?? .unlikelyError
            let handle: UInt16 = bytes.count >= 3 && opcode != .maximumTransmissionUnitRequest && opcode != .executeWriteRequest ? bytes.uint16(at: 1) : 0
            response = opcode.type == .request ? Data(ATTErrorResponse(request: opcode, attributeHandle: handle, error: status)) : nil
        }
        if closed { return }
        do { if let response { try await transmit(response) } }
        catch { await abort(error); return }
        if opcode.type == .request { peerRequestPending = false }
        serverProcessing = false
        processServerQueue()
        if opcode == .maximumTransmissionUnitRequest, response?.first == ATTOpcode.maximumTransmissionUnitResponse.rawValue {
            await mtuChanged(mtu)
        }
    }

    private func respond(_ opcode: ATTOpcode, _ bytes: Data) async throws -> Data? {
        guard try await guardCaching(opcode, bytes) else { return nil }
        switch opcode {
        case .maximumTransmissionUnitRequest:
            guard !enhanced else { throw ATTError.requestNotSupported }
            guard let request = ATTMaximumTransmissionUnitRequest(data: bytes), (23...517).contains(request.clientMTU) else { throw ATTError.invalidPDU }
            mtu = min(preferredMTU, request.clientMTU)
            exchangedMTU = true
            return Data(ATTMaximumTransmissionUnitResponse(serverMTU: preferredMTU))
        case .findInformationRequest:
            guard let request = ATTFindInformationRequest(data: bytes) else { throw ATTError.invalidPDU }
            let attributes = try await range(request.startHandle, request.endHandle)
            guard let first = attributes.first else { throw ATTError.attributeNotFound }
            let size = wireUUID(first.uuid).count
            var result = Data([ATTOpcode.findInformationResponse.rawValue, size == 2 ? 1 : 2])
            for attribute in attributes {
                let uuid = wireUUID(attribute.uuid)
                guard uuid.count == size, result.count + 2 + size <= mtu else { break }
                result += Data(littleEndian: attribute.handle) + uuid
            }
            return result
        case .findByTypeRequest:
            guard bytes.count >= 7 else { throw ATTError.invalidPDU }
            let type = BluetoothUUID.bit16(bytes.uint16(at: 5))
            let attributes = try await range(bytes.uint16(at: 1), bytes.uint16(at: 3))
            var result = Data([ATTOpcode.findByTypeResponse.rawValue])
            let value = Data(bytes.dropFirst(7))
            for attribute in attributes where attribute.uuid == type && attribute.value == value {
                let end = await database.groupEnd(handle: attribute.handle) ?? attribute.handle
                guard result.count + 4 <= mtu else { break }
                result += Data(littleEndian: attribute.handle) + Data(littleEndian: end)
            }
            guard result.count > 1 else { throw ATTError.attributeNotFound }
            return result
        case .readByGroupTypeRequest:
            guard let request = ATTReadByGroupTypeRequest(data: bytes) else { throw ATTError.invalidPDU }
            let type = request.type
            guard type == .bit16(0x2800) || type == .bit16(0x2801) else { throw ATTError.unsupportedGroupType }
            let attributes = try await range(request.startHandle, request.endHandle).filter { $0.uuid == type }
            var entries: [ATTReadByGroupTypeResponse<Data>.AttributeData] = []
            var length = 2
            for attribute in attributes {
                guard let end = await database.groupEnd(handle: attribute.handle) else { continue }
                let item = ATTReadByGroupTypeResponse<Data>.AttributeData(attributeHandle: attribute.handle, endGroupHandle: end, value: attribute.value)
                if let first = entries.first, first.value.count != item.value.count { break }
                guard length + 4 + item.value.count <= mtu else { break }
                entries.append(item)
                length += 4 + item.value.count
            }
            guard !entries.isEmpty, let response = ATTReadByGroupTypeResponse(attributeData: entries) else { throw ATTError.attributeNotFound }
            return Data(response)
        case .readByTypeRequest:
            guard let request = ATTReadByTypeRequest(data: bytes) else { throw ATTError.invalidPDU }
            let attributes = try await range(request.startHandle, request.endHandle).filter { $0.uuid == request.attributeType }
            var entries: [ATTReadByTypeResponse<Data>.AttributeData] = []
            var length = 2
            for attribute in attributes {
                do {
                    let value = try await read(attribute.handle, offset: 0, length: min(Int(mtu) - 4, 253))
                    if let first = entries.first, first.value.count != value.count { break }
                    guard length + 2 + value.count <= mtu else { break }
                    entries.append(.init(handle: attribute.handle, value: value))
                    length += 2 + value.count
                } catch {
                    if entries.isEmpty { throw error }
                    break
                }
            }
            guard !entries.isEmpty, let response = ATTReadByTypeResponse(attributeData: entries) else { throw ATTError.attributeNotFound }
            return Data(response)
        case .readRequest:
            guard let request = ATTReadRequest(data: bytes) else { throw ATTError.invalidPDU }
            return Data(ATTReadResponse(attributeValue: try await read(request.handle, offset: 0, length: Int(mtu) - 1)))
        case .readBlobRequest:
            guard let request = ATTReadBlobRequest(data: bytes) else { throw ATTError.invalidPDU }
            return Data(ATTReadBlobResponse(partAttributeValue: try await read(request.handle, offset: request.offset, length: Int(mtu) - 1)))
        case .readMultipleRequest, .readMultipleVariableLengthRequest:
            guard bytes.count >= 5, bytes.count % 2 == 1 else { throw ATTError.invalidPDU }
            var result = Data([opcode.response!.rawValue])
            for offset in stride(from: 1, to: bytes.count, by: 2) {
                let remaining = Int(mtu) - result.count
                if remaining <= (opcode == .readMultipleVariableLengthRequest ? 2 : 0) { break }
                let value = try await read(bytes.uint16(at: offset), offset: 0, length: remaining - (opcode == .readMultipleVariableLengthRequest ? 2 : 0))
                if opcode == .readMultipleVariableLengthRequest { result += Data(littleEndian: UInt16(value.count)) }
                result += value
            }
            return result
        case .writeRequest, .writeCommand:
            guard bytes.count >= 3 else { throw ATTError.invalidPDU }
            let handle = bytes.uint16(at: 1)
            if let properties = await database.properties(for: handle) {
                let property: UInt8 = opcode == .writeCommand ? 0x04 : 0x08
                guard properties & property != 0 else { throw ATTError.writeNotPermitted }
            }
            try await write(handle, value: Data(bytes.dropFirst(3)))
            return opcode == .writeRequest ? Data([ATTOpcode.writeResponse.rawValue]) : nil
        case .preparedWriteRequest:
            guard let request = ATTPrepareWriteRequest<Data>(data: bytes), Int(request.offset) + request.partValue.count <= 512 else { throw ATTError.invalidAttributeValueLength }
            guard prepared.count < 64 else { throw ATTError.prepareQueueFull }
            try await database.validate(request.handle, writing: true, security: security)
            guard await database.configuration(for: request.handle) == nil else { throw ATTError.writeNotPermitted }
            prepared.append(Fragment(handle: request.handle, offset: request.offset, value: request.partValue))
            return Data(ATTPrepareWriteResponse(handle: request.handle, offset: request.offset, partValue: request.partValue))
        case .executeWriteRequest:
            guard let request = ATTExecuteWriteRequest(data: bytes) else { throw ATTError.invalidPDU }
            let fragments = prepared
            prepared.removeAll()
            if request == .write {
                var values: [UInt16: Data] = [:]
                for fragment in fragments {
                    var value: Data
                    if let current = values[fragment.handle] { value = current }
                    else { value = try await database.attribute(fragment.handle).value }
                    let offset = Int(fragment.offset)
                    guard offset <= value.count else { throw ATTError.invalidOffset }
                    if offset == 0 { value = Data() }
                    let end = offset + fragment.value.count
                    if end > value.count { value += Data(repeating: 0, count: end - value.count) }
                    value.replaceSubrange(offset..<end, with: fragment.value)
                    values[fragment.handle] = value
                }
                try await database.write(peer: peer, writes: values.sorted { $0.key < $1.key }.map { GATTAttributeWrite(handle: $0.key, value: $0.value) }, prepared: true, security: security)
            }
            return Data([ATTOpcode.executeWriteResponse.rawValue])
        case .signedWriteCommand:
            guard !security.encrypted, bytes.count >= 15, let bondStore else { return nil }
            let handle = bytes.uint16(at: 1)
            guard let properties = await database.properties(for: handle), properties & 0x40 != 0 else { return nil }
            let counter = bytes.uint32(at: bytes.count - 12)
            let signedSecurity = try await bondStore.acceptSignature(peer: peer, counter: counter, message: Data(bytes.dropLast(8)), signature: Data(bytes.suffix(8)))
            try await database.write(peer: peer, writes: [.init(handle: handle, value: Data(bytes.dropFirst(3).dropLast(12)))], prepared: false, security: signedSecurity, signed: true)
            return nil
        default: throw ATTError.requestNotSupported
        }
    }

    private func wireUUID(_ uuid: BluetoothUUID) -> Data {
        if case .bit32 = uuid { return Data(uuid.bit128.littleEndian) }
        return Data(uuid.littleEndian)
    }

    private func range(_ start: UInt16, _ end: UInt16) async throws -> [GATTDatabase<Data>.Attribute] {
        guard start != 0, start <= end else { throw ATTError.invalidHandle }
        return await database.attributes(start: start, end: end)
    }

    private func read(_ handle: UInt16, offset: UInt16, length: Int) async throws -> Data {
        if handle == (await database.clientFeaturesHandle()) {
            guard offset <= 1 else { throw ATTError.invalidOffset }
            return Data(Data([await sharedState.clientFeatures()]).dropFirst(Int(offset)).prefix(length))
        }
        if handle == (await database.databaseHashHandle()) { awarenessPending = true }
        if await database.configuration(for: handle) != nil {
            try await database.validate(handle, writing: false, security: security)
            let data = Data(littleEndian: await sharedState.subscription(handle))
            guard offset <= 2 else { throw ATTError.invalidOffset }
            return Data(data.dropFirst(Int(offset)).prefix(length))
        }
        return try await database.read(peer: peer, handle: handle, offset: offset, maximumLength: length, security: security)
    }

    private func write(_ handle: UInt16, value: Data) async throws {
        if handle == (await database.clientFeaturesHandle()) {
            let clientFeatures = await sharedState.clientFeatures()
            guard value.count == 1, value[0] & clientFeatures == clientFeatures else { throw ATTError(rawValue: 0x13) }
            let newlyRobust = clientFeatures & 1 == 0 && value[0] & 1 != 0
            await sharedState.setFeatures(value[0])
            if newlyRobust { try await markAware() }
            if security.encrypted { try await bondStore?.saveClientState(peer: peer, features: value[0]) }
            return
        }
        if let characteristic = await database.configuration(for: handle) {
            try await database.validate(handle, writing: true, security: security)
            guard value.count == 2, let properties = await database.properties(for: characteristic) else { throw ATTError.invalidAttributeValueLength }
            let bits = value.uint16(at: 0)
            let allowed = UInt16((properties >> 4) & 3)
            guard bits & ~allowed == 0 else { throw ATTError.cccdImproperlyConfigured }
            try await database.subscription(peer: peer, characteristic: characteristic, configuration: bits)
            await sharedState.setSubscription(handle, bits)
            if security.encrypted, let bondStore, await bondStore.bond(for: peer) != nil {
                try await bondStore.saveSubscription(peer: peer, characteristic: characteristic, configuration: bits, databaseHash: try await database.databaseHash())
            }
            return
        }
        try await database.write(peer: peer, writes: [GATTAttributeWrite(handle: handle, value: value)], prepared: false, security: security)
    }

    /// Notify or indicate a local characteristic to this subscribed peer.
    public func notify(handle: UInt16, value: Data, confirm: Bool) async throws {
        guard !closed, value.count <= Int(mtu) - 3, let descriptor = await database.descriptor(for: handle),
              await sharedState.subscription(descriptor) & (confirm ? 2 : 1) != 0 else { throw BluetoothHostError.invalidParameter }
        if await sharedState.clientFeatures() & 1 != 0, handle != (await database.serviceChangedHandle()), await sharedState.databaseHash() != (try await database.databaseHash()) { throw ATTError(rawValue: 0x12) }
        if !confirm {
            try await transmit(Data(ATTHandleValueNotification(handle: handle, value: value)))
            return
        }
        guard indication == nil else { throw BluetoothHostError.busy }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                indication = (id, continuation)
                indicationTimer = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(30)) } catch { return }
                    await self?.expireIndication(id)
                }
                Task { [weak self, transmit] in
                    do { try await transmit(Data(ATTHandleValueIndication(handle: handle, value: value))) }
                    catch { await self?.abort(error) }
                }
            }
        } onCancel: {
            Task { await self.expireIndication(id) }
        }
    }

    private func expireIndication(_ id: UUID) async {
        if indication?.0 == id { await abort(BluetoothHostError.timedOut) }
    }

    public func close() {
        guard !closed else { return }
        closed = true
        timer?.cancel()
        indicationTimer?.cancel()
        active?.continuation.resume(throwing: BluetoothHostError.disconnected)
        active = nil
        requests.forEach { $0.continuation.resume(throwing: BluetoothHostError.disconnected) }
        requests.removeAll()
        indication?.1.resume(throwing: BluetoothHostError.disconnected)
        indication = nil
        listeners.values.forEach { $0.finish() }
        listeners.removeAll()
        serverQueue.removeAll()
        prepared.removeAll()
    }

    private func abort(_ error: any Error) async {
        guard !closed else { return }
        if let request = active { active = nil; request.continuation.resume(throwing: error) }
        close()
        await terminate()
    }
}
