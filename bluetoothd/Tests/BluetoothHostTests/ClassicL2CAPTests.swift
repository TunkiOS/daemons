import Foundation
import Testing
import Bluetooth
@testable import BluetoothHost

private let device = BluetoothAddress(rawValue: "AA:BB:CC:DD:EE:01")!
private let handle: UInt16 = 0x20

private func words(_ values: UInt16...) -> Data { values.reduce(into: Data()) { $0 += Data(littleEndian: $1) } }
private func command(_ code: UInt8, _ number: UInt8, _ parameters: Data) -> Data {
    Data([code, number]) + Data(littleEndian: UInt16(parameters.count)) + parameters
}

/// Channels that were accepted.
private actor Accepted {
    private(set) var channels: [ClassicChannel] = []
    func add(_ channel: ClassicChannel) { channels.append(channel) }
}

/// A host whose device is written out byte by byte.
private final class Bench {
    let fixture: ClassicFixture
    let security: ClassicSecurity
    let l2cap: ClassicL2CAP
    let directory: URL
    var fake: ClassicController { fixture.fake }

    init(patience: Duration = .seconds(30)) async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        fixture = try await ClassicFixture()
        await fixture.fake.completePackets()
        security = ClassicSecurity(adapter: fixture.classic, store: try BondStore(path: directory.appendingPathComponent("keys.json")), patience: patience)
        l2cap = ClassicL2CAP(adapter: fixture.classic, security: security, patience: patience)
        await security.open()
        await l2cap.open()
    }
    deinit { try? FileManager.default.removeItem(at: directory) }

    func receive(on channel: UInt16 = 1, _ payload: Data) async {
        await fake.enqueue(.acl(words(handle | 0x2000, UInt16(payload.count + 4), UInt16(payload.count), channel) + payload))
    }
    /// The signals that were sent, once there are as many as said.
    func signals(_ count: Int) async throws -> [Data] {
        for _ in 0..<500 {
            let signals = await fake.packets(on: 1)
            if signals.count >= count { return signals }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("There were not \(count) signals: \(await fake.packets(on: 1).map { Array($0) })")
        throw BluetoothHostError.timedOut
    }
    /// The device connects by itself.
    func connectIncoming() async throws {
        try await fixture.classic.setVisibility(discoverable: false, connectable: true)
        await fake.request(device)
        _ = try await fixture.wait(0x0409)
        await fake.connected(device, handle: handle)
        while await fixture.classic.connectedLinks().isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    }
    /// Begin to open a channel, up to its request.
    func connect(psm: UInt16 = 0x1001, mtu: UInt16 = 500) async throws -> Task<ClassicChannel, any Error> {
        let l2cap = l2cap
        let task = Task { try await l2cap.connect(device, psm: psm, mtu: mtu) }
        _ = try await fixture.wait(0x0405)
        await fake.connected(device, handle: handle)
        #expect(try await signals(1)[0] == command(2, 1, words(psm, 0x40)))
        return task
    }
    /// Open a channel whose other end is 0x51.
    func open() async throws -> ClassicChannel {
        let task = try await connect()
        await receive(command(3, 1, words(0x51, 0x40, 0, 0)))
        #expect(try await signals(2)[1] == command(4, 2, words(0x51, 0) + Data([1, 2]) + words(500)))
        await receive(command(5, 2, words(0x40, 0, 0)))
        await receive(command(4, 9, words(0x40, 0) + Data([1, 2]) + words(100)))
        #expect(try await signals(3)[2] == command(5, 9, words(0x51, 0, 0) + Data([1, 2]) + words(100)))
        return try await task.value
    }
}

@Suite(.timeLimit(.minutes(1))) struct ClassicL2CAPTests {
    @Test func aChannelOpensCarriesPacketsAndCloses() async throws {
        let bench = try await Bench()
        let channel = try await bench.open()
        #expect(await channel.remoteMTU == 100 && channel.localMTU == 500 && channel.psm == 0x1001 && !channel.incoming)
        try await channel.send(Data(repeating: 7, count: 100))
        #expect(await bench.fake.packets(on: 0x51) == [Data(repeating: 7, count: 100)])
        await #expect(throws: BluetoothHostError.invalidParameter) { try await channel.send(Data(count: 101)) }
        await bench.receive(on: 0x40, Data("one".utf8))
        await bench.receive(on: 0x40, Data())
        #expect(try await channel.receive() == Data("one".utf8))
        #expect(try await channel.receive() == Data())

        await channel.close()
        #expect(try await bench.signals(4)[3] == command(6, 3, words(0x51, 0x40)))
        await #expect(throws: BluetoothHostError.disconnected) { try await channel.send(Data()) }
        await #expect(throws: BluetoothHostError.disconnected) { _ = try await channel.receive() }
        // Its number is free only once the device knows of its end.
        let l2cap = bench.l2cap
        let next = Task { try await l2cap.connect(device, psm: 0x1001) }
        #expect(try await bench.signals(5)[4] == command(2, 4, words(0x1001, 0x41)))
        next.cancel()
        await #expect(throws: CancellationError.self) { _ = try await next.value }
    }

    @Test func theDeviceClosesAndWhatCameBeforeIsStillReceived() async throws {
        let bench = try await Bench()
        let channel = try await bench.open()
        await bench.receive(on: 0x40, Data([1]))
        await bench.receive(command(6, 20, words(0x40, 0x51)))
        #expect(try await bench.signals(4)[3] == command(7, 20, words(0x40, 0x51)))
        #expect(try await channel.receive() == Data([1]))
        await #expect(throws: BluetoothHostError.disconnected) { _ = try await channel.receive() }
        // A number that isn't a channel's is refused.
        await bench.receive(command(6, 21, words(0x40, 0x51)))
        #expect(try await bench.signals(5)[4] == command(1, 21, words(2, 0x40, 0x51)))
    }

    @Test func aLostLinkEndsItsChannels() async throws {
        let bench = try await Bench()
        let channel = try await bench.open()
        let receiving = Task { try await channel.receive() }
        await bench.fake.event(0x05, Data([0]) + words(handle) + Data([0x08]))
        await #expect(throws: BluetoothHostError.disconnected) { _ = try await receiving.value }
        await #expect(throws: BluetoothHostError.disconnected) { try await channel.send(Data()) }
    }

    @Test(arguments: [(2, .unsupported), (3, .unauthorized), (4, .insufficientResources), (6, .invalidPacket)] as [(UInt16, BluetoothHostError)])
    func refusalsSayWhy(_ result: UInt16, _ error: BluetoothHostError) async throws {
        let bench = try await Bench()
        let task = try await bench.connect()
        // First the device asks for time.
        await bench.receive(command(3, 1, words(0x51, 0x40, 1, 2)))
        await bench.receive(command(3, 1, words(0, 0x40, result, 0)))
        await #expect(throws: error) { _ = try await task.value }
        #expect(await bench.fake.packets(on: 1).count == 1)
    }

    @Test func aDeviceThatNeverAnswersIsGivenUp() async throws {
        let bench = try await Bench(patience: .milliseconds(200))
        let task = try await bench.connect()
        await #expect(throws: BluetoothHostError.timedOut) { _ = try await task.value }
        // The answer comes too late, and the channel it opened is closed.
        await bench.receive(command(3, 1, words(0x51, 0x40, 0, 0)))
        #expect(try await bench.signals(2)[1] == command(6, 2, words(0x51, 0x40)))
    }

    @Test func theDeviceWantsSmallerPackets() async throws {
        let bench = try await Bench()
        let task = try await bench.connect()
        await bench.receive(command(3, 1, words(0x51, 0x40, 0, 0)))
        _ = try await bench.signals(2)
        await bench.receive(command(5, 2, words(0x40, 0, 1) + Data([1, 2]) + words(200)))
        #expect(try await bench.signals(3)[2] == command(4, 3, words(0x51, 0) + Data([1, 2]) + words(200)))
        // One below the least that is allowed can't be had.
        await bench.receive(command(5, 3, words(0x40, 0, 1) + Data([1, 2]) + words(20)))
        await #expect(throws: BluetoothHostError.unsupported) { _ = try await task.value }
        #expect(try await bench.signals(4)[3] == command(6, 4, words(0x51, 0x40)))
    }

    @Test func aConfigurationComesInPartsAndIsAnsweredByWhatIsThere() async throws {
        let bench = try await Bench()
        let task = try await bench.connect()
        await bench.receive(command(3, 1, words(0x51, 0x40, 0, 0)))
        _ = try await bench.signals(2)
        await bench.receive(command(5, 2, words(0x40, 0, 0)))
        // An unknown option, and one that may be ignored.
        await bench.receive(command(4, 10, words(0x40, 0) + Data([0x70, 1, 0, 0xf1, 1, 0])))
        #expect(try await bench.signals(3)[2] == command(5, 10, words(0x51, 0, 3) + Data([0x70])))
        // Retransmission.
        await bench.receive(command(4, 11, words(0x40, 0) + Data([4, 9, 3]) + Data(count: 8)))
        #expect(try await bench.signals(4)[3] == command(5, 11, words(0x51, 0, 1) + Data([4, 9]) + Data(count: 9)))
        // Packets that are too small.
        await bench.receive(command(4, 12, words(0x40, 0) + Data([1, 2]) + words(47)))
        #expect(try await bench.signals(5)[4] == command(5, 12, words(0x51, 0, 1) + Data([1, 2]) + words(48)))
        // An option that is cut off.
        await bench.receive(command(4, 13, words(0x40, 0) + Data([1, 2, 0])))
        #expect(try await bench.signals(6)[5] == command(5, 13, words(0x51, 0, 2)))
        // In two parts.
        await bench.receive(command(4, 14, words(0x40, 1) + Data([1, 2])))
        #expect(try await bench.signals(7)[6] == command(5, 14, words(0x51, 1, 0)))
        await bench.receive(command(4, 15, words(0x40, 0) + words(300)))
        #expect(try await bench.signals(8)[7] == command(5, 15, words(0x51, 0, 0) + Data([1, 2]) + words(300)))
        #expect(await (try task.value).remoteMTU == 300)
    }

    @Test func devicesOpenChannelsThatAreListenedFor() async throws {
        let bench = try await Bench(), accepted = Accepted()
        try await bench.l2cap.listen(psm: 0x1003, mtu: 256) { await accepted.add($0) }
        await #expect(throws: BluetoothHostError.busy) { try await bench.l2cap.listen(psm: 0x1003) { _ in } }
        for psm: UInt16 in [0, 0x1002, 0x0101] { await #expect(throws: BluetoothHostError.invalidParameter) { try await bench.l2cap.listen(psm: psm) { _ in } } }
        try await bench.connectIncoming()
        await bench.receive(command(2, 1, words(0x1005, 0x60)))
        #expect(try await bench.signals(1)[0] == command(3, 1, words(0, 0x60, 2, 0)))
        await bench.receive(command(2, 2, words(0x1003, 0x30)))
        #expect(try await bench.signals(2)[1] == command(3, 2, words(0, 0x30, 6, 0)))
        await bench.receive(command(2, 3, words(0x1003, 0x60)))
        #expect(try await bench.signals(4)[2...] == [command(3, 3, words(0x40, 0x60, 0, 0)), command(4, 1, words(0x60, 0) + Data([1, 2]) + words(256))])
        await bench.receive(command(2, 4, words(0x1003, 0x60)))
        #expect(try await bench.signals(5)[4] == command(3, 4, words(0, 0x60, 7, 0)))
        #expect(await accepted.channels.isEmpty)
        await bench.receive(command(4, 5, words(0x40, 0)))
        await bench.receive(command(5, 1, words(0x40, 0, 0)))
        while await accepted.channels.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let channel = await accepted.channels[0]
        // Without an option, the packets are as large as they are by default.
        #expect(await channel.remoteMTU == 672 && channel.localMTU == 256 && channel.incoming && channel.link.address == device)
        // A packet that is larger than was agreed ends the channel.
        await bench.receive(on: 0x40, Data(count: 257))
        await #expect(throws: BluetoothHostError.disconnected) { _ = try await channel.receive() }
    }

    @Test func anEncryptedServiceRefusesADeviceThatIsNotPaired() async throws {
        let bench = try await Bench(), accepted = Accepted()
        try await bench.l2cap.listen(psm: 0x1003, encrypted: true) { await accepted.add($0) }
        try await bench.connectIncoming()
        await bench.receive(command(2, 1, words(0x1003, 0x60)))
        let signals = try await bench.signals(2)
        #expect(signals == [command(3, 1, words(0x40, 0x60, 1, 1)), command(3, 1, words(0, 0x60, 3, 0))])
        #expect(await accepted.channels.isEmpty)
    }

    @Test func questionsAreAnswered() async throws {
        let bench = try await Bench()
        try await bench.connectIncoming()
        await bench.receive(command(8, 1, Data("hi".utf8)) + command(0x0a, 2, words(2)))
        await bench.receive(command(0x0a, 3, words(3)) + command(0x0a, 4, words(1)) + command(0x1f, 5, Data()))
        #expect(try await bench.signals(5) == [
            command(9, 1, Data("hi".utf8)), command(0x0b, 2, words(2, 0, 0x80, 0)), command(0x0b, 3, words(3, 0, 2, 0, 0, 0)),
            command(0x0b, 4, words(1, 1)), command(1, 5, words(0)),
        ])
    }

    @Test func packetsThatNobodyReceivesEndTheChannel() async throws {
        let bench = try await Bench()
        let channel = try await bench.open()
        for _ in 0...(ClassicChannel.mostWaiting / 500) { await channel.deliver(Data(count: 500)) }
        #expect(try await bench.signals(4)[3] == command(6, 3, words(0x51, 0x40)))
    }
}
