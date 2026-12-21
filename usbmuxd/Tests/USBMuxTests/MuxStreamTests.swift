import XCTest
@testable import USBMuxCore

final class MuxStreamTests: XCTestCase {
    func makeStream(capacity: Int = 1000, segment: Int = 100) -> MuxStream {
        MuxStream(localPort: 5, remotePort: 62078, receiveCapacity: capacity, maximumSegmentSize: segment)
    }

    func synAck(window: Int = 10_000) -> (MuxSegment, Int) {
        (MuxSegment(sourcePort: 62078, destinationPort: 5, sequence: 0, acknowledgement: 0, flags: [.syn, .ack], window: 0), window)
    }

    func data(_ stream: MuxStream, seq: UInt32, ack: UInt32 = 0, _ bytes: Data) -> MuxSegment {
        MuxSegment(sourcePort: 62078, destinationPort: 5, sequence: seq, acknowledgement: ack, flags: .ack, window: 0, payload: bytes)
    }

    func established(window: Int = 10_000, capacity: Int = 1000, segment: Int = 100) -> MuxStream {
        let stream = makeStream(capacity: capacity, segment: segment)
        _ = stream.open()
        let (syn, bytes) = synAck(window: window)
        _ = stream.receive(syn, peerWindowBytes: bytes)
        return stream
    }

    func testOpenProducesSyn() {
        let syn = makeStream().open()
        XCTAssertEqual(syn.flags, .syn)
        XCTAssertEqual(syn.sourcePort, 5)
        XCTAssertEqual(syn.destinationPort, 62078)
    }

    func testSynAckEstablishesAndAcknowledges() {
        let stream = makeStream()
        _ = stream.open()
        let (syn, window) = synAck()
        let output = stream.receive(syn, peerWindowBytes: window)
        XCTAssertEqual(stream.state, .established)
        XCTAssertEqual(output.events, [.established])
        XCTAssertEqual(output.segments.map(\.flags), [.ack])
    }

    func testResetWhileConnectingMeansRefused() {
        let stream = makeStream()
        _ = stream.open()
        let rst = MuxSegment(sourcePort: 62078, destinationPort: 5, sequence: 0, acknowledgement: 0, flags: [.rst, .ack], window: 0)
        let output = stream.receive(rst, peerWindowBytes: 0)
        XCTAssertEqual(output.events, [.closed(.refused)])
        XCTAssertTrue(output.segments.isEmpty)
        XCTAssertEqual(stream.state, .closed)
    }

    func testResetWhenEstablishedMeansReset() {
        let stream = established()
        let rst = MuxSegment(sourcePort: 62078, destinationPort: 5, sequence: 0, acknowledgement: 0, flags: .rst, window: 0)
        XCTAssertEqual(stream.receive(rst, peerWindowBytes: 0).events, [.closed(.reset)])
    }

    func testDataBeforeSynAckResetsStream() {
        let stream = makeStream()
        _ = stream.open()
        let output = stream.receive(data(stream, seq: 0, Data([1])), peerWindowBytes: 100)
        XCTAssertEqual(output.events, [.closed(.protocolError)])
        XCTAssertTrue(output.segments[0].flags.contains(.rst))
    }

    func testReceivedDataIsDeliveredAndAcknowledged() {
        let stream = established()
        let output = stream.receive(data(stream, seq: 0, Data("abc".utf8)), peerWindowBytes: 10_000)
        XCTAssertEqual(output.events, [.data(Data("abc".utf8))])
        XCTAssertEqual(output.segments.last?.acknowledgement, 3)
        XCTAssertEqual(stream.unconsumedByteCount, 3)
        _ = stream.receive(data(stream, seq: 3, Data("de".utf8)), peerWindowBytes: 10_000)
        XCTAssertEqual(stream.unconsumedByteCount, 5)
    }

    func testOutOfOrderDataResetsStream() {
        let stream = established()
        let output = stream.receive(data(stream, seq: 50, Data("late".utf8)), peerWindowBytes: 10_000)
        XCTAssertEqual(output.events, [.closed(.protocolError)])
        XCTAssertTrue(output.segments.contains { $0.flags.contains(.rst) })
        // Everything after closing is ignored and never answered with another reset.
        let after = stream.receive(data(stream, seq: 0, Data([1])), peerWindowBytes: 10_000)
        XCTAssertTrue(after.events.isEmpty && after.segments.isEmpty)
    }

    func testDuplicateDataIsDroppedWithoutDelivery() {
        let stream = established()
        _ = stream.receive(data(stream, seq: 0, Data("abcd".utf8)), peerWindowBytes: 10_000)
        let output = stream.receive(data(stream, seq: 0, Data("abcd".utf8)), peerWindowBytes: 10_000)
        XCTAssertTrue(output.events.isEmpty)
        XCTAssertEqual(output.segments.map(\.flags), [.ack])
        XCTAssertEqual(stream.state, .established)
    }

    func testDataBeyondAdvertisedWindowResetsStream() {
        let stream = established(capacity: 10)
        let output = stream.receive(data(stream, seq: 0, Data(repeating: 1, count: 11)), peerWindowBytes: 10_000)
        XCTAssertEqual(output.events, [.closed(.protocolError)])
    }

    func testWritesAreSegmentedAndLimitedByPeerWindow() {
        let stream = established(window: 250, segment: 100)
        let segments = stream.write(Data(repeating: 7, count: 400))
        XCTAssertEqual(segments.map(\.payload.count), [100, 100, 50])
        XCTAssertEqual(segments.map(\.sequence), [0, 100, 200])
        XCTAssertEqual(stream.queuedByteCount, 150)
        XCTAssertEqual(stream.inFlightByteCount, 250)

        // An acknowledgement that reopens the window releases the rest in order.
        let ack = MuxSegment(sourcePort: 62078, destinationPort: 5, sequence: 0, acknowledgement: 250, flags: .ack, window: 0)
        let output = stream.receive(ack, peerWindowBytes: 250)
        XCTAssertEqual(output.segments.map(\.payload.count), [100, 50])
        XCTAssertEqual(output.segments.map(\.sequence), [250, 350])
        XCTAssertEqual(stream.queuedByteCount, 0)
    }

    func testZeroWindowHoldsDataUntilUpdate() {
        let stream = established(window: 0)
        XCTAssertTrue(stream.write(Data([1, 2, 3])).isEmpty)
        let update = MuxSegment(sourcePort: 62078, destinationPort: 5, sequence: 0, acknowledgement: 0, flags: .ack, window: 0)
        XCTAssertEqual(stream.receive(update, peerWindowBytes: 10).segments.map(\.payload), [Data([1, 2, 3])])
    }

    func testWritesBeforeEstablishmentAreHeld() {
        let stream = makeStream(segment: 100)
        _ = stream.open()
        XCTAssertTrue(stream.write(Data([1, 2])).isEmpty)
        let (syn, window) = synAck()
        let output = stream.receive(syn, peerWindowBytes: window)
        XCTAssertEqual(output.segments.map(\.payload), [Data(), Data([1, 2])])
    }

    func testAcknowledgementBeyondSentDataResetsStream() {
        let stream = established()
        let ack = MuxSegment(sourcePort: 62078, destinationPort: 5, sequence: 0, acknowledgement: 99, flags: .ack, window: 0)
        XCTAssertEqual(stream.receive(ack, peerWindowBytes: 10).events, [.closed(.protocolError)])
    }

    func testConsumingDataReopensWindow() {
        let stream = established(capacity: 100)
        _ = stream.receive(data(stream, seq: 0, Data(repeating: 1, count: 80)), peerWindowBytes: 10_000)
        XCTAssertEqual(stream.advertisedWindowBytes, 20)
        XCTAssertTrue(stream.consumed(10).isEmpty) // 30 free: less than half of capacity opened
        let update = stream.consumed(70)
        XCTAssertEqual(update.count, 1)
        XCTAssertEqual(stream.advertisedWindowBytes, 100)
    }

    func testLocalResetSendsRstAndClosesOnce() {
        let stream = established()
        let first = stream.reset()
        XCTAssertTrue(first.segments[0].flags.contains(.rst))
        XCTAssertEqual(first.events, [.closed(.local)])
        let second = stream.reset()
        XCTAssertTrue(second.segments.isEmpty && second.events.isEmpty)
        XCTAssertTrue(stream.write(Data([1])).isEmpty)
    }

    func testDeviceLostClosesWithoutTraffic() {
        let stream = established()
        let output = stream.deviceLost()
        XCTAssertEqual(output.events, [.closed(.deviceLost)])
        XCTAssertTrue(output.segments.isEmpty)
    }
}
