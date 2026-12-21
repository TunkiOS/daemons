import Foundation
@testable import USBMuxCore

/// A client connection held in memory.
final class FakeChannel: ClientChannel {
    var processID = 4242
    private(set) var written = Data()
    private(set) var closed = false
    private(set) var readingPaused = false
    var holdCompletions = false
    private var held: [() -> Void] = []
    private var parser = ClientPacketParser()
    var session: ClientSession!

    func send(_ data: Data, completion: (() -> Void)?) {
        written.append(data)
        if holdCompletions, let completion { held.append(completion) } else { completion?() }
    }

    func setReadingPaused(_ paused: Bool) { readingPaused = paused }
    func close() { closed = true }

    func releaseCompletions() {
        let pending = held
        held = []
        pending.forEach { $0() }
    }

    /// Packets written since the last call, with the raw stream consumed.
    func takePackets() -> [ClientPacket] {
        parser.append(written)
        written = Data()
        var packets: [ClientPacket] = []
        while let packet = try? parser.next() { packets.append(packet) }
        return packets
    }

    /// Sends a plist request and returns decoded replies that arrive synchronously.
    @discardableResult
    func request(_ request: ClientRequest, tag: UInt32 = 1, info: ClientInfo = ClientInfo(programName: "test", clientVersion: "1", libraryVersion: 3)) -> [(ClientPacket, [String: Any])] {
        session.receive(ClientPacket(version: 1, kind: ClientPacket.Kind.plist, tag: tag,
                                     payload: ClientMessage.encodeRequest(request, info: info)).encoded())
        return takePackets().map { ($0, ClientMessage.decodeDictionary($0.payload) ?? [:]) }
    }
}

/// A daemon wired to a temporary pair record directory.
final class DaemonHarness {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("daemon-\(UUID().uuidString)")
    let daemon: USBMuxDaemon

    init() { daemon = USBMuxDaemon(store: PairRecordStore(directory: directory)) }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func client() -> FakeChannel {
        let channel = FakeChannel()
        channel.session = daemon.accept(channel)
        return channel
    }

    /// Attaches a simulated device and completes its handshake.
    @discardableResult
    func plugIn(serial: String = "0000811000096C200EA1801E", product: UInt16 = 0x12a8, location: UInt32 = 0x0310_0000,
                version: MuxVersion = .v2) -> DeviceSim {
        let sim = DeviceSim(version: version)
        sim.echo = true
        daemon.attach(USBAttachedDevice(info: USBDeviceInfo(productID: product, locationID: location, speed: 480_000_000, serialNumber: serial), link: sim.link))
        sim.flush()
        return sim
    }
}
