import Foundation
import Bluetooth

/// How this computer is seen by BR/EDR devices.
public struct ClassicControllerState: Equatable, Sendable {
    public let address: BluetoothAddress
    public let name: String
    public let deviceClass: UInt32
    /// Whether inquiries find it.
    public let discoverable: Bool
    /// Whether devices can connect to it.
    public let connectable: Bool
}

/// What is known of a BR/EDR device.
public struct ClassicDevice: Equatable, Sendable {
    public let address: BluetoothAddress
    public let name: String?
    public let deviceClass: UInt32?
    /// As an inquiry last told it.
    public let rssi: Int8?
    public let services: [BluetoothUUID]
    public let paired: Bool
    public let connected: Bool
}

public enum ClassicTransport: String, Sendable { case rfcomm, l2cap }

/// A channel that a client owns.
public struct ClassicChannelInfo: Equatable, Sendable {
    public let identifier: UUID
    public let address: BluetoothAddress
    public let transport: ClassicTransport
    /// The RFCOMM channel or the L2CAP service multiplexer.
    public let number: UInt16
    /// The largest packets, or for RFCOMM the largest pieces of the stream.
    public let incomingMTU: UInt16
    public let outgoingMTU: UInt16
}

public enum ClassicHostEvent: Sendable {
    case controllerChanged(ClassicControllerState?)
    case deviceFound(ClassicDevice)
    case deviceChanged(ClassicDevice)
    case deviceRemoved(BluetoothAddress)
    /// The inquiry ended other than by the client's request.
    case inquiryFinished((any Error)?)
    /// A device opened a channel that the client listens for.
    case channelOpened(ClassicChannelInfo)
}

/// Shares BR/EDR between clients. Each has inquiries, connections, services and channels of its own, which end with it.
public actor ClassicHost {
    private struct Client {
        var events: AsyncStream<ClassicHostEvent>.Continuation
        /// Whether it is told of changes, and if so whether of all devices or of those it uses.
        var observes = false, observesAll = false
        var records: Set<UInt32> = []
    }
    private struct Service: Hashable { let transport: ClassicTransport; let number: UInt16 }
    private enum Stream: Sendable {
        case rfcomm(RFCOMMChannel), l2cap(ClassicChannel)
        var identifier: UUID { switch self { case .rfcomm(let channel): channel.identifier; case .l2cap(let channel): channel.identifier } }
        var address: BluetoothAddress { switch self { case .rfcomm(let channel): channel.link.address; case .l2cap(let channel): channel.link.address } }
        func send(_ data: Data) async throws { switch self { case .rfcomm(let channel): try await channel.send(data); case .l2cap(let channel): try await channel.send(data) } }
        func receive() async throws -> Data { switch self { case .rfcomm(let channel): try await channel.receive(); case .l2cap(let channel): try await channel.receive() } }
        func close() async { switch self { case .rfcomm(let channel): await channel.close(); case .l2cap(let channel): await channel.close() } }
        func info() async -> ClassicChannelInfo {
            switch self {
            case .rfcomm(let channel):
                let size = UInt16(clamping: channel.frameSize)
                return .init(identifier: channel.identifier, address: address, transport: .rfcomm, number: UInt16(channel.number), incomingMTU: size, outgoingMTU: size)
            case .l2cap(let channel):
                return .init(identifier: channel.identifier, address: address, transport: .l2cap, number: channel.psm, incomingMTU: channel.localMTU, outgoingMTU: await channel.remoteMTU)
            }
        }
    }
    private struct Observation {
        var name: String?, deviceClass: UInt32?, rssi: Int8?
        var services: Set<BluetoothUUID> = []
    }

    /// A computer of no particular kind.
    static let deviceClass: UInt32 = 0x000100
    /// The most channels, and the most records, of one client.
    static let mostChannels = 32
    private static let mostObservations = 256

    private let adapter: ClassicAdapter
    private let security: ClassicSecurity
    private let l2cap: ClassicL2CAP
    private let discovery: ServiceDiscovery
    private let rfcomm: RFCOMM
    private let store: BondStore
    private let policy: BluetoothAdminPolicy
    private let idle: Duration

    private var receivers: [Task<Void, Never>] = []
    private var clients: [UUID: Client] = [:]
    private var links: [BluetoothAddress: ClassicLink] = [:]
    /// Links that this computer is ending, and who waits for that.
    private var ending: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    private var observations: [BluetoothAddress: Observation] = [:]
    private var inquiries: [UUID: (id: UUID, timer: Task<Void, Never>?)] = [:]
    private var inquiring = false
    private var discoverers: Set<UUID> = []
    private var visibility = (discoverable: false, connectable: false)
    private var agentOwner: UUID?
    /// The clients that want a device connected.
    private var leases: [BluetoothAddress: Set<UUID>] = [:]
    /// Requests under way that need a device's connection.
    private var uses: [BluetoothAddress: Int] = [:]
    private var services: [Service: UUID] = [:]
    private var channels: [UUID: (owner: UUID, stream: Stream)] = [:]
    /// Only one device can be paged at a time, so that requests take turns.
    private var paging = false
    private var turns: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []

    /// `idle` is how long a connection that this computer made stays when nobody uses it any more.
    init(adapter: ClassicAdapter, security: ClassicSecurity, l2cap: ClassicL2CAP, discovery: ServiceDiscovery, rfcomm: RFCOMM,
         store: BondStore, policy: BluetoothAdminPolicy, idle: Duration = .seconds(10)) {
        (self.adapter, self.security, self.l2cap, self.discovery, self.rfcomm) = (adapter, security, l2cap, discovery, rfcomm)
        (self.store, self.policy, self.idle) = (store, policy, idle)
    }

    /// Follow the adapter's events. This comes before the adapter opens.
    func open() async {
        guard receivers.isEmpty else { return }
        let changes = await adapter.events(), pairings = await security.events()
        receivers = [
            Task { [weak self] in for await event in changes { await self?.receive(event) } },
            Task { [weak self] in for await event in pairings { await self?.receive(event) } },
        ]
    }
    func close() async {
        receivers.forEach { $0.cancel() }
        receivers.removeAll()
        await reset()
    }
    private func reset() async {
        let lost = Set(links.keys)
        visibility = (false, false)
        inquiring = false
        for owner in Array(inquiries.keys) { finishInquiry(owner, BluetoothHostError.unavailable) }
        links.removeAll()
        for address in lost { await changed(address) }
        leases.removeAll()
        for waiters in ending.values { waiters.forEach { $0.resume() } }
        ending.removeAll()
        tellController(nil)
    }

    // MARK: Clients

    /// Each client has a stream of events and owns what it asks for.
    public func register(_ owner: UUID) -> AsyncStream<ClassicHostEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: ClassicHostEvent.self, bufferingPolicy: .bufferingOldest(256))
        clients.updateValue(Client(events: continuation), forKey: owner)?.events.finish()
        return stream
    }

    public func unregister(_ owner: UUID) async {
        guard let client = clients.removeValue(forKey: owner) else { return }
        client.events.finish()
        discoverers.remove(owner)
        if inquiries.removeValue(forKey: owner).map({ $0.timer?.cancel() }) != nil { await stopInquiryIfUnused() }
        if agentOwner == owner {
            agentOwner = nil
            await security.setAgent(nil)
        }
        for (service, holder) in services where holder == owner { await stopListening(service) }
        for record in client.records { try? await discovery.unpublish(record) }
        for (id, channel) in channels where channel.owner == owner {
            channels.removeValue(forKey: id)
            await channel.stream.close()
            releaseLater(channel.stream.address)
        }
        for address in Array(leases.keys) where leases[address]?.remove(owner) != nil { releaseLater(address) }
        try? await applyVisibility()
    }

    private func emit(_ event: ClassicHostEvent, to owner: UUID) {
        guard let client = clients[owner], case .dropped = client.events.yield(event) else { return }
        // It doesn't read what it is told.
        client.events.finish()
        Task { await self.unregister(owner) }
    }

    /// A client that went while something was done for it owns nothing.
    private func check(_ owner: UUID) throws {
        guard clients[owner] != nil else { throw BluetoothHostError.disconnected }
    }
    private func checkOpen() async throws {
        guard await adapter.info != nil else { throw BluetoothHostError.unavailable }
    }

    /// Tell a client of changes, to all devices or to those it uses.
    public func observe(owner: UUID, enabled: Bool, allDevices: Bool) {
        clients[owner]?.observes = enabled
        clients[owner]?.observesAll = allDevices
    }

    // MARK: The controller

    public func controller() async -> ClassicControllerState? {
        guard let info = await adapter.info else { return nil }
        return .init(address: info.address, name: await name(), deviceClass: Self.deviceClass, discoverable: visibility.discoverable, connectable: visibility.connectable)
    }
    private func name() async -> String { await store.localName() ?? ProcessInfo.processInfo.hostName }

    private func tellController(_ state: ClassicControllerState?) {
        for (owner, client) in clients where client.observes { emit(.controllerChanged(state), to: owner) }
    }

    /// The computer's name changed.
    func nameChanged() async throws {
        guard await adapter.info != nil else { return }
        try await adapter.setIdentity(name: name(), deviceClass: Self.deviceClass)
        tellController(await controller())
    }

    /// Let inquiries find this computer until the client ends, or no longer let them, whichever client asked for it.
    public func setDiscoverable(owner: UUID, _ enabled: Bool) async throws {
        try await checkOpen()
        try check(owner)
        let before = discoverers
        if enabled { discoverers.insert(owner) } else { discoverers.removeAll() }
        do { try await applyVisibility() } catch {
            discoverers = before
            throw error
        }
    }

    /// Devices can connect while there is something here for them.
    private func applyVisibility() async throws {
        let discoverable = !discoverers.isEmpty
        let wanted = (discoverable: discoverable, connectable: discoverable || !services.isEmpty || clients.values.contains { !$0.records.isEmpty })
        guard wanted != visibility, await adapter.info != nil else { return }
        let before = visibility
        visibility = wanted
        do { try await adapter.setVisibility(discoverable: wanted.discoverable, connectable: wanted.connectable) } catch {
            if visibility == wanted { visibility = before }
            throw error
        }
        tellController(await controller())
    }

    // MARK: Devices

    /// The paired and the connected devices, or those of them that the client uses.
    public func devices(owner: UUID, all: Bool) async -> [ClassicDevice] {
        var known = Set(links.keys)
        for bond in await store.classicBonds() { known.insert(bond.address) }
        var devices: [ClassicDevice] = []
        for address in known.sorted(by: { $0.rawValue < $1.rawValue }) where all || isUsed(address, by: owner) { devices.append(await device(address)) }
        return devices
    }
    private func isUsed(_ address: BluetoothAddress, by owner: UUID) -> Bool {
        leases[address]?.contains(owner) == true || channels.values.contains { $0.owner == owner && $0.stream.address == address }
    }

    private func device(_ address: BluetoothAddress) async -> ClassicDevice {
        let bond = await store.classicBond(for: address), seen = observations[address]
        return .init(address: address, name: seen?.name ?? bond?.name, deviceClass: seen?.deviceClass ?? links[address]?.deviceClass ?? bond?.deviceClass, rssi: seen?.rssi,
                     services: (seen?.services ?? []).sorted { $0.rawValue < $1.rawValue }, paired: bond != nil, connected: links[address] != nil)
    }
    private func changed(_ address: BluetoothAddress) async {
        // Its users are those of now, also if they lose it meanwhile.
        let told = clients.filter { $0.value.observes && ($0.value.observesAll || isUsed(address, by: $0.key)) }.keys
        guard !told.isEmpty else { return }
        let device = await device(address)
        for owner in told { emit(.deviceChanged(device), to: owner) }
    }
    private func observe(_ address: BluetoothAddress, _ change: (inout Observation) -> Void) {
        if observations[address] == nil, observations.count >= Self.mostObservations { observations = observations.filter { links[$0.key] != nil } }
        change(&observations[address, default: Observation()])
    }

    /// Ask a device for its name.
    public func refresh(owner: UUID, _ address: BluetoothAddress) async throws -> ClassicDevice {
        try await checkOpen()
        try await learnName(address)
        return await device(address)
    }
    private func learnName(_ address: BluetoothAddress) async throws {
        begin(address)
        defer { end(address) }
        let name = try await turn { try await self.adapter.remoteName(address) }
        let old = observations[address]?.name
        observe(address) { $0.name = name }
        try? await store.setClassicName(name, for: address)
        if old != name { await changed(address) }
    }

    /// Look for devices, for a time or until the client stops it.
    public func startInquiry(owner: UUID, duration: Duration? = nil) async throws {
        try await checkOpen()
        try check(owner)
        if let duration, duration <= .zero { throw BluetoothHostError.invalidParameter }
        let id = UUID()
        inquiries[owner]?.timer?.cancel()
        inquiries[owner] = (id, duration.map { duration in
            Task { [weak self] in
                do { try await Task.sleep(for: duration) } catch { return }
                await self?.inquiryTimedOut(owner, id)
            }
        })
        guard !inquiring else { return }
        inquiring = true
        do { try await adapter.startInquiry() } catch {
            inquiring = false
            if inquiries[owner]?.id == id { inquiries.removeValue(forKey: owner)?.timer?.cancel() }
            throw error
        }
    }
    public func stopInquiry(owner: UUID) async {
        inquiries.removeValue(forKey: owner)?.timer?.cancel()
        await stopInquiryIfUnused()
    }
    private func stopInquiryIfUnused() async {
        guard inquiries.isEmpty, inquiring else { return }
        inquiring = false
        await adapter.stopInquiry()
    }
    private func inquiryTimedOut(_ owner: UUID, _ id: UUID) async {
        guard inquiries[owner]?.id == id else { return }
        // This is the timer's own task, which must not be cancelled before the inquiry is stopped.
        inquiries.removeValue(forKey: owner)
        emit(.inquiryFinished(nil), to: owner)
        await stopInquiryIfUnused()
    }
    private func finishInquiry(_ owner: UUID, _ error: (any Error)?) {
        guard let inquiry = inquiries.removeValue(forKey: owner) else { return }
        inquiry.timer?.cancel()
        emit(.inquiryFinished(error), to: owner)
    }

    // MARK: Connections

    /// Connect to a device, and keep it connected until the client disconnects or ends.
    public func connect(owner: UUID, _ address: BluetoothAddress) async throws {
        try await checkOpen()
        begin(address)
        defer { end(address) }
        let link = try await link(to: address)
        try check(owner)
        guard links[address]?.identifier == link.identifier else { throw BluetoothHostError.disconnected }
        guard leases[address, default: []].insert(owner).inserted, let client = clients[owner], client.observes, !client.observesAll else { return }
        // The connection's event came before the client had to do with it.
        emit(.deviceChanged(await device(address)), to: owner)
    }

    /// End the client's use of a device, with its channels. The connection ends unless another client uses it.
    public func disconnect(owner: UUID, _ address: BluetoothAddress) async throws {
        guard isUsed(address, by: owner) else { throw BluetoothHostError.disconnected }
        leases[address]?.remove(owner)
        for (id, channel) in channels where channel.owner == owner && channel.stream.address == address {
            channels.removeValue(forKey: id)
            await channel.stream.close()
        }
        guard !isNeeded(address), let link = links[address] else { return }
        // Until it has ended it is the client's, who is told.
        leases[address, default: []].insert(owner)
        try await end(link)
    }
    private func end(_ link: ClassicLink) async throws {
        if ending[link.identifier] == nil {
            ending[link.identifier] = []
            do { try await adapter.disconnect(link) } catch {
                ended(link)
                throw error
            }
        }
        await waitForEnd(of: link)
    }
    private func waitForEnd(of link: ClassicLink) async {
        guard ending[link.identifier] != nil else { return }
        await withCheckedContinuation { ending[link.identifier]?.append($0) }
    }
    private func ended(_ link: ClassicLink) { ending.removeValue(forKey: link.identifier)?.forEach { $0.resume() } }

    private func link(to address: BluetoothAddress) async throws -> ClassicLink {
        while let link = links[address] {
            guard ending[link.identifier] != nil else { return link }
            await waitForEnd(of: link)
        }
        let link = try await turn { try await self.adapter.connect(address) }
        // The adapter's event may still be on its way.
        if links[address] == nil, await adapter.connectedLinks().contains(link) { links[address] = link }
        return link
    }

    /// Do something that pages a device, after those who asked before.
    private func turn<Value: Sendable>(_ work: @Sendable () async throws -> Value) async throws -> Value {
        if paging {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()) } else { turns.append((id, continuation)) }
                }
            } onCancel: { Task { await self.leaveTurns(id) } }
        } else { paging = true }
        defer { if turns.isEmpty { paging = false } else { turns.removeFirst().continuation.resume() } }
        return try await work()
    }
    private func leaveTurns(_ id: UUID) {
        guard let index = turns.firstIndex(where: { $0.id == id }) else { return }
        turns.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func begin(_ address: BluetoothAddress) { uses[address, default: 0] += 1 }
    private func end(_ address: BluetoothAddress) {
        let left = uses[address, default: 1] - 1
        uses[address] = left > 0 ? left : nil
        releaseLater(address)
    }
    private func isNeeded(_ address: BluetoothAddress) -> Bool {
        uses[address] != nil || leases[address]?.isEmpty == false || channels.values.contains { $0.stream.address == address }
    }
    /// End a connection that this computer made for a request, once nobody has used it for a while. A device ends its own.
    private func releaseLater(_ address: BluetoothAddress) {
        guard let link = links[address], !link.incoming, !isNeeded(address) else { return }
        Task { [weak self, idle] in
            try? await Task.sleep(for: idle)
            await self?.release(link)
        }
    }
    private func release(_ link: ClassicLink) async {
        guard links[link.address]?.identifier == link.identifier, !isNeeded(link.address) else { return }
        try? await end(link)
    }

    // MARK: Pairing

    /// Say who answers for pairings that devices begin. There is one client that does.
    public func setAgent(owner: UUID, _ options: ClassicPairingOptions?) async throws {
        try check(owner)
        guard agentOwner == nil || agentOwner == owner else { throw BluetoothHostError.busy }
        agentOwner = options == nil ? nil : owner
        await security.setAgent(options)
    }

    public func pair(owner: UUID, _ address: BluetoothAddress, options: ClassicPairingOptions) async throws {
        try await checkOpen()
        begin(address)
        defer { end(address) }
        _ = try await link(to: address)
        try await security.pair(address, options: options)
    }
    public func cancelPairing(_ address: BluetoothAddress) async { await security.cancelPairing(address) }
    public func unpair(_ address: BluetoothAddress) async throws { try await security.unpair(address) }

    // MARK: Service records

    /// Ask a device for its records of a service, or for all that are public.
    public func records(owner: UUID, of service: BluetoothUUID?, on address: BluetoothAddress) async throws -> [ServiceRecord] {
        try await checkOpen()
        begin(address)
        defer { end(address) }
        _ = try await link(to: address)
        let records = try await discovery.records(of: service.map(Self.identifier), on: address)
        let offered = Set(records.flatMap(\.serviceClasses))
        if observations[address].map({ offered.isSubset(of: $0.services) }) != true {
            observe(address) { $0.services.formUnion(offered) }
            await changed(address)
        }
        return records
    }
    private static func identifier(_ service: BluetoothUUID) throws -> UUID {
        guard let value = UUID(uuidString: service.bit128.rawValue) else { throw BluetoothHostError.invalidParameter }
        return value
    }

    /// Offer a service to devices until the client withdraws it or ends.
    public func publish(owner: UUID, _ record: ServiceRecord) async throws -> UInt32 {
        try await checkOpen()
        try check(owner)
        guard clients[owner]!.records.count < Self.mostChannels else { throw BluetoothHostError.insufficientResources }
        let handle = try await discovery.publish(record)
        guard clients[owner] != nil else {
            try? await discovery.unpublish(handle)
            throw BluetoothHostError.disconnected
        }
        clients[owner]?.records.insert(handle)
        do { try await applyVisibility() } catch {
            try? await unpublish(owner: owner, handle)
            throw error
        }
        return handle
    }
    public func unpublish(owner: UUID, _ handle: UInt32) async throws {
        guard clients[owner]?.records.remove(handle) != nil else { throw BluetoothHostError.invalidHandle }
        try await discovery.unpublish(handle)
        try await applyVisibility()
    }

    // MARK: Channels

    /// Open a channel by its number, or an RFCOMM channel by the service that it belongs to.
    public func openChannel(owner: UUID, _ address: BluetoothAddress, _ transport: ClassicTransport, number: UInt16, service: BluetoothUUID? = nil, encrypted: Bool) async throws -> ClassicChannelInfo {
        try await checkOpen()
        try checkRoom(owner)
        // Service discovery and RFCOMM have these to themselves.
        guard number != 0 || (transport == .rfcomm && service != nil), transport == .rfcomm || (number != ServiceDiscovery.psm && number != RFCOMM.psm) else { throw BluetoothHostError.invalidParameter }
        begin(address)
        defer { end(address) }
        _ = try await link(to: address)
        let number = try await permitted(owner, address, transport, number, service)
        let stream: Stream
        switch transport {
        case .rfcomm:
            guard let channel = UInt8(exactly: number) else { throw BluetoothHostError.invalidParameter }
            stream = .rfcomm(try await rfcomm.connect(address, number: channel, encrypted: encrypted))
        case .l2cap: stream = .l2cap(try await l2cap.connect(address, psm: number, encrypted: encrypted))
        }
        return try await add(stream, owner)
    }

    /// The number to open. If the administrator allows only some services, a device's record has to name an allowed one for it.
    private func permitted(_ owner: UUID, _ address: BluetoothAddress, _ transport: ClassicTransport, _ number: UInt16, _ service: BluetoothUUID?) async throws -> UInt16 {
        let restricted = await !policy.allowedServices().isEmpty
        if number != 0, !restricted { return number }
        var refused = false
        for record in try await records(owner: owner, of: number == 0 ? service : nil, on: address) {
            guard let offered = transport == .rfcomm ? record.rfcommChannel.map(UInt16.init) : record.psm, number == 0 || number == offered else { continue }
            if !restricted { return offered }
            for name in record.serviceClasses where await policy.isAllowed(name) { return offered }
            refused = true
        }
        throw refused || number != 0 ? BluetoothHostError.unauthorized : BluetoothHostError.unsupported
    }

    private func checkRoom(_ owner: UUID) throws {
        try check(owner)
        guard channels.values.count(where: { $0.owner == owner }) < Self.mostChannels else { throw BluetoothHostError.insufficientResources }
    }
    private func add(_ stream: Stream, _ owner: UUID) async throws -> ClassicChannelInfo {
        do { try checkRoom(owner) } catch {
            await stream.close()
            throw error
        }
        channels[stream.identifier] = (owner, stream)
        return await stream.info()
    }

    /// Accept channels that devices open, with the number given, or with a free one if it is 0.
    public func listen(owner: UUID, _ transport: ClassicTransport, number: UInt16, encrypted: Bool) async throws -> UInt16 {
        try await checkOpen()
        try check(owner)
        let chosen: UInt16
        switch transport {
        case .rfcomm:
            guard let channel = UInt8(exactly: number) else { throw BluetoothHostError.invalidParameter }
            chosen = UInt16(try await rfcomm.listen(number: channel == 0 ? nil : channel, encrypted: encrypted) { [weak self] channel in
                await self?.accepted(.rfcomm(channel), Service(transport: .rfcomm, number: UInt16(channel.number)))
            })
        case .l2cap: chosen = try await listenL2CAP(number, encrypted)
        }
        let service = Service(transport: transport, number: chosen)
        services[service] = owner
        do {
            try check(owner)
            try await applyVisibility()
        } catch {
            await stopListening(service)
            throw error
        }
        return chosen
    }
    private func listenL2CAP(_ number: UInt16, _ encrypted: Bool) async throws -> UInt16 {
        // The numbers from 0x1001 aren't assigned to anything.
        for psm in number == 0 ? Array(stride(from: UInt16(0x1001), through: 0x10ff, by: 2)) : [number] {
            do {
                try await l2cap.listen(psm: psm, encrypted: encrypted) { [weak self] channel in await self?.accepted(.l2cap(channel), Service(transport: .l2cap, number: psm)) }
                return psm
            } catch BluetoothHostError.busy where number == 0 { continue }
        }
        throw BluetoothHostError.insufficientResources
    }
    private func accepted(_ stream: Stream, _ service: Service) async {
        guard let owner = services[service] else { await stream.close(); return }
        guard let info = try? await add(stream, owner) else { return }
        emit(.channelOpened(info), to: owner)
    }

    /// Channels that are open stay.
    public func stopListening(owner: UUID, _ transport: ClassicTransport, number: UInt16) async throws {
        let service = Service(transport: transport, number: number)
        guard services[service] == owner else { throw BluetoothHostError.unauthorized }
        await stopListening(service)
        try await applyVisibility()
    }
    private func stopListening(_ service: Service) async {
        services.removeValue(forKey: service)
        switch service.transport {
        case .rfcomm: await rfcomm.stopListening(number: UInt8(service.number))
        case .l2cap: await l2cap.stopListening(psm: service.number)
        }
    }

    private func stream(_ owner: UUID, _ identifier: UUID) throws -> Stream {
        guard let channel = channels[identifier], channel.owner == owner else { throw BluetoothHostError.unauthorized }
        return channel.stream
    }
    /// Send a packet, or bytes of a stream. The next one has to wait for this to end, or they may change places.
    public func send(owner: UUID, channel: UUID, _ data: Data) async throws { try await stream(owner, channel).send(data) }
    public func receive(owner: UUID, channel: UUID) async throws -> Data { try await stream(owner, channel).receive() }
    public func closeChannel(owner: UUID, _ identifier: UUID) async throws {
        let stream = try stream(owner, identifier)
        channels.removeValue(forKey: identifier)
        await stream.close()
        releaseLater(stream.address)
    }

    // MARK: Events

    private func receive(_ event: ClassicAdapterEvent) async {
        switch event {
        case .ready:
            do {
                try await adapter.setIdentity(name: name(), deviceClass: Self.deviceClass)
                try await applyVisibility()
            } catch { BluetoothLogging.shared.log(.warning, "The Bluetooth Classic name can't be set: \(error)") }
            tellController(await controller())
        case .unavailable: await reset()
        case .found(let result):
            observe(result.address) {
                if let name = result.localName { $0.name = name }
                $0.deviceClass = result.deviceClass
                $0.rssi = result.rssi
                $0.services.formUnion(result.serviceUUIDs)
            }
            let device = await device(result.address)
            for owner in inquiries.keys { emit(.deviceFound(device), to: owner) }
        case .inquiryFinished(let error):
            inquiring = false
            for owner in Array(inquiries.keys) { finishInquiry(owner, error) }
        case .connected(let link):
            // It may have ended again before this is read.
            guard await adapter.connectedLinks().contains(link) else { return }
            links[link.address] = link
            await changed(link.address)
        case .disconnected(let link, _):
            defer { ended(link) }
            guard links[link.address] == nil || links[link.address]?.identifier == link.identifier else { return }
            links.removeValue(forKey: link.address)
            await changed(link.address)
            if links[link.address] == nil { leases.removeValue(forKey: link.address) }
        case .l2cap, .hci: break
        }
    }

    private func receive(_ event: ClassicSecurityEvent) async {
        switch event {
        case .paired(let address):
            if let name = observations[address]?.name { try? await store.setClassicName(name, for: address) }
            else { Task { try? await self.learnName(address) } }
            await changed(address)
        case .unpaired(let address):
            for (owner, client) in clients where client.observes && client.observesAll { emit(.deviceRemoved(address), to: owner) }
        case .security: break
        }
    }
}

extension ServiceRecord {
    /// The services that the record says it is of (attribute 1), most specific first.
    var serviceClasses: [BluetoothUUID] {
        guard case .sequence(let names)? = attributes[1] else { return [] }
        return names.compactMap { name in
            guard let service = name.service, case .uuid(let bytes) = SDPElement.service(service) else { return nil }
            return switch bytes.count {
            case 2: .bit16(bytes.reduce(0) { $0 << 8 | UInt16($1) })
            case 4: .bit32(bytes.reduce(0) { $0 << 8 | UInt32($1) })
            default: BluetoothUUID(rawValue: service.uuidString)
            }
        }
    }
}
