import Foundation
import BluetoothHCI

/// Failures reported by the local Bluetooth host.
public enum BluetoothHostError: Error, Equatable, Sendable {
    case unavailable
    case disconnected
    case invalidPacket
    case invalidParameter
    case controllerStatus(UInt8)
    case controllerReset
    case queueOverflow
    case timedOut
    case busy
    case unsupported
    case unauthorized
    case invalidHandle
    case insufficientResources
}

/// A framed packet crossing the host/controller boundary.
public enum HCIPacket: Equatable, Sendable {
    case command(Data)
    case acl(Data)
    case event(Data)
    case gone
    case overflow

    /// Decode one H4 packet received from the controller transport.
    public init(h4: Data) throws {
        guard let type = h4.first else { throw BluetoothHostError.invalidPacket }
        let body = Data(h4.dropFirst())
        switch type {
        case 0x00 where body.isEmpty: self = .gone
        case 0xff where body.isEmpty: self = .overflow
        case 0x01: self = .command(body)
        case 0x02: self = .acl(body)
        case 0x04: self = .event(body)
        default: throw BluetoothHostError.invalidPacket
        }
    }

    /// Encode one H4 packet including its packet indicator.
    public var h4: Data {
        switch self {
        case .command(let body): Data([0x01]) + body
        case .acl(let body): Data([0x02]) + body
        case .event(let body): Data([0x04]) + body
        case .gone: Data([0x00])
        case .overflow: Data([0xff])
        }
    }
}

/// Properties exported by a controller's transport before HCI initialization.
public struct HCITransportInfo: Equatable, Sendable {
    public let identifier: UInt64
    public let vendor: UInt16
    public let product: UInt16
    public let release: UInt16

    public init(identifier: UInt64, vendor: UInt16, product: UInt16, release: UInt16) {
        self.identifier = identifier
        self.vendor = vendor
        self.product = product
        self.release = release
    }
}

/// Exclusive packet transport. Reads and writes may be active concurrently.
public protocol HCITransport: Sendable {
    func open() async throws -> HCITransportInfo
    func receive() async throws -> HCIPacket
    func send(_ packet: HCIPacket) async throws
    func close() async
}

/// An HCI event with its validated parameter bytes.
public struct HCIEvent: Equatable, Sendable {
    public let code: UInt8
    public let parameters: Data

    public init(data: Data) throws {
        guard data.count >= 2, Int(data[1]) == data.count - 2 else {
            throw BluetoothHostError.invalidPacket
        }
        code = data[0]
        parameters = Data(data.dropFirst(2))
    }
}

/// An ACL packet with its connection handle, packet boundary and data.
public struct ACLPacket: Equatable, Sendable {
    public let handle: UInt16
    public let boundary: UInt8
    public let payload: Data

    public init(handle: UInt16, boundary: UInt8, payload: Data) throws {
        guard handle <= 0x0eff, boundary <= 3, payload.count <= Int(UInt16.max) else {
            throw BluetoothHostError.invalidParameter
        }
        self.handle = handle
        self.boundary = boundary
        self.payload = payload
    }

    public init(data: Data) throws {
        guard data.count >= 4, Int(data.uint16(at: 2)) == data.count - 4 else {
            throw BluetoothHostError.invalidPacket
        }
        let header = data.uint16(at: 0)
        guard header & 0xc000 == 0 else { throw BluetoothHostError.invalidPacket }
        try self.init(handle: header & 0x0fff, boundary: UInt8((header >> 12) & 3), payload: Data(data.dropFirst(4)))
    }

    public var data: Data {
        Data(littleEndian: handle | (UInt16(boundary) << 12))
            + Data(littleEndian: UInt16(payload.count)) + payload
    }
}

extension Data {
    init(littleEndian value: UInt16) {
        self.init([UInt8(truncatingIfNeeded: value), UInt8(truncatingIfNeeded: value >> 8)])
    }

    init(littleEndian value: UInt32) {
        self.init((0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }

    init(littleEndian value: UInt64) {
        self.init((0..<8).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }

    // Callers validate the complete containing packet before accessing fields.
    func uint16(at offset: Int) -> UInt16 {
        UInt16(self[startIndex + offset]) | (UInt16(self[startIndex + offset + 1]) << 8)
    }

    func uint32(at offset: Int) -> UInt32 {
        UInt32(uint16(at: offset)) | (UInt32(uint16(at: offset + 2)) << 16)
    }
}

/// Events delivered by the HCI scheduler to the host protocols.
public enum HCIControllerEvent: Sendable {
    case event(HCIEvent)
    case acl(ACLPacket)
    case reset(BluetoothHostError)
}

/// Serializes commands, matches their status/completion, and owns ACL credits.
public actor HCIController {
    private struct CommandRequest {
        let id: UUID
        let opcode: UInt16
        let parameters: Data
        let continuation: CheckedContinuation<Data, any Error>
        let timeout: Duration
    }

    private struct ACLRequest {
        let id: UUID
        var packets: [ACLPacket]
        let continuation: CheckedContinuation<Void, any Error>
    }

    /// Traffic that shares one set of the controller's packet buffers.
    private struct ACLPool {
        var requests: [ACLRequest] = []
        var outstanding: [UInt16: Int] = [:]
        var capacity = 0
        var credits = 0
        var length = 0
    }

    private enum ACLPoolKind: Hashable { case shared, classic }

    private let transport: any HCITransport
    private var receiveTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var commands: [CommandRequest] = []
    private var pending: CommandRequest?
    private var commandCredits = 1
    /// LE links use the shared pool. BR/EDR links use their own if the controller has buffers for them.
    private var pools: [ACLPoolKind: ACLPool] = [.shared: ACLPool()]
    private var lastPool = ACLPoolKind.classic
    private var classicHandles: Set<UInt16> = []
    private var dedicatedLEBuffers = false
    private var aclSending = false
    private var listeners: [UUID: AsyncStream<HCIControllerEvent>.Continuation] = [:]
    private var running = false
    private var diagnostics = HCIDiagnostics()
    private var trace: HCITrace?
    private var epoch = UUID()

    public init(transport: any HCITransport) { self.transport = transport }

    /// Subscribe before opening the controller to observe all link events.
    public func events() -> AsyncStream<HCIControllerEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: HCIControllerEvent.self, bufferingPolicy: .bufferingOldest(512))
        listeners[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.removeListener(id) } }
        return stream
    }

    private func removeListener(_ id: UUID) { listeners.removeValue(forKey: id) }

    private func emit(_ event: HCIControllerEvent) {
        for (id, listener) in listeners {
            if case .dropped = listener.yield(event) {
                listener.finish()
                listeners.removeValue(forKey: id)
            }
        }
    }

    /// Open the transport and start its receive pump.
    public func open() async throws -> HCITransportInfo {
        guard !running else { throw BluetoothHostError.busy }
        let info = try await transport.open()
        running = true
        commandCredits = 1
        let generation = UUID()
        epoch = generation
        receiveTask = Task { [weak self, transport] in
            do {
                while !Task.isCancelled {
                    let packet = try await transport.receive()
                    await self?.receive(packet, generation: generation)
                }
            } catch {
                await self?.transportFailed(generation: generation)
            }
        }
        return info
    }

    /// Close and invalidate every pending controller operation.
    public func close() async { await invalidate(.disconnected) }

    /// Send a typed PureSwift HCI command.
    public func command<C: HCICommand>(_ command: C, timeout: Duration = .seconds(5)) async throws -> Data {
        try await self.command(opcode: command.opcode, timeout: timeout)
    }

    /// Send a command and return its status-free return parameters.
    public func command(opcode: UInt16, parameters: Data = Data(), timeout: Duration = .seconds(5)) async throws -> Data {
        guard running else { throw BluetoothHostError.unavailable }
        guard parameters.count <= 255, timeout > .zero else { throw BluetoothHostError.invalidParameter }
        guard commands.count < 128 else { throw BluetoothHostError.insufficientResources }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                commands.append(CommandRequest(id: id, opcode: opcode, parameters: parameters, continuation: continuation, timeout: timeout))
                dispatchCommand()
            }
        } onCancel: {
            Task { await self.cancelCommand(id) }
        }
    }

    public func statistics() -> HCIDiagnostics { diagnostics }

    /// Start or stop a bounded capture using a new private file.
    public func setTrace(path: URL?) throws -> String? {
        trace = nil
        diagnostics.tracePath = nil
        if let path {
            trace = try HCITrace(path: path)
            diagnostics.tracePath = path.path
        }
        return diagnostics.tracePath
    }

    private func record(_ packet: HCIPacket, incoming: Bool) {
        switch packet {
        case .command: diagnostics.commandsSent &+= 1
        case .event: diagnostics.eventsReceived &+= 1
        case .acl:
            if incoming { diagnostics.aclReceived &+= 1 } else { diagnostics.aclSent &+= 1 }
        case .overflow:
            diagnostics.overflows &+= 1
            BluetoothLogging.shared.log(.warning, "HCI transport overflow")
        case .gone: break
        }
        if BluetoothLogging.shared.level == .debug {
            let direction = incoming ? "RX" : "TX"
            switch packet {
            case .command(let bytes):
                BluetoothLogging.shared.log(.debug, "HCI \(direction) command \(bytes.count >= 2 ? String(bytes.uint16(at: 0), radix: 16) : "invalid"), \(bytes.count) bytes")
            case .event(let bytes):
                BluetoothLogging.shared.log(.debug, "HCI \(direction) event \(bytes.first.map { String($0, radix: 16) } ?? "invalid"), \(bytes.count) bytes")
            case .acl(let bytes):
                BluetoothLogging.shared.log(.debug, "HCI \(direction) ACL, \(bytes.count) bytes")
            case .gone: BluetoothLogging.shared.log(.debug, "HCI transport removed")
            case .overflow: break
            }
        }
        if let trace {
            do { if try !trace.append(packet, incoming: incoming) { self.trace = nil; diagnostics.tracePath = nil } }
            catch { self.trace = nil; diagnostics.tracePath = nil; BluetoothLogging.shared.log(.error, "Bluetooth packet capture ended: \(error)") }
        }
    }

    private func dispatchCommand() {
        guard running, pending == nil, commandCredits > 0, !commands.isEmpty else { return }
        let request = commands.removeFirst()
        pending = request
        commandCredits -= 1
        let generation = epoch
        let packet = HCIPacket.command(Data(littleEndian: request.opcode) + Data([UInt8(request.parameters.count)]) + request.parameters)
        record(packet, incoming: false)
        timeoutTask = Task { [weak self] in
            do { try await Task.sleep(for: request.timeout) } catch { return }
            await self?.commandExpired(request.id, generation: generation)
        }
        Task { [weak self, transport] in
            do { try await transport.send(packet) }
            catch { await self?.transportFailed(generation: generation) }
        }
    }

    private func cancelCommand(_ id: UUID) async {
        if pending?.id == id {
            // An on-wire command cannot be removed safely. Reset the epoch so
            // a delayed completion cannot satisfy a later command.
            await invalidate(.controllerReset)
        } else if let index = commands.firstIndex(where: { $0.id == id }) {
            commands.remove(at: index).continuation.resume(throwing: CancellationError())
        }
    }

    private func commandExpired(_ id: UUID, generation: UUID) async {
        guard generation == epoch, pending?.id == id else { return }
        await invalidate(.timedOut)
    }

    private func completeCommand(opcode: UInt16, status: UInt8, parameters: Data) {
        guard let request = pending, request.opcode == opcode else { return }
        pending = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        if status == 0 { request.continuation.resume(returning: parameters) }
        else { request.continuation.resume(throwing: BluetoothHostError.controllerStatus(status)) }
        dispatchCommand()
    }

    /// Configure ACL fragmentation and controller packet credits after buffer discovery.
    /// `dedicated` tells that the buffers are only for LE links.
    public func configureACL(length: Int, count: Int, dedicated: Bool = false) throws {
        try configure(.shared, length: length, count: count)
        dedicatedLEBuffers = dedicated
    }

    /// Whether BR/EDR links have packet buffers apart from those of LE links.
    public func hasClassicBuffers() -> Bool { dedicatedLEBuffers }

    /// Configure the packet buffers of BR/EDR links on a controller that has separate ones.
    public func configureClassicACL(length: Int, count: Int) throws {
        guard dedicatedLEBuffers else { throw BluetoothHostError.invalidParameter }
        try configure(.classic, length: length, count: count)
    }

    private func configure(_ kind: ACLPoolKind, length: Int, count: Int) throws {
        guard running, (4...4091).contains(length), count > 0, count <= Int(UInt16.max), pools[kind]?.outstanding.isEmpty != false else {
            throw BluetoothHostError.invalidParameter
        }
        pools[kind] = ACLPool(capacity: count, credits: count, length: length)
    }

    private func pool(for handle: UInt16) -> ACLPoolKind {
        classicHandles.contains(handle) && pools[.classic] != nil ? .classic : .shared
    }

    /// Queue a complete L2CAP SDU for transmission on an established ACL link.
    public func sendL2CAP(handle: UInt16, channel: UInt16, payload: Data) async throws {
        let kind = pool(for: handle)
        guard running, let pool = pools[kind], pool.length > 0 else { throw BluetoothHostError.unavailable }
        guard payload.count <= Int(UInt16.max), channel != 0 else { throw BluetoothHostError.invalidParameter }
        guard pool.requests.count < 256 else { throw BluetoothHostError.insufficientResources }
        let frame = Data(littleEndian: UInt16(payload.count)) + Data(littleEndian: channel) + payload
        var packets: [ACLPacket] = []
        for index in stride(from: 0, to: frame.count, by: pool.length) {
            let chunk = Data(frame[index..<min(index + pool.length, frame.count)])
            packets.append(try ACLPacket(handle: handle, boundary: index == 0 ? 0 : 1, payload: chunk))
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                pools[kind]?.requests.append(ACLRequest(id: id, packets: packets, continuation: continuation))
                dispatchACL()
            }
        } onCancel: {
            Task { await self.cancelACL(id) }
        }
    }

    private func cancelACL(_ id: UUID) async {
        for kind in Array(pools.keys) {
            guard let index = pools[kind]?.requests.firstIndex(where: { $0.id == id }) else { continue }
            // Cancellation after a fragment was sent must not truncate the SDU.
            if index == 0 { await invalidate(.controllerReset) }
            else { pools[kind]?.requests.remove(at: index).continuation.resume(throwing: CancellationError()) }
            return
        }
    }

    private func dispatchACL() {
        guard running, !aclSending else { return }
        // Take turns, so that one kind of link doesn't hold up the other.
        let order: [ACLPoolKind] = lastPool == .shared ? [.classic, .shared] : [.shared, .classic]
        for kind in order {
            guard let pool = pools[kind], pool.credits > 0, let first = pool.requests.first, let packet = first.packets.first else { continue }
            aclSending = true
            lastPool = kind
            pools[kind]?.credits -= 1
            pools[kind]?.outstanding[packet.handle, default: 0] += 1
            record(.acl(packet.data), incoming: false)
            let generation = epoch
            Task { [weak self, transport] in
                do {
                    try await transport.send(.acl(packet.data))
                    await self?.aclSent(first.id, kind: kind, generation: generation)
                } catch { await self?.transportFailed(generation: generation) }
            }
            return
        }
    }

    private func aclSent(_ id: UUID, kind: ACLPoolKind, generation: UUID) {
        guard epoch == generation else { return }
        aclSending = false
        if pools[kind]?.requests.first?.id == id {
            pools[kind]?.requests[0].packets.removeFirst()
            if pools[kind]?.requests[0].packets.isEmpty == true { pools[kind]?.requests.removeFirst().continuation.resume() }
        }
        dispatchACL()
    }

    private func releaseACL(handle: UInt16, count: Int) {
        for kind in Array(pools.keys) {
            guard var pool = pools[kind], let outstanding = pool.outstanding[handle] else { continue }
            let released = min(count, outstanding)
            pool.outstanding[handle] = released == outstanding ? nil : outstanding - released
            pool.credits = min(pool.capacity, pool.credits + released)
            pools[kind] = pool
        }
        dispatchACL()
    }

    /// Discard traffic for a disconnected link and release its ACL credits.
    public func disconnected(handle: UInt16) {
        for kind in Array(pools.keys) {
            let failed = pools[kind]?.requests.filter { $0.packets.first?.handle == handle } ?? []
            pools[kind]?.requests.removeAll { $0.packets.first?.handle == handle }
            failed.forEach { $0.continuation.resume(throwing: BluetoothHostError.disconnected) }
        }
        releaseACL(handle: handle, count: .max)
    }

    private func receive(_ packet: HCIPacket, generation: UUID) async {
        guard running, epoch == generation else { return }
        record(packet, incoming: true)
        do {
            switch packet {
            case .gone: await invalidate(.disconnected)
            case .overflow: await invalidate(.queueOverflow)
            case .command: throw BluetoothHostError.invalidPacket
            case .acl(let bytes): emit(.acl(try ACLPacket(data: bytes)))
            case .event(let bytes):
                let event = try HCIEvent(data: bytes)
                let data = event.parameters
                switch event.code {
                case 0x0e:
                    guard data.count >= 3, let complete = HCICommandComplete(data: Data(data.prefix(3))) else { throw BluetoothHostError.invalidPacket }
                    commandCredits = Int(complete.numberOfCommandPackets)
                    if complete.opcode == 0 { dispatchCommand(); return }
                    guard data.count >= 4 else { throw BluetoothHostError.invalidPacket }
                    completeCommand(opcode: complete.opcode, status: data[3], parameters: Data(data.dropFirst(4)))
                    dispatchCommand()
                case 0x0f:
                    guard data.count == 4 else { throw BluetoothHostError.invalidPacket }
                    commandCredits = Int(data[1])
                    completeCommand(opcode: data.uint16(at: 2), status: data[0], parameters: Data())
                    dispatchCommand()
                case 0x13:
                    guard let count = data.first, data.count == 1 + Int(count) * 4 else { throw BluetoothHostError.invalidPacket }
                    for index in 0..<Int(count) {
                        let offset = 1 + index * 4
                        releaseACL(handle: data.uint16(at: offset) & 0x0fff, count: Int(data.uint16(at: offset + 2)))
                    }
                case 0x03:
                    // Known before a listener can send on the link.
                    if data.count == 11, data[0] == 0, data[9] == 1 { classicHandles.insert(data.uint16(at: 1) & 0x0fff) }
                    emit(.event(event))
                case 0x05:
                    if data.count == 4, data[0] == 0 { classicHandles.remove(data.uint16(at: 1) & 0x0fff) }
                    emit(.event(event))
                case 0x10, 0x1a: await invalidate(.controllerReset)
                default: emit(.event(event))
                }
            }
        } catch { await invalidate(.invalidPacket) }
    }

    private func transportFailed(generation: UUID) async {
        guard epoch == generation, running else { return }
        await invalidate(.disconnected)
    }

    private func invalidate(_ error: BluetoothHostError) async {
        guard running else { return }
        running = false
        diagnostics.resets &+= 1
        trace = nil
        diagnostics.tracePath = nil
        epoch = UUID()
        receiveTask?.cancel()
        receiveTask = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        pending?.continuation.resume(throwing: error)
        pending = nil
        commands.forEach { $0.continuation.resume(throwing: error) }
        commands.removeAll()
        for pool in pools.values { pool.requests.forEach { $0.continuation.resume(throwing: error) } }
        pools = [.shared: ACLPool()]
        classicHandles.removeAll()
        dedicatedLEBuffers = false
        aclSending = false
        emit(.reset(error))
        await transport.close()
    }
}
