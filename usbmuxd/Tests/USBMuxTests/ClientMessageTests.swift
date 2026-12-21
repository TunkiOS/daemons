import XCTest
@testable import USBMuxCore

final class ClientMessageTests: XCTestCase {
    func roundTrip(_ request: ClientRequest) throws -> ClientRequest {
        try ClientMessage.decodeRequest(plist: ClientMessage.encodeRequest(request, info: ClientInfo(programName: "t", clientVersion: "1", libraryVersion: 3)))
    }

    func testRequestsRoundTrip() throws {
        let requests: [ClientRequest] = [
            .listDevices, .listListeners, .readBUID,
            .connect(deviceID: 7, port: 62078),
            .readPairRecord(id: "AAAA-BBBB"),
            .savePairRecord(id: "AAAA-BBBB", data: Data([1, 2, 3]), deviceID: 4),
            .deletePairRecord(id: "AAAA-BBBB"),
            .unsupported("Frobnicate")
        ]
        for request in requests { XCTAssertEqual(try roundTrip(request), request) }
    }

    func testListenCarriesClientMetadata() throws {
        let info = ClientInfo(programName: "tool", clientVersion: "1.2", libraryVersion: 3, connectionType: 1)
        let decoded = try ClientMessage.decodeRequest(plist: ClientMessage.encodeRequest(.listen(info), info: info))
        XCTAssertEqual(decoded, .listen(info))
    }

    func testConnectPortIsByteSwappedOnTheWire() throws {
        let body = ClientMessage.encodeRequest(.connect(deviceID: 1, port: 62078))
        let dictionary = try XCTUnwrap(ClientMessage.decodeDictionary(body))
        // 62078 is 0xF27E; the wire value is 0x7EF2.
        XCTAssertEqual(dictionary["PortNumber"] as? Int, 0x7EF2)
    }

    func testMissingFieldsDecodeAsNil() throws {
        let body = ClientMessage.plist(["MessageType": "Connect"])
        XCTAssertEqual(try ClientMessage.decodeRequest(plist: body), .connect(deviceID: nil, port: nil))
        let pair = ClientMessage.plist(["MessageType": "ReadPairRecord"])
        XCTAssertEqual(try ClientMessage.decodeRequest(plist: pair), .readPairRecord(id: nil))
    }

    func testMalformedPayloadsThrow() {
        XCTAssertThrowsError(try ClientMessage.decodeRequest(plist: Data("not a plist".utf8)))
        XCTAssertThrowsError(try ClientMessage.decodeRequest(plist: ClientMessage.plist(["Other": 1])))
    }

    func testResultReply() throws {
        let dictionary = try XCTUnwrap(ClientMessage.decodeDictionary(ClientMessage.result(.connectionRefused)))
        XCTAssertEqual(dictionary["MessageType"] as? String, "Result")
        XCTAssertEqual(dictionary["Number"] as? Int, 3)
    }

    func testBinaryConnectRoundTrip() {
        let payload = ClientMessage.encodeBinaryConnect(deviceID: 9, port: 22)
        XCTAssertEqual(payload.count, 8)
        XCTAssertEqual(ClientMessage.decodeBinaryConnect(payload), .connect(deviceID: 9, port: 22))
        XCTAssertNil(ClientMessage.decodeBinaryConnect(Data([1, 2, 3])))
    }

    func testBinaryAttachLayout() {
        let device = AttachedDevice(id: 3, info: USBDeviceInfo(productID: 0x12a8, locationID: 0x1400_0000, speed: 480_000_000, serialNumber: "ABCDEF"))
        let payload = ClientMessage.binaryAttach(device)
        XCTAssertEqual(payload.count, 268)
        XCTAssertEqual([UInt8](payload.prefix(6)), [3, 0, 0, 0, 0xa8, 0x12])
        XCTAssertEqual(String(decoding: payload[6..<12], as: UTF8.self), "ABCDEF")
        XCTAssertEqual([UInt8](payload.suffix(4)), [0, 0, 0, 0x14])
    }

    func testUDIDInsertsDashForTwentyFourCharacterSerials() {
        func udid(_ serial: String) -> String { USBDeviceInfo(productID: 0, locationID: 0, speed: 0, serialNumber: serial).udid }
        XCTAssertEqual(udid("0000811000096C200EA1801E"), "00008110-00096C200EA1801E")
        XCTAssertEqual(udid("00008110-00096C200EA1801E"), "00008110-00096C200EA1801E")
        XCTAssertEqual(udid("0123456789abcdef0123456789abcdef01234567"), "0123456789abcdef0123456789abcdef01234567")
    }
}
