import XCTest
@testable import USBMuxCore

final class MuxFrameTests: XCTestCase {
    func testVersionOneHeaderLayout() {
        let frame = MuxFrame(protocolID: 6, payload: Data([9, 9]))
        XCTAssertEqual([UInt8](frame.encoded(version: .v1)), [0, 0, 0, 6, 0, 0, 0, 10, 9, 9])
    }

    func testVersionTwoHeaderLayout() {
        let frame = MuxFrame(protocolID: 6, sequence: 0x0102, acknowledgement: 0x0304, payload: Data([7]))
        XCTAssertEqual([UInt8](frame.encoded(version: .v2)), [
            0, 0, 0, 6,  0, 0, 0, 17,  0xfe, 0xed, 0xfa, 0xce,  1, 2, 3, 4,  7
        ])
    }

    func testHandshakeFrameAlwaysUsesShortHeader() {
        let frame = MuxFrame(protocolID: MuxProtocol.version, payload: Data(count: 12))
        XCTAssertEqual(frame.encoded(version: .v2).count, 20)
    }

    func testParserRoundTripsBothVersionsInChunks() throws {
        for version in [MuxVersion.v1, .v2] {
            var parser = MuxFrameParser()
            parser.version = version
            let frames = (0..<3).map { MuxFrame(protocolID: 6, sequence: UInt16($0), acknowledgement: 1, payload: Data(repeating: UInt8($0), count: $0 * 5)) }
            let wire = frames.reduce(Data()) { $0 + $1.encoded(version: version) }
            var parsed: [MuxFrame] = []
            for start in stride(from: 0, to: wire.count, by: 3) {
                parser.append(wire[start..<min(wire.count, start + 3)])
                while let frame = try parser.next() { parsed.append(frame) }
            }
            XCTAssertEqual(parsed.map(\.payload), frames.map(\.payload))
            if version == .v2 { XCTAssertEqual(parsed.map(\.sequence), [0, 1, 2]) }
        }
    }

    func testParserRejectsBadMagicAndLength() {
        var parser = MuxFrameParser()
        parser.version = .v2
        var bad = MuxFrame(protocolID: 6).encoded(version: .v2)
        bad.replaceSubrange(8..<12, with: [0, 0, 0, 0])
        parser.append(bad)
        XCTAssertThrowsError(try parser.next()) { XCTAssertEqual($0 as? MuxFrameError, .badMagic(0)) }

        var short = MuxFrameParser()
        short.append(Data([0, 0, 0, 6, 0, 0, 0, 4]))
        XCTAssertThrowsError(try short.next())
    }

    func testSegmentRoundTrip() throws {
        let segment = MuxSegment(sourcePort: 40000, destinationPort: 62078, sequence: 5, acknowledgement: 9,
                                 flags: [.syn, .ack], window: 512, payload: Data("hi".utf8))
        let wire = segment.encoded()
        XCTAssertEqual(wire.count, 22)
        XCTAssertEqual(wire[12], 0x50)
        XCTAssertEqual(wire[13], 0x12)
        XCTAssertEqual(MuxSegment(decoding: wire), segment)
        XCTAssertNil(MuxSegment(decoding: wire.prefix(19)))
    }
}
