import Foundation
import Bluetooth
import BluetoothGATT

/// A consumer of an authenticated system HID profile.
public protocol HIDDevice: Sendable {
    func input(report: Data) async throws
    func close() async
}

/// Metadata and report callbacks for a virtual HID device.
public struct HIDDeviceDefinition: Sendable {
    public let peer: BluetoothPeer
    public let reportMap: Data
    public let name: String
    public let vendor: UInt16
    public let product: UInt16
    public let version: UInt16
}

public typealias HIDDeviceFactory = @Sendable (HIDDeviceDefinition, @escaping @Sendable (UInt8, UInt8, Data) async throws -> Void) async throws -> any HIDDevice

/// Persistent bond or in-progress pairing state of an LE peer.
public enum BluetoothBondState: String, Sendable {
    case notBonded, bonding, bonded
}

/// Application-visible host status and events.
public enum BluetoothHostEvent: Sendable {
    case adapter(LEControllerInfo?)
    case advertisement(Advertisement)
    case advertisementFound(UUID, Advertisement)
    case advertisementLost(UUID, Advertisement)
    case discoveryChanged(Bool)
    case discoveryFinished
    case connected(LELink)
    case disconnected(UUID, UInt8)
    case linkUpdated(UUID, LELinkUpdate)
    case mtuChanged(UUID, UInt16)
    case security(UUID, LinkSecurity)
    case bondStateChanged(BluetoothPeer, BluetoothBondState)
    case deviceKeyMissing(BluetoothPeer)
    case value(UUID, GATTValueUpdate)
    case databaseChanged(UUID)
    case incomingChannel(UUID, UUID, UInt16)
    case advertisingStopped(handle: UInt8, status: UInt8, completedEvents: UInt8)
    case suspended(Bool)
    case battery(BluetoothBatteryInfo)
    case batteryInfoChanged(BluetoothPeer, [BluetoothBatteryInfo])
    case refreshBatteryInfo
    case localNameChanged(String)
    case remoteDeviceChanged(BluetoothRemoteDeviceInfo)
    case remoteDeviceCleared(BluetoothPeer)
    case connectionObserved(LELink)
    case disconnectionObserved(LELink, UInt8)
    case connectionFailed(BluetoothPeer, any Error)
    case allowedServicesChanged([BluetoothUUID])
    case devicePolicyEffectChanged(BluetoothPeer, BluetoothDevicePolicyEffect)
}

/// Battery level reported by a peer or an authorized system provider.
public struct BluetoothBatteryInfo: Codable, Equatable, Sendable {
    public let peer: BluetoothPeer
    public let source: String
    public let percentage: UInt8
    public init(peer: BluetoothPeer, source: String, percentage: UInt8) {
        self.peer = peer; self.source = source; self.percentage = percentage
    }
}

/// Device Information Service PnP identifier.
public struct BluetoothPnPIdentifier: Equatable, Sendable {
    public let vendorSource: UInt8
    public let vendor: UInt16
    public let product: UInt16
    public let version: UInt16
}

/// Observed properties of a remote LE device, independent of individual client leases.
public struct BluetoothRemoteDeviceInfo: Equatable, Sendable {
    public let peer: BluetoothPeer
    public let name: String?
    public let alias: String?
    public let appearance: UInt16?
    public let identifier: BluetoothPnPIdentifier?
    public let rssi: Int8?
    public let services: [BluetoothUUID]
    public let bonded: Bool
    public let connected: Bool
    /// A connection procedure to this peer is pending and no link exists yet.
    public let connecting: Bool
    public let systemHID: Bool
    public let wakeAllowed: Bool
}

/// Owns physical links, client leases, GATT databases and security sessions for an adapter.
public actor BluetoothHost {
    private struct DeviceObservation {
        var name: String?
        var appearance: UInt16?
        var identifier: BluetoothPnPIdentifier?
        var rssi: Int8?
    }
    private struct Scan {
        let generation = UUID()
        let deadline: ContinuousClock.Instant?
        let filter: LEScanFilter
        let duplicates: Bool
        let active: Bool
        var seen: [AdvertisementCache.Key: Data] = [:]
    }
    private struct EnhancedContext {
        let bearer: ATTBearer
        let client: HostGATTClient
        let channel: LECreditChannel
        let receive: Task<Void, Never>
        let updates: Task<Void, Never>
    }
    private struct LinkContext {
        var link: LELink
        let bearer: ATTBearer
        let client: HostGATTClient
        let security: SecurityManager
        let sharedState: ATTClientState
        let remoteSubscriptions: RemoteSubscriptions
        var enhanced: [UUID: EnhancedContext] = [:]
        var nextBearer = 0
        let channels: LECreditChannelManager
        var owners: Set<UUID>
        var updates: Task<Void, Never>?
        var hid: HOGPProfile?
    }

    public let adapter: LEAdapter
    /// BR/EDR on the same controller; it has no `info` if the controller is LE only.
    public let classic: ClassicAdapter
    /// Pairing and encryption of BR/EDR links.
    public let classicSecurity: ClassicSecurity
    public let classicL2CAP: ClassicL2CAP
    /// Service records of this host and of BR/EDR devices.
    public let serviceDiscovery: ServiceDiscovery
    /// Serial channels to BR/EDR devices.
    public let rfcomm: RFCOMM
    /// BR/EDR as clients share it.
    public let classicHost: ClassicHost
    public let database: LocalGATTDatabase
    public let store: BondStore
    public let policy: BluetoothAdminPolicy
    private let hidFactory: HIDDeviceFactory?
    private let systemOwner = UUID()
    private var info: LEControllerInfo?
    private var connections: [UUID: LinkContext] = [:]
    private var reconnecting: [UUID: Task<LinkSecurity, any Error>] = [:]
    private var handles: [UInt16: UUID] = [:]
    private var scans: [UUID: Scan] = [:]
    private var scanTimers: [UUID: Task<Void, Never>] = [:]
    private var reportedDiscovery = false
    private var monitors: [UUID: (owner: UUID, active: Bool, monitor: AdvertisementMonitor)] = [:]
    private var monitorTimer: Task<Void, Never>?
    private var advertisingCache = AdvertisementCache()
    private var backgroundConnections: [UUID: Set<BluetoothPeer>] = [:]
    private var backgroundConnecting: Set<BluetoothPeer> = []
    private var backgroundRetry: [BluetoothPeer: ContinuousClock.Instant] = [:]
    private var eventsByOwner: [UUID: AsyncStream<BluetoothHostEvent>.Continuation] = [:]
    private var receiver: Task<Void, Never>?
    private var hidScan = false
    private var connectingHID: Set<BluetoothPeer> = []
    private var suppressedHID: Set<BluetoothPeer> = []
    private var attachingHID: Set<UUID> = []
    private var hidRetry: [BluetoothPeer: (attempt: Int, deadline: ContinuousClock.Instant)] = [:]
    private var advertiseOwner: UUID?
    private var legacyAdvertising: (data: Data, response: Data, connectable: Bool)?
    private var enabledAdvertisingSets: [UInt8: (duration: UInt16, events: UInt8)] = [:]
    private var enabledPeriodicSets: Set<UInt8> = []
    private var suspended = false
    private var tabletMode = false
    private var advertisingConnectionOwners: [UInt16: UUID] = [:]
    private var publishedServices: [UInt16: UUID] = [:]
    private var publicationOperations: [UUID: Int] = [:]
    private var clearingServices: Set<UUID> = []
    private var unregisteringOwners: Set<UUID> = []
    private var publicationWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var batteries: [BluetoothPeer: [String: BluetoothBatteryInfo]] = [:]
    private let serviceChangedOwner = UUID()
    private var batteryHandles: [UUID: [UInt16: String]] = [:]
    private var batteryProviders: [UUID: [BluetoothBatteryInfo]] = [:]
    private var batteryProviderCallbacks: Set<UUID> = []
    private var batteryCallbacks: [UUID: Bool] = [:]
    private var adminCallbacks: Set<UUID> = []
    private var remoteServices: [BluetoothPeer: Set<BluetoothUUID>] = [:]
    private var policyEffects: [BluetoothPeer: BluetoothDevicePolicyEffect] = [:]
    private var observedDevices: [BluetoothPeer: DeviceObservation] = [:]
    private var deviceCallbacks: Set<UUID> = []
    private var connectionCallbacks: Set<UUID> = []
    private var lastSeen: [BluetoothPeer: ContinuousClock.Instant] = [:]
    private var freshnessTimer: Task<Void, Never>?
    private var lastDeviceEvents: [BluetoothPeer: BluetoothRemoteDeviceInfo] = [:]
    private var advertisingOwners: [UInt8: UUID] = [:]
    private var activePairingOwner: UUID?
    private var pairingOptions: PairingOptions?
    private var channelListeners: [UInt16: (owner: UUID, secure: Bool)] = [:]
    /// Listener PSMs whose owners accept or reject each incoming channel explicitly.
    private var manualChannelPSMs: Set<UInt16> = []
    private var pendingChannelDecisions: [UUID: (owner: UUID, continuation: CheckedContinuation<Bool, Never>)] = [:]
    private var channels: [UUID: (owner: UUID, connection: UUID, channel: LECreditChannel)] = [:]

    public init(adapter: LEAdapter, store: BondStore, policy: BluetoothAdminPolicy = BluetoothAdminPolicy(), hidFactory: HIDDeviceFactory? = nil) {
        self.adapter = adapter
        self.classic = ClassicAdapter(controller: adapter.controller)
        self.classicSecurity = ClassicSecurity(adapter: classic, store: store)
        self.classicL2CAP = ClassicL2CAP(adapter: classic, security: classicSecurity)
        self.serviceDiscovery = ServiceDiscovery(l2cap: classicL2CAP)
        self.rfcomm = RFCOMM(l2cap: classicL2CAP)
        self.classicHost = ClassicHost(adapter: classic, security: classicSecurity, l2cap: classicL2CAP, discovery: serviceDiscovery, rfcomm: rfcomm,
                                       store: store, policy: policy)
        self.store = store
        self.policy = policy
        self.hidFactory = hidFactory
        self.database = LocalGATTDatabase()
    }

    public func open() async throws -> LEControllerInfo {
        try await prepareReceiver()
        do {
            let value = try await adapter.open()
            try await finishOpening(value)
            return value
        } catch {
            await close()
            throw error
        }
    }

    /// Attach the host to a controller already probed by the adapter registry.
    public func adoptOpenedController() async throws {
        guard let value = await adapter.info else { throw BluetoothHostError.unavailable }
        try await prepareReceiver()
        do { try await finishOpening(value) }
        catch { await close(); throw error }
    }

    private func prepareReceiver() async throws {
        try await database.installSystemServices(name: store.localName() ?? ProcessInfo.processInfo.hostName)
        receiver?.cancel()
        freshnessTimer?.cancel()
        freshnessTimer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) }
                catch { return }
                guard let self else { return }
                await self.expireRemoteDevices(now: .now)
            }
        }
        let stream = await adapter.events()
        receiver = Task { [weak self] in
            for await event in stream { await self?.receive(event) }
            if !Task.isCancelled { await self?.close() }
        }
    }

    private func finishOpening(_ value: LEControllerInfo) async throws {
        info = value
        do {
            await classicSecurity.open()
            await classicL2CAP.open()
            try await serviceDiscovery.open()
            try await rfcomm.open()
            await classicHost.open()
            _ = try await classic.open()
        }
        catch BluetoothHostError.unsupported { /* An LE controller. */ }
        catch { BluetoothLogging.shared.log(.warning, "Bluetooth Classic is unavailable: \(error)") }
        try await refreshHIDScan()
    }

    public func close() async {
        await classic.close()
        await classicHost.close()
        await rfcomm.close()
        await serviceDiscovery.close()
        await classicL2CAP.close()
        await classicSecurity.close()
        await adapter.close()
        receiver?.cancel()
        receiver = nil
        freshnessTimer?.cancel()
        freshnessTimer = nil
        await clear()
    }

    public func powerOff() async {
        await classic.close()
        await classicHost.close()
        await rfcomm.close()
        await serviceDiscovery.close()
        await classicL2CAP.close()
        await classicSecurity.close()
        await adapter.powerOff()
        receiver?.cancel()
        receiver = nil
        freshnessTimer?.cancel()
        freshnessTimer = nil
        await clear()
    }

    public func status() -> LEControllerInfo? { info }

    /// Each client receives a distinct event stream and owns its registrations.
    public func register(_ owner: UUID) -> AsyncStream<BluetoothHostEvent> {
        eventsByOwner.removeValue(forKey: owner)?.finish()
        let (stream, continuation) = AsyncStream.makeStream(of: BluetoothHostEvent.self, bufferingPolicy: .bufferingOldest(256))
        eventsByOwner[owner] = continuation
        continuation.yield(.adapter(info))
        continuation.yield(.suspended(suspended))
        continuation.onTermination = { [weak self] _ in Task { await self?.unregister(owner) } }
        return stream
    }

    public func unregister(_ owner: UUID) async {
        guard unregisteringOwners.insert(owner).inserted else { return }
        defer { unregisteringOwners.remove(owner) }
        eventsByOwner.removeValue(forKey: owner)?.finish()
        await classicHost.unregister(owner)
        scans.removeValue(forKey: owner)
        scanTimers.removeValue(forKey: owner)?.cancel()
        monitors = monitors.filter { $0.value.owner != owner }
        stopMonitorTimerIfIdle()
        backgroundConnections.removeValue(forKey: owner)
        batteryCallbacks.removeValue(forKey: owner)
        adminCallbacks.remove(owner)
        deviceCallbacks.remove(owner)
        connectionCallbacks.remove(owner)
        unregisterBatteryProvider(owner: owner)
        if publicationOperations[owner] != nil {
            await withCheckedContinuation { publicationWaiters[owner] = $0 }
        }
        publishedServices = publishedServices.filter { $0.value != owner }
        if advertiseOwner == owner { try? await stopAdvertising(owner: owner) }
        for handle in advertisingOwners.keys.filter({ advertisingOwners[$0] == owner }) { try? await removeAdvertisingSet(owner: owner, handle: handle) }
        await database.remove(owner: owner)
        databaseChanged()
        for (id, decision) in pendingChannelDecisions where decision.owner == owner { resolveChannelDecision(id, accepted: false) }
        channelListeners = channelListeners.filter { $0.value.owner != owner }
        manualChannelPSMs = manualChannelPSMs.filter { channelListeners[$0] != nil }
        for id in channels.keys.filter({ channels[$0]?.owner == owner }) { try? await closeChannel(owner: owner, identifier: id) }
        for id in Array(connections.keys) where connections[id]?.owners.contains(owner) == true {
            try? await disconnect(owner: owner, connection: id)
        }
        if activePairingOwner == owner { try? await configurePairing(owner: owner, options: nil) }
        try? await applyScan()
    }

    private func emit(_ event: BluetoothHostEvent, to owner: UUID) {
        if let continuation = eventsByOwner[owner], case .dropped = continuation.yield(event) {
            continuation.finish()
            eventsByOwner.removeValue(forKey: owner)
            Task { await self.unregister(owner) }
        }
    }

    private func broadcast(_ event: BluetoothHostEvent) {
        for owner in Array(eventsByOwner.keys) { emit(event, to: owner) }
    }

    public func startScan(owner: UUID, services: [BluetoothUUID] = [], duplicates: Bool = false) async throws {
        try await startScan(owner: owner, filter: LEScanFilter(services: services), duplicates: duplicates, active: true)
    }

    public func startScan(owner: UUID, filter: LEScanFilter, duplicates: Bool, active: Bool, durationMilliseconds: UInt32? = nil) async throws {
        guard info != nil else { throw BluetoothHostError.unavailable }
        if durationMilliseconds == 0 { throw BluetoothHostError.invalidParameter }
        let deadline = durationMilliseconds.map { ContinuousClock.now.advanced(by: .milliseconds($0)) }
        let scan = Scan(deadline: deadline, filter: filter, duplicates: duplicates, active: active)
        scanTimers.removeValue(forKey: owner)?.cancel()
        scans[owner] = scan
        do { try await applyScan() }
        catch {
            if scans[owner]?.generation == scan.generation { scans.removeValue(forKey: owner) }
            throw error
        }
        guard let deadline, scans[owner]?.generation == scan.generation else { return }
        scanTimers[owner] = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: deadline) }
            catch { return }
            await self?.finishDiscovery(owner: owner, generation: scan.generation)
        }
    }

    public func stopScan(owner: UUID) async throws {
        scans.removeValue(forKey: owner)
        scanTimers.removeValue(forKey: owner)?.cancel()
        try await applyScan()
    }

    private func finishDiscovery(owner: UUID, generation: UUID) async {
        guard scans[owner]?.generation == generation else { return }
        scans.removeValue(forKey: owner)
        scanTimers.removeValue(forKey: owner)
        try? await applyScan()
        if scans[owner] == nil { emit(.discoveryFinished, to: owner) }
    }

    public func discoveryStatus(owner: UUID) -> (discovering: Bool, ownerActive: Bool, remainingMilliseconds: UInt64?) {
        let remaining = scans[owner]?.deadline.map { deadline -> UInt64 in
            let interval = max(.zero, ContinuousClock.now.duration(to: deadline)).components
            return UInt64(interval.seconds) * 1000 + UInt64(interval.attoseconds / 1_000_000_000_000_000)
        }
        return (info != nil && !suspended && !scans.isEmpty, scans[owner] != nil, remaining)
    }

    private func reportDiscoveryState() {
        let discovering = info != nil && !suspended && !scans.isEmpty
        guard discovering != reportedDiscovery else { return }
        reportedDiscovery = discovering
        for owner in deviceCallbacks { emit(.discoveryChanged(discovering), to: owner) }
    }

    public func startAdvertisementMonitor(owner: UUID, filter: LEScanFilter, patterns: [LEAdvertisementPattern],
                                          active: Bool, highThreshold: Int8, lowThreshold: Int8,
                                          timeout: UInt8, samplingPeriod: UInt8) async throws -> UUID {
        guard info != nil else { throw BluetoothHostError.unavailable }
        guard monitors.count < 64 else { throw BluetoothHostError.insufficientResources }
        let monitor = try AdvertisementMonitor(filter: filter, patterns: patterns, highThreshold: highThreshold,
                                               lowThreshold: lowThreshold, timeout: timeout, samplingPeriod: samplingPeriod)
        let id = UUID()
        monitors[id] = (owner, active, monitor)
        do { try await applyScan() }
        catch { monitors.removeValue(forKey: id); throw error }
        if monitorTimer == nil {
            monitorTimer = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(250)) }
                    catch { return }
                    guard let self else { return }
                    await self.expireMonitors()
                }
            }
        }
        return id
    }

    public func stopAdvertisementMonitor(owner: UUID, id: UUID) async throws {
        guard monitors[id]?.owner == owner else { throw BluetoothHostError.invalidHandle }
        monitors.removeValue(forKey: id)
        stopMonitorTimerIfIdle()
        try await applyScan()
    }

    private func stopMonitorTimerIfIdle() {
        guard monitors.isEmpty else { return }
        monitorTimer?.cancel()
        monitorTimer = nil
    }

    private func expireMonitors() {
        guard !suspended, info != nil else { return }
        let now = ContinuousClock.now
        for id in Array(monitors.keys) {
            guard var entry = monitors[id] else { continue }
            let lost = entry.monitor.expire(now: now)
            monitors[id] = entry
            for report in lost { emit(.advertisementLost(id, report), to: entry.owner) }
        }
    }

    private func applyScan() async throws {
        if info != nil {
            let background = backgroundConnections.values.contains { !$0.isEmpty }
            let enabled = !suspended && (!scans.isEmpty || !monitors.isEmpty || hidScan || background)
            try await adapter.setScan(enabled: enabled, active: hidScan || background || scans.values.contains(where: \.active) || monitors.values.contains(where: { $0.active }))
            if !enabled { advertisingCache.clear() }
        }
        reportDiscoveryState()
    }

    /// Keep a connection lease that is fulfilled when the peer is discovered.
    public func startBackgroundConnection(owner: UUID, peer: BluetoothPeer) async throws {
        guard info != nil else { throw BluetoothHostError.unavailable }
        backgroundConnections[owner, default: []].insert(peer)
        do { try await applyScan() }
        catch { backgroundConnections[owner]?.remove(peer); throw error }
    }

    public func stopBackgroundConnection(owner: UUID, peer: BluetoothPeer) async throws {
        backgroundConnections[owner]?.remove(peer)
        try await applyScan()
    }

    private func connectBackground(_ advertisement: BluetoothPeer, identity: BluetoothPeer, owners: [UUID]) async {
        defer { backgroundConnecting.remove(identity) }
        for owner in owners {
            guard backgroundConnections[owner]?.contains(identity) == true || backgroundConnections[owner]?.contains(advertisement) == true else { continue }
            do {
                let link = try await connect(owner: owner, peer: advertisement)
                if eventsByOwner[owner] == nil { try? await disconnect(owner: owner, connection: link.identifier) }
                backgroundRetry.removeValue(forKey: identity)
            } catch { backgroundRetry[identity] = ContinuousClock.now.advanced(by: .seconds(3)) }
        }
    }

    public func connect(owner: UUID, peer: BluetoothPeer, restoreSecurity: Bool = true) async throws -> LELink {
        do {
            guard !suspended else { throw BluetoothHostError.unavailable }
            let link = try await adapter.connect(peer)
            let context = try ensureLink(link)
            var current = context
            let inserted = current.owners.insert(owner).inserted
            connections[link.identifier] = current
            if restoreSecurity, let bond = await store.bond(for: peer), (link.central ? bond.peerKey : bond.localKey) != nil {
                do {
                    _ = try await reconnectBond(context)
                    try Task.checkCancellation()
                } catch {
                    if inserted { try? await disconnect(owner: owner, connection: link.identifier) }
                    throw error
                }
            }
            if inserted { emit(.connected(link), to: owner) }
            return link
        } catch {
            if !(error is CancellationError) {
                for observer in connectionCallbacks { emit(.connectionFailed(peer, error), to: observer) }
            }
            throw error
        }
    }

    private func reconnectBond(_ context: LinkContext) async throws -> LinkSecurity {
        if let task = reconnecting[context.link.identifier] { return try await task.value }
        let task = Task { try await context.security.reconnect() }
        reconnecting[context.link.identifier] = task
        defer { reconnecting.removeValue(forKey: context.link.identifier) }
        return try await task.value
    }

    public func disconnect(owner: UUID, connection: UUID) async throws {
        guard var context = connections[connection], context.owners.remove(owner) != nil else { throw BluetoothHostError.invalidHandle }
        connections[connection] = context
        await context.client.abandonReliableWrite(owner: owner)
        guard let current = connections[connection] else { return }
        if current.owners.isEmpty, current.link.central { try await adapter.disconnect(context.link) }
        else { await context.remoteSubscriptions.unsubscribe(owner: owner) }
    }

    /// Discover services and automatically observe database changes where the peer offers that service.
    public func services(owner: UUID, connection: UUID, primary: Bool = true, uuid: BluetoothUUID? = nil) async throws -> [RemoteGATTService] {
        let client = try client(owner: owner, connection: connection)
        let services = try await client.services(primary: primary)
        guard let context = connections[connection], context.owners.contains(owner) else { throw BluetoothHostError.disconnected }
        let identity = await store.bond(for: context.link.peer)?.peer ?? context.link.peer
        await observeRemoteServices(peer: identity, services: services.map(\.uuid), replace: primary)
        await notifyDeviceChange(identity)
        if primary, let gatt = services.first(where: { $0.uuid.bit128 == BluetoothUUID.bit16(0x1801).bit128 }) {
            // Some peers require encryption before allowing this CCCD to be written.
            // Discovery remains available, and the next discovery retries observation.
            try? await context.remoteSubscriptions.observeServiceChanged(owner: serviceChangedOwner, service: gatt, client: client)
        }
        try Task.checkCancellation()
        guard connections[connection]?.owners.contains(owner) == true else { throw BluetoothHostError.disconnected }
        return uuid.map { uuid in services.filter { $0.uuid.bit128 == uuid.bit128 } } ?? services
    }

    /// Forget cached remote attribute identities and require clients to rediscover the peer database.
    public func refreshDevice(owner: UUID, connection: UUID) async throws {
        guard let context = connections[connection], context.owners.contains(owner) else { throw BluetoothHostError.unauthorized }
        await invalidateRemoteDatabase(connection, subscriptions: context.remoteSubscriptions)
    }

    private func invalidateRemoteDatabase(_ connection: UUID, subscriptions: RemoteSubscriptions) async {
        batteryHandles.removeValue(forKey: connection)
        await subscriptions.invalidate()
        guard let context = connections[connection] else { return }
        for owner in context.owners { emit(.databaseChanged(connection), to: owner) }
    }

    /// Discover descriptors and remember their value-handle associations.
    public func descriptors(owner: UUID, connection: UUID, characteristic: RemoteGATTCharacteristic) async throws -> [RemoteGATTDescriptor] {
        let client = try client(owner: owner, connection: connection)
        let descriptors = try await client.descriptors(in: characteristic)
        guard let context = connections[connection], context.owners.contains(owner) else { throw BluetoothHostError.disconnected }
        await context.remoteSubscriptions.remember(characteristic, descriptors: descriptors)
        return descriptors
    }

    /// Change only one session's interest in a remote characteristic.
    public func subscribe(owner: UUID, connection: UUID, descriptor: UInt16, notifications: Bool, indications: Bool) async throws {
        guard let context = connections[connection], context.owners.contains(owner) else { throw BluetoothHostError.unauthorized }
        let configuration: UInt16 = (notifications ? 1 : 0) | (indications ? 2 : 0)
        try await context.remoteSubscriptions.subscribe(owner: owner, descriptor: descriptor, configuration: configuration)
    }

    /// Route a direct CCCD write through the same session ownership rules as subscription requests.
    public func write(owner: UUID, connection: UUID, handle: UInt16, value: Data, offset: UInt16, withResponse: Bool) async throws {
        guard let context = connections[connection], context.owners.contains(owner) else { throw BluetoothHostError.unauthorized }
        if await context.remoteSubscriptions.contains(descriptor: handle) {
            guard offset == 0, value.count == 2, withResponse else { throw BluetoothHostError.invalidParameter }
            try await context.remoteSubscriptions.subscribe(owner: owner, descriptor: handle, configuration: value.uint16(at: 0))
        } else { try await client(owner: owner, connection: connection).write(handle: handle, value: value, withResponse: withResponse, offset: offset) }
    }

    /// Start an owner-scoped reliable write on the fixed ATT bearer.
    public func beginReliableWrite(owner: UUID, connection: UUID) async throws {
        guard let context = connections[connection], context.owners.contains(owner) else { throw BluetoothHostError.unauthorized }
        try await context.client.beginReliableWrite(owner: owner)
        guard connections[connection]?.owners.contains(owner) == true else {
            await context.client.abandonReliableWrite(owner: owner)
            throw BluetoothHostError.disconnected
        }
    }

    /// Prepare a value within the owner's existing reliable write.
    public func prepareReliableWrite(owner: UUID, connection: UUID, write: RemoteGATTWrite) async throws {
        guard let context = connections[connection], context.owners.contains(owner) else { throw BluetoothHostError.unauthorized }
        try await context.client.prepareReliableWrite(owner: owner, write: write)
    }

    /// Execute or cancel the owner's fixed-bearer reliable write.
    public func endReliableWrite(owner: UUID, connection: UUID, execute: Bool) async throws {
        guard let context = connections[connection], context.owners.contains(owner) else { throw BluetoothHostError.unauthorized }
        try await context.client.endReliableWrite(owner: owner, execute: execute)
    }

    /// Whether scanning is suspended by the system power policy.
    public func scanSuspended() -> Bool { suspended }

    public func exchangeMTU(owner: UUID, connection: UUID) async throws -> UInt16 {
        guard let context = connections[connection], context.owners.contains(owner) else { throw BluetoothHostError.unauthorized }
        return try await context.bearer.exchangeMTU()
    }

    private func mtuChanged(connection: UUID, mtu: UInt16) {
        guard let context = connections[connection] else { return }
        for owner in context.owners { emit(.mtuChanged(connection, mtu), to: owner) }
    }

    public func client(owner: UUID, connection: UUID) throws -> HostGATTClient {
        guard var context = connections[connection], context.owners.contains(owner) else { throw BluetoothHostError.unauthorized }
        let clients = [context.client] + context.enhanced.values.map(\.client)
        let client = clients[context.nextBearer % clients.count]
        context.nextBearer = (context.nextBearer + 1) % clients.count
        connections[connection] = context
        return client
    }

    public func link(owner: UUID, connection: UUID) throws -> LELink {
        guard let context = connections[connection], context.owners.contains(owner) else { throw BluetoothHostError.unauthorized }
        return context.link
    }

    /// Install or remove the authorized agent for peer-initiated pairing.
    public func configurePairing(owner: UUID, options: PairingOptions?) async throws {
        if let activePairingOwner, activePairingOwner != owner { throw BluetoothHostError.busy }
        activePairingOwner = options == nil ? nil : owner
        pairingOptions = options
        for context in connections.values { await context.security.setPairingOptions(options) }
    }

    public func pair(owner: UUID, peer: BluetoothPeer, options: PairingOptions, systemHID: Bool = false) async throws -> LELink {
        if systemHID {
            guard options.bonding else { throw BluetoothHostError.invalidParameter }
            guard await policy.isAllowed(.bit16(0x1812)) else { throw BluetoothHostError.unauthorized }
            suppressedHID.remove(await store.bond(for: peer)?.peer ?? peer)
        }
        let link = try await connect(owner: owner, peer: peer, restoreSecurity: false)
        guard let context = connections[link.identifier] else { throw BluetoothHostError.disconnected }
        var needsCommit = false
        do {
            var reconnected = false
            if let existing = await store.bond(for: peer), let key = existing.peerKey, !options.authenticated || key.security.authenticated {
                do {
                    _ = try await context.security.reconnect()
                    reconnected = true
                } catch {
                    try Task.checkCancellation()
                    guard connections[link.identifier] != nil else { throw error }
                }
            }
            if !reconnected {
                var pairing = options
                pairing.deferBond = systemHID
                needsCommit = systemHID
                _ = try await context.security.pair(options: pairing)
            }
            if systemHID {
                try await attachHID(link.identifier)
                if needsCommit { try await context.security.commitDeferredHIDBond() }
                else { try await store.markSystemHID(peer) }
                if let bond = await store.bond(for: peer) { hidRetry.removeValue(forKey: bond.peer) }
                try await refreshHIDScan()
            }
            await notifyDeviceChange(peer)
            return link
        } catch {
            await context.security.discardDeferredBond()
            if needsCommit, var failed = connections[link.identifier] {
                await failed.hid?.close()
                failed.hid = nil
                failed.owners.remove(systemOwner)
                connections[link.identifier] = failed
            }
            try? await disconnect(owner: owner, connection: link.identifier)
            throw error
        }
    }

    public func bondedPeers() async -> [BluetoothPeer] { await store.bonds().map(\.peer) }

    /// Resolve a peer and report its current pairing or persistent bond state.
    public func bondState(peer: BluetoothPeer) async -> BluetoothBondState {
        let bond = await store.bond(for: peer)
        for context in connections.values {
            let identity = await store.bond(for: context.link.peer)?.peer ?? context.link.peer
            if (context.link.peer == peer || identity == bond?.peer || identity == peer),
               await context.security.isBonding { return .bonding }
        }
        return bond == nil ? .notBonded : .bonded
    }

    private func bondChanged(peer: BluetoothPeer, active: Bool) async {
        let bond = await store.bond(for: peer)
        let identity = bond?.peer ?? peer
        let state: BluetoothBondState = active ? .bonding : (bond == nil ? .notBonded : .bonded)
        for owner in deviceCallbacks { emit(.bondStateChanged(identity, state), to: owner) }
        if !active { await notifyDeviceChange(identity) }
    }

    private func reportMissingKey(peer: BluetoothPeer) async {
        let identity = await store.bond(for: peer)?.peer ?? peer
        for owner in deviceCallbacks { emit(.deviceKeyMissing(identity), to: owner) }
    }

    /// Explicitly acquire a system HID lease for an already bonded LE device.
    public func connectHIDProfile(peer: BluetoothPeer) async throws -> LELink {
        guard hidFactory != nil, let bond = await store.bond(for: peer), bond.peerKey != nil || bond.localKey != nil,
              await policy.isAllowed(.bit16(0x1812)) else { throw BluetoothHostError.unauthorized }
        let identity = bond.peer
        guard connectingHID.insert(identity).inserted else { throw BluetoothHostError.busy }
        defer { connectingHID.remove(identity) }
        suppressedHID.remove(identity)
        let link = try await connectSystemHID(peer, identity: identity)
        do { try await store.markSystemHID(peer) }
        catch {
            try? await detachSystemHID(connection: link.identifier)
            throw error
        }
        try? await refreshHIDScan()
        return link
    }

    /// Release only the system profile lease and pause its automatic reconnect until explicitly requested.
    public func disconnectHIDProfile(peer: BluetoothPeer) async throws {
        guard let bond = await store.bond(for: peer) else { throw BluetoothHostError.invalidHandle }
        let identity = bond.peer
        suppressedHID.insert(identity)
        hidRetry.removeValue(forKey: identity)
        do {
            for context in Array(connections.values) where context.owners.contains(systemOwner) {
                let connectedIdentity = await store.bond(for: context.link.peer)?.peer ?? context.link.peer
                if connectedIdentity == identity { try await detachSystemHID(connection: context.link.identifier) }
            }
        } catch {
            try? await refreshHIDScan()
            throw error
        }
        try await refreshHIDScan()
    }

    private func detachSystemHID(connection: UUID) async throws {
        guard var context = connections[connection], context.owners.contains(systemOwner) else { return }
        let profile = context.hid
        context.hid = nil
        connections[connection] = context
        await profile?.close()
        try await disconnect(owner: systemOwner, connection: connection)
        await notifyDeviceChange(context.link.peer)
    }

    private func systemHIDProfile(peer: BluetoothPeer) async throws -> HOGPProfile {
        guard await policy.isAllowed(.bit16(0x1812)) else { throw BluetoothHostError.unauthorized }
        let identity = await store.bond(for: peer)?.peer ?? peer
        for context in Array(connections.values) {
            let connectedIdentity = await store.bond(for: context.link.peer)?.peer ?? context.link.peer
            if connectedIdentity == identity, let hid = context.hid, await context.security.security.encrypted { return hid }
        }
        throw BluetoothHostError.unavailable
    }

    public func readHIDReport(peer: BluetoothPeer, service: Int, type: UInt8, id: UInt8) async throws -> Data {
        try await systemHIDProfile(peer: peer).readReport(service: service, type: type, id: id)
    }

    public func writeHIDReport(peer: BluetoothPeer, service: Int, type: UInt8, id: UInt8, value: Data) async throws {
        try await systemHIDProfile(peer: peer).writeReport(service: service, type: type, id: id, value: value)
    }

    public func localName() async -> String { await store.localName() ?? ProcessInfo.processInfo.hostName }

    public func setLocalName(_ name: String) async throws {
        try await store.setLocalName(name)
        try await database.setDeviceName(name)
        try await classicHost.nameChanged()
        for owner in deviceCallbacks { emit(.localNameChanged(name), to: owner) }
    }

    public func setConnectionCallback(owner: UUID, enabled: Bool) {
        if enabled { connectionCallbacks.insert(owner) }
        else { connectionCallbacks.remove(owner) }
    }

    public func setDeviceCallback(owner: UUID, enabled: Bool) {
        if enabled { deviceCallbacks.insert(owner) }
        else { deviceCallbacks.remove(owner) }
        if deviceCallbacks.isEmpty { lastDeviceEvents.removeAll() }
    }

    public func setRemoteAlias(peer: BluetoothPeer, alias: String?) async throws {
        let identity = await store.bond(for: peer)?.peer ?? peer
        try await store.setAlias(alias, peer: identity)
        await notifyDeviceChange(identity)
    }

    public func remoteDevice(peer: BluetoothPeer) async -> BluetoothRemoteDeviceInfo {
        let bond = await store.bond(for: peer)
        let identity = bond?.peer ?? peer
        var connected = false
        var systemHID = false
        for context in Array(connections.values) {
            let connectedIdentity = await store.bond(for: context.link.peer)?.peer ?? context.link.peer
            guard connectedIdentity.address == identity.address, connectedIdentity.type & 1 == identity.type & 1 else { continue }
            connected = true
            systemHID = systemHID || context.hid != nil
        }
        var connecting = false
        if !connected, let pending = await adapter.connectingPeer() {
            let pendingIdentity = await store.bond(for: pending)?.peer ?? pending
            connecting = pendingIdentity.address == identity.address && pendingIdentity.type & 1 == identity.type & 1
        }
        let known = observedDevices[identity]
        let services = (remoteServices[identity] ?? []).sorted { $0.rawValue < $1.rawValue }
        return BluetoothRemoteDeviceInfo(peer: identity, name: known?.name, alias: await store.alias(for: identity),
                                         appearance: known?.appearance, identifier: known?.identifier, rssi: known?.rssi,
                                         services: services, bonded: bond != nil, connected: connected, connecting: connecting, systemHID: systemHID,
                                         wakeAllowed: !tabletMode && (bond?.systemHID == true || services.contains(BluetoothUUID.bit16(0x1812).bit128)))
    }

    public func remoteDevices() async -> [BluetoothRemoteDeviceInfo] {
        let bonds = await store.bonds()
        let aliases = await store.aliasPeers()
        let peers = Set(observedDevices.keys).union(remoteServices.keys).union(bonds.map(\.peer))
            .union(aliases).union(connections.values.map { $0.link.peer })
        var devices: [BluetoothPeer: BluetoothRemoteDeviceInfo] = [:]
        for peer in peers {
            let device = await remoteDevice(peer: peer)
            devices[device.peer] = device
        }
        return devices.values.sorted { $0.peer.description < $1.peer.description }
    }

    private func notifyDeviceChange(_ peer: BluetoothPeer) async {
        guard !deviceCallbacks.isEmpty else { return }
        let device = await remoteDevice(peer: peer)
        guard lastDeviceEvents[device.peer] != device else { return }
        if lastDeviceEvents.count >= 512, lastDeviceEvents[device.peer] == nil, let oldest = lastDeviceEvents.keys.first {
            lastDeviceEvents.removeValue(forKey: oldest)
        }
        lastDeviceEvents[device.peer] = device
        for owner in deviceCallbacks { emit(.remoteDeviceChanged(device), to: owner) }
    }

    public func readRSSI(owner: UUID, connection: UUID) async throws -> Int8? {
        let link = try link(owner: owner, connection: connection)
        let value = try await adapter.readRSSI(link)
        let identity = await store.bond(for: link.peer)?.peer ?? link.peer
        if let value {
            if observedDevices[identity] == nil {
                await observeRemoteServices(peer: identity, services: [])
            }
            observedDevices[identity, default: DeviceObservation()].rssi = value
            await notifyDeviceChange(identity)
        }
        return value
    }

    /// Fetch GAP and Device Information properties using the client's existing GATT lease.
    public func refreshRemoteDevice(owner: UUID, connection: UUID) async throws -> BluetoothRemoteDeviceInfo {
        let link = try link(owner: owner, connection: connection)
        let client = try client(owner: owner, connection: connection)
        let identity = await store.bond(for: link.peer)?.peer ?? link.peer
        let discovered = try await services(owner: owner, connection: connection)
        var observation = observedDevices[identity] ?? DeviceObservation()
        for service in discovered where [BluetoothUUID.bit16(0x1800).bit128, BluetoothUUID.bit16(0x180a).bit128].contains(service.uuid.bit128) {
            guard let characteristics = try? await client.characteristics(in: service) else { continue }
            for characteristic in characteristics {
                switch characteristic.uuid.bit128 {
                case BluetoothUUID.bit16(0x2a00).bit128:
                    if let data = try? await client.read(handle: characteristic.valueHandle),
                       let name = String(data: data, encoding: .utf8) { observation.name = name }
                case BluetoothUUID.bit16(0x2a01).bit128:
                    if let data = try? await client.read(handle: characteristic.valueHandle), data.count == 2 {
                        observation.appearance = data.uint16(at: 0)
                    }
                case BluetoothUUID.bit16(0x2a50).bit128:
                    if let data = try? await client.read(handle: characteristic.valueHandle), data.count == 7 {
                        observation.identifier = BluetoothPnPIdentifier(vendorSource: data[0], vendor: data.uint16(at: 1),
                                                                         product: data.uint16(at: 3), version: data.uint16(at: 5))
                    }
                default: break
                }
            }
        }
        try Task.checkCancellation()
        guard connections[connection]?.owners.contains(owner) == true else { throw BluetoothHostError.disconnected }
        observation.rssi = (try? await adapter.readRSSI(link)) ?? observation.rssi
        try Task.checkCancellation()
        guard connections[connection]?.owners.contains(owner) == true else { throw BluetoothHostError.disconnected }
        observedDevices[identity] = observation
        await notifyDeviceChange(identity)
        return await remoteDevice(peer: identity)
    }

    /// Human-readable status retained by the administrative command interface.
    public func legacyBondList() async -> [String] {
        var lines: [String] = []
        for bond in await store.bonds() {
            var connected: LinkContext?
            for context in connections.values {
                if await store.bond(for: context.link.peer)?.peer == bond.peer { connected = context; break }
            }
            if let connected {
                let name = await connected.hid?.deviceName
                lines.append("\(bond.peer) connected\(name.map { " " + $0 } ?? "")")
            } else if let retry = hidRetry[bond.peer], retry.deadline > ContinuousClock.now {
                lines.append("\(bond.peer) reconnect delayed after a failure")
            } else { lines.append("\(bond.peer) bonded") }
        }
        return lines.isEmpty ? ["no bonded devices"] : lines
    }

    public func legacyStatus() async -> String? {
        guard let info else { return nil }
        let suffix = await adapter.connecting() ? ", busy" : hidScan ? ", waiting for bonded devices" : ""
        return "controller \(info.address)/public, ready\(suffix)"
    }

    public func removeBond(_ peer: BluetoothPeer) async throws {
        let bond = await store.bond(for: peer)
        try await store.remove(peer)
        if let bond { hidRetry.removeValue(forKey: bond.peer); suppressedHID.remove(bond.peer) }
        for context in connections.values where context.link.peer == peer || context.link.peer == bond?.peer {
            try? await adapter.disconnect(context.link)
        }
        try await refreshHIDScan()
        await bondChanged(peer: bond?.peer ?? peer, active: false)
    }

    public func publish(owner: UUID, service: GATTServiceDefinition, handler: GATTServerHandler? = nil) async throws -> GATTServiceRegistration {
        try beginPublication(owner: owner)
        defer { endPublication(owner: owner) }
        let registration = try await database.register(owner: owner, service: service, handler: handler)
        publishedServices[registration.handle] = owner
        for context in connections.values where !context.link.central { addOwner(owner, to: context.link) }
        databaseChanged()
        return registration
    }

    private func beginPublication(owner: UUID) throws {
        guard !clearingServices.contains(owner), !unregisteringOwners.contains(owner) else { throw BluetoothHostError.busy }
        publicationOperations[owner, default: 0] += 1
    }

    private func endPublication(owner: UUID) {
        let count = publicationOperations[owner, default: 0]
        if count <= 1 {
            publicationOperations.removeValue(forKey: owner)
            publicationWaiters.removeValue(forKey: owner)?.resume()
        } else { publicationOperations[owner] = count - 1 }
    }

    public func clearServices(owner: UUID) async throws {
        guard !unregisteringOwners.contains(owner), publicationOperations[owner] == nil, clearingServices.insert(owner).inserted else { throw BluetoothHostError.busy }
        defer { clearingServices.remove(owner) }
        guard publishedServices.values.contains(owner) else { return }
        await database.remove(owner: owner)
        publishedServices = publishedServices.filter { $0.value != owner }
        databaseChanged()
    }

    public func unpublish(owner: UUID, handle: UInt16) async throws {
        try beginPublication(owner: owner)
        defer { endPublication(owner: owner) }
        try await database.remove(owner: owner, handle: handle)
        publishedServices.removeValue(forKey: handle)
        databaseChanged()
    }

    private func databaseChanged() {
        for context in connections.values { Task { await context.bearer.databaseChanged() } }
    }

    public func advertise(owner: UUID, data: Data, scanResponse: Data = Data(), connectable: Bool = true) async throws {
        guard advertiseOwner == nil || advertiseOwner == owner else { throw BluetoothHostError.busy }
        guard info != nil else { throw BluetoothHostError.unavailable }
        if !suspended { try await adapter.advertise(data: data, scanResponse: scanResponse, connectable: connectable) }
        legacyAdvertising = (data, scanResponse, connectable)
        advertiseOwner = owner
    }

    public func stopAdvertising(owner: UUID) async throws {
        guard advertiseOwner == owner else { return }
        try await adapter.stopAdvertising()
        legacyAdvertising = nil
        advertiseOwner = nil
    }

    public func createAdvertisingSet(owner: UUID, parameters: LEAdvertisingParameters, data: Data, scanResponse: Data) async throws -> UInt8 {
        let handle = try await adapter.createAdvertisingSet(parameters: parameters, data: data, scanResponse: scanResponse)
        advertisingOwners[handle] = owner
        return handle
    }

    public func advertisingAddress(owner: UUID, handle: UInt8) async throws -> BluetoothPeer? {
        guard advertisingOwners[handle] == owner else { throw BluetoothHostError.unauthorized }
        return try await adapter.advertisingAddress(handle)
    }

    public func setAdvertisingData(owner: UUID, handle: UInt8, data: Data, scanResponse: Bool) async throws {
        guard advertisingOwners[handle] == owner else { throw BluetoothHostError.unauthorized }
        try await adapter.setAdvertisingData(handle, data: data, scanResponse: scanResponse)
    }

    public func updateAdvertisingParameters(owner: UUID, handle: UInt8, parameters: LEAdvertisingParameters) async throws {
        guard advertisingOwners[handle] == owner else { throw BluetoothHostError.unauthorized }
        try await adapter.updateAdvertisingParameters(handle, parameters: parameters)
    }

    public func enableAdvertisingSet(owner: UUID, handle: UInt8, enabled: Bool, duration: UInt16, maximumEvents: UInt8) async throws {
        guard advertisingOwners[handle] == owner else { throw BluetoothHostError.unauthorized }
        if !suspended { try await adapter.enableAdvertisingSet(handle, enabled: enabled, duration: duration, maximumEvents: maximumEvents) }
        if enabled { enabledAdvertisingSets[handle] = (duration, maximumEvents) }
        else { enabledAdvertisingSets.removeValue(forKey: handle) }
    }

    public func configurePeriodicAdvertising(owner: UUID, handle: UInt8, parameters: LEPeriodicAdvertisingParameters, data: Data) async throws {
        guard advertisingOwners[handle] == owner else { throw BluetoothHostError.unauthorized }
        try await adapter.setPeriodicAdvertising(handle, parameters: parameters, data: data)
    }

    public func enablePeriodicAdvertising(owner: UUID, handle: UInt8, enabled: Bool) async throws {
        guard advertisingOwners[handle] == owner else { throw BluetoothHostError.unauthorized }
        if !suspended { try await adapter.enablePeriodicAdvertising(handle, enabled: enabled) }
        if enabled { enabledPeriodicSets.insert(handle) } else { enabledPeriodicSets.remove(handle) }
    }

    public func removeAdvertisingSet(owner: UUID, handle: UInt8) async throws {
        guard advertisingOwners[handle] == owner else { throw BluetoothHostError.unauthorized }
        try await adapter.removeAdvertisingSet(handle)
        advertisingOwners.removeValue(forKey: handle)
        enabledAdvertisingSets.removeValue(forKey: handle)
        enabledPeriodicSets.remove(handle)
    }

    /// Temporarily stop discovery and advertising while retaining registrations and links.
    /// Tablet mode disables system HID wake delivery. HID-only links are
    /// released before suspend; shared application GATT leases are preserved.
    public func setTabletMode(_ enabled: Bool) async throws {
        tabletMode = enabled
        if suspended && enabled { try await disconnectSleepingHID() }
        for peer in Array(remoteServices.keys) { await notifyDeviceChange(peer) }
    }

    private func disconnectSleepingHID() async throws {
        for context in Array(connections.values) where context.hid != nil && context.owners == [systemOwner] {
            try await detachSystemHID(connection: context.link.identifier)
        }
    }

    public func suspend() async throws {
        guard info != nil else { throw BluetoothHostError.unavailable }
        guard !suspended else { return }
        guard !(await adapter.connecting()) else { throw BluetoothHostError.busy }
        suspended = true
        do {
            try await applyScan()
            for handle in enabledPeriodicSets { try await adapter.enablePeriodicAdvertising(handle, enabled: false) }
            for handle in enabledAdvertisingSets.keys { try await adapter.enableAdvertisingSet(handle, enabled: false) }
            if legacyAdvertising != nil { try await adapter.stopAdvertising() }
            if tabletMode { try await disconnectSleepingHID() }
            try await classic.setSuspended(true)
            broadcast(.suspended(true))
        } catch {
            try? await resume()
            throw error
        }
    }

    public func resume() async throws {
        guard info != nil else { throw BluetoothHostError.unavailable }
        guard suspended else { return }
        if let legacyAdvertising {
            try await adapter.advertise(data: legacyAdvertising.data, scanResponse: legacyAdvertising.response, connectable: legacyAdvertising.connectable)
        }
        for (handle, settings) in enabledAdvertisingSets {
            try await adapter.enableAdvertisingSet(handle, enabled: true, duration: settings.duration, maximumEvents: settings.events)
        }
        for handle in enabledPeriodicSets { try await adapter.enablePeriodicAdvertising(handle, enabled: true) }
        try await classic.setSuspended(false)
        suspended = false
        for id in Array(monitors.keys) { monitors[id]?.monitor.resume(now: .now) }
        do { try await applyScan() }
        catch { suspended = true; throw error }
        broadcast(.suspended(false))
    }

    public func configurePrivacy(enabled: Bool) async throws {
        try await adapter.setScan(enabled: false)
        do {
            try await adapter.configurePrivacy(enabled: enabled, bonds: store.bonds(), identityKey: store.identityKey())
        } catch { try? await applyScan(); throw error }
        try await applyScan()
    }

    public func notify(owner: UUID, handle: UInt16, value: Data, connection: UUID, confirm: Bool = false) async throws {
        guard let context = connections[connection] else { throw BluetoothHostError.disconnected }
        try await database.update(owner: owner, handle: handle, value: value)
        try await context.bearer.notify(handle: handle, value: value, confirm: confirm)
    }

    /// Register a dynamic LE credit-based service owned by a client.
    public func listenChannel(owner: UUID, psm: UInt16, secure: Bool) throws {
        guard (0x80...0xff).contains(psm), channelListeners[psm] == nil else { throw BluetoothHostError.invalidParameter }
        channelListeners[psm] = (owner, secure)
    }

    public func publishChannel(owner: UUID, secure: Bool) throws -> UInt16 {
        guard let psm = (UInt16(0x80)...UInt16(0xff)).first(where: { channelListeners[$0] == nil }) else {
            throw BluetoothHostError.insufficientResources
        }
        try listenChannel(owner: owner, psm: psm, secure: secure)
        return psm
    }

    public func unlistenChannel(owner: UUID, psm: UInt16) throws {
        guard channelListeners[psm]?.owner == owner else { throw BluetoothHostError.unauthorized }
        channelListeners.removeValue(forKey: psm)
        manualChannelPSMs.remove(psm)
    }

    /// Choose whether incoming channels on a listened PSM wait for `answerChannel`.
    public func setChannelAcceptance(owner: UUID, psm: UInt16, manual: Bool) throws {
        guard channelListeners[psm]?.owner == owner else { throw BluetoothHostError.unauthorized }
        if manual { manualChannelPSMs.insert(psm) } else { manualChannelPSMs.remove(psm) }
    }

    /// Accept or reject an incoming channel announced to a manual-acceptance listener.
    public func answerChannel(owner: UUID, channel: UUID, accepted: Bool) throws {
        guard pendingChannelDecisions[channel]?.owner == owner else { throw BluetoothHostError.unauthorized }
        resolveChannelDecision(channel, accepted: accepted)
    }

    private func resolveChannelDecision(_ id: UUID, accepted: Bool) {
        pendingChannelDecisions.removeValue(forKey: id)?.continuation.resume(returning: accepted)
    }

    /// Wait for the listener's decision; an unanswered request is rejected before the peer's signalling timeout.
    private func awaitChannelDecision(_ id: UUID, owner: UUID) async -> Bool {
        await withCheckedContinuation { continuation in
            pendingChannelDecisions[id] = (owner, continuation)
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(8))
                await self?.resolveChannelDecision(id, accepted: false)
            }
        }
    }

    private func acceptChannel(connection: UUID, channel: LECreditChannel) async -> Bool {
        if channel.psm == 0x27 {
            guard let context = connections[connection], context.enhanced.count < 5, await context.security.security.encrypted else { return false }
            do { try await attachEnhanced(connection: connection, channel: channel); return true } catch { return false }
        }
        guard let listener = channelListeners[channel.psm], let context = connections[connection] else { return false }
        if listener.secure, !(await context.security.security.encrypted) { return false }
        guard channelListeners[channel.psm]?.owner == listener.owner, let current = connections[connection] else { return false }
        channels[channel.identifier] = (listener.owner, connection, channel)
        addOwner(listener.owner, to: current.link)
        emit(.incomingChannel(connection, channel.identifier, channel.psm), to: listener.owner)
        if manualChannelPSMs.contains(channel.psm) {
            guard await awaitChannelDecision(channel.identifier, owner: listener.owner) else {
                channels.removeValue(forKey: channel.identifier)
                return false
            }
        }
        return true
    }

    public func openChannel(owner: UUID, connection: UUID, psm: UInt16, secure: Bool) async throws -> UUID {
        guard let context = connections[connection], context.owners.contains(owner) else { throw BluetoothHostError.unauthorized }
        if secure, !(await context.security.security.encrypted) { throw BluetoothHostError.unauthorized }
        let channel = try await context.channels.connect(psm: psm)
        guard connections[connection]?.owners.contains(owner) == true else { await channel.close(); throw BluetoothHostError.disconnected }
        channels[channel.identifier] = (owner, connection, channel)
        return channel.identifier
    }

    public func channelInfo(owner: UUID, identifier: UUID) throws -> (psm: UInt16, localMTU: UInt16, remoteMTU: UInt16) {
        guard let record = channels[identifier], record.owner == owner else { throw BluetoothHostError.unauthorized }
        return (record.channel.psm, record.channel.localMTU, record.channel.remoteMTU)
    }

    public func sendChannel(owner: UUID, identifier: UUID, data: Data) async throws {
        guard let record = channels[identifier], record.owner == owner else { throw BluetoothHostError.unauthorized }
        try await record.channel.send(data)
    }

    public func receiveChannel(owner: UUID, identifier: UUID) async throws -> Data {
        guard let record = channels[identifier], record.owner == owner else { throw BluetoothHostError.unauthorized }
        return try await record.channel.receive()
    }

    public func closeChannel(owner: UUID, identifier: UUID) async throws {
        guard let record = channels[identifier], record.owner == owner else { throw BluetoothHostError.unauthorized }
        channels.removeValue(forKey: identifier)
        await record.channel.close()
    }

    /// Negotiate and open encrypted enhanced ATT bearers on the EATT SPSM.
    public func openEnhancedBearers(owner: UUID, connection: UUID, count: Int) async throws -> Int {
        guard let context = connections[connection], context.owners.contains(owner), (1...5).contains(count),
              await context.security.security.encrypted else { throw BluetoothHostError.unauthorized }
        let features = try await context.client.readByType(uuid: .bit16(0x2b3a), start: 1, end: UInt16.max)
        guard features.first?.value.first.map({ $0 & 1 != 0 }) == true else { throw BluetoothHostError.unsupported }
        let clientFeatures = try await context.client.readByType(uuid: .bit16(0x2b29), start: 1, end: UInt16.max)
        guard let feature = clientFeatures.first else { throw BluetoothHostError.unsupported }
        let value = feature.value.first ?? 0
        try await context.client.write(handle: feature.handle, value: Data([value | 3]))
        for _ in 0..<count {
            guard let current = connections[connection], current.enhanced.count < 5 else { break }
            let channel = try await current.channels.connect(psm: 0x27, mtu: 517, mps: 128, enhanced: true)
            try await attachEnhanced(connection: connection, channel: channel)
        }
        return connections[connection]?.enhanced.count ?? 0
    }

    private func attachEnhanced(connection: UUID, channel: LECreditChannel) async throws {
        guard var context = connections[connection], context.enhanced.count < 5 else { throw BluetoothHostError.disconnected }
        let linkSecurity = await context.security.security
        guard linkSecurity.encrypted else { throw BluetoothHostError.unauthorized }
        let bearer = ATTBearer(peer: context.link.peer, database: database, bondStore: store, sharedState: context.sharedState,
                               enhancedMTU: min(channel.localMTU, channel.remoteMTU), transmit: { try await channel.send($0) }, terminate: { await channel.close() })
        await bearer.setSecurity(linkSecurity)
        let client = HostGATTClient(bearer: bearer)
        let receive = Task { [weak self] in
            do { while !Task.isCancelled { await bearer.receive(try await channel.receive()) } }
            catch { await bearer.close() }
            await self?.removeEnhanced(connection: connection, channel: channel.identifier)
        }
        let updates = Task { [weak self] in
            for await value in await bearer.updates() { await self?.value(connection, update: value) }
        }
        guard let current = connections[connection] else { receive.cancel(); updates.cancel(); await bearer.close(); throw BluetoothHostError.disconnected }
        context = current
        context.enhanced[channel.identifier] = EnhancedContext(bearer: bearer, client: client, channel: channel, receive: receive, updates: updates)
        connections[connection] = context
    }

    private func removeEnhanced(connection: UUID, channel: UUID) {
        guard var context = connections[connection], let enhanced = context.enhanced.removeValue(forKey: channel) else { return }
        enhanced.updates.cancel()
        connections[connection] = context
    }

    private func ensureLink(_ link: LELink) throws -> LinkContext {
        if let existing = connections[link.identifier] { return existing }
        guard let info else { throw BluetoothHostError.unavailable }
        let adapter = self.adapter
        let sharedState = ATTClientState()
        let bearer = ATTBearer(peer: link.peer, database: database, bondStore: store, sharedState: sharedState, transmit: { bytes in
            try await adapter.send(link, channel: L2CAPChannel.attribute, payload: bytes)
        }, terminate: { try? await adapter.disconnect(link) }, mtuChanged: { [weak self] mtu in
            await self?.mtuChanged(connection: link.identifier, mtu: mtu)
        })
        let local = try BluetoothPeer(address: info.address, type: 0)
        let security = SecurityManager(link: link, local: local, store: store, transmit: { bytes in
            try await adapter.send(link, channel: L2CAPChannel.securityManager, payload: bytes)
        }, startEncryption: { key in
            let parameters = Data(littleEndian: link.handle) + key.random + Data(littleEndian: key.ediv) + key.key
            _ = try await adapter.controller.command(opcode: 0x2019, parameters: parameters)
        }, replyKey: { key in
            let opcode: UInt16 = key == nil ? 0x201b : 0x201a
            _ = try await adapter.controller.command(opcode: opcode, parameters: Data(littleEndian: link.handle) + (key ?? Data()))
        }, changed: { [weak self] value in
            await bearer.setSecurity(value)
            await self?.securityChanged(link.identifier, value: value)
        }, bondingChanged: { [weak self] active in
            await self?.bondChanged(peer: link.peer, active: active)
        }, keyMissing: { [weak self] in
            await self?.reportMissingKey(peer: link.peer)
        })
        let client = HostGATTClient(bearer: bearer)
        let channels = LECreditChannelManager(send: { cid, bytes in try await adapter.send(link, channel: cid, payload: bytes) }, incoming: { [weak self] channel in
            await self?.acceptChannel(connection: link.identifier, channel: channel) ?? false
        })
        let subscriptions = RemoteSubscriptions { descriptor, configuration in
            try await client.subscribe(descriptor: descriptor, notifications: configuration & 1 != 0, indications: configuration & 2 != 0)
        }
        var context = LinkContext(link: link, bearer: bearer, client: client, security: security, sharedState: sharedState,
                                  remoteSubscriptions: subscriptions, channels: channels, owners: [])
        context.updates = Task { [weak self] in
            let stream = await bearer.updates()
            for await update in stream { await self?.value(link.identifier, update: update) }
        }
        handles[link.handle] = link.identifier
        connections[link.identifier] = context
        if let options = pairingOptions { Task { await security.setPairingOptions(options) } }
        return context
    }

    private func securityChanged(_ id: UUID, value: LinkSecurity) async {
        guard let context = connections[id] else { return }
        for owner in context.owners { emit(.security(id, value), to: owner) }
        for enhanced in context.enhanced.values {
            if value.encrypted { await enhanced.bearer.setSecurity(value) }
            else { await enhanced.channel.close() }
        }
    }

    private func addOwner(_ owner: UUID, to link: LELink) {
        guard var context = connections[link.identifier], context.owners.insert(owner).inserted else { return }
        connections[link.identifier] = context
        emit(.connected(link), to: owner)
        Task { [weak self] in await self?.emitCurrentMTU(owner: owner, connection: link.identifier) }
    }

    private func emitCurrentMTU(owner: UUID, connection: UUID) async {
        guard let context = connections[connection], context.owners.contains(owner) else { return }
        let mtu = await context.bearer.mtu
        if mtu > 23, connections[connection]?.owners.contains(owner) == true { emit(.mtuChanged(connection, mtu), to: owner) }
    }

    /// Read and subscribe to Battery Service instances through the same GATT client.
    public func monitorBattery(owner: UUID, connection: UUID) async throws -> [BluetoothBatteryInfo] {
        let client = try client(owner: owner, connection: connection)
        guard let context = connections[connection] else { throw BluetoothHostError.disconnected }
        let services = try await client.services(uuid: .bit16(0x180f))
        let identity = await store.bond(for: context.link.peer)?.peer ?? context.link.peer
        var readings: [BluetoothBatteryInfo] = []
        for service in services {
            for characteristic in try await client.characteristics(in: service) where characteristic.uuid.bit128 == BluetoothUUID.bit16(0x2a19).bit128 {
                let source = "gatt-\(characteristic.valueHandle)"
                let data = try await client.read(handle: characteristic.valueHandle)
                guard data.count == 1, data[0] <= 100 else { continue }
                let reading = BluetoothBatteryInfo(peer: identity, source: source, percentage: data[0])
                readings.append(reading)
                batteries[identity, default: [:]][source] = reading
                batteryHandles[connection, default: [:]][characteristic.valueHandle] = source
                notifyBatteryChange(peer: identity)
                if characteristic.properties & 0x30 != 0 {
                    let descriptors = try await self.descriptors(owner: owner, connection: connection, characteristic: characteristic)
                    if let cccd = descriptors.first(where: { $0.uuid.bit128 == BluetoothUUID.bit16(0x2902).bit128 }) {
                        try await subscribe(owner: owner, connection: connection, descriptor: cccd.handle,
                                            notifications: characteristic.properties & 0x10 != 0, indications: characteristic.properties & 0x10 == 0)
                    }
                }
            }
        }
        return readings
    }

    public func batteryInfo(peer: BluetoothPeer) async -> [BluetoothBatteryInfo] {
        let identity = await store.bond(for: peer)?.peer ?? peer
        let readings = batteryReadings(peer: identity)
        if readings.isEmpty { refreshBatteryProviders() }
        return readings
    }

    private func batteryReadings(peer: BluetoothPeer) -> [BluetoothBatteryInfo] {
        Array(batteries[peer, default: [:]].values) + batteryProviders.values.flatMap { $0.filter { $0.peer == peer } }
    }

    public func setBatteryCallback(owner: UUID, enabled: Bool) {
        batteryCallbacks[owner] = enabled
    }

    public func registerBatteryProvider(owner: UUID) {
        batteryProviderCallbacks.insert(owner)
    }

    public func unregisterBatteryProvider(owner: UUID) {
        batteryProviderCallbacks.remove(owner)
        let peers = Set((batteryProviders.removeValue(forKey: owner) ?? []).map(\.peer))
        for peer in peers { notifyBatteryChange(peer: peer) }
    }

    public func refreshBatteryProviders() {
        for owner in batteryProviderCallbacks { emit(.refreshBatteryInfo, to: owner) }
    }

    public func removeBatteryInfo(owner: UUID, peer: BluetoothPeer, source: String) async {
        let identity = await store.bond(for: peer)?.peer ?? peer
        guard let previous = batteryProviders[owner], previous.contains(where: { $0.peer == identity && $0.source == source }) else { return }
        batteryProviders[owner]?.removeAll { $0.peer == identity && $0.source == source }
        notifyBatteryChange(peer: identity)
    }

    private func notifyBatteryChange(peer: BluetoothPeer) {
        let readings = batteryReadings(peer: peer)
        for (owner, enabled) in batteryCallbacks where enabled {
            emit(.batteryInfoChanged(peer, readings), to: owner)
        }
    }

    public func reportBattery(owner: UUID, peer: BluetoothPeer, source: String, percentage: UInt8) async throws {
        guard !source.isEmpty, source.utf8.count <= 64, percentage <= 100 else { throw BluetoothHostError.invalidParameter }
        let identity = await store.bond(for: peer)?.peer ?? peer
        let reading = BluetoothBatteryInfo(peer: identity, source: source, percentage: percentage)
        batteryProviders[owner, default: []].removeAll { $0.peer == identity && $0.source == source }
        guard batteryProviders[owner, default: []].count < 128 else { throw BluetoothHostError.insufficientResources }
        batteryProviders[owner, default: []].append(reading)
        for owner in Array(eventsByOwner.keys) where batteryCallbacks[owner] == nil { emit(.battery(reading), to: owner) }
        notifyBatteryChange(peer: identity)
    }

    private func value(_ id: UUID, update: GATTValueUpdate) async {
        guard let context = connections[id] else { return }
        let recipients = await context.remoteSubscriptions.recipients(handle: update.handle)
        for owner in context.owners.intersection(recipients) { emit(.value(id, update), to: owner) }
        if let source = batteryHandles[id]?[update.handle], update.value.count == 1, update.value[0] <= 100 {
            let identity = await store.bond(for: context.link.peer)?.peer ?? context.link.peer
            let reading = BluetoothBatteryInfo(peer: identity, source: source, percentage: update.value[0])
            batteries[identity, default: [:]][source] = reading
            for owner in context.owners where batteryCallbacks[owner] == nil { emit(.battery(reading), to: owner) }
            notifyBatteryChange(peer: identity)
        }
        if await context.remoteSubscriptions.isServiceChanged(handle: update.handle) {
            await invalidateRemoteDatabase(id, subscriptions: context.remoteSubscriptions)
        }
        do { try await context.hid?.value(update, forwardInput: !(tabletMode && suspended)) }
        catch {
            if let bond = await store.bond(for: context.link.peer) {
                let attempt = min((hidRetry[bond.peer]?.attempt ?? -1) + 1, 7)
                hidRetry[bond.peer] = (attempt, ContinuousClock.now.advanced(by: .seconds(1 << attempt)))
            }
            try? await adapter.disconnect(context.link)
        }
    }

    public func setAdminCallback(owner: UUID, enabled: Bool) {
        if enabled { adminCallbacks.insert(owner) }
        else { adminCallbacks.remove(owner) }
    }

    public func devicePolicyEffect(peer: BluetoothPeer) async -> BluetoothDevicePolicyEffect? {
        let identity = await store.bond(for: peer)?.peer ?? peer
        guard let services = remoteServices[identity] else { return nil }
        return await policy.effect(services: services)
    }

    private func protectedRemotePeers() async -> Set<BluetoothPeer> {
        let bonds = await store.bonds()
        let aliases = await store.aliasPeers()
        var protected = Set(bonds.map(\.peer)).union(aliases)
        for context in Array(connections.values) {
            let identity = await store.bond(for: context.link.peer)?.peer ?? context.link.peer
            protected.insert(identity)
        }
        return protected
    }

    private func clearRemoteDevice(_ peer: BluetoothPeer, notify: Bool) {
        remoteServices.removeValue(forKey: peer)
        policyEffects.removeValue(forKey: peer)
        observedDevices.removeValue(forKey: peer)
        lastDeviceEvents.removeValue(forKey: peer)
        lastSeen.removeValue(forKey: peer)
        if notify {
            for owner in deviceCallbacks { emit(.remoteDeviceCleared(peer), to: owner) }
        }
    }

    /// Floss retains recently seen devices for 30 seconds, along with bonded and connected peers.
    func expireRemoteDevices(now: ContinuousClock.Instant) async {
        let protected = await protectedRemotePeers()
        for (peer, seen) in lastSeen where !protected.contains(peer) && seen.duration(to: now) >= .seconds(30) {
            clearRemoteDevice(peer, notify: true)
        }
    }

    private func observeRemoteServices(peer: BluetoothPeer, services: [BluetoothUUID], replace: Bool = false) async {
        if remoteServices[peer] == nil, remoteServices.count >= 512 {
            let protected = await protectedRemotePeers()
            if let oldest = lastSeen.filter({ !protected.contains($0.key) }).min(by: { $0.value < $1.value })?.key {
                clearRemoteDevice(oldest, notify: true)
            } else if let oldest = lastSeen.min(by: { $0.value < $1.value })?.key {
                clearRemoteDevice(oldest, notify: false)
            }
        }
        lastSeen[peer] = .now
        let next = Set(services.map(\.bit128))
        if replace { remoteServices[peer] = next }
        else { remoteServices[peer, default: []].formUnion(next) }
        await updatePolicyEffect(peer: peer)
    }

    private func updatePolicyEffect(peer: BluetoothPeer) async {
        guard let services = remoteServices[peer] else { return }
        let effect = await policy.effect(services: services)
        guard effect != policyEffects[peer] else { return }
        policyEffects[peer] = effect
        for owner in adminCallbacks { emit(.devicePolicyEffectChanged(peer, effect), to: owner) }
    }

    /// Apply a policy change to existing system profile leases and discovery.
    public func applyAdminPolicy() async {
        let services = await policy.allowedServices()
        for owner in adminCallbacks { emit(.allowedServicesChanged(services), to: owner) }
        if !(await policy.isAllowed(.bit16(0x1812))) {
            for id in Array(connections.keys) {
                guard connections[id]?.hid != nil else { continue }
                try? await detachSystemHID(connection: id)
            }
        }
        try? await refreshHIDScan()
        for peer in Array(remoteServices.keys) { await updatePolicyEffect(peer: peer) }
    }

    private func refreshHIDScan() async throws {
        let bonds = await store.bonds()
        let allowed = await policy.isAllowed(.bit16(0x1812))
        hidScan = allowed && hidFactory != nil && bonds.contains { $0.systemHID == true && !suppressedHID.contains($0.peer) }
        try await applyScan()
    }

    private func autoConnectHID(_ peer: BluetoothPeer, identity: BluetoothPeer) async {
        defer { connectingHID.remove(identity) }
        guard await policy.isAllowed(.bit16(0x1812)), !suppressedHID.contains(identity) else { return }
        do {
            _ = try await connectSystemHID(peer, identity: identity)
        } catch {
            if !suppressedHID.contains(identity) {
                let attempt = min((hidRetry[identity]?.attempt ?? -1) + 1, 7)
                hidRetry[identity] = (attempt, ContinuousClock.now.advanced(by: .seconds(1 << attempt)))
            }
        }
    }

    private func connectSystemHID(_ peer: BluetoothPeer, identity: BluetoothPeer) async throws -> LELink {
        let link = try await connect(owner: systemOwner, peer: peer)
        do {
            guard !suppressedHID.contains(identity) else { throw BluetoothHostError.unauthorized }
            try await attachHID(link.identifier)
            hidRetry.removeValue(forKey: identity)
            return link
        } catch {
            try? await detachSystemHID(connection: link.identifier)
            throw error
        }
    }

    private func attachHID(_ id: UUID) async throws {
        guard await policy.isAllowed(.bit16(0x1812)), var context = connections[id], await context.security.security.encrypted, let hidFactory else { throw BluetoothHostError.unauthorized }
        if context.hid != nil { return }
        let identity = await store.bond(for: context.link.peer)?.peer ?? context.link.peer
        guard let latest = connections[id] else { throw BluetoothHostError.disconnected }
        if latest.hid != nil { return }
        context = latest
        guard !suppressedHID.contains(identity), attachingHID.insert(id).inserted else { throw BluetoothHostError.busy }
        defer { attachingHID.remove(id) }
        let profile = HOGPProfile(peer: context.link.peer, client: context.client, factory: hidFactory, subscriptions: context.remoteSubscriptions, owner: systemOwner)
        do { try await profile.connect() }
        catch {
            await context.remoteSubscriptions.unsubscribe(owner: systemOwner)
            throw error
        }
        guard await policy.isAllowed(.bit16(0x1812)), !suppressedHID.contains(identity) else {
            await profile.close()
            await context.remoteSubscriptions.unsubscribe(owner: systemOwner)
            throw BluetoothHostError.unauthorized
        }
        guard let current = connections[id] else { await profile.close(); throw BluetoothHostError.disconnected }
        context = current
        context.hid = profile
        context.owners.insert(systemOwner)
        connections[id] = context
        await notifyDeviceChange(context.link.peer)
        let owner = systemOwner
        Task { [weak self] in _ = try? await self?.monitorBattery(owner: owner, connection: id) }
    }

    private func receive(_ event: LEAdapterEvent) async {
        switch event {
        case .ready(let info): self.info = info; broadcast(.adapter(info))
        case .unavailable: await clear(); broadcast(.adapter(nil))
        case .advertisement(let received):
            let advertisement = advertisingCache.process(received)
            let bond = await store.bond(for: advertisement.peer)
            let identity = bond?.peer ?? advertisement.peer
            await observeRemoteServices(peer: identity, services: advertisement.serviceUUIDs)
            var observation = observedDevices[identity] ?? DeviceObservation()
            if let name = advertisement.localName { observation.name = name }
            if let appearance = try? AdvertisementElement.decode(advertisement.data).first(where: { $0.type == 0x19 && $0.value.count == 2 }) {
                observation.appearance = appearance.value.uint16(at: 0)
            }
            if let rssi = advertisement.rssi { observation.rssi = rssi }
            observedDevices[identity] = observation
            await notifyDeviceChange(identity)
            let key = AdvertisementCache.Key(advertisement)
            if !suspended {
                for id in Array(monitors.keys) {
                    guard var entry = monitors[id] else { continue }
                    let now = ContinuousClock.now
                    let lost = entry.monitor.expire(now: now)
                    let found = entry.monitor.observe(advertisement, identity: identity, now: now)
                    monitors[id] = entry
                    for report in lost { emit(.advertisementLost(id, report), to: entry.owner) }
                    if found { emit(.advertisementFound(id, advertisement), to: entry.owner) }
                }
            }
            for owner in Array(scans.keys) {
                guard var scan = scans[owner], scan.filter.matches(advertisement, identity: identity) else { continue }
                if scan.duplicates || scan.seen[key] != advertisement.data { emit(.advertisement(advertisement), to: owner) }
                if scan.seen.count >= 512, scan.seen[key] == nil { scan.seen.removeAll() }
                scan.seen[key] = advertisement.data
                scans[owner] = scan
            }
            if hidScan, let bond, bond.systemHID == true, !suppressedHID.contains(bond.peer),
               !connections.values.contains(where: { $0.link.peer == advertisement.peer || $0.link.peer == bond.peer }),
               hidRetry[bond.peer].map({ $0.deadline <= ContinuousClock.now }) ?? true,
               connectingHID.insert(bond.peer).inserted {
                Task { [weak self] in await self?.autoConnectHID(advertisement.peer, identity: bond.peer) }
            }
            let interested = backgroundConnections.keys.filter { owner in
                let peers = backgroundConnections[owner, default: []]
                guard peers.contains(identity) || peers.contains(advertisement.peer) else { return false }
                return !connections.values.contains { ($0.link.peer == identity || $0.link.peer == advertisement.peer) && $0.owners.contains(owner) }
            }
            if !interested.isEmpty, backgroundRetry[identity].map({ $0 <= ContinuousClock.now }) ?? true,
               backgroundConnecting.insert(identity).inserted {
                Task { [weak self] in await self?.connectBackground(advertisement.peer, identity: identity, owners: interested) }
            }
        case .connected(let link):
            do { _ = try ensureLink(link) } catch { try? await adapter.disconnect(link); return }
            let identity = await store.bond(for: link.peer)?.peer ?? link.peer
            await observeRemoteServices(peer: identity, services: [])
            for owner in connectionCallbacks { emit(.connectionObserved(link), to: owner) }
            if !link.central {
                for owner in Set(publishedServices.values) { addOwner(owner, to: link) }
                if info?.extendedAdvertising != true, let owner = advertiseOwner {
                    legacyAdvertising = nil
                    addOwner(owner, to: link)
                }
                if let owner = advertisingConnectionOwners.removeValue(forKey: link.handle) { addOwner(owner, to: link) }
            }
            await notifyDeviceChange(link.peer)
        case .linkUpdated(let link, let update):
            if var context = connections[link.identifier] {
                context.link = link
                connections[link.identifier] = context
                for owner in context.owners { emit(.linkUpdated(link.identifier, update), to: owner) }
            }
        case .disconnected(let link, let reason):
            if let context = connections.removeValue(forKey: link.identifier) {
                handles.removeValue(forKey: link.handle)
                advertisingConnectionOwners.removeValue(forKey: link.handle)
                batteryHandles.removeValue(forKey: link.identifier)
                reconnecting.removeValue(forKey: link.identifier)?.cancel()
                context.updates?.cancel()
                await context.bearer.close()
                await context.remoteSubscriptions.close()
                await context.security.close()
                await context.channels.close()
                for enhanced in context.enhanced.values { enhanced.receive.cancel(); enhanced.updates.cancel(); await enhanced.bearer.close() }
                channels = channels.filter { $0.value.connection != link.identifier }
                await context.hid?.close()
                for owner in context.owners { emit(.disconnected(link.identifier, reason), to: owner) }
                for owner in connectionCallbacks { emit(.disconnectionObserved(link, reason), to: owner) }
                await notifyDeviceChange(link.peer)
            }
        case .l2cap(let packet):
            guard let id = handles[packet.handle], let context = connections[id] else { return }
            if packet.channel == L2CAPChannel.attribute { await context.bearer.receive(packet.payload) }
            else if packet.channel == L2CAPChannel.securityManager { await context.security.receive(packet.payload) }
            else if packet.channel == L2CAPChannel.signaling { await signal(packet.payload, link: context.link, manager: context.channels) }
            else { _ = try? await context.channels.receive(channel: packet.channel, data: packet.payload) }
        case .hci(let event):
            let data = event.parameters
            if event.code == 0x3e, data.count == 6, data[0] == 0x12 {
                let handle = data[2]
                enabledAdvertisingSets.removeValue(forKey: handle)
                let linkHandle = data.uint16(at: 3)
                let isLegacy = await adapter.legacyAdvertisingHandle() == handle
                let owner = advertisingOwners[handle] ?? (isLegacy ? advertiseOwner : nil)
                if let owner {
                    if isLegacy { legacyAdvertising = nil }
                    if data[1] == 0, linkHandle <= 0x0eff {
                        if let id = handles[linkHandle], let context = connections[id] { addOwner(owner, to: context.link) }
                        else { advertisingConnectionOwners[linkHandle] = owner }
                    }
                    emit(.advertisingStopped(handle: handle, status: data[1], completedEvents: data[5]), to: owner)
                }
            } else if event.code == 0x3e, data.count == 13, data[0] == 0x05,
               let id = handles[data.uint16(at: 1) & 0x0fff], let context = connections[id] {
                await context.security.longTermKeyRequested(random: Data(data[3..<11]), ediv: data.uint16(at: 11))
            } else if event.code == 0x08, data.count == 4, let id = handles[data.uint16(at: 1) & 0x0fff], let context = connections[id] {
                await context.security.encryptionChanged(enabled: data[3] != 0, status: data[0])
            } else if event.code == 0x30, data.count == 3, let id = handles[data.uint16(at: 1) & 0x0fff], let context = connections[id] {
                await context.security.encryptionChanged(enabled: data[0] == 0, status: data[0])
            }
        }
    }

    private func signal(_ data: Data, link: LELink, manager: LECreditChannelManager) async {
        guard let commands = try? L2CAPSignal.decode(data) else { try? await adapter.disconnect(link); return }
        for command in commands {
            do {
                if try await manager.receive(command) { continue }
                let response: L2CAPSignal
                if command.code == 0x12, command.parameters.count == 8, link.central {
                    let intervalMin = command.parameters.uint16(at: 0), intervalMax = command.parameters.uint16(at: 2)
                    let latency = command.parameters.uint16(at: 4), timeout = command.parameters.uint16(at: 6)
                    let valid = intervalMin >= 6 && intervalMax <= 3200 && intervalMin <= intervalMax && latency <= 499 && timeout >= 10 && timeout <= 3200 && Int(timeout) * 4 > Int(intervalMax) * (Int(latency) + 1)
                    response = try L2CAPSignal(code: 0x13, identifier: command.identifier, parameters: Data(littleEndian: UInt16(valid ? 0 : 1)))
                    if valid { _ = try await adapter.controller.command(opcode: 0x2013, parameters: Data(littleEndian: link.handle) + command.parameters + Data(repeating: 0, count: 4)) }
                } else if command.code == 1 || command.code == 0x13 { continue }
                else { response = try L2CAPSignal(code: 1, identifier: command.identifier, parameters: Data([0, 0])) }
                try await adapter.send(link, channel: L2CAPChannel.signaling, payload: response.data)
            } catch { try? await adapter.disconnect(link) }
        }
    }

    private func clear() async {
        info = nil
        reportDiscoveryState()
        advertisingCache.clear()
        for id in Array(monitors.keys) { monitors[id]?.monitor.observations.removeAll() }
        backgroundConnecting.removeAll()
        for task in reconnecting.values { task.cancel() }
        reconnecting.removeAll()
        for (id, context) in connections {
            context.updates?.cancel()
            await context.bearer.close()
            await context.remoteSubscriptions.close()
            await context.security.close()
            await context.channels.close()
            for enhanced in context.enhanced.values { enhanced.receive.cancel(); enhanced.updates.cancel(); await enhanced.bearer.close() }
            await context.hid?.close()
            for owner in context.owners { emit(.disconnected(id, 0x16), to: owner) }
            for owner in connectionCallbacks { emit(.disconnectionObserved(context.link, 0x16), to: owner) }
        }
        let disconnectedPeers = Set(connections.values.map { $0.link.peer })
        connections.removeAll()
        for peer in disconnectedPeers { await notifyDeviceChange(peer) }
        channels.removeAll()
        handles.removeAll()
        advertiseOwner = nil
        advertisingOwners.removeAll()
        advertisingConnectionOwners.removeAll()
        enabledAdvertisingSets.removeAll(); enabledPeriodicSets.removeAll(); legacyAdvertising = nil
        batteryHandles.removeAll(); suspended = false
    }
}
