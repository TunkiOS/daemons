import Foundation
import Testing
import Bluetooth
import BluetoothGATT
@testable import BluetoothHost

private actor ATTLoopback {
    private var client: ATTBearer?
    private var server: ATTBearer?
    func install(client: ATTBearer, server: ATTBearer) { self.client = client; self.server = server }
    func toClient(_ data: Data) async { await client?.receive(data) }
    func toServer(_ data: Data) async { await server?.receive(data) }
}

@Test func gattDiscoveryAndConcurrentRoles() async throws {
    let local = try BluetoothPeer("01:02:03:04:05:06/public")
    let remote = try BluetoothPeer("11:12:13:14:15:16/random")
    let loopback = ATTLoopback()
    let database = LocalGATTDatabase()
    let clientDatabase = LocalGATTDatabase()
    let owner = UUID()
    let registration = try await database.register(owner: owner, service: GATTServiceDefinition(uuid: .bit16(0x180d), characteristics: [
        .init(uuid: .bit16(0x2a37), properties: 0x1a, permissions: 3, value: Data([1])),
        .init(uuid: .bit16(0x2a37), properties: 0x0a, permissions: 3, value: Data([2]))
    ]))
    let reverse = try await clientDatabase.register(owner: UUID(), service: .init(uuid: .bit16(0x180f), characteristics: [
        .init(uuid: .bit16(0x2a19), properties: 2, permissions: 1, value: Data([99]))
    ]))
    let a = ATTBearer(peer: remote, database: clientDatabase, transmit: { await loopback.toServer($0) }, terminate: {})
    let b = ATTBearer(peer: local, database: database, transmit: { await loopback.toClient($0) }, terminate: {})
    await loopback.install(client: a, server: b)
    let client = HostGATTClient(bearer: a)
    let serverClient = HostGATTClient(bearer: b)
    #expect(try await a.exchangeMTU() == 247)
    let services = try await client.services()
    #expect(services.count == 1)
    let chars = try await client.characteristics(in: services[0])
    #expect(chars.count == 2)
    #expect(chars[0].uuid == chars[1].uuid)
    #expect(chars[0].valueHandle != chars[1].valueHandle)
    async let first = client.read(handle: chars[0].valueHandle)
    async let other = serverClient.read(handle: reverse.characteristics[0])
    #expect(try await first == Data([1]))
    #expect(try await other == Data([99]))
    let long = Data((0..<500).map { UInt8(truncatingIfNeeded: $0) })
    try await client.write(handle: chars[1].valueHandle, value: long)
    #expect(try await client.read(handle: chars[1].valueHandle) == long)
    let writer = UUID(), otherWriter = UUID()
    try await client.beginReliableWrite(owner: writer)
    try await client.prepareReliableWrite(owner: writer, write: .init(handle: chars[0].valueHandle, value: Data([4])))
    #expect(try await client.read(handle: chars[0].valueHandle) == Data([1]))
    await #expect(throws: BluetoothHostError.unauthorized) {
        try await client.endReliableWrite(owner: otherWriter, execute: true)
    }
    await #expect(throws: BluetoothHostError.busy) {
        try await client.write(handle: chars[0].valueHandle, value: Data([8]))
    }
    try await client.endReliableWrite(owner: writer, execute: false)
    #expect(try await client.read(handle: chars[0].valueHandle) == Data([1]))
    try await client.beginReliableWrite(owner: writer)
    try await client.prepareReliableWrite(owner: writer, write: .init(handle: chars[0].valueHandle, value: Data([5])))
    try await client.prepareReliableWrite(owner: writer, write: .init(handle: chars[1].valueHandle, value: Data([6])))
    try await client.endReliableWrite(owner: writer, execute: true)
    #expect(try await client.read(handle: chars[0].valueHandle) == Data([5]))
    #expect(try await client.read(handle: chars[1].valueHandle) == Data([6]))
    try await client.beginReliableWrite(owner: writer)
    try await client.prepareReliableWrite(owner: writer, write: .init(handle: chars[0].valueHandle, value: Data([9])))
    await client.abandonReliableWrite(owner: writer)
    try await client.beginReliableWrite(owner: otherWriter)
    try await client.endReliableWrite(owner: otherWriter, execute: true)
    #expect(try await client.read(handle: chars[0].valueHandle) == Data([5]))
    let descriptors = try await client.descriptors(in: chars[0])
    let cccd = try #require(descriptors.first { $0.uuid == .bit16(0x2902) })
    try await client.subscribe(descriptor: cccd.handle, notifications: true, indications: false)
    let values = await a.updates()
    var iterator = values.makeAsyncIterator()
    try await b.notify(handle: registration.characteristics[0], value: Data([7]), confirm: false)
    #expect(await iterator.next()?.value == Data([7]))
    await a.close(); await b.close()
}

@Test func invalidAttributeReturnsATTError() async throws {
    let peer = try BluetoothPeer("01:02:03:04:05:06")
    let loopback = ATTLoopback()
    let a = ATTBearer(peer: peer, database: LocalGATTDatabase(), transmit: { await loopback.toServer($0) }, terminate: {})
    let b = ATTBearer(peer: peer, database: LocalGATTDatabase(), transmit: { await loopback.toClient($0) }, terminate: {})
    await loopback.install(client: a, server: b)
    let client = HostGATTClient(bearer: a)
    do {
        _ = try await client.read(handle: 99)
        Issue.record("Unallocated handle unexpectedly succeeded")
    } catch let error as ATTErrorResponse {
        #expect(error.error == .invalidHandle)
        #expect(error.attributeHandle == 99)
    }
    await a.close(); await b.close()
}

private actor SubscriptionWrites {
    var configurations: [UInt16] = []
    func record(_ configuration: UInt16) { configurations.append(configuration) }
}

@Test func remoteCCCDIsSharedAcrossClientLeases() async throws {
    let writes = SubscriptionWrites()
    let subscriptions = RemoteSubscriptions { _, configuration in await writes.record(configuration) }
    let characteristic = RemoteGATTCharacteristic(uuid: .bit16(0x2a37), declarationHandle: 1, valueHandle: 2, endHandle: 3, properties: 0x30)
    await subscriptions.remember(characteristic, descriptors: [.init(uuid: .bit16(0x2902), handle: 3)])
    let first = UUID(), second = UUID(), third = UUID()
    try await subscriptions.subscribe(owner: first, descriptor: 3, configuration: 1)
    try await subscriptions.subscribe(owner: second, descriptor: 3, configuration: 1)
    try await subscriptions.subscribe(owner: third, descriptor: 3, configuration: 2)
    #expect(await subscriptions.recipients(handle: 2) == [first, second, third])
    await subscriptions.unsubscribe(owner: first)
    #expect(await subscriptions.recipients(handle: 2) == [second, third])
    await subscriptions.unsubscribe(owner: second)
    try await subscriptions.subscribe(owner: third, descriptor: 3, configuration: 0)
    #expect(await subscriptions.recipients(handle: 2).isEmpty)
    #expect(await writes.configurations == [1, 3, 2, 0])
    await subscriptions.close()
}

@Test func automaticServiceChangedObservation() async throws {
    let peer = try BluetoothPeer("01:02:03:04:05:06")
    let database = LocalGATTDatabase()
    try await database.installSystemServices(name: "Test")
    let loopback = ATTLoopback()
    let clientBearer = ATTBearer(peer: peer, database: LocalGATTDatabase(), transmit: { await loopback.toServer($0) }, terminate: {})
    let serverBearer = ATTBearer(peer: peer, database: database, transmit: { await loopback.toClient($0) }, terminate: {})
    await loopback.install(client: clientBearer, server: serverBearer)
    let client = HostGATTClient(bearer: clientBearer)
    let subscriptions = RemoteSubscriptions { handle, configuration in
        try await client.write(handle: handle, value: Data([UInt8(truncatingIfNeeded: configuration), UInt8(configuration >> 8)]))
    }
    let service = try #require(try await client.services(uuid: .bit16(0x1801)).first)
    let owner = UUID()
    try await subscriptions.observeServiceChanged(owner: owner, service: service, client: client)
    let handle = try #require(await database.serviceChangedHandle())
    #expect(await subscriptions.isServiceChanged(handle: handle))
    #expect(await subscriptions.recipients(handle: handle) == [owner])
    var updates = await clientBearer.updates().makeAsyncIterator()
    _ = try await database.register(owner: UUID(), service: .init(uuid: .bit16(0x180d), characteristics: []))
    await serverBearer.databaseChanged()
    let indication = try #require(await updates.next())
    #expect(indication.handle == handle && indication.indication)
    await subscriptions.invalidate()
    #expect(await subscriptions.recipients(handle: handle).isEmpty)
    await clientBearer.close(); await serverBearer.close()
}

private actor RecordingHIDDevice: HIDDevice {
    var reports: [Data] = []
    var definition: HIDDeviceDefinition?
    var closed = false

    func configure(_ definition: HIDDeviceDefinition) { self.definition = definition }
    func input(report: Data) async throws { reports.append(report) }
    func close() async { closed = true }
}

@Test func hidProfileForwardsReportsAndSupportsAdministrativeAccess() async throws {
    let local = try BluetoothPeer("01:02:03:04:05:06")
    let remote = try BluetoothPeer("11:22:33:44:55:66")
    let loopback = ATTLoopback()
    let database = LocalGATTDatabase()
    let map = Data([0x05, 0x01, 0x09, 0x06])
    let registration = try await database.register(owner: UUID(), service: .init(uuid: .bit16(0x1812), characteristics: [
        .init(uuid: .bit16(0x2a4b), properties: 2, permissions: 1, value: map),
        .init(uuid: .bit16(0x2a4d), properties: 0x12, permissions: 1, value: Data([1]),
              descriptors: [.init(uuid: .bit16(0x2908), value: Data([1, 1]))]),
        .init(uuid: .bit16(0x2a4d), properties: 0x0a, permissions: 3, value: Data([2]),
              descriptors: [.init(uuid: .bit16(0x2908), value: Data([2, 2]))])
    ]))
    let a = ATTBearer(peer: remote, database: LocalGATTDatabase(), transmit: { await loopback.toServer($0) }, terminate: {})
    let b = ATTBearer(peer: local, database: database, transmit: { await loopback.toClient($0) }, terminate: {})
    await loopback.install(client: a, server: b)
    let recorder = RecordingHIDDevice()
    let profile = HOGPProfile(peer: remote, client: HostGATTClient(bearer: a)) { definition, _ in
        await recorder.configure(definition)
        return recorder
    }
    try await profile.connect()
    #expect(await recorder.definition?.reportMap == map)
    try await profile.value(.init(handle: registration.characteristics[1], value: Data([0x12]), indication: false))
    #expect(await recorder.reports == [Data([1, 0x12])])
    try await profile.value(.init(handle: registration.characteristics[1], value: Data([0x13]), indication: false), forwardInput: false)
    #expect(await recorder.reports == [Data([1, 0x12])])
    #expect(try await profile.readReport(service: 0, type: 2, id: 2) == Data([2]))
    try await profile.writeReport(service: 0, type: 2, id: 2, value: Data([7, 8]))
    #expect(try await profile.readReport(service: 0, type: 2, id: 2) == Data([7, 8]))
    await #expect(throws: BluetoothHostError.unsupported) {
        try await profile.writeReport(service: 0, type: 1, id: 1, value: Data([9]))
    }
    await profile.close()
    #expect(await recorder.closed)
    await a.close()
    await b.close()
}

@Test func fixedATTMTUChangesReachBothPeers() async throws {
    let peer = try BluetoothPeer("01:02:03:04:05:06")
    let loopback = ATTLoopback()
    let (clientUpdates, clientContinuation) = AsyncStream<UInt16>.makeStream()
    let (serverUpdates, serverContinuation) = AsyncStream<UInt16>.makeStream()
    let a = ATTBearer(peer: peer, database: LocalGATTDatabase(), preferredMTU: 200,
                      transmit: { await loopback.toServer($0) }, terminate: {},
                      mtuChanged: { clientContinuation.yield($0) })
    let b = ATTBearer(peer: peer, database: LocalGATTDatabase(), preferredMTU: 100,
                      transmit: { await loopback.toClient($0) }, terminate: {},
                      mtuChanged: { serverContinuation.yield($0) })
    await loopback.install(client: a, server: b)
    #expect(try await a.exchangeMTU() == 100)
    var clientEvents = clientUpdates.makeAsyncIterator(), serverEvents = serverUpdates.makeAsyncIterator()
    #expect(await clientEvents.next() == 100)
    #expect(await serverEvents.next() == 100)
    #expect(await b.mtu == 100)
    await a.close()
    await b.close()
    clientContinuation.finish()
    serverContinuation.finish()
}
