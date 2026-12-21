import XCTest
@testable import USBMuxCore

final class DeviceMuxTests: XCTestCase {
    func ready(version: MuxVersion = .v2) -> (DeviceMux, DeviceSim) {
        let sim = DeviceSim(version: version)
        let mux = DeviceMux(link: sim.link)
        mux.start()
        sim.flush()
        return (mux, sim)
    }

    func testVersionTwoHandshakeSendsSetup() {
        let (mux, sim) = ready()
        XCTAssertEqual(mux.state, .ready)
        XCTAssertEqual(mux.version, .v2)
        XCTAssertTrue(sim.sawSetup)
        XCTAssertEqual(sim.hostFrames.first?.protocolID, MuxProtocol.version)
        XCTAssertEqual(sim.hostFrames.first?.payload.prefix(4), Data([0, 0, 0, 2]))
    }

    func testVersionOneDeviceIsAcceptedWithoutSetup() {
        let (mux, sim) = ready(version: .v1)
        XCTAssertEqual(mux.version, .v1)
        XCTAssertFalse(sim.sawSetup)
    }

    func testConnectIsRefusedBeforeHandshake() {
        let sim = DeviceSim()
        sim.answersHandshake = false
        let mux = DeviceMux(link: sim.link)
        mux.start()
        XCTAssertNil(mux.connect(port: 22))
    }

    func testUnsupportedVersionClosesMux() {
        let sim = DeviceSim()
        let mux = DeviceMux(link: sim.link)
        var closes = 0
        mux.onClose = { closes += 1 }
        mux.start()
        var reply = ByteWriter()
        reply.bigEndian(UInt32(9)); reply.bigEndian(UInt32(0)); reply.bigEndian(UInt32(0))
        sim.link.onReceive?(MuxFrame(protocolID: MuxProtocol.version, payload: reply.data).encoded(version: .v1))
        XCTAssertEqual(mux.state, .closed)
        XCTAssertEqual(closes, 1)
    }

    func testStreamEstablishesAndMovesDataBothWays() {
        let (mux, sim) = ready()
        let connection = mux.connect(port: 62078)!
        var events: [MuxStream.Event] = []
        connection.onEvent = { events.append($0) }
        sim.flush()
        XCTAssertEqual(events, [.established])

        connection.write(Data("hello".utf8))
        XCTAssertEqual(sim.receivedBytes(hostPort: 1), Data("hello".utf8))
        XCTAssertEqual(sim.violations, 0)

        sim.sendData(toHostPort: 1, Data("world".utf8))
        sim.flush()
        XCTAssertEqual(events.last, .data(Data("world".utf8)))
    }

    func testRefusedPortReportsRefusal() {
        let (mux, sim) = ready()
        sim.refusedPorts = [22]
        let connection = mux.connect(port: 22)!
        var events: [MuxStream.Event] = []
        connection.onEvent = { events.append($0) }
        sim.flush()
        XCTAssertEqual(events, [.closed(.refused)])
    }

    func testConcurrentStreamsGetDistinctPorts() {
        let (mux, sim) = ready()
        let first = mux.connect(port: 1000)!
        let second = mux.connect(port: 2000)!
        var firstData = Data(), secondData = Data()
        first.onEvent = { if case let .data(d) = $0 { firstData.append(d) } }
        second.onEvent = { if case let .data(d) = $0 { secondData.append(d) } }
        sim.flush()
        sim.sendData(toHostPort: 2, Data("B".utf8))
        sim.sendData(toHostPort: 1, Data("A".utf8))
        sim.flush()
        XCTAssertEqual(firstData, Data("A".utf8))
        XCTAssertEqual(secondData, Data("B".utf8))
        XCTAssertEqual(sim.openHostPorts, [1, 2])
    }

    func testWritesAreHeldByTheDevicesWindowAndFlowAsItOpens() {
        let (mux, sim) = ready()
        let connection = mux.connect(port: 22)!
        connection.onEvent = { _ in }
        sim.flush()
        // The simulated device grants 65535 << 8 bytes; shrink it by lying in an ack.
        sim.sendRaw(MuxSegment(sourcePort: 22, destinationPort: 1, sequence: 0, acknowledgement: 0, flags: .ack, window: 1))
        sim.flush()
        connection.write(Data(repeating: 9, count: 1000))
        XCTAssertEqual(sim.receivedBytes(hostPort: 1).count, 256) // one scaled window unit
        XCTAssertEqual(connection.queuedByteCount, 744)

        var drained = false
        connection.onDrain = { drained = true }
        sim.sendRaw(MuxSegment(sourcePort: 22, destinationPort: 1, sequence: 0, acknowledgement: 256, flags: .ack, window: 4))
        sim.flush()
        XCTAssertEqual(sim.receivedBytes(hostPort: 1).count, 1000)
        XCTAssertTrue(drained)
    }

    func testHostResetIsSentAndStreamClosed() {
        let (mux, sim) = ready()
        let connection = mux.connect(port: 22)!
        var events: [MuxStream.Event] = []
        connection.onEvent = { events.append($0) }
        sim.flush()
        connection.close()
        XCTAssertEqual(sim.resets, [1])
        XCTAssertEqual(events.last, .closed(.local))
        connection.write(Data([1])) // ignored after closing
        XCTAssertTrue(sim.openHostPorts.isEmpty)
    }

    func testDeviceResetClosesStream() {
        let (mux, sim) = ready()
        let connection = mux.connect(port: 22)!
        var events: [MuxStream.Event] = []
        connection.onEvent = { events.append($0) }
        sim.flush()
        sim.reset(hostPort: 1)
        sim.flush()
        XCTAssertEqual(events.last, .closed(.reset))
    }

    func testOutOfOrderDataFromDeviceResetsOnlyThatStream() {
        let (mux, sim) = ready()
        let bad = mux.connect(port: 22)!, good = mux.connect(port: 23)!
        var badEvents: [MuxStream.Event] = [], goodEvents: [MuxStream.Event] = []
        bad.onEvent = { badEvents.append($0) }
        good.onEvent = { goodEvents.append($0) }
        sim.flush()
        sim.sendRaw(MuxSegment(sourcePort: 22, destinationPort: 1, sequence: 77, acknowledgement: 0, flags: .ack, window: .max, payload: Data([1])))
        sim.flush()
        XCTAssertEqual(badEvents.last, .closed(.protocolError))
        XCTAssertEqual(sim.resets, [1])
        XCTAssertEqual(goodEvents, [.established])
    }

    func testSegmentForUnknownPortIsIgnored() {
        let (mux, sim) = ready()
        sim.sendRaw(MuxSegment(sourcePort: 22, destinationPort: 99, sequence: 0, acknowledgement: 0, flags: .rst, window: 0))
        sim.flush()
        XCTAssertEqual(mux.state, .ready)
    }

    func testUnpluggingClosesEveryStreamOnceAndNotifies() {
        let (mux, sim) = ready()
        var closes = 0
        mux.onClose = { closes += 1 }
        let connection = mux.connect(port: 22)!
        var events: [MuxStream.Event] = []
        connection.onEvent = { events.append($0) }
        sim.flush()
        sim.link.unplug()
        sim.link.unplug()
        XCTAssertEqual(events, [.established, .closed(.deviceLost)])
        XCTAssertEqual(closes, 1)
        XCTAssertNil(mux.connect(port: 22))
    }

    func testGarbageFromDeviceClosesMux() {
        let (mux, sim) = ready()
        sim.link.onReceive?(Data([0, 0, 0, 6, 0, 0, 0, 4, 0, 0, 0, 0]))
        XCTAssertEqual(mux.state, .closed)
        XCTAssertTrue(sim.link.closed)
    }

    func testStreamsSurviveFragmentedBulkReads() {
        let (mux, sim) = ready()
        let connection = mux.connect(port: 22)!
        var received = Data()
        connection.onEvent = { if case let .data(d) = $0 { received.append(d) } }
        sim.flush()
        let segment = MuxSegment(sourcePort: 22, destinationPort: 1, sequence: 0, acknowledgement: 0, flags: .ack, window: .max, payload: Data("fragmented".utf8))
        let wire = MuxFrame(protocolID: MuxProtocol.tcp, sequence: 5, payload: segment.encoded()).encoded(version: .v2)
        for byte in wire { sim.link.onReceive?(Data([byte])) }
        XCTAssertEqual(received, Data("fragmented".utf8))
    }
}
