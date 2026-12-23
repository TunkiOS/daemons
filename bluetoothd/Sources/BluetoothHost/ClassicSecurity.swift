import Foundation
import Bluetooth

/// What pairing with a BR/EDR device needs of the user.
public enum ClassicPairingPrompt: Equatable, Sendable {
    /// Whether the device may pair, with nothing to compare.
    case authorize(BluetoothAddress)
    /// Whether the device shows the same number.
    case confirmNumber(BluetoothAddress, UInt32)
    /// The number that the device shows.
    case enterPasskey(BluetoothAddress)
    /// The PIN of a device that is older than simple pairing.
    case enterPIN(BluetoothAddress)
    /// To be typed on the device. The answer isn't used, except to reject.
    case showPasskey(BluetoothAddress, UInt32)
    case showPIN(BluetoothAddress, String)
}

public enum ClassicPairingAnswer: Equatable, Sendable {
    case accept, reject, passkey(UInt32), pin(String)
}

/// Asks the user. Its task is cancelled when the pairing ends before there is an answer.
public typealias ClassicPairingAgent = @Sendable (ClassicPairingPrompt) async -> ClassicPairingAnswer

public struct ClassicPairingOptions: Sendable {
    public var io: PairingIO
    /// Refuse a pairing that a device in between could have taken part in.
    public var requiresAuthentication: Bool
    public var agent: ClassicPairingAgent

    public init(io: PairingIO = .displayYesNo, requiresAuthentication: Bool = false, agent: @escaping ClassicPairingAgent) {
        (self.io, self.requiresAuthentication, self.agent) = (io, requiresAuthentication, agent)
    }

    /// The number that HCI has for the capabilities. A display with a keyboard counts as one that confirms.
    fileprivate var capability: UInt8 { io == .keyboardDisplay ? PairingIO.displayYesNo.rawValue : io.rawValue }
}

/// Pairing and security changes of BR/EDR devices.
public enum ClassicSecurityEvent: Sendable {
    case paired(BluetoothAddress)
    case unpaired(BluetoothAddress)
    case security(ClassicLink, LinkSecurity)
}

/// Pairs with BR/EDR devices, keeps their link keys, and encrypts links.
///
/// Pairings that a device begins need an agent, and never replace a key there is.
public actor ClassicSecurity {
    private enum Step: Hashable { case authentication, encryption }
    private struct Wait: Hashable { let handle: UInt16; let step: Step }
    /// One pairing, from its first event to its key.
    private struct Session {
        let id = UUID()
        let options: ClassicPairingOptions
        /// Whether this host asked for it.
        let outgoing: Bool
        /// Whether a stored key is left aside.
        var fresh = false
        var capability: UInt8?
        var requirements: UInt8 = 0
        /// Whether what the user had to agree to is done, so that a key may come.
        var agreed = false
        var refused = false
        var prompt: Task<Void, Never>?
    }

    private static let shortestKey: UInt8 = 7

    public let adapter: ClassicAdapter
    private let store: BondStore
    private let patience: Duration
    private var controller: HCIController { adapter.controller }
    private var receiver: Task<Void, Never>?
    private var listeners: [UUID: AsyncStream<ClassicSecurityEvent>.Continuation] = [:]
    private var agent: ClassicPairingOptions?
    private var links: [UInt16: ClassicLink] = [:]
    private var sessions: [BluetoothAddress: Session] = [:]
    private var pairing: [BluetoothAddress: Task<Void, any Error>] = [:]
    private var securing: [UInt16: Task<LinkSecurity, any Error>] = [:]
    private var waits: [Wait: CheckedContinuation<Void, any Error>] = [:]
    private var states: [UInt16: LinkSecurity] = [:]
    /// The keys that connected devices use, also those that aren't stored.
    private var keys: [BluetoothAddress: ClassicBond] = [:]

    /// `patience` is how long the user has to answer.
    public init(adapter: ClassicAdapter, store: BondStore, patience: Duration = .seconds(30)) {
        (self.adapter, self.store, self.patience) = (adapter, store, patience)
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

    public func close() {
        receiver?.cancel()
        ended()
    }

    private func ended() {
        receiver = nil
        reset(.disconnected)
    }

    public func events() -> AsyncStream<ClassicSecurityEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: ClassicSecurityEvent.self, bufferingPolicy: .bufferingOldest(512))
        listeners[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.removeListener(id) } }
        return stream
    }
    private func removeListener(_ id: UUID) { listeners.removeValue(forKey: id) }
    private func emit(_ event: ClassicSecurityEvent) {
        for (id, continuation) in listeners {
            if case .dropped = continuation.yield(event) {
                continuation.finish()
                listeners.removeValue(forKey: id)
            }
        }
    }

    // MARK: Requests

    /// Say who answers for pairings that devices begin. Without anybody, they are refused.
    public func setAgent(_ options: ClassicPairingOptions?) { agent = options }

    public func security(of link: ClassicLink) -> LinkSecurity {
        links[link.handle]?.identifier == link.identifier ? states[link.handle] ?? LinkSecurity() : LinkSecurity()
    }

    /// Pair with a device, connecting to it if need be. A device that still has its key is only encrypted.
    public func pair(_ address: BluetoothAddress, options: ClassicPairingOptions) async throws {
        guard receiver != nil else { throw BluetoothHostError.unavailable }
        guard sessions[address] == nil, pairing[address] == nil else { throw BluetoothHostError.busy }
        sessions[address] = Session(options: options, outgoing: true)
        let task = Task { try await self.run(address) }
        pairing[address] = task
        defer {
            pairing.removeValue(forKey: address)
            endSession(address)
        }
        try await withTaskCancellationHandler { try await task.value } onCancel: { Task { await self.cancelPairing(address) } }
    }

    private func run(_ address: BluetoothAddress) async throws {
        let wasConnected = await adapter.connectedLinks().contains { $0.address == address }
        let link = try await adapter.connect(address)
        do {
            try Task.checkCancellation()
            if await store.classicBond(for: address) != nil {
                do { _ = try await secure(link); return }
                catch BluetoothHostError.controllerStatus(let status) where status == 0x05 || status == 0x06 {
                    // The device lost its key, or has another. This host's user asked to pair, so a new one takes its place.
                }
            }
            links[link.handle] = link
            sessions[address]?.fresh = true
            try await authenticate(link)
            guard await store.classicBond(for: address) != nil else { throw BluetoothHostError.unauthorized }
            try await encrypt(link)
        } catch {
            let refused = sessions[address]?.refused == true
            if !wasConnected || refused { try? await adapter.disconnect(link) }
            throw refused ? BluetoothHostError.unauthorized : error
        }
    }

    /// End a pairing that this host or the device began.
    public func cancelPairing(_ address: BluetoothAddress) async {
        guard sessions[address] != nil || pairing[address] != nil else { return }
        pairing[address]?.cancel()
        sessions[address]?.prompt?.cancel()
        guard let link = links.values.first(where: { $0.address == address }) else { return }
        fail(link.handle, CancellationError())
        // There is no command that ends a pairing in every one of its steps.
        try? await adapter.disconnect(link)
    }

    /// Forget a device's key and end its connection.
    public func unpair(_ address: BluetoothAddress) async throws {
        await cancelPairing(address)
        let existed = try await store.removeClassic(address)
        keys.removeValue(forKey: address)
        for link in await adapter.connectedLinks() where link.address == address { try? await adapter.disconnect(link) }
        if existed { emit(.unpaired(address)) }
    }

    /// Encrypt a link to a paired device. A device that isn't paired is unauthorized.
    public func secure(_ link: ClassicLink) async throws -> LinkSecurity {
        // The connection's event may not have come here yet.
        if links[link.handle]?.identifier != link.identifier {
            guard await adapter.connectedLinks().contains(link) else { throw BluetoothHostError.disconnected }
            links[link.handle] = link
        }
        if let state = states[link.handle], state.encrypted { return state }
        if let running = securing[link.handle] { return try await running.value }
        let task = Task { () throws -> LinkSecurity in
            if self.keys[link.address] == nil {
                guard await self.store.classicBond(for: link.address) != nil else { throw BluetoothHostError.unauthorized }
            }
            try await self.authenticate(link)
            try await self.encrypt(link)
            guard let state = self.states[link.handle], state.encrypted else { throw BluetoothHostError.disconnected }
            return state
        }
        securing[link.handle] = task
        defer { if securing[link.handle] == task { securing.removeValue(forKey: link.handle) } }
        return try await task.value
    }

    private func authenticate(_ link: ClassicLink) async throws {
        try await wait(.init(handle: link.handle, step: .authentication), opcode: 0x0411, parameters: Data(littleEndian: link.handle))
    }
    private func encrypt(_ link: ClassicLink) async throws {
        if states[link.handle]?.encrypted == true { return }
        try await wait(.init(handle: link.handle, step: .encryption), opcode: 0x0413, parameters: Data(littleEndian: link.handle) + Data([1]))
    }

    /// Send a command whose end is an event of the link.
    private func wait(_ key: Wait, opcode: UInt16, parameters: Data) async throws {
        guard waits[key] == nil else { throw BluetoothHostError.busy }
        try await withCheckedThrowingContinuation { continuation in
            waits[key] = continuation
            Task {
                do { _ = try await self.controller.command(opcode: opcode, parameters: parameters) }
                catch { self.finish(key, .failure(error)) }
            }
        }
    }
    private func finish(_ key: Wait, _ result: Result<Void, any Error>) { waits.removeValue(forKey: key)?.resume(with: result) }
    private func fail(_ handle: UInt16, _ error: any Error) {
        for step in [Step.authentication, .encryption] { finish(Wait(handle: handle, step: step), .failure(error)) }
    }

    // MARK: Events

    private func receive(_ event: ClassicAdapterEvent) async {
        switch event {
        case .connected(let link): links[link.handle] = link
        case .disconnected(let link, _):
            guard links[link.handle]?.identifier == link.identifier else { return }
            links.removeValue(forKey: link.handle)
            states.removeValue(forKey: link.handle)
            keys.removeValue(forKey: link.address)
            fail(link.handle, BluetoothHostError.disconnected)
            if sessions[link.address]?.outgoing == false { endSession(link.address) }
            else { sessions[link.address]?.prompt?.cancel() }
        case .unavailable(let error): reset(error)
        case .hci(let event): await receive(event)
        case .ready, .found, .inquiryFinished, .l2cap: break
        }
    }

    private func reset(_ error: BluetoothHostError) {
        for handle in Set(waits.keys.map(\.handle)) { fail(handle, error) }
        for address in Array(sessions.keys) where sessions[address]?.outgoing == false { endSession(address) }
        for session in sessions.values { session.prompt?.cancel() }
        links.removeAll()
        states.removeAll()
        keys.removeAll()
    }

    private func receive(_ event: HCIEvent) async {
        let data = event.parameters
        switch event.code {
        case 0x06:
            guard data.count == 3 else { return }
            finish(Wait(handle: data.uint16(at: 1) & 0x0fff, step: .authentication), data[0] == 0 ? .success(()) : .failure(BluetoothHostError.controllerStatus(data[0])))
        case 0x08:
            guard data.count == 4 else { return }
            await encryptionChanged(handle: data.uint16(at: 1) & 0x0fff, status: data[0], enabled: data[3])
        case 0x16, 0x17, 0x18, 0x31...0x36, 0x3b:
            // Simple pairing's end has a status before the address.
            let start = event.code == 0x36 ? 1 : 0
            guard data.count >= start + 6, let address = BluetoothAddress(data: Data(data[start..<(start + 6)]))?.littleEndian else { return }
            await receivePairing(event.code, address, data)
        default: break
        }
    }

    private func receivePairing(_ code: UInt8, _ address: BluetoothAddress, _ data: Data) async {
        switch code {
        case 0x17:
            var bond = keys[address]
            if bond == nil { bond = await store.classicBond(for: address) }
            if let bond, sessions[address]?.fresh != true {
                keys[address] = bond
                await reply(0x040b, address, bond.key)
            } else { await reply(0x040c, address) }
        case 0x16: await pinRequested(address)
        case 0x32 where data.count == 9:
            guard await session(for: address) else { return }
            sessions[address]?.capability = data[6]
            sessions[address]?.requirements = data[8]
        case 0x31:
            guard await session(for: address), let session = sessions[address] else {
                await reply(0x0434, address, Data([0x18]))
                return
            }
            // Ask for a method that is safe from a device in between if this host has a part in one, and for a key that is kept.
            let requirements: UInt8 = 0x04 | (session.options.io == .noInputNoOutput ? 0 : 1)
            await reply(0x042b, address, Data([session.options.capability, 0, requirements]))
        case 0x33 where data.count == 10: confirmationRequested(address, data.uint32(at: 6))
        case 0x34:
            ask(address, .enterPasskey(address)) { answer in
                guard case .passkey(let number) = answer, number <= 999_999 else { return nil }
                return (0x042e, Data(littleEndian: number))
            } refusal: { (0x042f, Data()) }
        case 0x3b where data.count == 10:
            // What is only shown has no reply: refusing it ends the connection.
            ask(address, .showPasskey(address, data.uint32(at: 6))) { $0 == .reject ? nil : (0, Data()) } refusal: { (0, Data()) }
        case 0x36:
            guard var session = sessions[address] else { return }
            session.prompt?.cancel()
            session.agreed = data[0] == 0 && !session.refused
            sessions[address] = session
            if data[0] != 0, !session.outgoing { endSession(address) }
        case 0x18 where data.count == 23: await keyCreated(address, Data(data[6..<22]), kind: data[22])
        default: break
        }
    }

    /// Whether a device may pair, beginning a session if it is the one to begin.
    private func session(for address: BluetoothAddress) async -> Bool {
        if let session = sessions[address] {
            if !session.outgoing || session.fresh { return !session.refused }
            // The device forgot its key, and wants another before this host's user was told.
            return false
        }
        guard let agent, await store.classicBond(for: address) == nil, sessions[address] == nil else { return sessions[address] != nil }
        sessions[address] = Session(options: agent, outgoing: false)
        return true
    }
    private func endSession(_ address: BluetoothAddress) { sessions.removeValue(forKey: address)?.prompt?.cancel() }

    private func pinRequested(_ address: BluetoothAddress) async {
        // The key that a PIN makes can't be told to be safe from a device in between.
        guard await session(for: address), let session = sessions[address], !session.options.requiresAuthentication else {
            sessions[address]?.refused = true
            await reply(0x040e, address)
            return
        }
        let deviceClass = await adapter.deviceClass(of: address) ?? 0
        // A keyboard has its user type any PIN that it is shown.
        if deviceClass & 0x1f00 == 0x0500, deviceClass & 0x40 != 0, session.options.io.display {
            let pin = String(format: "%06u", UInt32.random(in: 0...999_999))
            sessions[address]?.agreed = true
            ask(address, .showPIN(address, pin)) { $0 == .reject ? nil : (0, Data()) } refusal: { (0, Data()) }
            await reply(0x040d, address, Self.parameter(ofPIN: pin)!)
            return
        }
        ask(address, .enterPIN(address)) { answer in
            guard case .pin(let pin) = answer, let parameter = Self.parameter(ofPIN: pin) else { return nil }
            return (0x040d, parameter)
        } refusal: { (0x040e, Data()) }
    }
    private static func parameter(ofPIN pin: String) -> Data? {
        let bytes = Data(pin.utf8)
        guard (1...16).contains(bytes.count) else { return nil }
        return Data([UInt8(bytes.count)]) + bytes + Data(count: 16 - bytes.count)
    }

    private func confirmationRequested(_ address: BluetoothAddress, _ number: UInt32) {
        guard let session = sessions[address] else {
            Task { await self.reply(0x042d, address) }
            return
        }
        // With a side that can't show or confirm, or neither asking for more, both accept without comparing.
        let compares = session.options.io.confirms && session.capability != PairingIO.noInputNoOutput.rawValue
        if !compares, session.options.requiresAuthentication {
            refuse(address, (0x042d, Data()))
        } else if !compares, session.outgoing {
            // The request to pair was the user's agreement.
            Task { await self.reply(0x042c, address) }
        } else {
            ask(address, compares ? .confirmNumber(address, number) : .authorize(address)) { $0 == .accept ? (0x042c, Data()) : nil } refusal: { (0x042d, Data()) }
        }
    }

    private typealias Reply = (opcode: UInt16, parameters: Data)

    /// Ask the user, and reply what `accepted` makes of the answer. An opcode of 0 stands for no reply.
    private func ask(_ address: BluetoothAddress, _ prompt: ClassicPairingPrompt, accepted: @escaping @Sendable (ClassicPairingAnswer) -> Reply?, refusal: @escaping @Sendable () -> Reply) {
        guard let session = sessions[address] else {
            Task { await self.send(refusal(), address) }
            return
        }
        session.prompt?.cancel()
        let agent = session.options.agent, patience = patience
        sessions[address]?.prompt = Task {
            let answer = await withTaskGroup(of: ClassicPairingAnswer.self) { group in
                group.addTask { await agent(prompt) }
                group.addTask { try? await Task.sleep(for: patience); return .reject }
                defer { group.cancelAll() }
                return await group.next()!
            }
            // The pairing ended, or went on to something else.
            guard !Task.isCancelled, self.sessions[address]?.id == session.id else { return }
            if let reply = accepted(answer) {
                if reply.opcode == 0x040d { self.sessions[address]?.agreed = true }
                await self.send(reply, address)
            } else { self.refuse(address, refusal()) }
        }
    }
    private func refuse(_ address: BluetoothAddress, _ reply: Reply) {
        sessions[address]?.refused = true
        sessions[address]?.agreed = false
        Task { await self.send(reply, address) }
        guard reply.opcode == 0, let link = links.values.first(where: { $0.address == address }) else { return }
        Task { try? await self.adapter.disconnect(link) }
    }
    private func send(_ reply: Reply, _ address: BluetoothAddress) async {
        if reply.opcode != 0 { await self.reply(reply.opcode, address, reply.parameters) }
    }
    private func reply(_ opcode: UInt16, _ address: BluetoothAddress, _ parameters: Data = Data()) async {
        // It fails if the pairing or the link ended first, which has events of its own.
        _ = try? await controller.command(opcode: opcode, parameters: Data(address.littleEndian) + parameters)
    }

    private func keyCreated(_ address: BluetoothAddress, _ key: Data, kind: UInt8) async {
        // A key that is changed on a link stays as safe as the one before it.
        if kind == 6, let old = keys[address], let bond = try? ClassicBond(address: address, key: key, kind: old.kind, name: old.name, deviceClass: old.deviceClass) {
            keys[address] = bond
            if await store.classicBond(for: address) != nil { await keep(bond, replacing: true) }
            return
        }
        guard let session = sessions[address], session.agreed,
              let bond = try? ClassicBond(address: address, key: key, kind: kind, deviceClass: await adapter.deviceClass(of: address)),
              bond.authenticated || !session.options.requiresAuthentication, sessions[address]?.id == session.id else {
            // Nobody agreed to this key, or anybody could know it.
            sessions[address]?.refused = true
            if let link = links.values.first(where: { $0.address == address }) { try? await adapter.disconnect(link) }
            return
        }
        keys[address] = bond
        sessions[address]?.fresh = false
        // A device that began may want a key for this connection only.
        if session.outgoing || kind == 0 || session.requirements >= 2 { await keep(bond, replacing: session.outgoing) }
        if !session.outgoing { endSession(address) }
    }
    private func keep(_ bond: ClassicBond, replacing: Bool) async {
        do {
            try await store.saveClassic(bond, replacing: replacing)
            emit(.paired(bond.address))
        } catch { BluetoothLogging.shared.log(.error, "A link key can't be stored: \(error)") }
    }

    private func encryptionChanged(handle: UInt16, status: UInt8, enabled: UInt8) async {
        let wait = Wait(handle: handle, step: .encryption)
        guard let link = links[handle] else { return }
        guard status == 0 else { finish(wait, .failure(BluetoothHostError.controllerStatus(status))); return }
        guard enabled != 0 else {
            states.removeValue(forKey: handle)
            emit(.security(link, LinkSecurity()))
            return
        }
        // A device in between can talk both sides into a short key, so a link with one isn't used.
        let answer = try? await controller.command(opcode: 0x1408, parameters: Data(littleEndian: handle))
        guard links[handle]?.identifier == link.identifier else { return }
        guard let answer, answer.count == 3, answer[2] >= Self.shortestKey else {
            finish(wait, .failure(BluetoothHostError.unauthorized))
            try? await adapter.disconnect(link)
            return
        }
        let key = keys[link.address]
        let state = LinkSecurity(encrypted: true, authenticated: key?.authenticated == true, secureConnections: enabled == 2 && key?.secureConnections == true, keySize: answer[2])
        states[handle] = state
        emit(.security(link, state))
        finish(wait, .success(()))
    }
}
