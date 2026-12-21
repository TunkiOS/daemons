import Dispatch
import XCTest
@testable import USBMuxCore
@testable import USBMuxServer
import Darwin

/// A blocking unix-socket client with timeouts, like a client library.
final class TestClient {
    let descriptor: Int32
    var parser = ClientPacketParser()
    var tag: UInt32 = 0

    init(path: String) throws {
        descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno)!) }
    }

    deinit { close(descriptor) }

    func write(_ data: Data) {
        var offset = 0
        while offset < data.count {
            let count = data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress! + offset, data.count - offset) }
            if count <= 0 { return }
            offset += count
        }
    }

    func send(_ request: ClientRequest, version: UInt32 = 1) {
        tag += 1
        write(ClientPacket(version: version, kind: ClientPacket.Kind.plist, tag: tag, payload: ClientMessage.encodeRequest(request)).encoded())
    }

    /// Reads up to `count` bytes (fewer at EOF), or `nil` on timeout with nothing read.
    func readBytes(_ count: Int, timeout: TimeInterval = 5) -> Data? {
        var result = Data()
        let deadline = Date().addingTimeInterval(timeout)
        while result.count < count {
            let remaining = Int32(max(0, deadline.timeIntervalSinceNow) * 1000)
            var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, remaining) > 0 else { break }
            var buffer = [UInt8](repeating: 0, count: min(65_536, count - result.count))
            let got = read(descriptor, &buffer, buffer.count)
            if got <= 0 { break }
            result.append(contentsOf: buffer[0..<got])
        }
        return result.isEmpty && count > 0 ? nil : result
    }

    func packet(timeout: TimeInterval = 5) -> (ClientPacket, [String: Any])? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let packet = try? parser.next() { return (packet, ClientMessage.decodeDictionary(packet.payload) ?? [:]) }
            guard let bytes = readBytes(1, timeout: max(0.01, deadline.timeIntervalSinceNow)) else { return nil }
            parser.append(bytes)
        }
        return nil
    }

    /// Whether the peer closed the connection within the timeout.
    func reachedEOF(timeout: TimeInterval = 5) -> Bool {
        var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&poller, 1, Int32(timeout * 1000)) > 0 else { return false }
        var byte: UInt8 = 0
        return read(descriptor, &byte, 1) == 0
    }
}

final class SocketServerTests: XCTestCase {
    var path: String!
    var directory: URL!
    var server: USBMuxServer!
    var sims: [DeviceSim] = []

    override func setUpWithError() throws {
        let name = UUID().uuidString.prefix(8)
        path = FileManager.default.temporaryDirectory.appendingPathComponent("mux-\(name).sock").path
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("lockdown-\(name)")
        server = USBMuxServer(daemon: USBMuxDaemon(store: PairRecordStore(directory: directory)), socketPath: path)
        try server.start()
    }

    override func tearDown() {
        server.stop()
        sims = []
        try? FileManager.default.removeItem(at: directory)
    }

    func plugIn(serial: String = "0000811000096C200EA1801E", echo: Bool = true, refusing: Set<UInt16> = []) -> DeviceSim {
        let sim = DeviceSim()
        sim.echo = echo
        sim.refusedPorts = refusing
        sim.queue = server.queue
        sims.append(sim)
        server.queue.sync {
            server.daemon.attach(USBAttachedDevice(info: USBDeviceInfo(productID: 0x12a8, locationID: 1, speed: 480_000_000, serialNumber: serial), link: sim.link))
        }
        return sim
    }

    func waitForDevices(_ count: Int) {
        for _ in 0..<500 {
            if server.queue.sync(execute: { server.daemon.attachedDevices.count }) == count { return }
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTFail("devices did not reach \(count)")
    }

    func connected(to port: UInt16, deviceID: Int = 1) throws -> TestClient {
        let client = try TestClient(path: path)
        client.send(.connect(deviceID: deviceID, port: port))
        let reply = try XCTUnwrap(client.packet())
        XCTAssertEqual(reply.1["Number"] as? Int, 0)
        return client
    }

    func testSocketIsWorldAccessible() throws {
        var info = stat()
        XCTAssertEqual(stat(path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o666)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFSOCK)
    }

    func testStartReplacesStaleSocketFile() throws {
        server.stop()
        FileManager.default.createFile(atPath: path, contents: Data("stale".utf8))
        server = USBMuxServer(daemon: USBMuxDaemon(store: PairRecordStore(directory: directory)), socketPath: path)
        try server.start()
        XCTAssertNoThrow(try TestClient(path: path))
    }

    func testOverlongPathIsRejected() {
        let long = USBMuxServer(daemon: USBMuxDaemon(store: PairRecordStore(directory: directory)), socketPath: "/tmp/" + String(repeating: "x", count: 200))
        XCTAssertThrowsError(try long.start()) { XCTAssertEqual($0 as? USBMuxServerError, .pathTooLong("/tmp/" + String(repeating: "x", count: 200))) }
    }

    func testListenOverRealSocketSeesAttachAndDetach() throws {
        let client = try TestClient(path: path)
        client.send(.listen(ClientInfo(programName: "socket-test")))
        XCTAssertEqual(client.packet()?.1["Number"] as? Int, 0)
        let sim = plugIn()
        let attached = try XCTUnwrap(client.packet())
        XCTAssertEqual(attached.1["MessageType"] as? String, "Attached")
        XCTAssertEqual(attached.0.tag, 0)
        server.queue.sync { sim.link.unplug() }
        let detached = try XCTUnwrap(client.packet())
        XCTAssertEqual(detached.1["MessageType"] as? String, "Detached")
    }

    func testListDevicesAndPairRecordsOverRealSocket() throws {
        _ = plugIn()
        waitForDevices(1)
        let client = try TestClient(path: path)
        client.send(.listDevices)
        let list = try XCTUnwrap(client.packet()?.1["DeviceList"] as? [[String: Any]])
        XCTAssertEqual(list.count, 1)

        client.send(.readBUID)
        XCTAssertEqual((client.packet()?.1["BUID"] as? String)?.count, 36)
        client.send(.savePairRecord(id: "rec", data: Data([1, 2, 3]), deviceID: 1))
        XCTAssertEqual(client.packet()?.1["Number"] as? Int, 0)
        client.send(.readPairRecord(id: "rec"))
        XCTAssertEqual(client.packet()?.1["PairRecordData"] as? Data, Data([1, 2, 3]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("rec.plist").path))
    }

    func testRequestSplitIntoSingleBytesIsHandled() throws {
        let client = try TestClient(path: path)
        let wire = ClientPacket(version: 1, kind: 8, tag: 5, payload: ClientMessage.encodeRequest(.listDevices)).encoded()
        for byte in wire {
            client.write(Data([byte]))
            Thread.sleep(forTimeInterval: 0.0005)
        }
        XCTAssertEqual(client.packet()?.0.tag, 5)
    }

    func testTunnelEchoesThroughTheDevice() throws {
        _ = plugIn()
        waitForDevices(1)
        let client = try connected(to: 62078)
        client.write(Data("hello device".utf8))
        XCTAssertEqual(client.readBytes(12), Data("hello device".utf8))
    }

    func testLargeTransferIsFlowControlledEndToEnd() throws {
        let sim = plugIn()
        waitForDevices(1)
        let client = try connected(to: 62078)
        let payload = Data((0..<(2 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ ($0 >> 8)) })
        let writer = Thread { client.write(payload) }
        writer.start()
        let echoed = try XCTUnwrap(client.readBytes(payload.count, timeout: 30))
        XCTAssertEqual(echoed.count, payload.count)
        XCTAssertTrue(echoed == payload)
        XCTAssertEqual(sim.violations, 0)
    }

    func testClientDisconnectResetsDeviceStream() throws {
        let sim = plugIn()
        waitForDevices(1)
        var client: TestClient? = try connected(to: 22)
        XCTAssertEqual(sim.openHostPorts, [1])
        client = nil
        var waited = 0
        while sim.resets.isEmpty, waited < 500 {
            Thread.sleep(forTimeInterval: 0.01)
            waited += 1
        }
        XCTAssertEqual(sim.resets, [1])
    }

    func testRefusedConnectGivesResult3ThenEOF() throws {
        _ = plugIn(refusing: [9999])
        waitForDevices(1)
        let client = try TestClient(path: path)
        client.send(.connect(deviceID: 1, port: 9999))
        XCTAssertEqual(client.packet()?.1["Number"] as? Int, 3)
        XCTAssertTrue(client.reachedEOF())
    }

    func testUnpluggedDeviceClosesTunnelAndRejectsNewConnects() throws {
        let sim = plugIn()
        waitForDevices(1)
        let client = try connected(to: 22)
        server.queue.sync { sim.link.unplug() }
        XCTAssertTrue(client.reachedEOF())
        let late = try TestClient(path: path)
        late.send(.connect(deviceID: 1, port: 22))
        XCTAssertEqual(late.packet()?.1["Number"] as? Int, 2)
    }

    func testDeviceInitiatedDataReachesClient() throws {
        let sim = plugIn(echo: false)
        waitForDevices(1)
        let client = try connected(to: 22)
        sim.sendData(toHostPort: 1, Data("banner".utf8))
        XCTAssertEqual(client.readBytes(6), Data("banner".utf8))
    }

    func testManyClientsShareOneDevice() throws {
        _ = plugIn()
        waitForDevices(1)
        let clients = try (0..<8).map { _ in try connected(to: 62078) }
        for (index, client) in clients.enumerated() { client.write(Data("client-\(index)".utf8)) }
        for (index, client) in clients.enumerated() {
            XCTAssertEqual(client.readBytes("client-\(index)".utf8.count), Data("client-\(index)".utf8))
        }
    }

    func testGarbageClosesOnlyThatClient() throws {
        let bad = try TestClient(path: path)
        let good = try TestClient(path: path)
        bad.write(Data(repeating: 0xee, count: 32))
        XCTAssertTrue(bad.reachedEOF())
        good.send(.readBUID)
        XCTAssertNotNil(good.packet())
    }
}
