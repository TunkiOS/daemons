import Foundation
import Bluetooth

/// A service that devices open channels to.
struct RFCOMMListener: Sendable {
    let encrypted: Bool
    let accept: @Sendable (RFCOMMChannel) async -> Void
}

/// The multiplexer on one L2CAP channel, which carries all the RFCOMM channels between two devices.
actor RFCOMMSession {
    /// A channel, from the first message about it to its end.
    private final class Entry {
        let id = UUID()
        let incoming: Bool
        var frameSize: Int, credits: Int
        var waiter: CheckedContinuation<RFCOMMChannel, any Error>?
        var timer: Task<Void, Never>?
        /// The device is asked for the channel, or a service is being encrypted.
        var requested = false
        var channel: RFCOMMChannel?
        /// Both sides tell their lines' state before anything is sent.
        var told = false, heard = false, open = false
        init(incoming: Bool, frameSize: Int, credits: Int) { (self.incoming, self.frameSize, self.credits) = (incoming, frameSize, credits) }
    }
    /// The device ended the multiplexer in good order, so that a channel that wasn't open yet may be tried on a new one.
    private struct EndedByDevice: Error {}
    static let frameSizes = 23...32767
    /// What a channel has that nothing was agreed on.
    private static let defaultFrameSize = 127

    nonisolated let link: ClassicLink
    private let l2cap: ClassicChannel
    /// Whether this side opened the L2CAP channel, which decides the numbers of channels and the bits of frames.
    private let initiator: Bool
    private let patience: Duration
    private let listener: @Sendable (UInt8) async -> RFCOMMListener?
    private let secure: @Sendable () async throws -> Void
    private let onEnd: @Sendable () async -> Void
    private var receiver: Task<Void, Never>?
    private var starter: CheckedContinuation<Void, any Error>?
    private var timer: Task<Void, Never>?
    private var isUp = false, usesCredits = false, isEnding = false, hasEnded = false
    private var entries: [UInt8: Entry] = [:]
    /// Channels whose end the device hasn't confirmed.
    private var closing: [UInt8: UUID] = [:]
    /// What waits for the multiplexer to begin or end, or for a channel to be free again.
    private var waiting: [CheckedContinuation<Void, Never>] = []
    var isOver: Bool { hasEnded }

    init(l2cap: ClassicChannel, initiator: Bool, patience: Duration, listener: @escaping @Sendable (UInt8) async -> RFCOMMListener?,
         secure: @escaping @Sendable () async throws -> Void, onEnd: @escaping @Sendable () async -> Void) {
        (link, self.l2cap, self.initiator, self.patience) = (l2cap.link, l2cap, initiator, patience)
        (self.listener, self.secure, self.onEnd) = (listener, secure, onEnd)
    }

    // MARK: The multiplexer

    /// Begin, and if this side is the one to ask, wait until the device has agreed.
    func start() async throws {
        receiver = Task { [weak self, l2cap] in
            while let packet = try? await l2cap.receive() {
                guard let self else { return }
                await self.receive(packet)
            }
            await self?.end(BluetoothHostError.disconnected)
        }
        endLater(BluetoothHostError.timedOut)
        guard initiator else { return }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                starter = continuation
                Task { await self.command(.connect, 0) }
            }
        } onCancel: { Task { await self.end(CancellationError()) } }
    }
    private func change() {
        waiting.forEach { $0.resume() }
        waiting.removeAll()
    }
    /// The device confirmed a channel's end.
    private func confirmed(_ key: UInt8) async -> Bool {
        guard closing.removeValue(forKey: key) != nil else { return false }
        await shutDown()
        change()
        return true
    }
    private func up() {
        isUp = true
        timer?.cancel()
        starter?.resume()
        starter = nil
        change()
        endIfUnused()
    }
    private func endLater(_ error: any Error) {
        timer?.cancel()
        timer = Task { [weak self, patience] in
            do { try await Task.sleep(for: patience) } catch { return }
            await self?.end(error)
        }
    }
    /// The side that ends the last channel ends the multiplexer. If the device doesn't, this side does after a while.
    private func endIfUnused() {
        if entries.isEmpty, closing.isEmpty { endLater(BluetoothHostError.disconnected) }
    }
    private func shutDown() async {
        guard !isEnding, entries.isEmpty, closing.isEmpty else { return }
        isEnding = true
        endLater(BluetoothHostError.disconnected)
        await command(.disconnect, 0)
    }
    func end(_ error: any Error) async {
        guard !hasEnded else { return }
        (isEnding, hasEnded) = (true, true)
        timer?.cancel()
        starter?.resume(throwing: error)
        starter = nil
        let old = entries.values
        entries.removeAll()
        closing.removeAll()
        for entry in old { await finish(entry, error) }
        await l2cap.close()
        await onEnd()
        change()
    }

    // MARK: Channels

    /// Channels of a service on the side that began the multiplexer are odd, and those of the other side even.
    private func key(_ number: UInt8, local: Bool) -> UInt8 { number << 1 | (local == initiator ? 1 : 0) }

    /// Open a channel to the device's service, or give nil if the multiplexer is ending, whichever side ends it.
    func open(_ number: UInt8, frameSize: Int) async throws -> RFCOMMChannel? {
        let key = key(number, local: false), most = min(frameSize, mostPayload(await l2cap.remoteMTU))
        while !isEnding, !isUp || closing[key] != nil { await withCheckedContinuation { waiting.append($0) } }
        guard !isEnding else { return nil }
        guard let entry = makeEntry(key, incoming: false, frameSize: most) else { throw BluetoothHostError.busy }
        let id = entry.id
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    entry.waiter = continuation
                    Task { await self.propose(key, id) }
                }
            } onCancel: { Task { await self.end(key, id, CancellationError()) } }
        } catch is EndedByDevice { return nil }
    }
    private func mostPayload(_ remote: UInt16) -> Int { Int(min(remote, l2cap.localMTU)) - RFCOMMFrame.overhead }

    private func makeEntry(_ key: UInt8, incoming: Bool, frameSize: Int, credits: Int = 0) -> Entry? {
        guard !isEnding, entries[key] == nil else { return nil }
        let entry = Entry(incoming: incoming, frameSize: frameSize, credits: credits), id = entry.id
        entries[key] = entry
        timer?.cancel()
        entry.timer = Task { [weak self, patience] in
            do { try await Task.sleep(for: patience) } catch { return }
            await self?.end(key, id, BluetoothHostError.timedOut)
        }
        return entry
    }
    private func finish(_ entry: Entry, _ error: any Error) async {
        entry.timer?.cancel()
        entry.waiter?.resume(throwing: error)
        entry.waiter = nil
        await entry.channel?.ended()
    }
    /// End a channel from this side, open or not.
    private func end(_ key: UInt8, _ id: UUID, _ error: any Error) async {
        guard let entry = entries[key], entry.id == id else { return }
        entries.removeValue(forKey: key)
        if entry.requested || entry.channel != nil {
            closing[key] = id
            // If the device never answers, all of it ends.
            Task { [weak self, patience] in
                try? await Task.sleep(for: patience)
                await self?.giveUp(key, id)
            }
        }
        await finish(entry, error)
        if closing[key] == id { await command(.disconnect, key) } else { await shutDown() }
    }
    private func giveUp(_ key: UInt8, _ id: UUID) async { if closing[key] == id { await end(BluetoothHostError.disconnected) } }
    /// The device ended a channel, or refused it.
    private func drop(_ key: UInt8, _ error: any Error) async {
        guard let entry = entries.removeValue(forKey: key) else { return }
        await finish(entry, error)
        endIfUnused()
    }

    private func makeChannel(_ key: UInt8, _ entry: Entry) {
        let id = entry.id
        entry.channel = RFCOMMChannel(link: link, number: key >> 1, incoming: entry.incoming, frameSize: entry.frameSize, credits: entry.credits,
                                      transmit: { [weak self] in try await self?.transmit(key, $0, $1) },
                                      disconnect: { [weak self] in await self?.end(key, id, BluetoothHostError.disconnected) })
    }
    private func openIfReady(_ key: UInt8, _ entry: Entry) async {
        guard entry.told, entry.heard, !entry.open, let channel = entry.channel else { return }
        entry.open = true
        entry.timer?.cancel()
        entry.waiter?.resume(returning: channel)
        entry.waiter = nil
        if entry.incoming, let listener = await self.listener(key >> 1) { Task { await listener.accept(channel) } }
        else if entry.incoming { await channel.close() }
    }

    // MARK: Frames

    private func command(_ kind: RFCOMMFrame.Kind, _ key: UInt8) async { await send(RFCOMMFrame(kind, channel: key, isCommand: initiator)) }
    private func answer(_ kind: RFCOMMFrame.Kind, _ key: UInt8) async { await send(RFCOMMFrame(kind, channel: key, isCommand: !initiator)) }
    private func send(_ frame: RFCOMMFrame) async {
        // It fails if the link ends, which the receiver is told.
        try? await l2cap.send(frame.data)
    }
    private func message(_ type: UInt8, isCommand: Bool = true, _ value: Data) async {
        await send(RFCOMMFrame(.data, channel: 0, isCommand: initiator, final: false, payload: RFCOMMMessage(type, isCommand: isCommand, value).data))
    }
    private func transmit(_ key: UInt8, _ payload: Data, _ credits: UInt8) async throws {
        try await l2cap.send(RFCOMMFrame(.data, channel: key, isCommand: initiator, final: credits > 0, credits: credits, payload: payload).data)
    }
    /// The sizes and first credits of a channel. The number in the second byte's high half asks for credits or agrees to them.
    private func parameters(_ key: UInt8, _ entry: Entry, agreeing: Bool) -> Data {
        Data([key, agreeing ? 0xe0 : 0xf0, 7, 0]) + Data(littleEndian: UInt16(entry.frameSize)) + Data([0, UInt8(RFCOMMChannel.firstCredits)])
    }
    private func propose(_ key: UInt8, _ id: UUID) async {
        guard let entry = entries[key], entry.id == id else { return }
        await message(RFCOMMMessage.parameters, parameters(key, entry, agreeing: false))
    }
    /// Ready to send and to receive, with a carrier.
    private func tellStatus(_ key: UInt8) async { await message(RFCOMMMessage.status, Data([key << 2 | 3, 0x8d])) }

    private func receive(_ packet: Data) async {
        guard let frame = RFCOMMFrame(packet) else { return }
        let key = frame.channel
        switch frame.kind {
        case .connect where key == 0:
            guard !initiator else { await answer(.disconnected, 0); return }
            await answer(.acknowledge, 0)
            if !isUp { up() }
        case .connect: await connectionRequested(key)
        case .acknowledge where key == 0:
            if isEnding { await end(BluetoothHostError.disconnected) } else if initiator, !isUp { up() }
        case .acknowledge:
            if await confirmed(key) { return }
            guard let entry = entries[key], entry.requested, !entry.incoming, entry.channel == nil else { return }
            makeChannel(key, entry)
            await tellStatus(key)
        case .disconnected where key == 0: await end(isUp ? BluetoothHostError.disconnected : BluetoothHostError.unsupported)
        case .disconnected:
            if await confirmed(key) { return }
            await drop(key, entries[key]?.channel == nil ? BluetoothHostError.unsupported : BluetoothHostError.disconnected)
        case .disconnect where key == 0:
            await answer(.acknowledge, 0)
            await end(isUp ? EndedByDevice() : BluetoothHostError.disconnected)
        case .disconnect:
            // Both sides may have ended it at once.
            guard entries[key] != nil || closing[key] != nil else { await answer(.disconnected, key); return }
            await answer(.acknowledge, key)
            await drop(key, BluetoothHostError.disconnected)
        case .data where key == 0:
            guard isUp, let messages = RFCOMMMessage.read(frame.payload) else { return }
            for message in messages { await receive(message) }
        case .data:
            if let channel = entries[key]?.channel { await channel.deliver(frame.payload, credits: frame.credits) }
            else if closing[key] == nil { await answer(.disconnected, key) }
        }
    }

    // MARK: Requests of the device

    private func connectionRequested(_ key: UInt8) async {
        let number = key >> 1
        guard isUp, !isEnding, key == self.key(number, local: true), closing[key] == nil, let listener = await self.listener(number) else { await answer(.disconnected, key); return }
        if let entry = entries[key], entry.channel != nil { await answer(.acknowledge, key); return }
        // The sizes of a channel needn't be agreed on, once it is known that the device uses credits.
        let size = min(Self.defaultFrameSize, mostPayload(await l2cap.remoteMTU))
        guard let entry = entries[key] ?? (usesCredits ? makeEntry(key, incoming: true, frameSize: size) : nil) else { await answer(.disconnected, key); return }
        guard !entry.requested else { return }
        entry.requested = true
        let id = entry.id
        if !listener.encrypted { await accept(key, id); return }
        // Frames go on while the link is encrypted.
        Task {
            if (try? await self.secure()) != nil { await self.accept(key, id); return }
            guard self.entries[key]?.id == id else { return }
            await self.answer(.disconnected, key)
            await self.drop(key, BluetoothHostError.unauthorized)
        }
    }
    private func accept(_ key: UInt8, _ id: UUID) async {
        guard let entry = entries[key], entry.id == id else { return }
        // Data may follow the answer at once.
        makeChannel(key, entry)
        await answer(.acknowledge, key)
        await tellStatus(key)
    }

    private func receive(_ message: RFCOMMMessage) async {
        let value = [UInt8](message.value)
        switch (message.type, message.isCommand) {
        case (RFCOMMMessage.parameters, let asks) where value.count == 8: await parametersReceived(value, asks: asks)
        case (RFCOMMMessage.status, let tells) where value.count >= 2:
            let key = value[0] >> 2
            guard let entry = entries[key], entry.channel != nil else {
                if tells, closing[key] == nil { await answer(.disconnected, key) }
                return
            }
            if tells {
                await self.message(RFCOMMMessage.status, isCommand: false, message.value)
                entry.heard = true
            } else { entry.told = true }
            await openIfReady(key, entry)
        case (RFCOMMMessage.test, true): await self.message(RFCOMMMessage.test, isCommand: false, message.value)
        // With credits these have no effect, but they are answered.
        case (RFCOMMMessage.flowOn, true), (RFCOMMMessage.flowOff, true): await self.message(message.type, isCommand: false, Data())
        // There is no serial port, so any setting will do. Asked for them, these are 9600 baud, 8 data bits, no parity and 1 stop bit.
        case (RFCOMMMessage.port, true) where value.count == 1:
            await self.message(RFCOMMMessage.port, isCommand: false, message.value + Data([3, 3, 0, 0x11, 0x13, 0x7f, 0x3f]))
        case (RFCOMMMessage.port, true) where value.count == 8: await self.message(RFCOMMMessage.port, isCommand: false, message.value)
        case (RFCOMMMessage.lineStatus, true) where value.count == 2: await self.message(RFCOMMMessage.lineStatus, isCommand: false, message.value)
        case (_, true): await self.message(RFCOMMMessage.unsupported, isCommand: false, Data([message.type | 3]))
        case (_, false): break
        }
    }

    private func parametersReceived(_ value: [UInt8], asks: Bool) async {
        let key = value[0] & 0x3f, size = Int(value[4]) | Int(value[5]) << 8, credits = Int(value[7] & 7), flow = value[1] >> 4
        if !asks {
            guard let entry = entries[key], !entry.incoming, !entry.requested else { return }
            // Devices without credits are older than any that the protocol's current versions allow.
            guard flow == 0xe, Self.frameSizes.contains(size), size <= entry.frameSize else {
                entries.removeValue(forKey: key)
                await finish(entry, BluetoothHostError.unsupported)
                await shutDown()
                return
            }
            (entry.frameSize, entry.credits, entry.requested, usesCredits) = (size, credits, true, true)
            await command(.connect, key)
            return
        }
        // What was agreed on stays once the channel is being opened.
        if let entry = entries[key], entry.requested { await message(RFCOMMMessage.parameters, isCommand: false, parameters(key, entry, agreeing: true)); return }
        let most = mostPayload(await l2cap.remoteMTU)
        guard flow == 0xf, Self.frameSizes.contains(size), key == self.key(key >> 1, local: true), closing[key] == nil, await listener(key >> 1) != nil,
              let entry = entries[key] ?? makeEntry(key, incoming: true, frameSize: 0) else { await answer(.disconnected, key); return }
        (entry.frameSize, entry.credits, usesCredits) = (min(size, most), credits, true)
        await message(RFCOMMMessage.parameters, isCommand: false, parameters(key, entry, agreeing: true))
    }
}

/// RFCOMM with BR/EDR devices: channels to their services and to this host's.
public actor RFCOMM {
    static let psm: UInt16 = 0x0003
    static let numbers: ClosedRange<UInt8> = 1...30
    private static let mtu: UInt16 = 1024

    private let l2cap: ClassicL2CAP
    private let patience: Duration
    private var listeners: [UInt8: RFCOMMListener] = [:]
    private var sessions: [UUID: RFCOMMSession] = [:]
    /// Multiplexers that are being opened, one for each device.
    private var opening: [BluetoothAddress: Opening] = [:]
    private struct Opening { let id = UUID(); let task: Task<RFCOMMSession, any Error>; var waiters = 0 }
    private var endings: [UUID: [CheckedContinuation<Void, Never>]] = [:]

    /// `patience` is how long a channel may take to open.
    public init(l2cap: ClassicL2CAP, patience: Duration = .seconds(30)) { (self.l2cap, self.patience) = (l2cap, patience) }

    /// Let devices connect. This is for all channels; each service says whether it needs encryption.
    public func open() async throws {
        try await l2cap.listen(psm: Self.psm, mtu: Self.mtu) { [weak self] in await self?.accepted($0) }
    }
    public func close() async {
        await l2cap.stopListening(psm: Self.psm)
        opening.values.forEach { $0.task.cancel() }
        for session in Array(sessions.values) { await session.end(BluetoothHostError.disconnected) }
    }

    /// Accept channels that devices open, with the number given or a free one. A device that isn't paired is refused if `encrypted`.
    public func listen(number: UInt8? = nil, encrypted: Bool = true, accept: @escaping @Sendable (RFCOMMChannel) async -> Void) throws -> UInt8 {
        if let number, !Self.numbers.contains(number) { throw BluetoothHostError.invalidParameter }
        guard let free = number ?? Self.numbers.first(where: { listeners[$0] == nil }) else { throw BluetoothHostError.insufficientResources }
        guard listeners[free] == nil else { throw BluetoothHostError.busy }
        listeners[free] = RFCOMMListener(encrypted: encrypted, accept: accept)
        return free
    }
    /// Channels that are open stay.
    public func stopListening(number: UInt8) { listeners.removeValue(forKey: number) }
    private func listener(_ number: UInt8) -> RFCOMMListener? { listeners[number] }

    /// Open a channel to a device's service, connecting to the device if need be. There can be one to each number.
    public func connect(_ address: BluetoothAddress, number: UInt8, encrypted: Bool = true) async throws -> RFCOMMChannel {
        guard Self.numbers.contains(number) else { throw BluetoothHostError.invalidParameter }
        for _ in 0..<3 {
            try Task.checkCancellation()
            let session = try await session(address, encrypted: encrypted)
            if encrypted { _ = try await l2cap.security.secure(session.link) }
            if let channel = try await session.open(number, frameSize: Int(Self.mtu) - RFCOMMFrame.overhead) { return channel }
            // It is on its way to its end, and then there is room for another.
            await ending(of: session)
        }
        throw BluetoothHostError.disconnected
    }

    private func session(_ address: BluetoothAddress, encrypted: Bool) async throws -> RFCOMMSession {
        if let session = sessions.values.first(where: { $0.link.address == address }) { return session }
        let current = opening[address] ?? Opening(task: Task {
            let channel = try await l2cap.connect(address, psm: Self.psm, mtu: Self.mtu, encrypted: encrypted)
            return try await self.begin(channel, initiator: true)
        })
        opening[address] = current
        opening[address]?.waiters += 1
        defer { leave(address, current.id, cancelled: false) }
        return try await withTaskCancellationHandler { try await current.task.value } onCancel: { Task { await self.leave(address, current.id, cancelled: true) } }
    }
    /// It is over for one that waited. If that was the last one and it has given up, so does this.
    private func leave(_ address: BluetoothAddress, _ id: UUID, cancelled: Bool) {
        guard let current = opening[address], current.id == id else { return }
        if !cancelled { opening.removeValue(forKey: address); return }
        opening[address]?.waiters -= 1
        if current.waiters <= 1 { current.task.cancel() }
    }
    private func accepted(_ channel: ClassicChannel) async { _ = try? await begin(channel, initiator: false) }

    private func begin(_ channel: ClassicChannel, initiator: Bool) async throws -> RFCOMMSession {
        let id = channel.identifier, security = l2cap.security, link = channel.link
        let session = RFCOMMSession(l2cap: channel, initiator: initiator, patience: patience, listener: { [weak self] in await self?.listener($0) },
                                    secure: { _ = try await security.secure(link) }, onEnd: { [weak self] in await self?.ended(id) })
        // Others find it only once it is up, but it may end before.
        try await session.start()
        if await !session.isOver { sessions[id] = session }
        if await session.isOver { ended(id) }
        return session
    }
    private func ended(_ id: UUID) {
        sessions.removeValue(forKey: id)
        endings.removeValue(forKey: id)?.forEach { $0.resume() }
    }
    private func ending(of session: RFCOMMSession) async {
        guard let id = sessions.first(where: { $0.value === session })?.key else { return }
        await withCheckedContinuation { endings[id, default: []].append($0) }
    }
}
