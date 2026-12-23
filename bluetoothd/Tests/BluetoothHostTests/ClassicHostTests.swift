import Foundation
import Testing
import Bluetooth
@testable import BluetoothHost

private let device = BluetoothAddress(rawValue: "AA:BB:CC:DD:EE:01")!
private let other = BluetoothAddress(rawValue: "AA:BB:CC:DD:EE:02")!
private let handle: UInt16 = 0x20

/// A record of a serial port on an RFCOMM channel.
func serialRecord(_ service: UInt16 = 0x1101, channel: UInt8) -> ServiceRecord {
    ServiceRecord(attributes: [1: .sequence([.service(service)]), 4: .sequence([.sequence([.service(0x0100)]), .sequence([.service(0x0003), .unsigned(Data([channel]))])]),
                               5: .sequence([.service(0x1002)])])
}

private func eventually(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<500 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}

private struct Bench {
    let fixture: ClassicFixture
    let store: BondStore
    let policy = BluetoothAdminPolicy()
    let host: ClassicHost
    let discovery: ServiceDiscovery
    var fake: ClassicController { fixture.fake }

    init(idle: Duration = .seconds(30)) async throws {
        fixture = try await ClassicFixture()
        store = try BondStore(path: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("keys"))
        let security = ClassicSecurity(adapter: fixture.classic, store: store), l2cap = ClassicL2CAP(adapter: fixture.classic, security: security)
        discovery = ServiceDiscovery(l2cap: l2cap)
        let rfcomm = RFCOMM(l2cap: l2cap)
        host = ClassicHost(adapter: fixture.classic, security: security, l2cap: l2cap, discovery: discovery, rfcomm: rfcomm, store: store, policy: policy, idle: idle)
        await security.open()
        await l2cap.open()
        try await discovery.open()
        try await rfcomm.open()
        let id = UUID()
        var events = await host.register(id).makeAsyncIterator()
        await host.observe(owner: id, enabled: true, allDevices: true)
        await host.open()
        // The controller is told of once the host has set its name.
        guard case .controllerChanged(.some)? = await events.next() else { throw BluetoothHostError.unavailable }
        #expect(await fixture.fake.sent(0x0c13).count == 1)
        await host.unregister(id)
    }
    func client(observes: Bool = false, all: Bool = false) async -> (id: UUID, events: AsyncStream<ClassicHostEvent>.Iterator) {
        let id = UUID(), events = await host.register(id)
        if observes { await host.observe(owner: id, enabled: true, allDevices: all) }
        return (id, events.makeAsyncIterator())
    }
    func connect(_ id: UUID, _ address: BluetoothAddress = device) async throws {
        let host = host, count = await fake.sent(0x0405).count
        let connecting = Task { try await host.connect(owner: id, address) }
        _ = try await fixture.wait(0x0405, count: count + 1)
        await fake.connected(address, handle: handle)
        try await connecting.value
    }
    func disconnected() async { await fake.event(0x05, Data([0]) + Data(littleEndian: handle) + Data([0x13])) }
    /// Both computers, connected, so that this one can use the other's services.
    func join(_ there: Bench) async throws {
        await fake.completePackets(to: there.fake)
        await there.fake.completePackets(to: fake)
        await there.fake.request(device)
        _ = try await there.fixture.wait(0x0409)
        await there.fake.connected(device, handle: handle)
        #expect(await eventually { await there.fixture.classic.connectedLinks().count == 1 })
    }
}

@Suite(.timeLimit(.minutes(1))) struct ClassicHostTests {
    @Test func clientsShareAnInquiry() async throws {
        let bench = try await Bench(), host = bench.host
        var first = await bench.client(), second = await bench.client()
        try await host.startInquiry(owner: first.id)
        try await host.startInquiry(owner: second.id)
        #expect(await bench.fake.sent(0x0401).count == 1)
        await bench.fake.event(0x22, Data([1]) + Data(device.littleEndian) + Data([1, 0, 0x04, 0x04, 0x24, 0, 0, UInt8(bitPattern: -40)]))
        guard case .deviceFound(let found)? = await first.events.next(), case .deviceFound? = await second.events.next() else { Issue.record("Nothing was found"); return }
        #expect(found.address == device && found.deviceClass == 0x240404 && found.rssi == -40 && !found.paired && !found.connected)
        await host.stopInquiry(owner: first.id)
        #expect(await bench.fake.sent(0x0402).isEmpty)
        // One that ends takes its inquiry along.
        await host.unregister(second.id)
        #expect(await bench.fake.sent(0x0402).count == 1)

        try await host.startInquiry(owner: first.id, duration: .milliseconds(30))
        guard case .inquiryFinished(nil)? = await first.events.next() else { Issue.record("The inquiry didn't end"); return }
        _ = try await bench.fixture.wait(0x0402, count: 2)
        await #expect(throws: BluetoothHostError.invalidParameter) { try await host.startInquiry(owner: first.id, duration: .zero) }
    }

    @Test func aConnectionLastsWhileAClientWantsIt() async throws {
        let bench = try await Bench(), host = bench.host
        let first = await bench.client().id, second = await bench.client().id
        try await bench.connect(first)
        try await host.connect(owner: second, device)
        #expect(await bench.fake.sent(0x0405).count == 1)
        try await host.disconnect(owner: first, device)
        #expect(await bench.fake.sent(0x0406).isEmpty)
        await #expect(throws: BluetoothHostError.disconnected) { try await host.disconnect(owner: first, device) }
        let leaving = Task { try await host.disconnect(owner: second, device) }
        _ = try await bench.fixture.wait(0x0406)
        // Who connects now gets a new connection, not the one that is ending.
        let again = Task { try await host.connect(owner: first, device) }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await bench.fake.sent(0x0405).count == 1)
        await bench.disconnected()
        try await leaving.value
        _ = try await bench.fixture.wait(0x0405, count: 2)
        await bench.fake.connected(device, handle: handle)
        try await again.value
    }

    @Test func anUnusedConnectionEnds() async throws {
        let bench = try await Bench(idle: .milliseconds(50)), host = bench.host
        let client = await bench.client()
        try await bench.connect(client.id)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await bench.fake.sent(0x0406).isEmpty)
        await host.unregister(client.id)
        _ = try await bench.fixture.wait(0x0406)
    }

    @Test func devicesArePagedOneAfterTheOther() async throws {
        let bench = try await Bench(), host = bench.host
        let id = await bench.client().id
        let first = Task { try await host.connect(owner: id, device) }
        _ = try await bench.fixture.wait(0x0405)
        let second = Task { try await host.connect(owner: id, other) }, third = Task { try await host.refresh(owner: id, other) }
        try await Task.sleep(for: .milliseconds(30))
        second.cancel()
        await #expect(throws: CancellationError.self) { try await second.value }
        #expect(await bench.fake.sent(0x0419).isEmpty)
        await bench.fake.connected(device, handle: handle)
        try await first.value
        _ = try await bench.fixture.wait(0x0419)
        await bench.fake.event(0x07, Data([0]) + Data(other.littleEndian) + Data("Pen".utf8) + Data(count: 245))
        #expect(try await third.value.name == "Pen")
        #expect(await bench.fake.sent(0x0405).count == 1)
    }

    @Test func clientsHearOfTheDevicesTheyMay() async throws {
        let bench = try await Bench(), host = bench.host
        try await bench.store.saveClassic(ClassicBond(address: other, key: Data(repeating: 1, count: 16), kind: 5, name: "Phone"), replacing: false)
        var all = await bench.client(observes: true, all: true), own = await bench.client(observes: true), none = await bench.client(observes: true)
        #expect(await host.devices(owner: all.id, all: true).map(\.name) == ["Phone"])
        #expect(await host.devices(owner: own.id, all: false).isEmpty)
        try await bench.connect(own.id)
        // A change may be told more than once.
        func next(_ events: inout AsyncStream<ClassicHostEvent>.Iterator, connected: Bool) async -> ClassicDevice? {
            while let event = await events.next() {
                if case .deviceChanged(let device) = event, device.connected == connected { return device }
            }
            return nil
        }
        let known = await next(&all.events, connected: true), same = await next(&own.events, connected: true)
        #expect(known?.address == device && known == same)
        #expect(await host.devices(owner: own.id, all: false).map(\.address) == [device])
        await bench.disconnected()
        let lost = await next(&all.events, connected: false)
        #expect(await next(&own.events, connected: false) == lost && lost?.address == device)
        #expect(await host.devices(owner: own.id, all: false).isEmpty)
        // The third has heard nothing of any of it.
        await host.unregister(none.id)
        #expect(await none.events.next() == nil)
    }

    @Test func theComputerIsConnectableWhileThereIsAService() async throws {
        let bench = try await Bench(), host = bench.host
        let first = await bench.client(), second = await bench.client()
        #expect(await bench.fake.sent(0x0c1a).isEmpty)
        let record = try await host.publish(owner: first.id, serialRecord(channel: 4))
        #expect(await bench.fake.sent(0x0c1a) == [Data([2])])
        #expect(try await host.listen(owner: second.id, .rfcomm, number: 0, encrypted: true) == 1)
        let psm = try await host.listen(owner: second.id, .l2cap, number: 0, encrypted: true)
        #expect(psm == 0x1001)
        #expect(try await host.listen(owner: first.id, .l2cap, number: 0, encrypted: true) == 0x1003)
        await #expect(throws: BluetoothHostError.busy) { _ = try await host.listen(owner: first.id, .l2cap, number: psm, encrypted: true) }
        await #expect(throws: BluetoothHostError.busy) { _ = try await host.listen(owner: first.id, .l2cap, number: 1, encrypted: true) }
        await #expect(throws: BluetoothHostError.unauthorized) { try await host.stopListening(owner: first.id, .l2cap, number: psm) }
        await #expect(throws: BluetoothHostError.invalidHandle) { try await host.unpublish(owner: second.id, record) }
        try await host.setDiscoverable(owner: second.id, true)
        #expect(await host.controller()?.discoverable == true)
        await host.unregister(first.id)
        await host.unregister(second.id)
        #expect(await bench.fake.sent(0x0c1a) == [Data([2]), Data([3]), Data([0])])
        await #expect(throws: BluetoothHostError.disconnected) { _ = try await host.publish(owner: first.id, serialRecord(channel: 4)) }
    }

    @Test func channelsBelongToTheirClient() async throws {
        let here = try await Bench(), there = try await Bench()
        let mine = await here.client(), stranger = await here.client()
        var served = await there.client()
        let service = try await there.host.listen(owner: served.id, .rfcomm, number: 0, encrypted: false)
        _ = try await there.host.publish(owner: served.id, serialRecord(channel: UInt8(service)))
        let psm = try await there.host.listen(owner: served.id, .l2cap, number: 0, encrypted: false)
        try await here.join(there)
        try await here.connect(mine.id, other)

        // By its service, whose record tells the number.
        let opened = try await here.host.openChannel(owner: mine.id, other, .rfcomm, number: 0, service: .bit16(0x1101), encrypted: false)
        guard case .channelOpened(let accepted)? = await served.events.next() else { Issue.record("No channel came"); return }
        #expect(opened.transport == .rfcomm && opened.number == service && accepted.number == service && accepted.address == device)
        try await here.host.send(owner: mine.id, channel: opened.identifier, Data("hello".utf8))
        #expect(try await there.host.receive(owner: served.id, channel: accepted.identifier) == Data("hello".utf8))
        await #expect(throws: BluetoothHostError.unauthorized) { try await here.host.send(owner: stranger.id, channel: opened.identifier, Data([1])) }
        await #expect(throws: BluetoothHostError.unauthorized) { try await here.host.closeChannel(owner: stranger.id, opened.identifier) }
        #expect(await here.host.devices(owner: mine.id, all: false).first?.services == [.bit16(0x1101)])

        let packets = try await here.host.openChannel(owner: mine.id, other, .l2cap, number: psm, encrypted: false)
        guard case .channelOpened(let taken)? = await served.events.next() else { Issue.record("No channel came"); return }
        #expect(packets.outgoingMTU == taken.incomingMTU && taken.transport == .l2cap)
        try await there.host.send(owner: served.id, channel: taken.identifier, Data([1, 2]))
        try await there.host.send(owner: served.id, channel: taken.identifier, Data([3]))
        #expect(try await here.host.receive(owner: mine.id, channel: packets.identifier) == Data([1, 2]))
        #expect(try await here.host.receive(owner: mine.id, channel: packets.identifier) == Data([3]))

        await #expect(throws: BluetoothHostError.unsupported) { _ = try await here.host.openChannel(owner: mine.id, other, .rfcomm, number: 0, service: .bit16(0x1105), encrypted: false) }
        for (transport, number) in [(ClassicTransport.l2cap, UInt16(1)), (.l2cap, 3), (.l2cap, 0), (.rfcomm, 0), (.rfcomm, 300)] {
            await #expect(throws: BluetoothHostError.invalidParameter) { _ = try await here.host.openChannel(owner: mine.id, other, transport, number: number, encrypted: false) }
        }
        // A client's channels end with it.
        await here.host.unregister(mine.id)
        await #expect(throws: BluetoothHostError.disconnected) { _ = try await there.host.receive(owner: served.id, channel: accepted.identifier) }
        await #expect(throws: BluetoothHostError.disconnected) { _ = try await there.host.receive(owner: served.id, channel: taken.identifier) }
    }

    @Test func onlyAllowedServicesAreOpened() async throws {
        let here = try await Bench(), there = try await Bench()
        let mine = await here.client(), served = await there.client()
        let first = try await there.host.listen(owner: served.id, .rfcomm, number: 0, encrypted: false), second = try await there.host.listen(owner: served.id, .rfcomm, number: 0, encrypted: false)
        _ = try await there.host.publish(owner: served.id, serialRecord(channel: UInt8(first)))
        _ = try await there.host.publish(owner: served.id, serialRecord(0x1105, channel: UInt8(second)))
        try await here.join(there)
        try await here.connect(mine.id, other)
        _ = try await here.policy.setAllowedServices([.bit16(0x1101)])
        #expect(try await here.host.openChannel(owner: mine.id, other, .rfcomm, number: first, encrypted: false).number == first)
        // Neither by its number nor by its name, nor one that no record tells of.
        for (number, service) in [(second, nil), (0, BluetoothUUID.bit16(0x1105)), (30, nil)] {
            await #expect(throws: BluetoothHostError.unauthorized) { _ = try await here.host.openChannel(owner: mine.id, other, .rfcomm, number: number, service: service, encrypted: false) }
        }
    }

    @Test func aLostControllerEndsEverything() async throws {
        let bench = try await Bench(), host = bench.host
        var client = await bench.client(observes: true)
        let id = client.id
        try await bench.connect(id)
        try await host.startInquiry(owner: id)
        await bench.fixture.controller.close()
        var seen: [String] = []
        while !seen.contains("gone"), let event = await client.events.next() {
            switch event {
            // A change may be told more than once.
            case .deviceChanged(let device):
                let state = device.connected ? "connected" : "disconnected"
                if seen.last != state { seen.append(state) }
            case .inquiryFinished(let error): seen.append(error == nil ? "finished" : "failed")
            case .controllerChanged(nil): seen.append("gone")
            default: seen.append("else")
            }
        }
        // The inquiry's end and the connection's may change places.
        #expect([["connected", "failed", "disconnected", "gone"], ["connected", "disconnected", "failed", "gone"]].contains(seen), "\(seen)")
        #expect(await host.controller() == nil)
        await #expect(throws: BluetoothHostError.unavailable) { try await host.connect(owner: id, device) }
        await #expect(throws: BluetoothHostError.unavailable) { _ = try await host.listen(owner: id, .rfcomm, number: 0, encrypted: false) }
    }
}
