import Foundation
import Bluetooth

/// An open BR/EDR channel in basic mode: each packet arrives whole and in order.
public actor ClassicChannel {
    /// The most bytes that wait to be received. Basic mode has no way to hold the device back.
    static let mostWaiting = 1 << 20

    public nonisolated let identifier = UUID()
    public nonisolated let link: ClassicLink
    public nonisolated let psm: UInt16
    /// The largest packet that is received.
    public nonisolated let localMTU: UInt16
    /// Whether the device opened it.
    public nonisolated let incoming: Bool
    /// The largest packet that the device takes.
    public private(set) var remoteMTU: UInt16
    private let transmit: @Sendable (Data) async throws -> Void
    private let disconnect: @Sendable () async -> Void
    private var packets: [Data] = []
    private var waitingBytes = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Data, any Error>)] = []
    private var closed = false

    init(link: ClassicLink, psm: UInt16, localMTU: UInt16, remoteMTU: UInt16, incoming: Bool,
         transmit: @escaping @Sendable (Data) async throws -> Void, disconnect: @escaping @Sendable () async -> Void) {
        (self.link, self.psm, self.localMTU, self.remoteMTU, self.incoming) = (link, psm, localMTU, remoteMTU, incoming)
        (self.transmit, self.disconnect) = (transmit, disconnect)
    }

    public func send(_ packet: Data) async throws {
        guard !closed else { throw BluetoothHostError.disconnected }
        guard packet.count <= remoteMTU else { throw BluetoothHostError.invalidParameter }
        try await transmit(packet)
    }

    /// The next packet. What came before the channel closed can still be received.
    public func receive() async throws -> Data {
        if !packets.isEmpty {
            let packet = packets.removeFirst()
            waitingBytes -= packet.count
            return packet
        }
        guard !closed else { throw BluetoothHostError.disconnected }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                waiters.append((id, continuation))
            }
        } onCancel: { Task { await self.cancelReceive(id) } }
    }
    private func cancelReceive(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    public func close() async {
        guard !closed else { return }
        ended()
        await disconnect()
    }

    func deliver(_ packet: Data) async {
        let packet = Data(packet)
        guard !closed else { return }
        guard packet.count <= localMTU, waitingBytes + packet.count <= Self.mostWaiting else { await close(); return }
        if waiters.isEmpty {
            packets.append(packet)
            waitingBytes += packet.count
        } else { waiters.removeFirst().continuation.resume(returning: packet) }
    }
    func update(remoteMTU: UInt16) { self.remoteMTU = remoteMTU }
    /// The channel is gone, and there is nobody to tell.
    func ended() {
        closed = true
        waiters.forEach { $0.continuation.resume(throwing: BluetoothHostError.disconnected) }
        waiters.removeAll()
    }
}

/// Channels of BR/EDR links: their signaling, in both directions, and their packets.
public actor ClassicL2CAP {
    public typealias Acceptor = @Sendable (ClassicChannel) async -> Void

    private struct Listener {
        let mtu: UInt16
        let encrypted: Bool
        let accept: Acceptor
    }
    /// A channel, from the first request for it to its end.
    private final class Entry {
        let id = UUID()
        let psm: UInt16, localCID: UInt16, incoming: Bool
        var localMTU: UInt16
        var remoteCID: UInt16?
        var remoteMTU: UInt16 = 672
        /// The number of the signal that waits for an answer.
        var request: UInt8?
        var proposals = 0
        var localReady = false, remoteReady = false
        /// Options that came with more to follow.
        var options = Data()
        var waiter: CheckedContinuation<ClassicChannel, any Error>?
        var accept: Acceptor?
        var timer: Task<Void, Never>?
        var channel: ClassicChannel?
        init(psm: UInt16, localCID: UInt16, localMTU: UInt16, incoming: Bool) {
            (self.psm, self.localCID, self.localMTU, self.incoming) = (psm, localCID, localMTU, incoming)
        }
    }
    private struct Peer {
        let link: ClassicLink
        var entries: [UInt16: Entry] = [:]
        /// Channels whose end the device hasn't confirmed, so that their numbers aren't used again too soon.
        var closing: Set<UInt16> = []
        var sequence: UInt8 = 0
    }

    static let signaling: UInt16 = 0x0001
    static let smallestMTU: UInt16 = 48
    private static let mostChannels = 64

    public let adapter: ClassicAdapter
    public let security: ClassicSecurity
    private let patience: Duration
    private var receiver: Task<Void, Never>?
    private var peers: [UInt16: Peer] = [:]
    private var listeners: [UInt16: Listener] = [:]

    /// `patience` is how long a channel may take to open.
    public init(adapter: ClassicAdapter, security: ClassicSecurity, patience: Duration = .seconds(30)) {
        (self.adapter, self.security, self.patience) = (adapter, security, patience)
    }

    /// Follow the adapter's events. This comes before the adapter opens.
    public func open() async {
        guard receiver == nil else { return }
        let stream = await adapter.events()
        receiver = Task { [weak self] in
            for await event in stream { await self?.receive(event) }
            if !Task.isCancelled { await self?.ended() }
        }
    }
    public func close() async {
        receiver?.cancel()
        await ended()
    }
    private func ended() async {
        receiver = nil
        for handle in Array(peers.keys) { await forget(handle) }
    }

    /// Service multiplexers are odd, and so is their high byte even.
    static func isValid(psm: UInt16) -> Bool { psm & 0x0101 == 0x0001 }

    // MARK: Requests

    /// Open a channel, connecting to the device if need be.
    public func connect(_ address: BluetoothAddress, psm: UInt16, mtu: UInt16 = 1024, encrypted: Bool = false) async throws -> ClassicChannel {
        guard receiver != nil else { throw BluetoothHostError.unavailable }
        guard Self.isValid(psm: psm), mtu >= Self.smallestMTU else { throw BluetoothHostError.invalidParameter }
        let link = try await adapter.connect(address)
        if encrypted { _ = try await security.secure(link) }
        // The connection's event may not have come here yet.
        if peers[link.handle]?.link.identifier != link.identifier {
            guard await adapter.connectedLinks().contains(link) else { throw BluetoothHostError.disconnected }
            await began(link)
        }
        try Task.checkCancellation()
        guard let entry = makeEntry(link.handle, psm: psm, mtu: mtu, incoming: false) else { throw BluetoothHostError.insufficientResources }
        let id = entry.id, cid = entry.localCID, handle = link.handle
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                entry.waiter = continuation
                Task { await self.request(handle, cid, id) }
            }
        } onCancel: { Task { await self.end(handle, cid, id, CancellationError()) } }
    }
    private func request(_ handle: UInt16, _ cid: UInt16, _ id: UUID) async {
        guard let entry = entry(handle, cid, id) else { return }
        let number = nextNumber(handle)
        entry.request = number
        await signal(handle, 2, number, entry.psm, cid)
    }

    /// Accept channels that devices open. `encrypted` refuses a device that isn't paired.
    public func listen(psm: UInt16, mtu: UInt16 = 1024, encrypted: Bool = false, accept: @escaping Acceptor) throws {
        guard Self.isValid(psm: psm), mtu >= Self.smallestMTU else { throw BluetoothHostError.invalidParameter }
        guard listeners[psm] == nil else { throw BluetoothHostError.busy }
        listeners[psm] = Listener(mtu: mtu, encrypted: encrypted, accept: accept)
    }
    /// Channels that are open stay.
    public func stopListening(psm: UInt16) { listeners.removeValue(forKey: psm) }

    // MARK: Channels

    private func began(_ link: ClassicLink) async {
        if let old = peers[link.handle], old.link.identifier != link.identifier { await forget(link.handle) }
        if peers[link.handle] == nil { peers[link.handle] = Peer(link: link) }
    }
    private func forget(_ handle: UInt16) async {
        guard let peer = peers.removeValue(forKey: handle) else { return }
        for entry in peer.entries.values { await finish(entry, BluetoothHostError.disconnected) }
    }
    private func finish(_ entry: Entry, _ error: any Error) async {
        entry.timer?.cancel()
        entry.waiter?.resume(throwing: error)
        entry.waiter = nil
        await entry.channel?.ended()
    }
    private func entry(_ handle: UInt16, _ cid: UInt16, _ id: UUID? = nil) -> Entry? {
        guard let entry = peers[handle]?.entries[cid], id == nil || entry.id == id else { return nil }
        return entry
    }

    private func makeEntry(_ handle: UInt16, psm: UInt16, mtu: UInt16, incoming: Bool) -> Entry? {
        guard let peer = peers[handle], peer.entries.count < Self.mostChannels,
              let cid = (UInt16(0x0040)...UInt16.max).first(where: { peer.entries[$0] == nil && !peer.closing.contains($0) }) else { return nil }
        let entry = Entry(psm: psm, localCID: cid, localMTU: mtu, incoming: incoming)
        peers[handle]?.entries[cid] = entry
        let id = entry.id, patience = patience
        entry.timer = Task { [weak self] in
            do { try await Task.sleep(for: patience) } catch { return }
            await self?.end(handle, cid, id, BluetoothHostError.timedOut)
        }
        return entry
    }

    /// End a channel from this side, open or not.
    private func end(_ handle: UInt16, _ cid: UInt16, _ id: UUID, _ error: any Error) async {
        guard let entry = entry(handle, cid, id) else { return }
        peers[handle]?.entries.removeValue(forKey: cid)
        await finish(entry, error)
        guard let remote = entry.remoteCID, peers[handle] != nil else { return }
        peers[handle]?.closing.insert(cid)
        let link = peers[handle]?.link.identifier
        await signal(handle, 6, nextNumber(handle), remote, cid)
        Task { [weak self, patience] in
            try? await Task.sleep(for: patience)
            await self?.closed(handle, cid, link)
        }
    }
    private func closed(_ handle: UInt16, _ cid: UInt16, _ link: UUID?) {
        if peers[handle]?.link.identifier == link { peers[handle]?.closing.remove(cid) }
    }

    private func openIfReady(_ handle: UInt16, _ entry: Entry) {
        guard entry.localReady, entry.remoteReady, entry.channel == nil, let remote = entry.remoteCID, let link = peers[handle]?.link else { return }
        entry.timer?.cancel()
        let adapter = adapter, cid = entry.localCID, id = entry.id
        let channel = ClassicChannel(link: link, psm: entry.psm, localMTU: entry.localMTU, remoteMTU: entry.remoteMTU, incoming: entry.incoming,
                                     transmit: { try await adapter.send(link, channel: remote, payload: $0) },
                                     disconnect: { [weak self] in await self?.end(handle, cid, id, BluetoothHostError.disconnected) })
        entry.channel = channel
        entry.waiter?.resume(returning: channel)
        entry.waiter = nil
        if let accept = entry.accept { Task { await accept(channel) } }
    }

    // MARK: Signals

    private func nextNumber(_ handle: UInt16) -> UInt8 {
        let last = peers[handle]?.sequence ?? 0
        let next = last == 255 ? 1 : last + 1
        peers[handle]?.sequence = next
        return next
    }
    private func signal(_ handle: UInt16, _ code: UInt8, _ number: UInt8, _ values: UInt16..., data: Data = Data()) async {
        guard let link = peers[handle]?.link,
              let signal = try? L2CAPSignal(code: code, identifier: number, parameters: values.reduce(into: Data()) { $0 += Data(littleEndian: $1) } + data) else { return }
        // It fails if the link ends, which has an event of its own.
        try? await adapter.send(link, channel: Self.signaling, payload: signal.data)
    }

    /// Say how large the packets may be that this side receives.
    private func configure(_ handle: UInt16, _ entry: Entry) async {
        guard let remote = entry.remoteCID else { return }
        let number = nextNumber(handle)
        entry.request = number
        entry.proposals += 1
        await signal(handle, 4, number, remote, 0, data: Data([1, 2]) + Data(littleEndian: entry.localMTU))
    }

    private func receive(_ event: ClassicAdapterEvent) async {
        switch event {
        case .connected(let link): await began(link)
        case .disconnected(let link, _): if peers[link.handle]?.link.identifier == link.identifier { await forget(link.handle) }
        case .unavailable: for handle in Array(peers.keys) { await forget(handle) }
        case .l2cap(let packet):
            guard peers[packet.handle] != nil else { return }
            if packet.channel == Self.signaling {
                guard let signals = try? L2CAPSignal.decode(packet.payload) else { return }
                for signal in signals { await receive(signal, packet.handle) }
            } else if packet.channel >= 0x40 { await entry(packet.handle, packet.channel)?.channel?.deliver(packet.payload) }
        case .ready, .found, .inquiryFinished, .hci: break
        }
    }

    private func receive(_ command: L2CAPSignal, _ handle: UInt16) async {
        let data = command.parameters, number = command.identifier
        switch command.code {
        case 0x01:
            guard let entry = peers[handle]?.entries.values.first(where: { $0.request == number && $0.channel == nil }) else { return }
            await end(handle, entry.localCID, entry.id, BluetoothHostError.unsupported)
        case 0x02 where data.count == 4: await connectionRequested(handle, number, psm: data.uint16(at: 0), remote: data.uint16(at: 2))
        case 0x03 where data.count == 8: await connectionAnswered(handle, number, data)
        case 0x04 where data.count >= 4: await configurationRequested(handle, number, data)
        case 0x05 where data.count >= 6: await configurationAnswered(handle, number, data)
        case 0x06 where data.count == 4:
            let cid = data.uint16(at: 0), remote = data.uint16(at: 2)
            guard let entry = entry(handle, cid) else {
                // Both sides may have ended it at once.
                if peers[handle]?.closing.contains(cid) == true { await signal(handle, 7, number, cid, remote) }
                else { await signal(handle, 1, number, 2, cid, remote) }
                return
            }
            guard entry.remoteCID == remote else { return }
            peers[handle]?.entries.removeValue(forKey: cid)
            await signal(handle, 7, number, cid, remote)
            await finish(entry, BluetoothHostError.disconnected)
        case 0x07 where data.count == 4: peers[handle]?.closing.remove(data.uint16(at: 2))
        case 0x08: await signal(handle, 9, number, data: data)
        case 0x09, 0x0b: break
        case 0x0a where data.count == 2:
            switch data.uint16(at: 0) {
            // The one feature is that fixed channels can be asked for, and signaling is the only one.
            case 2: await signal(handle, 0x0b, number, 2, 0, data: Data(littleEndian: UInt32(0x80)))
            case 3: await signal(handle, 0x0b, number, 3, 0, data: Data(littleEndian: UInt64(0x02)))
            case let kind: await signal(handle, 0x0b, number, kind, 1)
            }
        default: await signal(handle, 1, number, 0)
        }
    }

    private func connectionRequested(_ handle: UInt16, _ number: UInt8, psm: UInt16, remote: UInt16) async {
        func refuse(_ reason: UInt16) async { await signal(handle, 3, number, 0, remote, reason, 0) }
        guard let listener = listeners[psm] else { await refuse(2); return }
        guard remote >= 0x40 else { await refuse(6); return }
        guard let peer = peers[handle], !peer.entries.values.contains(where: { $0.remoteCID == remote }) else { await refuse(7); return }
        guard let entry = makeEntry(handle, psm: psm, mtu: listener.mtu, incoming: true) else { await refuse(4); return }
        entry.remoteCID = remote
        entry.accept = listener.accept
        let id = entry.id, cid = entry.localCID, link = peer.link
        let isEncrypted = await security.security(of: link).encrypted
        if !listener.encrypted || isEncrypted { await accept(handle, number, cid, id); return }
        // The device waits while the link is encrypted. Signals go on meanwhile.
        await signal(handle, 3, number, cid, remote, 1, 1)
        Task {
            if (try? await self.security.secure(link)) != nil { await self.accept(handle, number, cid, id); return }
            guard let entry = self.entry(handle, cid, id) else { return }
            self.peers[handle]?.entries.removeValue(forKey: cid)
            await self.finish(entry, BluetoothHostError.unauthorized)
            await refuse(3)
        }
    }
    private func accept(_ handle: UInt16, _ number: UInt8, _ cid: UInt16, _ id: UUID) async {
        guard let entry = entry(handle, cid, id), let remote = entry.remoteCID else { return }
        await signal(handle, 3, number, cid, remote, 0, 0)
        guard self.entry(handle, cid, id) != nil else { return }
        await configure(handle, entry)
    }

    private func connectionAnswered(_ handle: UInt16, _ number: UInt8, _ data: Data) async {
        let remote = data.uint16(at: 0), result = data.uint16(at: 4)
        let cid = data.uint16(at: 2)
        guard let entry = entry(handle, cid) else {
            // Nobody waits for this channel any more, but the device has opened it.
            if result == 0, remote >= 0x40, peers[handle]?.closing.contains(cid) == false { await signal(handle, 6, nextNumber(handle), remote, cid) }
            return
        }
        guard entry.request == number, entry.remoteCID == nil, !entry.incoming else { return }
        switch result {
        case 0 where remote >= 0x40 && peers[handle]?.entries.values.contains(where: { $0.remoteCID == remote }) == false:
            entry.remoteCID = remote
            await configure(handle, entry)
        case 1: break
        case 2: await end(handle, entry.localCID, entry.id, BluetoothHostError.unsupported)
        case 3: await end(handle, entry.localCID, entry.id, BluetoothHostError.unauthorized)
        case 4: await end(handle, entry.localCID, entry.id, BluetoothHostError.insufficientResources)
        default: await end(handle, entry.localCID, entry.id, BluetoothHostError.invalidPacket)
        }
    }

    private static func options(in data: Data) -> [(kind: UInt8, value: Data)]? {
        var rest = data, result: [(UInt8, Data)] = []
        while let kind = rest.first {
            guard rest.count >= 2, rest.count >= 2 + Int(rest[rest.startIndex + 1]) else { return nil }
            let length = Int(rest[rest.startIndex + 1])
            result.append((kind, Data(rest.dropFirst(2).prefix(length))))
            rest = rest.dropFirst(2 + length)
        }
        return result
    }

    private func configurationRequested(_ handle: UInt16, _ number: UInt8, _ data: Data) async {
        guard let entry = entry(handle, data.uint16(at: 0)), let remote = entry.remoteCID else {
            await signal(handle, 1, number, 2, data.uint16(at: 0), 0)
            return
        }
        guard entry.options.count + data.count <= 1024 else { await end(handle, entry.localCID, entry.id, BluetoothHostError.invalidPacket); return }
        entry.options += data.dropFirst(4)
        if data.uint16(at: 2) & 1 != 0 { await signal(handle, 5, number, remote, 1, 0); return }
        let all = entry.options
        entry.options = Data()
        guard let options = Self.options(in: all) else { await signal(handle, 5, number, remote, 0, 2); return }
        // Only basic mode is there. What an option asks for that can't be had is answered with what can.
        var mtu = entry.remoteMTU, unknown = Data(), better = Data()
        for option in options {
            switch (option.kind & 0x7f, option.value.count) {
            case (1, 2):
                let value = option.value.uint16(at: 0)
                if value >= Self.smallestMTU { mtu = value } else { better += Data([1, 2]) + Data(littleEndian: Self.smallestMTU) }
            case (2, 2), (3, 22), (5, 1): break
            case (4, 9): if option.value[0] != 0 { better += Data([4, 9]) + Data(count: 9) }
            default: if option.kind & 0x80 == 0 { unknown += Data([option.kind]) }
            }
        }
        if !unknown.isEmpty { await signal(handle, 5, number, remote, 0, 3, data: unknown); return }
        if !better.isEmpty { await signal(handle, 5, number, remote, 0, 1, data: better); return }
        entry.remoteMTU = mtu
        await signal(handle, 5, number, remote, 0, 0, data: Data([1, 2]) + Data(littleEndian: mtu))
        guard self.entry(handle, entry.localCID, entry.id) != nil else { return }
        entry.remoteReady = true
        if let channel = entry.channel { await channel.update(remoteMTU: mtu) } else { openIfReady(handle, entry) }
    }

    private func configurationAnswered(_ handle: UInt16, _ number: UInt8, _ data: Data) async {
        guard let entry = entry(handle, data.uint16(at: 0)), entry.request == number, !entry.localReady else { return }
        switch data.uint16(at: 4) {
        case 0:
            // There is one option, so a part of the answer without it is followed by another.
            guard data.uint16(at: 2) & 1 == 0 else { return }
            entry.localReady = true
            openIfReady(handle, entry)
        case 4: break
        case 1:
            let wanted = Self.options(in: Data(data.dropFirst(6)))?.first { $0.kind & 0x7f == 1 && $0.value.count == 2 }?.value.uint16(at: 0)
            guard let wanted, wanted >= Self.smallestMTU, wanted < entry.localMTU, entry.proposals < 3 else { fallthrough }
            entry.localMTU = wanted
            await configure(handle, entry)
        default: await end(handle, entry.localCID, entry.id, BluetoothHostError.unsupported)
        }
    }
}
