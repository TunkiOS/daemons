import Foundation
import Testing
import Bluetooth
@testable import BluetoothHost

/// A dual-mode controller that completes commands, and otherwise does what a test tells it.
actor ClassicController: HCITransport {
    var commands: [Data] = []
    var acl: [Data] = []
    var input: [HCIPacket] = []
    var waiter: CheckedContinuation<HCIPacket, any Error>?
    var opened = false
    var features: UInt64
    let dedicated: Bool
    var failures: [UInt16: UInt8] = [:]
    var keySize: UInt8 = 16
    /// Whether packets are sent at once, and the controller that gets them.
    private var completesPackets = false
    private var peer: ClassicController?
    /// Commands whose end comes as an event of their own.
    static let statusOnly: Set<UInt16> = [0x0401, 0x0405, 0x0406, 0x0409, 0x040a, 0x0411, 0x0413, 0x0419, 0x042a]

    init(features: UInt64 = 1 << 30 | 1 << 48, dedicated: Bool = true) { self.features = features; self.dedicated = dedicated }

    func open() async throws -> HCITransportInfo { opened = true; return .init(identifier: 1, vendor: 1, product: 2, release: 3) }
    func receive() async throws -> HCIPacket {
        if !input.isEmpty { return input.removeFirst() }
        guard opened else { throw BluetoothHostError.disconnected }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }
    func send(_ packet: HCIPacket) async throws {
        switch packet {
        case .command(let bytes):
            commands.append(bytes)
            let opcode = bytes.uint16(at: 0), status = failures.removeValue(forKey: opcode) ?? 0
            if Self.statusOnly.contains(opcode) {
                event(0x0f, Data([status, 1]) + Data(littleEndian: opcode))
                return
            }
            let result: Data = switch opcode {
            case 0x1001: Data([6, 0, 0, 6, 0, 0, 0, 0])
            case 0x1003: Data(littleEndian: features)
            case 0x1004: Data([bytes[3], 2, 0, 1, 0, 0, 0, 0, 0, 0])
            case 0x1408: Data(bytes[3...4]) + Data([keySize])
            case 0x1005: Data([0x40, 0, 0, 2, 0, 0, 0])
            case 0x1009: Data([6, 5, 4, 3, 2, 1])
            case 0x2002: Data([27, 0, dedicated ? 1 : 0])
            case 0x2003: Data(count: 8)
            default: Data()
            }
            event(0x0e, Data([1]) + Data(littleEndian: opcode) + Data([status]) + (status == 0 ? result : Data()))
        case .acl(let bytes):
            acl.append(bytes)
            if let peer {
                // The other controller gives its host the first part of a packet with another flag.
                var bytes = bytes
                if bytes[1] & 0x30 == 0 { bytes[1] |= 0x20 }
                await peer.enqueue(.acl(bytes))
            }
            if completesPackets { event(0x13, Data([1, bytes[0], bytes[1] & 0x0f, 1, 0])) }
        default: break
        }
    }
    func fail(_ opcode: UInt16, _ status: UInt8) { failures[opcode] = status }
    func completePackets(to peer: ClassicController? = nil) { completesPackets = true; self.peer = peer }
    /// The L2CAP packets that were sent on a channel.
    func packets(on channel: UInt16) -> [Data] {
        var whole: [Data] = []
        for packet in acl {
            if packet[1] & 0x30 == 0x10 { whole[whole.count - 1] += packet.dropFirst(4) } else { whole.append(Data(packet.dropFirst(4))) }
        }
        return whole.filter { $0.count >= 4 && $0.uint16(at: 2) == channel }.map { Data($0.dropFirst(4)) }
    }
    func shorten(keySize: UInt8) { self.keySize = keySize }
    func event(_ code: UInt8, _ parameters: Data) { enqueue(.event(Data([code, UInt8(parameters.count)]) + parameters)) }
    func enqueue(_ packet: HCIPacket) {
        if let waiter { self.waiter = nil; waiter.resume(returning: packet) } else { input.append(packet) }
    }
    func sent(_ opcode: UInt16) -> [Data] { commands.filter { $0.uint16(at: 0) == opcode }.map { Data($0.dropFirst(3)) } }
    func close() async { opened = false; waiter?.resume(throwing: BluetoothHostError.disconnected); waiter = nil }

    func connected(_ address: BluetoothAddress, handle: UInt16, status: UInt8 = 0, type: UInt8 = 1) {
        event(0x03, Data([status]) + Data(littleEndian: handle) + Data(address.littleEndian) + Data([type, 0]))
    }
    func request(_ address: BluetoothAddress, type: UInt8 = 1) { event(0x04, Data(address.littleEndian) + Data([0x04, 0x04, 0x24, type])) }
}

struct ClassicFixture {
    let fake: ClassicController
    let controller: HCIController
    let le: LEAdapter
    let classic: ClassicAdapter
    var events: AsyncStream<ClassicAdapterEvent>.Iterator

    init(_ fake: ClassicController = ClassicController()) async throws {
        self.fake = fake
        controller = HCIController(transport: fake)
        le = LEAdapter(controller: controller)
        classic = ClassicAdapter(controller: controller)
        _ = try await le.open()
        _ = try await classic.open()
        events = await classic.events().makeAsyncIterator()
        _ = await events.next()
    }

    /// Wait for the controller to have had a number of one command.
    func wait(_ opcode: UInt16, count: Int = 1) async throws -> [Data] {
        for _ in 0..<500 {
            let sent = await fake.sent(opcode)
            if sent.count >= count { return sent }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("The controller had no command \(String(opcode, radix: 16))")
        throw BluetoothHostError.timedOut
    }
}

private let headset = BluetoothAddress(rawValue: "AA:BB:CC:DD:EE:01")!
private let keyboard = BluetoothAddress(rawValue: "AA:BB:CC:DD:EE:02")!

@Suite(.timeLimit(.minutes(1))) struct ClassicTests {
    @Test func openingKeepsLEAndLeavesAnLEControllerAlone() async throws {
        let fixture = try await ClassicFixture()
        let masks = await fixture.fake.sent(0x0c01)
        #expect(masks.count == 2)
        for (le, both) in zip(masks[0], masks[1]) { #expect(le & both == le) }
        #expect(await fixture.fake.sent(0x0c45) == [Data([2])])
        #expect(await fixture.classic.info?.extendedInquiry == true)

        let fake = ClassicController(features: 1 << 37)
        let controller = HCIController(transport: fake)
        let le = LEAdapter(controller: controller), classic = ClassicAdapter(controller: controller)
        _ = try await le.open()
        await #expect(throws: BluetoothHostError.unsupported) { _ = try await classic.open() }
        #expect(await fake.sent(0x0c01).count == 1)
        #expect(await le.info != nil)
        await #expect(throws: BluetoothHostError.unavailable) { try await classic.startInquiry() }
        await le.close()
    }

    @Test func hostOpensClassic() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = BluetoothHost(adapter: LEAdapter(controller: HCIController(transport: ClassicController())),
                                 store: try BondStore(path: directory.appendingPathComponent("keys.json")))
        _ = try await host.open()
        #expect(await host.classic.info != nil)
        await host.close()
        #expect(await host.classic.info == nil)
        _ = try await host.open()
        #expect(await host.classic.info != nil)
        await host.close()
    }

    @Test func decodesEveryKindOfInquiryResult() throws {
        let address = Data(headset.littleEndian)
        func decode(_ code: UInt8, _ body: Data) throws -> [ClassicInquiryResult] {
            ClassicInquiryResult.decode(try HCIEvent(data: Data([code, UInt8(body.count)]) + body))
        }
        let plain = address + Data([1, 0, 0, 0x04, 0x04, 0x24, 0x34, 0x92])
        let two = try decode(0x02, Data([2]) + plain + Data(keyboard.littleEndian) + plain.dropFirst(6))
        #expect(two.map(\.address) == [headset, keyboard])
        #expect(two[0].deviceClass == 0x240404 && two[0].clockOffset == 0x1234 && two[0].rssi == nil && two[0].pageScanRepetitionMode == 1)
        let strong = address + Data([1, 0, 0x04, 0x04, 0x24, 0x34, 0x12, 0xc4])
        let one = try decode(0x22, Data([1]) + strong)
        #expect(one.first?.rssi == -60 && one.first?.deviceClass == 0x240404 && one.first?.clockOffset == 0x1234)
        let response = Data([5, 9]) + Data("Desk".utf8) + Data([3, 3, 0x0b, 0x11])
        let extended = try decode(0x2f, Data([1]) + strong + response + Data(count: 240 - response.count))
        #expect(extended.first?.localName == "Desk" && extended.first?.serviceUUIDs == [.bit16(0x110b)])
        #expect(try decode(0x22, Data([2]) + strong).isEmpty)
        #expect(try decode(0x02, Data()).isEmpty)
    }

    @Test func inquiryGoesOnUntilItsEnd() async throws {
        var fixture = try await ClassicFixture()
        try await fixture.classic.startInquiry()
        #expect(await fixture.fake.sent(0x0401) == [Data([0x33, 0x8b, 0x9e, 48, 0])])
        await #expect(throws: BluetoothHostError.busy) { try await fixture.classic.startInquiry() }
        await fixture.fake.event(0x22, Data([1]) + Data(headset.littleEndian) + Data([1, 0, 4, 4, 0x24, 0, 0, 0xc4]))
        guard case .found(let result) = await fixture.events.next() else { Issue.record("no result"); return }
        #expect(result.address == headset)
        // The controller's inquiry ends before the one that was asked for.
        await fixture.fake.event(0x01, Data([0]))
        _ = try await fixture.wait(0x0401, count: 2)
        await fixture.classic.stopInquiry()
        #expect(await fixture.fake.sent(0x0402).count == 1)

        try await fixture.classic.startInquiry(duration: .milliseconds(300))
        #expect(await fixture.fake.sent(0x0401).last?[3] == 1)
        try await Task.sleep(for: .milliseconds(350))
        await fixture.fake.event(0x01, Data([0]))
        guard case .inquiryFinished(nil) = await fixture.events.next() else { Issue.record("not finished"); return }

        await fixture.fake.fail(0x0401, 0x11)
        await #expect(throws: BluetoothHostError.controllerStatus(0x11)) { try await fixture.classic.startInquiry() }
        try await fixture.classic.startInquiry()
        await fixture.controller.close()
        guard case .inquiryFinished(.some) = await fixture.events.next() else { Issue.record("not ended by the reset"); return }
    }

    @Test func connectingPausesTheInquiry() async throws {
        var fixture = try await ClassicFixture()
        try await fixture.classic.startInquiry()
        await fixture.fake.event(0x22, Data([1]) + Data(headset.littleEndian) + Data([1, 0, 4, 4, 0x24, 0x34, 0x12, 0xc4]))
        _ = await fixture.events.next()
        let classic = fixture.classic
        async let connecting = classic.connect(headset)
        let create = try await fixture.wait(0x0405)
        #expect(create == [Data(headset.littleEndian) + Data([0x18, 0xcc, 1, 0, 0x34, 0x92, 1])])
        #expect(await fixture.fake.sent(0x0402).count == 1)
        await #expect(throws: BluetoothHostError.busy) { _ = try await classic.connect(keyboard) }
        await fixture.fake.connected(headset, handle: 0x20)
        let link = try await connecting
        #expect(link.address == headset && link.handle == 0x20 && !link.incoming)
        #expect(try await classic.connect(headset) == link)
        _ = try await fixture.wait(0x0401, count: 2)
        guard case .connected(link) = await fixture.events.next() else { Issue.record("no link"); return }

        try await classic.disconnect(link)
        #expect(await fixture.fake.sent(0x0406) == [Data([0x20, 0, 0x13])])
        await fixture.fake.event(0x05, Data([0, 0x20, 0, 0x16]))
        guard case .disconnected(link, reason: 0x16) = await fixture.events.next() else { Issue.record("still linked"); return }
        await #expect(throws: BluetoothHostError.disconnected) { try await classic.send(link, channel: 1, payload: Data([1])) }
    }

    @Test func connectionsFailAndAreCancelled() async throws {
        let fixture = try await ClassicFixture()
        let classic = fixture.classic
        let failing = Task { try await classic.connect(headset) }
        _ = try await fixture.wait(0x0405)
        await fixture.fake.connected(headset, handle: 0, status: 0x04)
        await #expect(throws: BluetoothHostError.controllerStatus(0x04)) { _ = try await failing.value }

        await #expect(throws: BluetoothHostError.timedOut) { _ = try await classic.connect(headset, timeout: .milliseconds(100)) }
        #expect(await fixture.fake.sent(0x0408) == [Data(headset.littleEndian)])
        // The connection was made all the same: nobody wants it.
        await fixture.fake.connected(headset, handle: 0x21)
        #expect(try await fixture.wait(0x0406) == [Data([0x21, 0, 0x13])])
        #expect(await classic.connectedLinks().isEmpty)

        let lost = Task { try await classic.connect(headset) }
        _ = try await fixture.wait(0x0405, count: 3)
        await fixture.controller.close()
        await #expect(throws: BluetoothHostError.disconnected) { _ = try await lost.value }
    }

    @Test func devicesConnectOnlyWhileAllowed() async throws {
        var fixture = try await ClassicFixture()
        await fixture.fake.request(headset)
        #expect(try await fixture.wait(0x040a) == [Data(headset.littleEndian) + Data([0x0f])])
        try await fixture.classic.setVisibility(discoverable: true, connectable: true)
        #expect(await fixture.fake.sent(0x0c1a) == [Data([3])])
        await fixture.fake.request(headset)
        #expect(try await fixture.wait(0x0409) == [Data(headset.littleEndian) + Data([1])])
        await fixture.fake.connected(headset, handle: 0x22)
        guard case .connected(let link) = await fixture.events.next() else { Issue.record("no link"); return }
        #expect(link.incoming && link.deviceClass == 0x240404)
        // Audio, plain and extended.
        await fixture.fake.request(headset, type: 0)
        #expect(try await fixture.wait(0x040a, count: 2).last?.last == 0x0d)
        await fixture.fake.request(headset, type: 2)
        #expect(try await fixture.wait(0x042a).last?.last == 0x0d)

        try await fixture.classic.setSuspended(true)
        #expect(await fixture.fake.sent(0x0c1a).last == Data([0]))
        await fixture.fake.request(keyboard)
        _ = try await fixture.wait(0x040a, count: 3)
        try await fixture.classic.setSuspended(false)
        #expect(await fixture.fake.sent(0x0c1a).last == Data([3]))
        #expect(await fixture.fake.sent(0x0409).count == 1)
    }

    @Test func namesAreAskedForAndTold() async throws {
        let fixture = try await ClassicFixture()
        let classic = fixture.classic
        async let name = classic.remoteName(headset)
        #expect(try await fixture.wait(0x0419) == [Data(headset.littleEndian) + Data([2, 0, 0, 0])])
        // Another device's name isn't the answer.
        await fixture.fake.event(0x07, Data([0]) + Data(keyboard.littleEndian) + Data("No".utf8) + Data(count: 246))
        await fixture.fake.event(0x07, Data([0]) + Data(headset.littleEndian) + Data("Désk".utf8) + Data(count: 243))
        #expect(try await name == "Désk")

        try await classic.setIdentity(name: String(repeating: "é", count: 130), deviceClass: 0x1c010c)
        let local = try #require(await fixture.fake.sent(0x0c13).first)
        #expect(local.count == 248 && local.allSatisfy { $0 != 0 })
        #expect(await fixture.fake.sent(0x0c24) == [Data([0x0c, 0x01, 0x1c])])
        let response = try #require(await fixture.fake.sent(0x0c52).first)
        #expect(response.count == 241 && AdvertisementElement.localName(in: Data(response.dropFirst())) == String(repeating: "é", count: 119))
        await #expect(throws: BluetoothHostError.invalidParameter) { try await classic.setIdentity(name: "", deviceClass: 0x1000000) }
    }

    @Test func linksOfEachKindHaveTheirOwnBuffers() async throws {
        var fixture = try await ClassicFixture()
        let classic = fixture.classic
        async let connecting = classic.connect(headset)
        _ = try await fixture.wait(0x0405)
        await fixture.fake.connected(headset, handle: 0x20)
        let link = try await connecting
        _ = await fixture.events.next()
        // The one LE buffer is taken, so this LE packet's second part has to wait. The classic link doesn't.
        let controller = fixture.controller
        let le = Task { try await controller.sendL2CAP(handle: 1, channel: 4, payload: Data(count: 30)) }
        for _ in 0..<500 where await fixture.fake.acl.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try await classic.send(link, channel: 1, payload: Data(count: 60))
        let packets = await fixture.fake.acl.map { try? ACLPacket(data: $0) }
        #expect(packets.map { $0?.handle } == [1, 0x20])
        #expect(packets.map { $0?.payload.count } == [27, 64])
        await fixture.fake.event(0x13, Data([1, 1, 0, 1, 0]))
        try await le.value
        #expect(await fixture.fake.acl.count == 3)

        await fixture.fake.enqueue(.acl(try ACLPacket(handle: 0x20, boundary: 2, payload: Data([2, 0, 1, 0, 7])).data))
        await fixture.fake.enqueue(.acl(try ACLPacket(handle: 0x20, boundary: 1, payload: Data([8])).data))
        guard case .l2cap(let packet) = await fixture.events.next() else { Issue.record("no packet"); return }
        #expect(packet.channel == 1 && packet.payload == Data([7, 8]))

        // What a lost link had in the controller's buffers is free again.
        try await classic.send(link, channel: 1, payload: Data([1]))
        let waiting = Task { try await classic.send(link, channel: 1, payload: Data([2])) }
        for _ in 0..<20 { await Task.yield() }
        await fixture.fake.event(0x05, Data([0, 0x20, 0, 0x08]))
        await #expect(throws: BluetoothHostError.disconnected) { try await waiting.value }
        async let again = classic.connect(headset)
        _ = try await fixture.wait(0x0405, count: 2)
        await fixture.fake.connected(headset, handle: 0x20)
        let second = try await again
        try await classic.send(second, channel: 1, payload: Data([3]))
        try await classic.send(second, channel: 1, payload: Data([4]))
    }

    @Test func sharedBuffersServeBothKinds() async throws {
        let fixture = try await ClassicFixture(ClassicController(dedicated: false))
        #expect(await fixture.fake.sent(0x1005).count == 1)
        let classic = fixture.classic
        async let connecting = classic.connect(headset)
        _ = try await fixture.wait(0x0405)
        await fixture.fake.connected(headset, handle: 0x20)
        let link = try await connecting
        try await classic.send(link, channel: 1, payload: Data(count: 60))
        try await fixture.controller.sendL2CAP(handle: 1, channel: 4, payload: Data(count: 60))
        #expect(await fixture.fake.acl.map(\.count) == [68, 68])
    }
}
