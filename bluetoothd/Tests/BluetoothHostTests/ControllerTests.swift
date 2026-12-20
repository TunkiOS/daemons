import Foundation
import Testing
import Bluetooth
import BluetoothGATT
@testable import BluetoothHost

private actor FakeController: HCITransport {
    var packets: [HCIPacket] = []
    var input: [HCIPacket] = []
    var waiter: CheckedContinuation<HCIPacket, any Error>?
    var opened = false
    var extended = false
    var privacy = false
    var connectionStatus: UInt8 = 0
    let identifier: UInt64
    let address: Data
    init(identifier: UInt64 = 42, address: Data = Data([6, 5, 4, 3, 2, 1])) { self.identifier = identifier; self.address = address }
    func useExtendedAdvertising(_ enabled: Bool) { extended = enabled }
    func usePrivacy(_ enabled: Bool) { privacy = enabled }
    func setConnectionStatus(_ status: UInt8) { connectionStatus = status }
    func open() async throws -> HCITransportInfo { opened = true; return .init(identifier: identifier, vendor: 1, product: 2, release: 3) }
    func receive() async throws -> HCIPacket {
        if !input.isEmpty { return input.removeFirst() }
        guard opened else { throw BluetoothHostError.disconnected }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }
    func send(_ packet: HCIPacket) async throws {
        packets.append(packet)
        switch packet {
        case .command(let bytes):
            let opcode = bytes.uint16(at: 0)
            let result: Data
            switch opcode {
            case 0x1001: result = Data([extended ? 9 : 6, 0, 0, 6, 0, 0, 0, 0])
            case 0x1009: result = address
            case 0x2003: result = Data([privacy ? 0x40 : 0, extended ? 0x10 : 0, 0, 0, 0, 0, 0, 0])
            case 0x201c: result = Data(littleEndian: UInt64(1) << 35 | UInt64(1) << 38 | UInt64(1) << 28)
            case 0x202a: result = Data([4])
            case 0x2002: result = Data([27, 0, 4])
            case 0x203a: result = Data([0x40, 0x06])
            case 0x203b: result = Data([4])
            case 0x200d, 0x2043:
                enqueue(.event(Data([0x0f, 4, 0, 1]) + Data(littleEndian: opcode)))
                let parameters = Data([1, connectionStatus, 1, 0, 0, 0, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11, 6, 0, 0, 0, 0xf4, 1, 0])
                enqueue(.event(Data([0x3e, UInt8(parameters.count)]) + parameters))
                return
            default: result = Data()
            }
            enqueue(.event(Data([0x0e, UInt8(4 + result.count), 1]) + Data(littleEndian: opcode) + Data([0]) + result))
        case .acl(let bytes):
            let handle = bytes.uint16(at: 0) & 0x0fff
            enqueue(.event(Data([0x13, 5, 1]) + Data(littleEndian: handle) + Data([1, 0])))
        default: break
        }
    }
    func enqueue(_ packet: HCIPacket) {
        if let waiter { self.waiter = nil; waiter.resume(returning: packet) }
        else { input.append(packet) }
    }
    func close() async { opened = false; waiter?.resume(throwing: BluetoothHostError.disconnected); waiter = nil }
}

@Test func schedulerAndACLReassembly() async throws {
    let fake = FakeController()
    let controller = HCIController(transport: fake)
    _ = try await controller.open()
    _ = try await controller.command(opcode: 0x0c03)
    try await controller.configureACL(length: 8, count: 1)
    let payload = Data(repeating: 0x12, count: 20)
    try await controller.sendL2CAP(handle: 1, channel: 4, payload: payload)
    let packets = await fake.packets.compactMap { packet -> Data? in if case .acl(let value) = packet { value } else { nil } }
    #expect(packets.count == 3)
    var reassembler = L2CAPReassembler()
    for (index, bytes) in packets.enumerated() {
        let result = try reassembler.receive(ACLPacket(data: bytes))
        if index == 2 { #expect(result?.payload == payload); #expect(result?.channel == 4) }
        else { #expect(result == nil) }
    }
    await controller.close()
}

@Test(arguments: [false, true]) func connectSuspendsAndRestoresScan(extended: Bool) async throws {
    let fake = FakeController()
    await fake.useExtendedAdvertising(extended)
    let adapter = LEAdapter(controller: HCIController(transport: fake))
    _ = try await adapter.open()
    try await adapter.setScan(enabled: true)
    let peer = try BluetoothPeer("11:22:33:44:55:66")
    let link = try await adapter.connect(peer)
    #expect(link.peer == peer)
    try await adapter.setScan(enabled: true)
    let commands = await fake.packets.compactMap { packet -> Data? in
        if case .command(let bytes) = packet { return bytes }
        return nil
    }
    let scanOpcode: UInt16 = extended ? 0x2042 : 0x200c
    let connectOpcode: UInt16 = extended ? 0x2043 : 0x200d
    let scanStates = commands.filter { $0.uint16(at: 0) == scanOpcode }.map { $0[3] }
    #expect(scanStates == [1, 0, 1])
    let create = try #require(commands.first { $0.uint16(at: 0) == connectOpcode })
    #expect(create[2] == (extended ? 26 : 25))
    await adapter.close()
}

@Test func registryKeepsStableAdapterSelectionAcrossReplug() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let settings = directory.appendingPathComponent("adapters.json")
    let registry = try BluetoothAdapterRegistry(settingsURL: settings) { id in
        let address = Data([id == 1 ? 1 : 2, 0, 0, 0, 0, 0])
        let adapter = LEAdapter(controller: HCIController(transport: FakeController(identifier: id, address: address)))
        _ = try await adapter.open()
        let store = try BondStore(path: directory.appendingPathComponent("bond-\(id).json"))
        let host = BluetoothHost(adapter: adapter, store: store)
        try await host.adoptOpenedController()
        return host
    }
    await registry.refresh(transportIDs: [1, 2])
    let first = try #require(await registry.snapshot().first { $0.info.transport.identifier == 1 })
    let second = try #require(await registry.snapshot().first { $0.info.transport.identifier == 2 })
    #expect(first.isDefault && first.ready && second.ready)
    try await registry.setDefault(second.identifier)
    #expect(await registry.defaultIdentifier() == second.identifier)
    try await registry.setEnabled(false, identifier: second.identifier)
    #expect(await registry.host(for: second.identifier) == nil)
    #expect(await registry.defaultIdentifier() == first.identifier)
    await registry.refresh(transportIDs: [1])
    await registry.refresh(transportIDs: [1, 3])
    let replugged = try #require(await registry.snapshot().first { $0.identifier == second.identifier })
    #expect(replugged.available && !replugged.enabled && !replugged.ready)
    #expect(replugged.info.transport.identifier == 3)
    try await registry.setEnabled(true, identifier: second.identifier)
    #expect(await registry.defaultIdentifier() == second.identifier)
    #expect(await registry.host(for: second.identifier) != nil)
    await registry.close()
}

@Test func suspendRetainsScanAdvertisingAndBatteryProviderLeases() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let fake = FakeController()
    let host = BluetoothHost(adapter: LEAdapter(controller: HCIController(transport: fake)),
                             store: try BondStore(path: directory.appendingPathComponent("keys.json")))
    _ = try await host.open()
    let owner = UUID()
    try await host.startScan(owner: owner)
    try await host.advertise(owner: owner, data: Data([2, 1, 6]))
    #expect(await host.scanSuspended() == false)
    try await host.suspend()
    #expect(await host.scanSuspended() == true)
    try await host.resume()
    #expect(await host.scanSuspended() == false)
    let commands = await fake.packets.compactMap { packet -> Data? in
        if case .command(let bytes) = packet { return bytes }
        return nil
    }
    #expect(commands.filter { $0.uint16(at: 0) == 0x200c }.map { $0[3] } == [1,0,1])
    #expect(commands.filter { $0.uint16(at: 0) == 0x200a }.map { $0[3] } == [1,0,1])
    let peer = try BluetoothPeer("10:20:30:40:50:60")
    try await host.reportBattery(owner: owner, peer: peer, source: "provider", percentage: 59)
    #expect(await host.batteryInfo(peer: peer).first?.percentage == 59)
    await host.unregister(owner)
    #expect(await host.batteryInfo(peer: peer).isEmpty)
    await host.close()
}

@Test func controllerLinkUpdateEvents() throws {
    let parameters = try HCIEvent(data: Data([0x3e, 10, 0x03, 0, 1, 0, 24, 0, 2, 0, 200, 0]))
    let connection = try #require(LELinkUpdate.decode(parameters))
    #expect(connection.handle == 1)
    #expect(connection.update == .parameters(status: 0, interval: 24, latency: 2, timeout: 200))
    let phy = try HCIEvent(data: Data([0x3e, 6, 0x0c, 0, 1, 0, 2, 2]))
    #expect(LELinkUpdate.decode(phy)?.update == .phy(status: 0, tx: 2, rx: 2))
    let length = try HCIEvent(data: Data([0x3e, 11, 0x07, 1, 0, 251, 0, 0x48, 0x08, 251, 0, 0x48, 0x08]))
    #expect(LELinkUpdate.decode(length)?.update == .dataLength(txOctets: 251, txTime: 2120, rxOctets: 251, rxTime: 2120))
    let subrate = try HCIEvent(data: Data([0x3e, 12, 0x23, 0, 1, 0, 2, 0, 3, 0, 4, 0, 200, 0]))
    #expect(LELinkUpdate.decode(subrate)?.update == .subrate(status: 0, factor: 2, latency: 3, continuation: 4, timeout: 200))
    let malformed = try HCIEvent(data: Data([0x3e, 3, 0x03, 0, 1]))
    #expect(LELinkUpdate.decode(malformed) == nil)
}

@Test func batteryProviderLifecycle() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let host = BluetoothHost(adapter: LEAdapter(controller: HCIController(transport: FakeController())),
                             store: try BondStore(path: directory.appendingPathComponent("keys.json")))
    let provider = UUID(), observer = UUID(), otherProvider = UUID()
    let peer = try BluetoothPeer("10:20:30:40:50:60")
    let providerStream = await host.register(provider)
    let observerStream = await host.register(observer)
    var providerEvents = providerStream.makeAsyncIterator()
    var observerEvents = observerStream.makeAsyncIterator()
    _ = await providerEvents.next()
    _ = await providerEvents.next()
    _ = await observerEvents.next()
    _ = await observerEvents.next()

    await host.registerBatteryProvider(owner: provider)
    await host.setBatteryCallback(owner: observer, enabled: true)
    #expect(await host.batteryInfo(peer: peer).isEmpty)
    guard case .refreshBatteryInfo? = await providerEvents.next() else {
        Issue.record("Provider did not receive refresh request")
        return
    }
    try await host.reportBattery(owner: provider, peer: peer, source: "headset", percentage: 70)
    guard case .batteryInfoChanged(let identity, let readings)? = await observerEvents.next() else {
        Issue.record("Observer did not receive battery update")
        return
    }
    #expect(identity == peer && readings.map(\.percentage) == [70])

    try await host.reportBattery(owner: otherProvider, peer: peer, source: "case", percentage: 50)
    _ = await observerEvents.next()
    await host.removeBatteryInfo(owner: otherProvider, peer: peer, source: "headset")
    #expect(await host.batteryInfo(peer: peer).count == 2)
    await host.removeBatteryInfo(owner: provider, peer: peer, source: "headset")
    guard case .batteryInfoChanged(_, let remaining)? = await observerEvents.next() else {
        Issue.record("Observer did not receive removal")
        return
    }
    #expect(remaining.map(\.percentage) == [50])
    await host.unregisterBatteryProvider(owner: otherProvider)
    guard case .batteryInfoChanged(_, let empty)? = await observerEvents.next() else {
        Issue.record("Observer did not receive provider removal")
        return
    }
    #expect(empty.isEmpty)
    await host.unregister(provider)
    await host.unregister(observer)
}

@Test func adminPolicyPersistsAndBlocksSystemHID() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("policy.json")
    let policy = try BluetoothAdminPolicy(path: path)
    #expect(await policy.isAllowed(.bit16(0x1812)))
    #expect(try await policy.setAllowedServices([.bit16(0x180f), .bit16(0x180f).bit128]))
    #expect(await policy.allowedServices().count == 1)
    let reloaded = try BluetoothAdminPolicy(path: path)
    #expect(await reloaded.isAllowed(.bit16(0x180f)))
    #expect(!(await reloaded.isAllowed(.bit16(0x1812))))

    let fake = FakeController()
    let host = BluetoothHost(adapter: LEAdapter(controller: HCIController(transport: fake)),
                             store: try BondStore(path: directory.appendingPathComponent("keys.json")), policy: reloaded)
    _ = try await host.open()
    let owner = UUID()
    let stream = await host.register(owner)
    await host.setAdminCallback(owner: owner, enabled: true)
    let peer = try BluetoothPeer("11:22:33:44:55:66")
    let options = PairingOptions { _ in .reject }
    await #expect(throws: BluetoothHostError.unauthorized) {
        _ = try await host.pair(owner: owner, peer: peer, options: options, systemHID: true)
    }
    let report = Data([0x02, 1, 0, 0, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11, 4, 3, 3, 0x12, 0x18, 0xd0])
    await fake.enqueue(.event(Data([0x3e, UInt8(report.count)]) + report))
    var observed = false
    var iterator = stream.makeAsyncIterator()
    while let event = await iterator.next() {
        if case .devicePolicyEffectChanged(let identity, let effect) = event {
            #expect(identity == peer && effect.affected)
            #expect(effect.blockedServices == [.bit16(0x1812).bit128])
            observed = true
            break
        }
    }
    #expect(observed)
    #expect(await host.devicePolicyEffect(peer: peer)?.affected == true)
    #expect(try await reloaded.setAllowedServices([]))
    await host.applyAdminPolicy()
    #expect(await host.devicePolicyEffect(peer: peer)?.affected == false)
    #expect(await reloaded.allowedServices().isEmpty)
    await host.unregister(owner)
    await host.close()
}

@Test func advertisementMonitorHysteresisAndExpiry() throws {
    let peer = try BluetoothPeer("11:22:33:44:55:66")
    let pattern = try LEAdvertisementPattern(type: 0xff, offset: 2, content: Data([0xAB]))
    var monitor = try AdvertisementMonitor(filter: LEScanFilter(), patterns: [pattern],
                                           highThreshold: -60, lowThreshold: -80, timeout: 2, samplingPeriod: 100)
    let now = ContinuousClock.now
    func report(_ rssi: Int8, pattern: UInt8 = 0xab) -> Advertisement {
        Advertisement(peer: peer, eventType: 0, rssi: rssi, data: Data([4, 0xff, 0x4c, 0, pattern]))
    }
    let mismatched = monitor.observe(report(-50, pattern: 0xcd), identity: peer, now: now)
    let belowHigh = monitor.observe(report(-65), identity: peer, now: now)
    let found = monitor.observe(report(-55), identity: peer, now: now)
    let retained = monitor.observe(report(-75), identity: peer, now: now.advanced(by: .seconds(1)))
    let belowLow = monitor.observe(report(-90), identity: peer, now: now.advanced(by: .seconds(2)))
    #expect(!mismatched && !belowHigh && found && !retained && !belowLow)
    let beforeTimeout = monitor.expire(now: now.advanced(by: .milliseconds(2999)))
    let expired = monitor.expire(now: now.advanced(by: .seconds(3)))
    #expect(beforeTimeout.isEmpty && expired == [report(-90)])
    let rediscovered = monitor.observe(report(-55), identity: peer, now: now.advanced(by: .seconds(4)))
    #expect(rediscovered)
    monitor.resume(now: now.advanced(by: .seconds(20)))
    let afterResume = monitor.expire(now: now.advanced(by: .seconds(21)))
    let expiredAfterResume = monitor.expire(now: now.advanced(by: .seconds(22)))
    #expect(afterResume.isEmpty && expiredAfterResume == [report(-55)])
}

@Test func advertisementMonitorOwnsIndependentScanLease() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let fake = FakeController()
    let host = BluetoothHost(adapter: LEAdapter(controller: HCIController(transport: fake)),
                             store: try BondStore(path: directory.appendingPathComponent("keys.json")))
    _ = try await host.open()
    let first = UUID(), second = UUID()
    let filter = try LEScanFilter()
    let id = try await host.startAdvertisementMonitor(owner: first, filter: filter, patterns: [], active: true,
                                                      highThreshold: -60, lowThreshold: -80, timeout: 2, samplingPeriod: 0)
    let stream = await host.register(first)
    let other = try await host.startAdvertisementMonitor(owner: second, filter: filter, patterns: [], active: true,
                                                         highThreshold: -30, lowThreshold: -60, timeout: 2, samplingPeriod: 0)
    await #expect(throws: BluetoothHostError.invalidHandle) {
        try await host.stopAdvertisementMonitor(owner: second, id: id)
    }
    let report = Data([0x02, 1, 0, 0, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11, 4, 3, 3, 0x12, 0x18, 0xd0])
    await fake.enqueue(.event(Data([0x3e, UInt8(report.count)]) + report))
    var iterator = stream.makeAsyncIterator()
    while let event = await iterator.next() {
        if case .advertisementFound(let monitor, let advertisement) = event {
            #expect(monitor == id && advertisement.rssi == -48)
            break
        }
    }
    try await host.stopAdvertisementMonitor(owner: first, id: id)
    try await host.stopAdvertisementMonitor(owner: second, id: other)
    let commands = await fake.packets.compactMap { packet -> Data? in
        if case .command(let bytes) = packet, bytes.uint16(at: 0) == 0x200c { return bytes }
        return nil
    }
    #expect(commands.map { $0[3] } == [1, 0])
    await host.unregister(first)
    await host.close()
}

@Test func localNameAndRemoteDevicePropertiesPersist() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("keys.json")
    let store = try BondStore(path: file)
    let fake = FakeController()
    let host = BluetoothHost(adapter: LEAdapter(controller: HCIController(transport: fake)), store: store)
    _ = try await host.open()
    let peer = try BluetoothPeer("11:22:33:44:55:66")
    let owner = UUID()
    let stream = await host.register(owner)
    await host.setDeviceCallback(owner: owner, enabled: true)
    try await host.setLocalName("Bluetooth Test")
    let gap = await host.database.attributes(start: 1, end: 0xffff)
    let nameAttribute = try #require(gap.first { $0.uuid == .bit16(0x2a00) })
    let data = try await host.database.read(peer: peer, handle: nameAttribute.handle, offset: 0, maximumLength: 248,
                                            security: LinkSecurity())
    #expect(String(data: data, encoding: .utf8) == "Bluetooth Test")
    let advertisement = Data([3, 3, 0x12, 0x18, 5, 9, 0x54, 0x65, 0x73, 0x74, 3, 0x19, 0xc1, 0x03])
    let report = Data([0x02, 1, 0, 0, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11, UInt8(advertisement.count)]) + advertisement + Data([0xd0])
    await fake.enqueue(.event(Data([0x3e, UInt8(report.count)]) + report))
    var iterator = stream.makeAsyncIterator()
    var received = false
    while let event = await iterator.next() {
        if case .remoteDeviceChanged(let device) = event {
            #expect(device.peer == peer && device.name == "Test" && device.appearance == 0x03c1)
            #expect(device.rssi == -48 && device.wakeAllowed)
            received = true
            break
        }
    }
    #expect(received)
    try await host.setRemoteAlias(peer: peer, alias: "Keyboard")
    let devices = await host.remoteDevices()
    #expect(devices.count == 1 && devices.first?.alias == "Keyboard")
    try await host.setTabletMode(true)
    #expect(!(await host.remoteDevice(peer: peer).wakeAllowed))
    try await host.setTabletMode(false)
    #expect(await host.remoteDevice(peer: peer).wakeAllowed)
    let reopened = try BondStore(path: file)
    #expect(await reopened.localName() == "Bluetooth Test")
    #expect(await reopened.alias(for: peer) == "Keyboard")
    try await host.setRemoteAlias(peer: peer, alias: nil)
    #expect(await store.alias(for: peer) == nil)
    await host.unregister(owner)
    await host.close()
}

@Test func timedDiscoveryExpiresOnlyItsOwnLease() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let fake = FakeController()
    let host = BluetoothHost(adapter: LEAdapter(controller: HCIController(transport: fake)),
                             store: try BondStore(path: directory.appendingPathComponent("keys.json")))
    _ = try await host.open()
    let timed = UUID(), indefinite = UUID()
    let stream = await host.register(timed)
    try await host.startScan(owner: indefinite)
    try await host.startScan(owner: timed, filter: LEScanFilter(), duplicates: false, active: true, durationMilliseconds: 100)
    let initial = await host.discoveryStatus(owner: timed)
    #expect(initial.discovering && initial.ownerActive && initial.remainingMilliseconds != nil)
    var iterator = stream.makeAsyncIterator()
    while let event = await iterator.next() {
        if case .discoveryFinished = event { break }
    }
    let expired = await host.discoveryStatus(owner: timed)
    #expect(expired.discovering && !expired.ownerActive && expired.remainingMilliseconds == nil)
    #expect(await host.discoveryStatus(owner: indefinite).ownerActive)
    try await host.stopScan(owner: indefinite)
    #expect(!(await host.discoveryStatus(owner: timed).discovering))
    let commands = await fake.packets.compactMap { packet -> Data? in
        if case .command(let bytes) = packet, bytes.uint16(at: 0) == 0x200c { return bytes }
        return nil
    }
    #expect(commands.map { $0[3] } == [1, 0])
    await host.unregister(timed)
    await host.close()
}

@Test func advertisingAddressRespectsControllerPrivacyAndOwnership() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let fake = FakeController()
    await fake.useExtendedAdvertising(true)
    await fake.usePrivacy(true)
    let host = BluetoothHost(adapter: LEAdapter(controller: HCIController(transport: fake)),
                             store: try BondStore(path: directory.appendingPathComponent("keys.json")))
    _ = try await host.open()
    let owner = UUID()
    let publicSet = try await host.createAdvertisingSet(owner: owner, parameters: .init(), data: Data(), scanResponse: Data())
    #expect(try await host.advertisingAddress(owner: owner, handle: publicSet) == BluetoothPeer("01:02:03:04:05:06"))
    await #expect(throws: BluetoothHostError.unauthorized) {
        _ = try await host.advertisingAddress(owner: UUID(), handle: publicSet)
    }
    try await host.configurePrivacy(enabled: true)
    let privateSet = try await host.createAdvertisingSet(owner: owner, parameters: .init(), data: Data(), scanResponse: Data())
    #expect(try await host.advertisingAddress(owner: owner, handle: privateSet) == nil)
    // The controller still uses the public address for the previously configured set.
    #expect(try await host.advertisingAddress(owner: owner, handle: publicSet) != nil)
    try await host.updateAdvertisingParameters(owner: owner, handle: publicSet, parameters: .init())
    #expect(try await host.advertisingAddress(owner: owner, handle: publicSet) == nil)
    try await host.removeAdvertisingSet(owner: owner, handle: privateSet)
    try await host.removeAdvertisingSet(owner: owner, handle: publicSet)
    await host.close()
}

private final class LogRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ message: String) { lock.lock(); defer { lock.unlock() }; storage.append(message) }
    var messages: [String] { lock.lock(); defer { lock.unlock() }; return storage }
}

@Test func bluetoothLogLevelControlsDebugAndSeverity() {
    let recorder = LogRecorder()
    let logger = BluetoothLogging(output: recorder.append)
    logger.log(.debug, "hidden")
    logger.log(.info, "ready")
    logger.setLevel(.warning)
    logger.log(.info, "hidden")
    logger.log(.error, "warning level")
    logger.setDebug(true)
    logger.log(.debug, "debug")
    logger.setDebug(false)
    #expect(logger.level == .warning)
    logger.log(.debug, "hidden")
    logger.log(.warning, "warning")
    #expect(recorder.messages == ["ready", "warning level", "debug", "warning"])
}

@Test func remoteDiscoveryFreshnessClearsUnbondedDevices() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let fake = FakeController()
    let host = BluetoothHost(adapter: LEAdapter(controller: HCIController(transport: fake)),
                             store: try BondStore(path: directory.appendingPathComponent("keys.json")))
    _ = try await host.open()
    let owner = UUID()
    let stream = await host.register(owner)
    await host.setDeviceCallback(owner: owner, enabled: true)
    let peer = try BluetoothPeer("11:22:33:44:55:66")
    let report = Data([0x02, 1, 0, 0, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11, 4, 3, 3, 0x12, 0x18, 0xd0])
    await fake.enqueue(.event(Data([0x3e, UInt8(report.count)]) + report))
    var iterator = stream.makeAsyncIterator()
    while let event = await iterator.next() {
        if case .remoteDeviceChanged(let device) = event {
            #expect(device.peer == peer)
            break
        }
    }
    #expect(await host.remoteDevices().count == 1)
    await host.expireRemoteDevices(now: .now.advanced(by: .seconds(31)))
    guard case .remoteDeviceCleared(let cleared)? = await iterator.next() else {
        Issue.record("Missing device freshness event")
        return
    }
    let remaining = await host.remoteDevices()
    #expect(cleared == peer && remaining.isEmpty)
    await host.unregister(owner)
    await host.close()
}

@Test func connectionObserverReceivesPhysicalLinkAndFailureEvents() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let fake = FakeController()
    let host = BluetoothHost(adapter: LEAdapter(controller: HCIController(transport: fake)),
                             store: try BondStore(path: directory.appendingPathComponent("keys.json")))
    _ = try await host.open()
    let observer = UUID(), client = UUID()
    let stream = await host.register(observer)
    await host.setConnectionCallback(owner: observer, enabled: true)
    let peer = try BluetoothPeer("11:22:33:44:55:66")
    await fake.setConnectionStatus(0x3e)
    await #expect(throws: BluetoothHostError.controllerStatus(0x3e)) {
        _ = try await host.connect(owner: client, peer: peer)
    }
    var iterator = stream.makeAsyncIterator()
    while let event = await iterator.next() {
        if case .connectionFailed(let device, let error) = event {
            #expect(device == peer && error as? BluetoothHostError == .controllerStatus(0x3e))
            break
        }
    }
    await fake.setConnectionStatus(0)
    let link = try await host.connect(owner: client, peer: peer)
    guard case .connectionObserved(let observed)? = await iterator.next() else {
        Issue.record("Missing connection observer event")
        return
    }
    #expect(observed.identifier == link.identifier && observed.peer == peer)
    try await host.disconnect(owner: client, connection: link.identifier)
    await fake.enqueue(.event(Data([0x05, 4, 0, 1, 0, 0x13])))
    guard case .disconnectionObserved(let disconnected, let reason)? = await iterator.next() else {
        Issue.record("Missing disconnection observer event")
        return
    }
    #expect(disconnected.identifier == link.identifier && reason == 0x13)
    await host.unregister(observer)
    await host.close()
}

@Test func manualHIDDisconnectPausesAutomaticReconnect() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try BondStore(path: directory.appendingPathComponent("keys.json"))
    let peer = try BluetoothPeer("11:22:33:44:55:66")
    var bond = BluetoothBond(peer: peer)
    bond.systemHID = true
    try await store.save(bond, replacing: false)
    let fake = FakeController()
    let host = BluetoothHost(adapter: LEAdapter(controller: HCIController(transport: fake)), store: store) { _, _ in
        throw BluetoothHostError.unsupported
    }
    _ = try await host.open()
    try await host.disconnectHIDProfile(peer: peer)
    let commands = await fake.packets.compactMap { packet -> Data? in
        if case .command(let bytes) = packet, bytes.uint16(at: 0) == 0x200c { return bytes }
        return nil
    }
    #expect(commands.map { $0[3] } == [1, 0])
    #expect(await store.bond(for: peer)?.systemHID == true)
    await host.close()
}

@Test func clearServicesRemovesOnlyTheRequestingOwnersDatabase() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let host = BluetoothHost(adapter: LEAdapter(controller: HCIController(transport: FakeController())),
                             store: try BondStore(path: directory.appendingPathComponent("keys.json")))
    let info = try await host.open()
    #expect(info.supportedRoles == ["central", "peripheral", "centralPeripheral"])
    let first = UUID(), second = UUID()
    let included = try await host.publish(owner: first, service: .init(uuid: .bit16(0x180f), primary: false, characteristics: []))
    let parent = try await host.publish(owner: first, service: .init(uuid: .bit16(0x180d), characteristics: [], includedServices: [included.handle]))
    let other = try await host.publish(owner: second, service: .init(uuid: .bit16(0x181a), characteristics: []))
    #expect(await host.database.serviceUUIDs().contains(BluetoothUUID.bit16(0x180d).bit128))
    try await host.clearServices(owner: first)
    let attributes = await host.database.attributes(start: 1, end: 0xffff)
    #expect(!attributes.contains { $0.handle == included.handle || $0.handle == parent.handle })
    #expect(attributes.contains { $0.handle == other.handle })
    try await host.clearServices(owner: second)
    await host.close()
}

@Test func dynamicLEChannelPSMsAreOwnedAndReusable() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let host = BluetoothHost(adapter: LEAdapter(controller: HCIController(transport: FakeController())),
                             store: try BondStore(path: directory.appendingPathComponent("keys.json")))
    let first = UUID(), second = UUID()
    let allocated = try await host.publishChannel(owner: first, secure: true)
    let next = try await host.publishChannel(owner: second, secure: false)
    #expect(allocated == 0x80 && next == 0x81)
    await #expect(throws: BluetoothHostError.unauthorized) {
        try await host.unlistenChannel(owner: second, psm: allocated)
    }
    try await host.unlistenChannel(owner: first, psm: allocated)
    #expect(try await host.publishChannel(owner: second, secure: false) == allocated)
    await host.unregister(second)
}

@Test func manualChannelAcceptanceIsOwnedByTheListener() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let host = BluetoothHost(adapter: LEAdapter(controller: HCIController(transport: FakeController())),
                             store: try BondStore(path: directory.appendingPathComponent("keys.json")))
    let owner = UUID(), other = UUID()
    let psm = try await host.publishChannel(owner: owner, secure: false)
    await #expect(throws: BluetoothHostError.unauthorized) {
        try await host.setChannelAcceptance(owner: other, psm: psm, manual: true)
    }
    try await host.setChannelAcceptance(owner: owner, psm: psm, manual: true)
    // No incoming request is pending, so neither session may answer.
    await #expect(throws: BluetoothHostError.unauthorized) {
        try await host.answerChannel(owner: owner, channel: UUID(), accepted: true)
    }
    await host.unregister(owner)
}

@Test func idleRemoteDeviceIsNotConnecting() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let host = BluetoothHost(adapter: LEAdapter(controller: HCIController(transport: FakeController())),
                             store: try BondStore(path: directory.appendingPathComponent("keys.json")))
    let device = await host.remoteDevice(peer: try BluetoothPeer("11:22:33:44:55:66"))
    #expect(!device.connected && !device.connecting)
}
