import Foundation
import Testing
import Bluetooth
@testable import BluetoothHost

private func bytes(_ text: String) -> Data {
    let digits = text.filter { !$0.isWhitespace }
    return Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(digits.dropFirst($0).prefix(2), radix: 16)! })
}
private let device = BluetoothAddress(rawValue: "AA:BB:CC:DD:EE:01")!

@Suite struct RFCOMMFrameTests {
    @Test func framesAreEncodedAsTheProtocolSays() {
        let cases: [(RFCOMMFrame, String)] = [
            (RFCOMMFrame(.connect, channel: 0, isCommand: true), "03 3f 01 1c"),
            (RFCOMMFrame(.acknowledge, channel: 0, isCommand: true), "03 73 01 d7"),
            (RFCOMMFrame(.disconnect, channel: 0, isCommand: true), "03 53 01 fd"),
            (RFCOMMFrame(.connect, channel: 2, isCommand: true), "0b 3f 01 59"),
            (RFCOMMFrame(.data, channel: 0, isCommand: true, final: false, payload: bytes("e3 05 0b 8d")), "03 ef 09 e3 05 0b 8d 70"),
            (RFCOMMFrame(.data, channel: 0, isCommand: false, final: false, payload: bytes("e1 05 0b 8d")), "01 ef 09 e1 05 0b 8d aa"),
        ]
        for (frame, text) in cases {
            #expect(frame.data == bytes(text), "\(text)")
            #expect(RFCOMMFrame(bytes(text)) == frame, "\(text)")
        }
    }

    @Test(arguments: [0, 1, 127, 128, 1000, 32767]) func lengthsAndCredits(_ count: Int) {
        for credits: UInt8 in [0, 9] {
            let frame = RFCOMMFrame(.data, channel: 5, isCommand: false, final: credits > 0, credits: credits, payload: Data(repeating: 3, count: count))
            #expect(frame.data.count == count + (count < 128 ? 4 : 5) + (credits > 0 ? 1 : 0))
            #expect(RFCOMMFrame(frame.data) == frame)
        }
    }

    @Test func brokenFramesAreDropped() {
        // Cut off, damaged, too long, of an unknown kind, and with data where none belongs.
        for text in ["", "03", "03 3f 01", "03 3f 01 1d", "03 3f 01 1c 00", "02 3f 01 1c", "03 7f 01 1c", "03 ef 0b e3 05 0b 8d 70", "0b ff 01 00"] {
            #expect(RFCOMMFrame(bytes(text)) == nil, "\(text)")
        }
        #expect(RFCOMMFrame(Data([0x03, 0x3f, 0x03, 0x00, RFCOMMFrame.checksum([0x03, 0x3f, 0x03])])) == nil)
    }

    @Test func messagesAreReadOneAfterTheOther() {
        let long = RFCOMMMessage(RFCOMMMessage.test, isCommand: true, Data(count: 200)), short = RFCOMMMessage(RFCOMMMessage.flowOn, isCommand: false)
        #expect(short.data == bytes("a1 01") && long.data.prefix(3) == bytes("23 90 03"))
        #expect(RFCOMMMessage.read(long.data + short.data) == [long, short])
        for text in ["82 01", "83", "83 11 02", "23 00 00 00 01"] { #expect(RFCOMMMessage.read(bytes(text)) == nil) }
    }
}

private actor Packets {
    private(set) var all: [Data] = []
    func add(_ packet: Data) { all.append(packet) }
}
private actor Accepted {
    private(set) var channels: [RFCOMMChannel] = []
    func add(_ channel: RFCOMMChannel) { channels.append(channel) }
    func first() async throws -> RFCOMMChannel {
        while channels.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        return channels.removeFirst()
    }
}

/// A multiplexer whose device is written out byte by byte.
private struct Bench {
    let sent = Packets(), accepted = Accepted(), ends = Packets()
    let l2cap: ClassicChannel
    let session: RFCOMMSession

    init(initiator: Bool, encrypted: Bool = false, paired: Bool = true, mtu: UInt16 = 1024, patience: Duration = .seconds(30)) {
        let sent = sent, accepted = accepted, ends = ends
        l2cap = ClassicChannel(link: ClassicLink(identifier: UUID(), handle: 1, address: device, incoming: !initiator, deviceClass: nil), psm: 3, localMTU: 1024, remoteMTU: mtu,
                               incoming: !initiator, transmit: { await sent.add($0) }, disconnect: {})
        session = RFCOMMSession(l2cap: l2cap, initiator: initiator, patience: patience,
                                listener: { $0 == 1 ? RFCOMMListener(encrypted: encrypted) { await accepted.add($0) } : nil },
                                secure: { if !paired { throw BluetoothHostError.unauthorized } }, onEnd: { await ends.add(Data()) })
    }
    func receive(_ frame: RFCOMMFrame) async { await l2cap.deliver(frame.data) }
    func receive(_ text: String) async { await l2cap.deliver(bytes(text)) }
    /// The frame with a number, once it was sent.
    func frame(_ index: Int) async throws -> Data {
        for _ in 0..<1000 {
            let all = await sent.all
            if all.count > index { return all[index] }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("There was no frame \(index): \(await sent.all.map { Array($0) })")
        throw BluetoothHostError.timedOut
    }
    /// Messages of the device, which is the other side.
    func message(_ initiator: Bool, _ text: String) -> RFCOMMFrame { RFCOMMFrame(.data, channel: 0, isCommand: !initiator, final: false, payload: bytes(text)) }

    /// Begin, and open a channel to service 1 with frames of 100 bytes and the credits given.
    func open(credits: UInt8 = 7) async throws -> RFCOMMChannel {
        let session = session
        let starting = Task { try await session.start() }
        #expect(try await frame(0) == bytes("03 3f 01 1c"))
        await receive("03 73 01 d7")
        try await starting.value
        let opening = Task { try await session.open(1, frameSize: 1018) }
        #expect(try await frame(1) == bytes("03 ef 15 83 11 02 f0 07 00 fa 03 00 07 70"))
        await receive(message(true, "81 11 02 e0 07 00 64 00 00") .appending(credits))
        #expect(try await frame(2) == bytes("0b 3f 01 59"))
        await receive(RFCOMMFrame(.acknowledge, channel: 2, isCommand: true))
        #expect(try await frame(3) == bytes("03 ef 09 e3 05 0b 8d 70"))
        await receive(message(true, "e3 05 0b 8d"))
        #expect(try await frame(4) == bytes("03 ef 09 e1 05 0b 8d 70"))
        await receive(message(true, "e1 05 0b 8d"))
        return try #require(try await opening.value)
    }
    /// The device begins, and asks for service 1.
    func ask(frameSize: UInt8 = 100) async throws {
        try await session.start()
        await receive("03 3f 01 1c")
        #expect(try await frame(0) == bytes("03 73 01 d7"))
        await receive(message(false, "83 11 02 f0 00 00").appending(frameSize, 0, 0, 5))
    }
}
private extension RFCOMMFrame {
    func appending(_ more: UInt8...) -> RFCOMMFrame {
        var frame = self
        frame.payload += Data(more)
        return frame
    }
}
private func data(_ channel: UInt8, _ payload: String, credits: UInt8 = 0, initiator: Bool) -> RFCOMMFrame {
    RFCOMMFrame(.data, channel: channel, isCommand: initiator, final: credits > 0, credits: credits, payload: Data(payload.utf8))
}

@Suite(.timeLimit(.minutes(1))) struct RFCOMMSessionTests {
    @Test func aChannelOpensCarriesBytesAndCloses() async throws {
        let bench = Bench(initiator: true)
        let channel = try await bench.open()
        #expect(channel.number == 1 && !channel.incoming && channel.frameSize == 100 && channel.link.address == device)
        try await channel.send(Data(repeating: 9, count: 150))
        #expect(RFCOMMFrame(try await bench.frame(5)) == RFCOMMFrame(.data, channel: 2, isCommand: true, final: false, payload: Data(repeating: 9, count: 100)))
        #expect(RFCOMMFrame(try await bench.frame(6)) == RFCOMMFrame(.data, channel: 2, isCommand: true, final: false, payload: Data(repeating: 9, count: 50)))
        await bench.receive(data(2, "hello", initiator: false))
        // The device had 7 credits and used one. With what waits here, the rest of the 16 is 9.
        #expect(RFCOMMFrame(try await bench.frame(7)) == RFCOMMFrame(.data, channel: 2, isCommand: true, credits: 9))
        #expect(try await channel.receive() == Data("hello".utf8))

        await channel.close()
        #expect(RFCOMMFrame(try await bench.frame(8)) == RFCOMMFrame(.disconnect, channel: 2, isCommand: true))
        await #expect(throws: BluetoothHostError.disconnected) { try await channel.send(Data([1])) }
        // The last channel's end is the multiplexer's.
        await bench.receive(RFCOMMFrame(.acknowledge, channel: 2, isCommand: true))
        #expect(try await bench.frame(9) == bytes("03 53 01 fd"))
        #expect(try await bench.session.open(1, frameSize: 100) == nil)
        await bench.receive("03 73 01 d7")
        while await bench.ends.all.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await bench.session.isOver)
    }

    @Test func nothingIsSentWithoutCredits() async throws {
        let bench = Bench(initiator: true)
        let channel = try await bench.open(credits: 1)
        let sending = Task { try await channel.send(Data(count: 300)) }
        _ = try await bench.frame(5)
        let later = Task { try await channel.send(Data([1, 2])) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await bench.sent.all.count == 6)
        await bench.receive(data(2, "", credits: 1, initiator: false))
        _ = try await bench.frame(6)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await bench.sent.all.count == 7)
        // One that is given up leaves the rest its turn.
        sending.cancel()
        await #expect(throws: CancellationError.self) { try await sending.value }
        await bench.receive(data(2, "", credits: 5, initiator: false))
        try await later.value
        #expect(RFCOMMFrame(try await bench.frame(7))?.payload == Data([1, 2]))
        // The end of the channel ends the wait for more.
        let last = Task { try await channel.send(Data(count: 1000)) }
        _ = try await bench.frame(11)
        await bench.receive(RFCOMMFrame(.disconnect, channel: 2, isCommand: false))
        await #expect(throws: BluetoothHostError.disconnected) { try await last.value }
        #expect(RFCOMMFrame(try await bench.frame(12)) == RFCOMMFrame(.acknowledge, channel: 2, isCommand: false))
    }

    @Test func aDeviceThatSendsMoreThanItMayIsEnded() async throws {
        let bench = Bench(initiator: true)
        let channel = try await bench.open()
        // It gets 9 credits after its first frame, so 16 frames are allowed while nobody receives them.
        for _ in 0..<16 { await bench.receive(data(2, "x", initiator: false)) }
        #expect(RFCOMMFrame(try await bench.frame(5)) == RFCOMMFrame(.data, channel: 2, isCommand: true, credits: 9))
        try await Task.sleep(for: .milliseconds(50))
        #expect(await bench.sent.all.count == 6)
        await bench.receive(data(2, "x", initiator: false))
        #expect(RFCOMMFrame(try await bench.frame(6)) == RFCOMMFrame(.disconnect, channel: 2, isCommand: true))
        for _ in 0..<16 { #expect(try await channel.receive() == Data("x".utf8)) }
        await #expect(throws: BluetoothHostError.disconnected) { _ = try await channel.receive() }
    }

    @Test func aDeviceRefuses() async throws {
        let bench = Bench(initiator: true)
        let session = bench.session
        let starting = Task { try await session.start() }
        _ = try await bench.frame(0)
        await bench.receive("03 73 01 d7")
        try await starting.value
        // It has no such service.
        let missing = Task { try await session.open(4, frameSize: 100) }
        _ = try await bench.frame(1)
        await bench.receive(RFCOMMFrame(.disconnected, channel: 8, isCommand: true))
        await #expect(throws: BluetoothHostError.unsupported) { _ = try await missing.value }
        // It has no credits.
        let old = Task { try await session.open(1, frameSize: 100) }
        _ = try await bench.frame(2)
        await bench.receive(bench.message(true, "81 11 02 00 07 00 64 00 00 00"))
        await #expect(throws: BluetoothHostError.unsupported) { _ = try await old.value }
        #expect(try await bench.frame(3) == bytes("03 53 01 fd"))
    }

    @Test func aChannelIsNotLostWithAMultiplexerThatTheDeviceEnds() async throws {
        let bench = Bench(initiator: true)
        let session = bench.session
        let starting = Task { try await session.start() }
        _ = try await bench.frame(0)
        await bench.receive("03 73 01 d7")
        try await starting.value
        let opening = Task { try await session.open(1, frameSize: 100) }
        _ = try await bench.frame(1)
        await bench.receive(RFCOMMFrame(.disconnect, channel: 0, isCommand: false))
        // Nothing went wrong, and it can be asked for on another.
        #expect(try await opening.value == nil)
        #expect(RFCOMMFrame(try await bench.frame(2)) == RFCOMMFrame(.acknowledge, channel: 0, isCommand: false))
        #expect(await session.isOver)
    }

    @Test func aDeviceThatNeverAnswersIsGivenUp() async throws {
        let bench = Bench(initiator: true, patience: .milliseconds(100))
        await #expect(throws: BluetoothHostError.timedOut) { try await bench.session.start() }
        while await bench.ends.all.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await bench.ends.all.count == 1)
        let refused = Bench(initiator: true), session = refused.session
        let starting = Task { try await session.start() }
        _ = try await refused.frame(0)
        await refused.receive(RFCOMMFrame(.disconnected, channel: 0, isCommand: true))
        await #expect(throws: BluetoothHostError.unsupported) { try await starting.value }
    }

    @Test func devicesOpenChannelsToServices() async throws {
        let bench = Bench(initiator: false)
        try await bench.ask()
        #expect(RFCOMMFrame(try await bench.frame(1)) == bench.message(true, "81 11 02 e0 07 00 64 00 00 07"))
        await bench.receive("0b 3f 01 59")
        #expect(RFCOMMFrame(try await bench.frame(2)) == RFCOMMFrame(.acknowledge, channel: 2, isCommand: true))
        #expect(RFCOMMFrame(try await bench.frame(3)) == bench.message(true, "e3 05 0b 8d"))
        await bench.receive(bench.message(false, "e1 05 0b 8d e3 05 0b 8d"))
        let channel = try await bench.accepted.first()
        #expect(channel.incoming && channel.number == 1 && channel.frameSize == 100)
        try await channel.send(Data("ok".utf8))
        #expect(RFCOMMFrame(try await bench.frame(5)) == data(2, "ok", initiator: false))
        await bench.receive(RFCOMMFrame(.disconnect, channel: 0, isCommand: true))
        await #expect(throws: BluetoothHostError.disconnected) { _ = try await channel.receive() }
    }

    @Test func whatIsNotOfferedIsRefused() async throws {
        let bench = Bench(initiator: false, mtu: 60)
        try await bench.ask()
        // Frames fit into the packets that the device takes.
        #expect(RFCOMMFrame(try await bench.frame(1)) == bench.message(true, "81 11 02 e0 07 00 36 00 00 07"))
        let refusals: [(RFCOMMFrame, UInt8)] = [
            (bench.message(false, "83 11 08 f0 00 00 64 00 00 05"), 8),  // No service.
            (bench.message(false, "83 11 03 f0 00 00 64 00 00 05"), 3),  // The other side's number.
            (bench.message(false, "83 11 02 f0 00 00 05 00 00 05"), 2),  // Frames that are too small.
            (bench.message(false, "83 11 02 00 00 00 64 00 00 00"), 2),  // No credits.
            (RFCOMMFrame(.connect, channel: 8, isCommand: true), 8),
            (RFCOMMFrame(.disconnect, channel: 6, isCommand: true), 6),
            (data(6, "x", initiator: true), 6),
        ]
        for (index, (frame, channel)) in refusals.enumerated() {
            await bench.receive(frame)
            #expect(RFCOMMFrame(try await bench.frame(2 + index)) == RFCOMMFrame(.disconnected, channel: channel, isCommand: true))
        }
    }

    @Test func anEncryptedServiceRefusesADeviceThatIsNotPaired() async throws {
        let bench = Bench(initiator: false, encrypted: true, paired: false)
        try await bench.ask()
        _ = try await bench.frame(1)
        await bench.receive("0b 3f 01 59")
        #expect(RFCOMMFrame(try await bench.frame(2)) == RFCOMMFrame(.disconnected, channel: 2, isCommand: true))
        #expect(await bench.accepted.channels.isEmpty)
    }

    @Test func messagesAreAnswered() async throws {
        let bench = Bench(initiator: false)
        try await bench.ask()
        _ = try await bench.frame(1)
        let questions = [("23 05 68 69", "21 05 68 69"), ("a3 01", "a1 01"), ("63 01", "61 01"), ("93 03 0b", "91 11 0b 03 03 00 11 13 7f 3f"),
                         ("93 11 0b 07 03 00 11 13 7f 3f", "91 11 0b 07 03 00 11 13 7f 3f"), ("53 05 0b 03", "51 05 0b 03"), ("d3 01", "11 03 d3")]
        for (index, (question, answer)) in questions.enumerated() {
            await bench.receive(bench.message(false, question))
            #expect(RFCOMMFrame(try await bench.frame(2 + index)) == bench.message(true, answer), "\(question)")
        }
    }
}

/// Two hosts, each with a controller that gives its packets to the other.
@Suite(.timeLimit(.minutes(1))) struct RFCOMMTests {
    private struct Host {
        let fixture: ClassicFixture
        let l2cap: ClassicL2CAP
        let rfcomm: RFCOMM
        init(_ directory: URL) async throws {
            fixture = try await ClassicFixture()
            let security = ClassicSecurity(adapter: fixture.classic, store: try BondStore(path: directory.appendingPathComponent(UUID().uuidString)))
            l2cap = ClassicL2CAP(adapter: fixture.classic, security: security)
            rfcomm = RFCOMM(l2cap: l2cap)
            await security.open()
            await l2cap.open()
            try await rfcomm.open()
        }
    }

    @Test func hostsOpenChannelsToEachOther() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let here = try await Host(directory), there = try await Host(directory)
        await here.fixture.fake.completePackets(to: there.fixture.fake)
        await there.fixture.fake.completePackets(to: here.fixture.fake)
        let hereAddress = device, thereAddress = BluetoothAddress(rawValue: "AA:BB:CC:DD:EE:02")!
        let echo = Accepted(), sink = Accepted(), back = Accepted()
        #expect(try await there.rfcomm.listen(number: 2, encrypted: false) { await echo.add($0) } == 2)
        #expect(try await there.rfcomm.listen(encrypted: false) { await sink.add($0) } == 1)
        await #expect(throws: BluetoothHostError.busy) { _ = try await there.rfcomm.listen(number: 2) { _ in } }
        await #expect(throws: BluetoothHostError.invalidParameter) { _ = try await there.rfcomm.listen(number: 31) { _ in } }
        _ = try await here.rfcomm.listen(number: 2, encrypted: false) { await back.add($0) }

        try await there.fixture.classic.setVisibility(discoverable: false, connectable: true)
        await there.fixture.fake.request(hereAddress)
        _ = try await there.fixture.wait(0x0409)
        await there.fixture.fake.connected(hereAddress, handle: 0x20)
        while await there.fixture.classic.connectedLinks().isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        // Two channels at once share a multiplexer.
        let rfcomm = here.rfcomm
        let first = Task { try await rfcomm.connect(thereAddress, number: 2, encrypted: false) }
        let second = Task { try await rfcomm.connect(thereAddress, number: 1, encrypted: false) }
        _ = try await here.fixture.wait(0x0405)
        await here.fixture.fake.connected(thereAddress, handle: 0x20)
        let one = try await first.value, two = try await second.value
        let served = try await echo.first(), other = try await sink.first()
        #expect(served.number == 2 && other.number == 1 && one.frameSize == 1018)
        await #expect(throws: BluetoothHostError.busy) { _ = try await rfcomm.connect(thereAddress, number: 2, encrypted: false) }
        await #expect(throws: BluetoothHostError.unsupported) { _ = try await rfcomm.connect(thereAddress, number: 9, encrypted: false) }

        // More than both sides' windows, in both directions.
        let text = Data((0..<100_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let echoing = Task { while let part = try? await served.receive() { try await served.send(part) } }
        let sending = Task { try await one.send(text) }
        var got = Data()
        while got.count < text.count { got += try await one.receive() }
        try await sending.value
        #expect(got == text)

        // The other side uses the same multiplexer for its own.
        let reverse = try await there.rfcomm.connect(hereAddress, number: 2, encrypted: false), taken = try await back.first()
        try await reverse.send(Data("back".utf8))
        #expect(try await taken.receive() == Data("back".utf8))

        // One can be opened again at once, also as the only one.
        await one.close()
        _ = await echoing.result
        let again = try await rfcomm.connect(thereAddress, number: 2, encrypted: false)
        _ = try await echo.first()
        for channel in [again, two, reverse] { await channel.close() }
        let last = try await rfcomm.connect(thereAddress, number: 2, encrypted: false)
        try await last.send(Data([1]))
        #expect(try await echo.first().receive() == Data([1]))
    }
}
