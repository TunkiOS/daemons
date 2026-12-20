import Foundation

/// A connection-oriented LE credit-based L2CAP channel.
public actor LECreditChannel {
    private struct PendingWrite {
        let id: UUID
        var fragments: [Data]
        let continuation: CheckedContinuation<Void, any Error>
    }

    public let identifier = UUID()
    public let psm: UInt16
    public let localCID: UInt16
    public let remoteCID: UInt16
    public let localMTU: UInt16
    public let remoteMTU: UInt16
    public let localMPS: UInt16
    public let remoteMPS: UInt16
    private let transmit: @Sendable (Data) async throws -> Void
    private let grant: @Sendable (UInt16) async throws -> Void
    private let disconnect: @Sendable () async -> Void
    private var remoteCredits: Int
    private var localCredits: Int
    private var writes: [PendingWrite] = []
    private var writing = false
    private var ready: Bool
    private var incoming: [Data] = []
    private var waiters: [UUID: CheckedContinuation<Data, any Error>] = [:]
    private var waiterOrder: [UUID] = []
    private var partialLength: Int?
    private var partial = Data()
    private var heldCredits = 0
    private var closed = false

    init(psm: UInt16, localCID: UInt16, remoteCID: UInt16, localMTU: UInt16, remoteMTU: UInt16,
         localMPS: UInt16, remoteMPS: UInt16, localCredits: UInt16, remoteCredits: UInt16, ready: Bool = true,
         transmit: @escaping @Sendable (Data) async throws -> Void,
         grant: @escaping @Sendable (UInt16) async throws -> Void,
         disconnect: @escaping @Sendable () async -> Void) {
        self.psm = psm; self.localCID = localCID; self.remoteCID = remoteCID
        self.localMTU = localMTU; self.remoteMTU = remoteMTU; self.localMPS = localMPS; self.remoteMPS = remoteMPS
        self.localCredits = Int(localCredits); self.remoteCredits = Int(remoteCredits)
        self.transmit = transmit; self.grant = grant; self.disconnect = disconnect
        self.ready = ready
    }

    /// Send one complete SDU, segmenting it at the negotiated remote MPS.
    public func send(_ data: Data) async throws {
        guard !closed, data.count <= remoteMTU, writes.count < 64 else { throw BluetoothHostError.invalidParameter }
        let sdu = Data(littleEndian: UInt16(data.count)) + data
        let fragments = stride(from: 0, to: sdu.count, by: Int(remoteMPS)).map { Data(sdu[$0..<min($0 + Int(remoteMPS), sdu.count)]) }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                writes.append(PendingWrite(id: id, fragments: fragments, continuation: continuation))
                flush()
            }
        } onCancel: { Task { await self.cancelWrite(id) } }
    }

    private func flush() {
        guard !closed, ready, !writing, remoteCredits > 0, let request = writes.first, let fragment = request.fragments.first else { return }
        writing = true
        remoteCredits -= 1
        Task { [weak self, transmit] in
            do { try await transmit(fragment); await self?.sent(request.id) }
            catch { await self?.fail() }
        }
    }

    func activate() {
        ready = true
        flush()
    }

    private func sent(_ id: UUID) {
        writing = false
        if writes.first?.id == id {
            writes[0].fragments.removeFirst()
            if writes[0].fragments.isEmpty { writes.removeFirst().continuation.resume() }
        }
        flush()
    }

    private func cancelWrite(_ id: UUID) async {
        if let index = writes.firstIndex(where: { $0.id == id }) {
            if index == 0 { await fail() }
            else { writes.remove(at: index).continuation.resume(throwing: CancellationError()) }
        }
    }

    func addCredits(_ count: UInt16) async throws {
        guard count != 0, remoteCredits + Int(count) <= Int(UInt16.max) else { await fail(); throw BluetoothHostError.invalidPacket }
        remoteCredits += Int(count)
        flush()
    }

    /// Receive one complete SDU. Credits are replenished as the app drains data.
    public func receive() async throws -> Data {
        guard !closed else { throw BluetoothHostError.disconnected }
        if !incoming.isEmpty {
            let data = incoming.removeFirst()
            try await replenish()
            return data
        }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                waiters[id] = continuation
                waiterOrder.append(id)
            }
        } onCancel: { Task { await self.cancelRead(id) } }
    }

    private func cancelRead(_ id: UUID) {
        waiterOrder.removeAll { $0 == id }
        waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    func fragment(_ data: Data) async throws {
        guard !closed, localCredits > 0, !data.isEmpty, data.count <= localMPS else { await fail(); throw BluetoothHostError.invalidPacket }
        localCredits -= 1
        do {
            if partialLength == nil {
                guard data.count >= 2 else { throw BluetoothHostError.invalidPacket }
                let length = Int(data.uint16(at: 0))
                guard length <= localMTU else { throw BluetoothHostError.invalidPacket }
                partialLength = length
                partial = Data(data.dropFirst(2))
            } else { partial += data }
            guard let length = partialLength, partial.count <= length else { throw BluetoothHostError.invalidPacket }
            heldCredits += 1
            if partial.count == length {
                let complete = partial
                partial.removeAll(); partialLength = nil
                if let id = waiterOrder.first, let waiter = waiters.removeValue(forKey: id) {
                    waiterOrder.removeFirst()
                    waiter.resume(returning: complete)
                    try await replenish()
                } else {
                    guard incoming.count < 64 else { throw BluetoothHostError.insufficientResources }
                    incoming.append(complete)
                }
            } else if localCredits == 0 {
                // One SDU may require more PDUs than the initial credit grant.
                // Its bytes are bounded by localMTU, so grant enough to finish.
                try await replenish()
            }
        } catch { await fail(); throw error }
    }

    private func replenish() async throws {
        guard heldCredits > 0, incoming.count < 64 else { return }
        let count = min(heldCredits, Int(UInt16.max) - localCredits)
        guard count > 0 else { return }
        heldCredits -= count
        localCredits += count
        try await grant(UInt16(count))
    }

    public func close() async { await fail() }

    func remoteClosed() {
        guard !closed else { return }
        closed = true
        writes.forEach { $0.continuation.resume(throwing: BluetoothHostError.disconnected) }
        writes.removeAll()
        waiters.values.forEach { $0.resume(throwing: BluetoothHostError.disconnected) }
        waiters.removeAll(); waiterOrder.removeAll(); incoming.removeAll(); partial.removeAll()
    }

    private func fail() async {
        guard !closed else { return }
        remoteClosed()
        await disconnect()
    }
}

/// Credit-based channel signaling and dynamic CID ownership for one LE link.
public actor LECreditChannelManager {
    private struct Pending {
        let psm: UInt16
        let localCID: UInt16
        let mtu: UInt16
        let mps: UInt16
        let credits: UInt16
        let enhanced: Bool
        let continuation: CheckedContinuation<LECreditChannel, any Error>
    }
    private let send: @Sendable (UInt16, Data) async throws -> Void
    private let incoming: @Sendable (LECreditChannel) async -> Bool
    private var channels: [UInt16: LECreditChannel] = [:]
    private var pending: [UInt8: Pending] = [:]
    private var closing: [UInt8: UInt16] = [:]
    private var sequence: UInt8 = 0
    private var closed = false

    public init(send: @escaping @Sendable (UInt16, Data) async throws -> Void, incoming: @escaping @Sendable (LECreditChannel) async -> Bool) {
        self.send = send; self.incoming = incoming
    }

    private func identifier() throws -> UInt8 {
        for _ in 0..<255 {
            sequence = sequence == 255 ? 1 : sequence + 1
            if pending[sequence] == nil && closing[sequence] == nil { return sequence }
        }
        throw BluetoothHostError.insufficientResources
    }

    private func cid() throws -> UInt16 {
        guard let cid = (UInt16(0x0040)...UInt16(0x007f)).first(where: { candidate in
            channels[candidate] == nil && !closing.values.contains(candidate) && !pending.values.contains(where: { $0.localCID == candidate })
        }) else { throw BluetoothHostError.insufficientResources }
        return cid
    }

    private func signal(_ code: UInt8, id: UInt8, parameters: Data) async throws {
        try await send(L2CAPChannel.signaling, L2CAPSignal(code: code, identifier: id, parameters: parameters).data)
    }

    public func connect(psm: UInt16, mtu: UInt16 = 512, mps: UInt16 = 128, credits: UInt16 = 8, enhanced: Bool = false) async throws -> LECreditChannel {
        guard !closed, (1...255).contains(psm), mtu >= (enhanced ? 64 : 23), mps >= (enhanced ? 64 : 23), credits > 0 else { throw BluetoothHostError.invalidParameter }
        let id = try identifier(), cid = try cid()
        let fields = enhanced ? [psm, mtu, mps, credits, cid] : [psm, cid, mtu, mps, credits]
        let data = fields.reduce(into: Data()) { $0 += Data(littleEndian: $1) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                pending[id] = Pending(psm: psm, localCID: cid, mtu: mtu, mps: mps, credits: credits, enhanced: enhanced, continuation: continuation)
                Task { [weak self] in
                    do { try await self?.signal(enhanced ? 0x17 : 0x14, id: id, parameters: data) }
                    catch { await self?.failPending(id, error: error) }
                }
                Task { [weak self] in try? await Task.sleep(for: .seconds(30)); await self?.failPending(id, error: BluetoothHostError.timedOut) }
            }
        } onCancel: { Task { await self.failPending(id, error: CancellationError()) } }
    }

    private func failPending(_ id: UInt8, error: any Error) { pending.removeValue(forKey: id)?.continuation.resume(throwing: error) }

    private func make(psm: UInt16, localCID: UInt16, remoteCID: UInt16, localMTU: UInt16, remoteMTU: UInt16,
                      localMPS: UInt16, remoteMPS: UInt16, localCredits: UInt16, remoteCredits: UInt16, ready: Bool = true) -> LECreditChannel {
        LECreditChannel(psm: psm, localCID: localCID, remoteCID: remoteCID, localMTU: localMTU, remoteMTU: remoteMTU,
                        localMPS: localMPS, remoteMPS: remoteMPS, localCredits: localCredits, remoteCredits: remoteCredits, ready: ready,
                        transmit: { [send] data in try await send(remoteCID, data) },
                        grant: { [weak self] count in try await self?.grant(cid: localCID, count: count) },
                        disconnect: { [weak self] in await self?.disconnect(cid: localCID) })
    }

    private func grant(cid: UInt16, count: UInt16) async throws {
        // Credits identify the sender's local channel endpoint.
        guard channels[cid] != nil else { throw BluetoothHostError.disconnected }
        try await signal(0x16, id: identifier(), parameters: Data(littleEndian: cid) + Data(littleEndian: count))
    }

    private func disconnect(cid: UInt16) async {
        guard let channel = channels.removeValue(forKey: cid), let id = try? identifier() else { return }
        closing[id] = cid
        try? await signal(6, id: id, parameters: Data(littleEndian: channel.remoteCID) + Data(littleEndian: cid))
        Task { [weak self] in try? await Task.sleep(for: .seconds(30)); await self?.finishClosing(id) }
    }

    private func finishClosing(_ id: UInt8) { closing.removeValue(forKey: id) }

    /// Consume a dynamic channel packet, returning false for unknown CIDs.
    public func receive(channel cid: UInt16, data: Data) async throws -> Bool {
        guard let channel = channels[cid] else { return false }
        try await channel.fragment(data)
        return true
    }

    /// Consume signaling for credit-based channels. Other signaling is handled by the adapter.
    public func receive(_ command: L2CAPSignal) async throws -> Bool {
        let data = command.parameters
        switch command.code {
        case 0x14:
            guard data.count == 10 else { throw BluetoothHostError.invalidPacket }
            let psm = data.uint16(at: 0), remoteCID = data.uint16(at: 2), mtu = data.uint16(at: 4), mps = data.uint16(at: 6), credits = data.uint16(at: 8)
            guard (1...255).contains(psm), (0x40...0x7f).contains(remoteCID), mtu >= 23, mps >= 23 else {
                try await signal(0x15, id: command.identifier, parameters: Data(repeating: 0, count: 8) + Data(littleEndian: UInt16(0x000b)))
                return true
            }
            guard !channels.values.contains(where: { $0.remoteCID == remoteCID }), let localCID = try? cid() else {
                try await signal(0x15, id: command.identifier, parameters: Data(repeating: 0, count: 8) + Data(littleEndian: UInt16(0x0004)))
                return true
            }
            let channel = make(psm: psm, localCID: localCID, remoteCID: remoteCID, localMTU: 512, remoteMTU: mtu, localMPS: 128, remoteMPS: mps, localCredits: 8, remoteCredits: credits, ready: false)
            channels[localCID] = channel
            if await incoming(channel) {
                var response = Data()
                for value: UInt16 in [localCID, 512, 128, 8, 0] { response += Data(littleEndian: value) }
                do {
                    try await signal(0x15, id: command.identifier, parameters: response)
                    await channel.activate()
                } catch {
                    channels.removeValue(forKey: localCID)
                    await channel.remoteClosed()
                    throw error
                }
            } else {
                channels.removeValue(forKey: localCID)
                await channel.remoteClosed()
                try await signal(0x15, id: command.identifier, parameters: Data(repeating: 0, count: 8) + Data(littleEndian: UInt16(2)))
            }
        case 0x17:
            guard data.count >= 10, data.count <= 18, data.count % 2 == 0 else { throw BluetoothHostError.invalidPacket }
            let psm = data.uint16(at: 0), mtu = data.uint16(at: 2), mps = data.uint16(at: 4), credits = data.uint16(at: 6)
            guard (1...255).contains(psm), mtu >= 64, mps >= 64 else { throw BluetoothHostError.invalidPacket }
            var destinations: [UInt16] = []
            var result: UInt16 = 0
            for index in stride(from: 8, to: data.count, by: 2) {
                let remoteCID = data.uint16(at: index)
                guard (0x40...0x7f).contains(remoteCID), !channels.values.contains(where: { $0.remoteCID == remoteCID }), let localCID = try? cid() else {
                    destinations.append(0); result = 4; continue
                }
                let channel = make(psm: psm, localCID: localCID, remoteCID: remoteCID, localMTU: 517, remoteMTU: mtu, localMPS: 128, remoteMPS: mps, localCredits: 8, remoteCredits: credits, ready: false)
                channels[localCID] = channel
                if await incoming(channel) { destinations.append(localCID) }
                else { channels.removeValue(forKey: localCID); await channel.remoteClosed(); destinations.append(0); result = 2 }
            }
            let fields: [UInt16] = [517, 128, 8, result] + destinations
            let response = fields.reduce(into: Data()) { $0 += Data(littleEndian: $1) }
            do {
                try await signal(0x18, id: command.identifier, parameters: response)
                for cid in destinations { await channels[cid]?.activate() }
            } catch {
                for cid in destinations {
                    if let channel = channels.removeValue(forKey: cid) { await channel.remoteClosed() }
                }
                throw error
            }
        case 0x15, 0x18:
            guard data.count == 10, let request = pending.removeValue(forKey: command.identifier) else { return true }
            guard request.enhanced == (command.code == 0x18) else { request.continuation.resume(throwing: BluetoothHostError.invalidPacket); return true }
            let result = data.uint16(at: request.enhanced ? 6 : 8), remoteCID = data.uint16(at: request.enhanced ? 8 : 0)
            let mtu = data.uint16(at: request.enhanced ? 0 : 2), mps = data.uint16(at: request.enhanced ? 2 : 4), credits = data.uint16(at: request.enhanced ? 4 : 6)
            guard result == 0, (0x40...0x7f).contains(remoteCID), mtu >= (request.enhanced ? 64 : 23), mps >= (request.enhanced ? 64 : 23) else {
                request.continuation.resume(throwing: BluetoothHostError.controllerStatus(UInt8(truncatingIfNeeded: result)))
                return true
            }
            let channel = make(psm: request.psm, localCID: request.localCID, remoteCID: remoteCID, localMTU: request.mtu, remoteMTU: mtu, localMPS: request.mps, remoteMPS: mps, localCredits: request.credits, remoteCredits: credits)
            channels[request.localCID] = channel
            request.continuation.resume(returning: channel)
        case 0x16:
            guard data.count == 4, let channel = channels.values.first(where: { $0.remoteCID == data.uint16(at: 0) }) else { throw BluetoothHostError.invalidPacket }
            try await channel.addCredits(data.uint16(at: 2))
        case 6:
            guard data.count == 4, let channel = channels[data.uint16(at: 0)], channel.remoteCID == data.uint16(at: 2) else { return false }
            channels.removeValue(forKey: data.uint16(at: 0))
            await channel.remoteClosed()
            try await signal(7, id: command.identifier, parameters: data)
        case 7:
            closing.removeValue(forKey: command.identifier)
        default: return false
        }
        return true
    }

    public func close() async {
        closed = true
        pending.values.forEach { $0.continuation.resume(throwing: BluetoothHostError.disconnected) }
        pending.removeAll(); closing.removeAll()
        for channel in channels.values { await channel.remoteClosed() }
        channels.removeAll()
    }
}
