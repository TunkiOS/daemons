import XCTest
@testable import USBMuxCore

final class ClientPacketTests: XCTestCase {
    func testHeaderLayoutIsLittleEndian() {
        let packet = ClientPacket(version: 1, kind: 8, tag: 0x0102_0304, payload: Data([0xaa, 0xbb]))
        XCTAssertEqual([UInt8](packet.encoded()), [
            18, 0, 0, 0,  1, 0, 0, 0,  8, 0, 0, 0,  4, 3, 2, 1,  0xaa, 0xbb
        ])
    }

    func testParserReassemblesByteAtATime() throws {
        let first = ClientPacket(version: 1, kind: 8, tag: 1, payload: Data("one".utf8))
        let second = ClientPacket(version: 0, kind: 3, tag: 2)
        var parser = ClientPacketParser()
        var parsed: [ClientPacket] = []
        for byte in first.encoded() + second.encoded() {
            parser.append(Data([byte]))
            while let packet = try parser.next() { parsed.append(packet) }
        }
        XCTAssertEqual(parsed, [first, second])
        XCTAssertEqual(parser.bufferedCount, 0)
    }

    func testParserWaitsForWholePacket() throws {
        var parser = ClientPacketParser()
        let wire = ClientPacket(version: 1, kind: 8, tag: 1, payload: Data(repeating: 1, count: 10)).encoded()
        parser.append(wire.prefix(20))
        XCTAssertNil(try parser.next())
        parser.append(wire.dropFirst(20))
        XCTAssertNotNil(try parser.next())
    }

    func testRejectsShortAndOversizeLengths() {
        var parser = ClientPacketParser()
        parser.append(Data([15, 0, 0, 0]))
        XCTAssertThrowsError(try parser.next()) { XCTAssertEqual($0 as? ClientPacketError, .invalidLength(15)) }
        var big = ClientPacketParser()
        big.append(Data([0, 0, 0, 0x7f]))
        XCTAssertThrowsError(try big.next())
    }

    func testTakeRemainingReturnsBytesAfterLastPacket() throws {
        var parser = ClientPacketParser()
        parser.append(ClientPacket(version: 1, kind: 8, tag: 1).encoded() + Data("raw".utf8))
        XCTAssertNotNil(try parser.next())
        XCTAssertEqual(parser.takeRemaining(), Data("raw".utf8))
        XCTAssertEqual(parser.bufferedCount, 0)
    }
}
