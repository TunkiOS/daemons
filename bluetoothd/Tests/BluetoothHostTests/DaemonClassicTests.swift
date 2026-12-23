import Foundation
import Socket
import Testing
import Bluetooth
@testable import BluetoothHost
@testable import BluetoothIPC
@testable import bluetoothd

private let device = BluetoothAddress(rawValue: "AA:BB:CC:DD:EE:01")!
private let handle: UInt16 = 0x20

/// Reads events until one is what is looked for.
private actor Events {
    private var all: [IPCEvent] = []
    private var reader: Task<Void, Never>?
    func follow(_ stream: AsyncStream<IPCEvent>) { reader = Task { for await event in stream { self.add(event) } } }
    private func add(_ event: IPCEvent) { all.append(event) }
    func next<Value>(_ match: (IPCEvent) -> Value?) async throws -> Value {
        for _ in 0..<1000 {
            for (index, event) in all.enumerated() {
                if let value = match(event) { all.removeFirst(index + 1); return value }
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("The event didn't come. There were: \(all)")
        throw BluetoothHostError.timedOut
    }
}

/// The daemon with a simulated controller, and a client that talks to it over XPC.
private struct Bench {
    let fake = ClassicController(features: 1 << 30 | 1 << 48 | 1 << 51)
    let listener = XPCTransportListener()
    let registry: BluetoothAdapterRegistry
    let store: BondStore
    let service: DaemonService

    init(privileged: Bool) async throws {
        let fake = fake, store = try BondStore(path: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("keys"))
        self.store = store
        registry = try BluetoothAdapterRegistry { _ in
            let host = BluetoothHost(adapter: LEAdapter(controller: HCIController(transport: fake)), store: store)
            _ = try await host.open()
            return host
        }
        await registry.refresh(transportIDs: [1])
        service = DaemonService(registry: registry, listeners: [listener]) { _ in privileged }
        service.start()
    }
    func client() async throws -> (BluetoothClient, Events) {
        // The service starts its listener in a task of its own.
        var endpoint = try? await listener.endpoint()
        while endpoint == nil {
            try await Task.sleep(for: .milliseconds(5))
            endpoint = try? await listener.endpoint()
        }
        let client = BluetoothClient(connection: XPCTransportConnection(endpoint: endpoint!)), events = Events()
        await events.follow(await client.events())
        // A listener hears of a connection by its first message.
        _ = try await client.request(.listAdapters)
        try await events.next { if case .adapter(.some) = $0 { () } else { nil } }
        return (client, events)
    }
    func wait(_ opcode: UInt16, count: Int = 1) async throws -> [Data] {
        for _ in 0..<1000 {
            let sent = await fake.sent(opcode)
            if sent.count >= count { return sent }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("The controller had no command \(String(opcode, radix: 16))")
        throw BluetoothHostError.timedOut
    }
    func close() async {
        await registry.close()
        await listener.close()
    }
}
private func refused(_ client: BluetoothClient, _ request: IPCRequest, _ message: String = "unauthorized") async {
    do {
        _ = try await client.request(request)
        Issue.record("\(request) was allowed")
    } catch { #expect((error as? IPCError)?.message == message, "\(request)") }
}

@Suite(.timeLimit(.minutes(1))) struct DaemonClassicTests {
    @Test func anyClientUsesDevicesButDoesntAdministerThem() async throws {
        let bench = try await Bench(privileged: false)
        try await bench.store.saveClassic(ClassicBond(address: BluetoothAddress(rawValue: "AA:BB:CC:DD:EE:07")!, key: Data(repeating: 1, count: 16), kind: 5), replacing: false)
        let (client, events) = try await bench.client()
        guard case .classicController(let controller?) = try await client.request(.classicController) else { Issue.record("No controller"); return }
        #expect(!controller.discoverable && !controller.connectable && controller.deviceClass == 0x100)
        let peer = device.rawValue
        for request: IPCRequest in [.setClassicDiscoverable(enabled: true), .pairClassic(peer: peer, io: 1, authenticated: false), .unpairClassic(peer: peer), .cancelClassicPairing(peer: peer),
                                    .registerClassicPairingAgent(io: 1, authenticated: false), .unregisterClassicPairingAgent,
                                    .openClassicChannel(peer: peer, transport: .l2cap, number: 0x13, service: nil, secure: true),
                                    .listenClassicChannel(transport: .l2cap, number: 0x11, secure: true)] { await refused(client, request) }
        await refused(client, .connectClassic(peer: "nobody"), "invalidParameter")
        await refused(client, .publishClassicRecord(record: Data([1])), "invalidParameter")
        await refused(client, .classicPairingAnswer(transaction: UUID(), accepted: true, passkey: nil, pin: nil), "invalidHandle")
        // Somebody else's pairings aren't its business.
        #expect(try await client.request(.listClassicDevices) == .classicDevices([]))

        #expect(try await client.request(.startClassicInquiry(durationMilliseconds: nil)) == .success)
        await bench.fake.event(0x22, Data([1]) + Data(device.littleEndian) + Data([1, 0, 0x04, 0x04, 0x24, 0, 0, UInt8(bitPattern: -40)]))
        let found = try await events.next { if case .classicDeviceFound(let device) = $0 { device } else { nil } }
        #expect(found == IPCClassicDevice(peer: peer, name: nil, deviceClass: 0x240404, rssi: -40, services: [], paired: false, connected: false))
        #expect(try await client.request(.stopClassicInquiry) == .success)

        #expect(try await client.request(.listenClassicChannel(transport: .rfcomm, number: 0, secure: true)) == .classicChannelNumber(1))
        guard case .classicRecord(let record) = try await client.request(.publishClassicRecord(record: serialRecord(channel: 1).data)) else { Issue.record("No record"); return }
        #expect(try await client.request(.unpublishClassicRecord(record: record)) == .success)
        #expect(try await client.request(.unlistenClassicChannel(transport: .rfcomm, number: 1)) == .success)
        #expect(await bench.fake.sent(0x0c1a) == [Data([2]), Data([0])])
        await client.close()
        await bench.close()
    }

    @Test func aChannelCarriesDataBetweenTwoDaemons() async throws {
        let here = try await Bench(privileged: false), there = try await Bench(privileged: false)
        await here.fake.completePackets(to: there.fake)
        await there.fake.completePackets(to: here.fake)
        let (client, events) = try await here.client(), (server, served) = try await there.client()
        let address = BluetoothAddress(rawValue: "AA:BB:CC:DD:EE:02")!, peer = address.rawValue
        guard case .classicChannelNumber(let number) = try await server.request(.listenClassicChannel(transport: .rfcomm, number: 0, secure: false)) else { Issue.record("No number"); return }
        _ = try await server.request(.publishClassicRecord(record: serialRecord(channel: UInt8(number)).data))
        await there.fake.request(device)
        _ = try await there.wait(0x0409)
        await there.fake.connected(device, handle: handle)

        _ = try await client.request(.setClassicCallback(enabled: true))
        async let connecting = client.request(.connectClassic(peer: peer))
        _ = try await here.wait(0x0405)
        await here.fake.connected(address, handle: handle)
        #expect(try await connecting == .success)
        #expect(try await events.next { if case .classicDeviceChanged(let device) = $0 { device } else { nil } }.connected)
        guard case .classicRecords(let records) = try await client.request(.findClassicRecords(peer: peer, service: "1101")) else { Issue.record("No records"); return }
        #expect(records.compactMap { ServiceRecord(data: $0)?.rfcommChannel } == [UInt8(number)])

        guard case .classicChannel(let channel) = try await client.request(.openClassicChannel(peer: peer, transport: .rfcomm, number: 0, service: "1101", secure: false)) else { Issue.record("No channel"); return }
        let taken = try await served.next { if case .classicChannelOpened(let channel) = $0 { channel } else { nil } }
        #expect(channel.number == number && channel.peer == peer && taken.peer == device.rawValue && taken.outgoingMTU > 0)
        #expect(try await client.request(.sendClassicChannel(channel: channel.identifier, data: Data("hello".utf8))) == .success)
        #expect(try await server.request(.receiveClassicChannel(channel: taken.identifier)) == .data(Data("hello".utf8)))
        // The other session doesn't have this one's channels.
        let (stranger, _) = try await here.client()
        await refused(stranger, .receiveClassicChannel(channel: channel.identifier))

        // A client that goes closes its channels.
        let last = Task { try await server.request(.receiveClassicChannel(channel: taken.identifier)) }
        await client.close()
        await #expect(throws: IPCError.self) { _ = try await last.value }
        for one in [stranger, server] { await one.close() }
        await here.close()
        await there.close()
    }

    @Test func pairingAsksItsClient() async throws {
        let bench = try await Bench(privileged: true)
        let (client, events) = try await bench.client()
        let peer = device.rawValue, address = Data(device.littleEndian)
        _ = try await client.request(.setClassicCallback(enabled: true))
        func prompt(_ number: UInt8) async throws -> UUID {
            await bench.fake.event(0x33, address + Data([number, 0, 0, 0]))
            let (id, kind, shown) = try await events.next { if case .classicPairingPrompt(let id, peer, let kind, let number, nil) = $0 { (id, kind, number) } else { nil } }
            #expect(kind == "confirm" && shown == UInt32(number))
            return id
        }
        async let pairing = client.request(.pairClassic(peer: peer, io: 1, authenticated: true))
        _ = try await bench.wait(0x0405)
        await bench.fake.connected(device, handle: handle)
        _ = try await bench.wait(0x0411)
        await bench.fake.event(0x17, address)
        await bench.fake.event(0x31, address)
        await bench.fake.event(0x32, address + Data([1, 0, 5]))
        // One that is replaced ends without an answer.
        let old = try await prompt(5), id = try await prompt(6)
        _ = old
        #expect(try await client.request(.classicPairingAnswer(transaction: id, accepted: true, passkey: nil, pin: nil)) == .success)
        _ = try await bench.wait(0x042c)
        await bench.fake.event(0x36, Data([0]) + address)
        await bench.fake.event(0x18, address + Data(repeating: 7, count: 16) + Data([5]))
        await bench.fake.event(0x06, Data([0]) + Data(littleEndian: handle))
        _ = try await bench.wait(0x0413)
        await bench.fake.event(0x08, Data([0]) + Data(littleEndian: handle) + Data([1]))
        #expect(try await pairing == .success)
        // Its name is asked for, and kept.
        _ = try await bench.wait(0x0419)
        await bench.fake.event(0x07, Data([0]) + address + Data("Headset".utf8) + Data(count: 241))
        _ = try await events.next { if case .classicDeviceChanged(let device) = $0, device.name == "Headset", device.paired { () } else { nil } }
        #expect(await bench.store.classicBond(for: device)?.name == "Headset")
        guard case .classicDevices(let devices) = try await client.request(.listClassicDevices) else { Issue.record("No devices"); return }
        #expect(devices.map(\.peer) == [peer] && devices[0].connected)

        _ = try await client.request(.setClassicDiscoverable(enabled: true))
        _ = try await events.next { if case .classicControllerChanged(let state?) = $0, state.discoverable { () } else { nil } }
        _ = try await client.request(.unpairClassic(peer: peer))
        #expect(try await events.next { if case .classicDeviceRemoved(let peer) = $0 { peer } else { nil } } == peer)
        await client.close()
        await bench.close()
    }

    @Test func aPromptEndsWithItsPairing() async throws {
        let bench = try await Bench(privileged: true)
        let (client, events) = try await bench.client()
        let address = Data(device.littleEndian)
        _ = try await client.request(.registerClassicPairingAgent(io: 1, authenticated: false))
        let (other, _) = try await bench.client()
        await refused(other, .registerClassicPairingAgent(io: 1, authenticated: false), "busy")
        _ = try await client.request(.setClassicDiscoverable(enabled: true))
        await bench.fake.request(device)
        _ = try await bench.wait(0x0409)
        await bench.fake.connected(device, handle: handle)
        await bench.fake.event(0x16, address)
        let id = try await events.next { if case .classicPairingPrompt(let id, _, "pin", nil, nil) = $0 { id } else { nil } }
        await bench.fake.event(0x05, Data([0]) + Data(littleEndian: handle) + Data([0x13]))
        #expect(try await events.next { if case .classicPairingEnded(let id) = $0 { id } else { nil } } == id)
        await refused(client, .classicPairingAnswer(transaction: id, accepted: true, passkey: nil, pin: "0000"), "invalidHandle")
        // Without its client nobody answers.
        await client.close()
        while (try? await other.request(.registerClassicPairingAgent(io: 1, authenticated: false))) != .success { try await Task.sleep(for: .milliseconds(10)) }
        await other.close()
        await bench.close()
    }
}
