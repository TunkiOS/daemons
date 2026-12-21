import XCTest
@testable import USBMuxCore

final class DaemonTests: XCTestCase {
    func message(_ packet: (ClientPacket, [String: Any])) -> String { packet.1["MessageType"] as? String ?? "" }
    func number(_ packet: (ClientPacket, [String: Any])) -> Int? { packet.1["Number"] as? Int }

    func testListenAnswersThenAnnouncesExistingAndNewDevices() {
        let harness = DaemonHarness()
        harness.plugIn(serial: "AAAAAAAA11111111BBBBBBBB")
        let client = harness.client()
        let replies = client.request(.listen(ClientInfo(programName: "t")), tag: 9)
        XCTAssertEqual(replies.count, 2)
        XCTAssertEqual(number(replies[0]), 0)
        XCTAssertEqual(replies[0].0.tag, 9)
        XCTAssertEqual(message(replies[1]), "Attached")
        XCTAssertEqual(replies[1].0.tag, 0)

        let sim = harness.plugIn(serial: "CCCCCCCC22222222DDDDDDDD")
        let events = client.takePackets().map { ClientMessage.decodeDictionary($0.payload) ?? [:] }
        XCTAssertEqual(events.map { $0["MessageType"] as? String }, ["Attached"])
        XCTAssertEqual(events[0]["DeviceID"] as? Int, 2)
        let properties = events[0]["Properties"] as? [String: Any]
        XCTAssertEqual(properties?["SerialNumber"] as? String, "CCCCCCCC-22222222DDDDDDDD")
        XCTAssertEqual(properties?["ConnectionType"] as? String, "USB")

        sim.link.unplug()
        let detach = client.takePackets().map { ClientMessage.decodeDictionary($0.payload) ?? [:] }
        XCTAssertEqual(detach.first?["MessageType"] as? String, "Detached")
        XCTAssertEqual(detach.first?["DeviceID"] as? Int, 2)
    }

    func testDeviceIsNotAnnouncedUntilHandshakeCompletes() {
        let harness = DaemonHarness()
        let client = harness.client()
        _ = client.request(.listen(ClientInfo()))
        let sim = DeviceSim()
        sim.answersHandshake = false
        harness.daemon.attach(USBAttachedDevice(info: USBDeviceInfo(productID: 1, locationID: 2, speed: 3, serialNumber: "X"), link: sim.link))
        XCTAssertTrue(client.takePackets().isEmpty)
        XCTAssertTrue(harness.daemon.attachedDevices.isEmpty)
        // A device that disappears mid-handshake is never announced or detached.
        sim.link.unplug()
        XCTAssertTrue(client.takePackets().isEmpty)
    }

    func testListDevicesReturnsSnapshotWithoutResult() {
        let harness = DaemonHarness()
        harness.plugIn()
        let client = harness.client()
        let replies = client.request(.listDevices, tag: 4)
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(replies[0].0.tag, 4)
        let list = replies[0].1["DeviceList"] as? [[String: Any]]
        XCTAssertEqual(list?.count, 1)
        XCTAssertEqual(list?[0]["DeviceID"] as? Int, 1)
        XCTAssertEqual(harness.client().request(.listDevices).count, 1)
    }

    func testDeviceIDsAreNeverReused() {
        let harness = DaemonHarness()
        let first = harness.plugIn()
        first.link.unplug()
        harness.plugIn()
        XCTAssertEqual(harness.daemon.attachedDevices.map(\.id), [2])
    }

    func testConnectEstablishesTunnelAndForwardsBytes() throws {
        let harness = DaemonHarness()
        let sim = harness.plugIn()
        let client = harness.client()
        client.session.receive(ClientPacket(version: 1, kind: 8, tag: 3,
            payload: ClientMessage.encodeRequest(.connect(deviceID: 1, port: 62078))).encoded())
        XCTAssertTrue(client.takePackets().isEmpty) // waits for the device
        sim.flush()
        let reply = client.takePackets()
        XCTAssertEqual(reply.count, 1)
        XCTAssertEqual(reply[0].tag, 3)
        XCTAssertEqual(ClientMessage.decodeDictionary(reply[0].payload)?["Number"] as? Int, 0)

        client.session.receive(Data("ping".utf8))
        XCTAssertEqual(sim.receivedBytes(hostPort: 1), Data("ping".utf8))
        sim.flush() // the echo
        XCTAssertEqual(client.written, Data("ping".utf8))
    }

    func testBytesPipelinedAfterConnectReachTheDevice() {
        let harness = DaemonHarness()
        let sim = harness.plugIn()
        let client = harness.client()
        let connect = ClientPacket(version: 1, kind: 8, tag: 1, payload: ClientMessage.encodeRequest(.connect(deviceID: 1, port: 22))).encoded()
        client.session.receive(connect + Data("early".utf8))
        client.session.receive(Data("+more".utf8))
        sim.flush()
        XCTAssertEqual(sim.receivedBytes(hostPort: 1), Data("early+more".utf8))
    }

    func testConnectToRefusedPortReportsResult3AndCloses() {
        let harness = DaemonHarness()
        let sim = harness.plugIn()
        sim.refusedPorts = [9999]
        let client = harness.client()
        client.session.receive(ClientPacket(version: 1, kind: 8, tag: 1, payload: ClientMessage.encodeRequest(.connect(deviceID: 1, port: 9999))).encoded())
        sim.flush()
        XCTAssertEqual(client.takePackets().compactMap { ClientMessage.decodeDictionary($0.payload)?["Number"] as? Int }, [3])
        XCTAssertTrue(client.closed)
        XCTAssertEqual(harness.daemon.clientCount, 0)
    }

    func testConnectToUnknownDeviceAndMissingFields() {
        let harness = DaemonHarness()
        let client = harness.client()
        XCTAssertEqual(client.request(.connect(deviceID: 99, port: 512)).compactMap(number), [2])
        XCTAssertEqual(client.request(.connect(deviceID: nil, port: nil)).compactMap(number), [5])
    }

    func testClientDisconnectResetsTheDeviceStream() {
        let harness = DaemonHarness()
        let sim = harness.plugIn()
        let client = harness.client()
        client.session.receive(ClientPacket(version: 1, kind: 8, tag: 1, payload: ClientMessage.encodeRequest(.connect(deviceID: 1, port: 22))).encoded())
        sim.flush()
        _ = client.takePackets()
        client.session.channelDidClose()
        XCTAssertEqual(sim.resets, [1])
        XCTAssertEqual(harness.daemon.clientCount, 0)
    }

    func testClientDisconnectWhileConnectingResetsStream() {
        let harness = DaemonHarness()
        let sim = harness.plugIn()
        let client = harness.client()
        client.session.receive(ClientPacket(version: 1, kind: 8, tag: 1, payload: ClientMessage.encodeRequest(.connect(deviceID: 1, port: 22))).encoded())
        client.session.channelDidClose()
        sim.flush()
        XCTAssertEqual(sim.resets, [1])
    }

    func testUnpluggingClosesTunneledClients() {
        let harness = DaemonHarness()
        let sim = harness.plugIn()
        let client = harness.client()
        client.session.receive(ClientPacket(version: 1, kind: 8, tag: 1, payload: ClientMessage.encodeRequest(.connect(deviceID: 1, port: 22))).encoded())
        sim.flush()
        sim.link.unplug()
        XCTAssertTrue(client.closed)
    }

    func testDeviceResetClosesTunneledClient() {
        let harness = DaemonHarness()
        let sim = harness.plugIn()
        let client = harness.client()
        client.session.receive(ClientPacket(version: 1, kind: 8, tag: 1, payload: ClientMessage.encodeRequest(.connect(deviceID: 1, port: 22))).encoded())
        sim.flush()
        sim.reset(hostPort: 1)
        sim.flush()
        XCTAssertTrue(client.closed)
    }

    func testSlowClientWithholdsWindowUpdatesUntilItDrains() {
        let harness = DaemonHarness()
        let sim = harness.plugIn()
        let client = harness.client()
        client.holdCompletions = true
        client.session.receive(ClientPacket(version: 1, kind: 8, tag: 1, payload: ClientMessage.encodeRequest(.connect(deviceID: 1, port: 22))).encoded())
        sim.flush()
        _ = client.takePackets()
        // Four times the stream's receive capacity, all echoed back.
        let big = Data(repeating: 0x5a, count: 512 * 1024)
        client.session.receive(big)
        for _ in 0..<64 { sim.flush() }
        XCTAssertLessThan(client.written.count, big.count) // the device stalled at the window
        XCTAssertGreaterThan(client.written.count, 0)
        var rounds = 0
        while client.written.count < big.count, rounds < 200 {
            client.releaseCompletions()
            sim.flush()
            rounds += 1
        }
        XCTAssertEqual(client.written.count, big.count)
        XCTAssertFalse(client.closed)
    }

    func testReadingPausesWhenDeviceCannotKeepUp() {
        let harness = DaemonHarness()
        let sim = harness.plugIn()
        sim.echo = false
        let client = harness.client()
        client.session.receive(ClientPacket(version: 1, kind: 8, tag: 1, payload: ClientMessage.encodeRequest(.connect(deviceID: 1, port: 22))).encoded())
        sim.flush()
        // Starve the host's window: the device acknowledges nothing and advertises almost none.
        sim.sendRaw(MuxSegment(sourcePort: 22, destinationPort: 1, sequence: 0, acknowledgement: 0, flags: .ack, window: 0))
        sim.flush()
        client.session.receive(Data(repeating: 1, count: 300 * 1024))
        XCTAssertTrue(client.readingPaused)
        sim.sendRaw(MuxSegment(sourcePort: 22, destinationPort: 1, sequence: 0, acknowledgement: 0, flags: .ack, window: .max))
        sim.flush()
        XCTAssertFalse(client.readingPaused)
        XCTAssertEqual(sim.receivedBytes(hostPort: 1).count, 300 * 1024)
    }

    func testBUIDIsStableAcrossClients() throws {
        let harness = DaemonHarness()
        let first = harness.client().request(.readBUID)[0].1["BUID"] as? String
        let second = harness.client().request(.readBUID)[0].1["BUID"] as? String
        XCTAssertNotNil(UUID(uuidString: try XCTUnwrap(first)))
        XCTAssertEqual(first, second)
    }

    func testPairRecordLifecycleAndPairedEvent() throws {
        let harness = DaemonHarness()
        harness.plugIn()
        let listener = harness.client()
        _ = listener.request(.listen(ClientInfo()))
        _ = listener.takePackets()
        let client = harness.client()
        let id = "00008110-00096C200EA1801E"
        XCTAssertEqual(client.request(.readPairRecord(id: id)).compactMap(number), [2])
        XCTAssertEqual(client.request(.savePairRecord(id: id, data: Data("plist".utf8), deviceID: 1)).compactMap(number), [0])
        XCTAssertEqual(client.request(.readPairRecord(id: id))[0].1["PairRecordData"] as? Data, Data("plist".utf8))
        let paired = listener.takePackets().compactMap { ClientMessage.decodeDictionary($0.payload) }
        XCTAssertEqual(paired.first?["MessageType"] as? String, "Paired")
        XCTAssertEqual(paired.first?["DeviceID"] as? Int, 1)
        XCTAssertEqual(client.request(.deletePairRecord(id: id)).compactMap(number), [0])
        XCTAssertEqual(client.request(.deletePairRecord(id: id)).compactMap(number), [2])
        XCTAssertEqual(client.request(.readPairRecord(id: id)).compactMap(number), [2])
    }

    func testPairRecordArgumentErrors() {
        let harness = DaemonHarness()
        let client = harness.client()
        XCTAssertEqual(client.request(.readPairRecord(id: nil)).compactMap(number), [22])
        XCTAssertEqual(client.request(.savePairRecord(id: "x", data: nil, deviceID: nil)).compactMap(number), [22])
        XCTAssertEqual(client.request(.savePairRecord(id: "../x", data: Data([1]), deviceID: nil)).compactMap(number), [22])
        XCTAssertEqual(client.request(.deletePairRecord(id: nil)).compactMap(number), [22])
    }

    func testListListenersDescribesSubscribers() {
        let harness = DaemonHarness()
        let listener = harness.client()
        _ = listener.request(.listen(ClientInfo(programName: "watcher", libraryVersion: 3, bundleID: "org.example.watcher", connectionType: 1)))
        let entries = harness.client().request(.listListeners)[0].1["ListenerList"] as? [[String: Any]]
        XCTAssertEqual(entries?.count, 1)
        XCTAssertEqual(entries?[0]["ProgName"] as? String, "watcher")
        XCTAssertEqual(entries?[0]["ID String"] as? String, "1-watcher[4242]")
        XCTAssertEqual(entries?[0]["ConnType"] as? Int, 1)
        XCTAssertEqual(entries?[0]["BundleID"] as? String, "org.example.watcher")
    }

    func testUnknownMessageGetsBadCommand() {
        let harness = DaemonHarness()
        XCTAssertEqual(harness.client().request(.unsupported("Bogus")).compactMap(number), [1])
    }

    func testUnsupportedHeaderVersionGetsBadVersion() {
        let harness = DaemonHarness()
        let client = harness.client()
        client.session.receive(ClientPacket(version: 7, kind: 8, tag: 5).encoded())
        let replies = client.takePackets()
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(replies[0].tag, 5)
    }

    func testGarbageClosesTheClient() {
        let harness = DaemonHarness()
        let client = harness.client()
        client.session.receive(Data(repeating: 0xff, count: 16))
        XCTAssertTrue(client.closed)
        XCTAssertEqual(harness.daemon.clientCount, 0)
    }

    // MARK: Binary dialect

    func testBinaryListenAndConnect() {
        let harness = DaemonHarness()
        let sim = harness.plugIn(serial: "SERIAL")
        let client = harness.client()
        client.session.receive(ClientPacket(version: 0, kind: ClientPacket.Kind.listen, tag: 1).encoded())
        let listen = client.takePackets()
        XCTAssertEqual(listen.map(\.kind), [ClientPacket.Kind.result, ClientPacket.Kind.deviceAdd])
        XCTAssertEqual(listen[0].payload, Data([0, 0, 0, 0]))
        XCTAssertEqual(listen[1].payload.count, 268)

        harness.plugIn(serial: "OTHER").link.unplug()
        let later = client.takePackets()
        XCTAssertEqual(later.map(\.kind), [ClientPacket.Kind.deviceAdd, ClientPacket.Kind.deviceRemove])
        XCTAssertEqual(later[1].payload, Data([2, 0, 0, 0]))

        let tunnel = harness.client()
        tunnel.session.receive(ClientPacket(version: 0, kind: ClientPacket.Kind.connect, tag: 2,
                                            payload: ClientMessage.encodeBinaryConnect(deviceID: 1, port: 22)).encoded())
        sim.flush()
        let result = tunnel.takePackets()
        XCTAssertEqual(result.map(\.kind), [ClientPacket.Kind.result])
        XCTAssertEqual(result[0].payload, Data([0, 0, 0, 0]))
        XCTAssertEqual(sim.openHostPorts, [1])
    }

    func testBinaryUnknownCommand() {
        let harness = DaemonHarness()
        let client = harness.client()
        client.session.receive(ClientPacket(version: 0, kind: 77, tag: 1).encoded())
        XCTAssertEqual(client.takePackets()[0].payload, Data([1, 0, 0, 0]))
    }

    func testVersionOneDeviceWorksEndToEnd() {
        let harness = DaemonHarness()
        let sim = harness.plugIn(version: .v1)
        let client = harness.client()
        client.session.receive(ClientPacket(version: 1, kind: 8, tag: 1, payload: ClientMessage.encodeRequest(.connect(deviceID: 1, port: 22))).encoded())
        sim.flush()
        _ = client.takePackets()
        client.session.receive(Data("v1".utf8))
        sim.flush()
        XCTAssertEqual(client.written, Data("v1".utf8))
    }
}
