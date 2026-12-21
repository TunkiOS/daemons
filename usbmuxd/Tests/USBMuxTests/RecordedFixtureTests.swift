import XCTest
@testable import USBMuxCore

/// Compares this daemon's replies with replies recorded from Apple's usbmuxd
/// through its client socket on macOS 26 (Darwin 27 kernel), December 2026.
///
/// The recording is a black-box observation: requests were sent over
/// `/var/run/usbmuxd` and the reply payloads kept. Serial numbers, location
/// ids and the BUID are replaced with synthetic values; the key sets, value
/// types, result numbers and tags are as observed. Pair state was not touched.
final class RecordedFixtureTests: XCTestCase {
    // Request ReadBUID. Reply tag equals request tag; header version 1, type 8.
    static let readBUIDReply = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
        \t<key>BUID</key>
        \t<string>00000000-0000-0000-0000-000000000000</string>
        </dict>
        </plist>

        """

    // Request Listen: the reply, then one attach event per device with tag 0.
    static let listenReply = resultXML(0)

    static func resultXML(_ code: Int) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
        \t<key>MessageType</key>
        \t<string>Result</string>
        \t<key>Number</key>
        \t<integer>\(code)</integer>
        </dict>
        </plist>

        """
    }

    // One USB entry of ListDevices as recorded (a network entry was also present).
    static let usbDeviceEntry = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
        \t<key>DeviceID</key>
        \t<integer>5482</integer>
        \t<key>MessageType</key>
        \t<string>Attached</string>
        \t<key>Properties</key>
        \t<dict>
        \t\t<key>ConnectionSpeed</key>
        \t\t<integer>480000000</integer>
        \t\t<key>ConnectionType</key>
        \t\t<string>USB</string>
        \t\t<key>DeviceID</key>
        \t\t<integer>5482</integer>
        \t\t<key>LocationID</key>
        \t\t<integer>51589120</integer>
        \t\t<key>ProductID</key>
        \t\t<integer>4776</integer>
        \t\t<key>SerialNumber</key>
        \t\t<string>00008110-00096C200EA1801E</string>
        \t\t<key>USBSerialNumber</key>
        \t\t<string>0000811000096C200EA1801E</string>
        \t</dict>
        </dict>
        </plist>

        """

    // Recorded ListListeners element, with identifying values replaced.
    static let listenerEntry = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
        \t<key>Blacklisted</key>
        \t<false/>
        \t<key>BundleID</key>
        \t<string>org.example.tool</string>
        \t<key>ConnType</key>
        \t<integer>1</integer>
        \t<key>ID String</key>
        \t<string>57284-tool[14304]</string>
        \t<key>ProcessID</key>
        \t<integer>14304</integer>
        \t<key>ProgName</key>
        \t<string>tool</string>
        \t<key>kLibUSBMuxVersion</key>
        \t<integer>3</integer>
        </dict>
        </plist>

        """

    /// Recursively describes a property list: dictionaries by key, scalars by type.
    func shape(_ value: Any) -> String {
        switch value {
        case let dictionary as [String: Any]:
            return "{" + dictionary.keys.sorted().map { "\($0):\(shape(dictionary[$0]!))" }.joined(separator: ",") + "}"
        case let array as [Any]: return "[" + (array.first.map(shape) ?? "") + "]"
        case is Data: return "data"
        case let number as NSNumber: return CFGetTypeID(number) == CFBooleanGetTypeID() ? "bool" : "int"
        case is String: return "string"
        default: return "?"
        }
    }

    func recorded(_ xml: String) throws -> [String: Any] { try XCTUnwrap(ClientMessage.decodeDictionary(Data(xml.utf8))) }

    func testResultMessagesAreByteIdenticalToRecordedOnes() {
        // Observed numbers: 0 for Listen, 1 for an unknown message type, 2 for
        // an unknown device or pair record, 5 for Connect without parameters,
        // 22 for ReadPairRecord without an identifier.
        for code in [0, 1, 2, 5, 22] {
            let ours = ClientMessage.result(ResultCode(rawValue: code)!)
            XCTAssertEqual(String(decoding: ours, as: UTF8.self), Self.resultXML(code), "code \(code)")
        }
        // The recorded reply was 294 bytes: a 16-byte header plus this payload.
        XCTAssertEqual(ClientPacket.headerLength + ClientMessage.result(.ok).count, 294)
    }

    func testRequestsBehaveAsObservedOnTheReferenceDaemon() {
        let harness = DaemonHarness()
        let client = harness.client()
        func codes(_ request: ClientRequest) -> [Int] { client.request(request, tag: 7).compactMap { $0.1["Number"] as? Int } }
        XCTAssertEqual(codes(.unsupported("Bogus")), [1])
        XCTAssertEqual(codes(.connect(deviceID: 99, port: 512)), [2])
        XCTAssertEqual(codes(.connect(deviceID: nil, port: nil)), [5])
        XCTAssertEqual(codes(.readPairRecord(id: "00000000-0000000000000000")), [2])
        XCTAssertEqual(codes(.readPairRecord(id: nil)), [22])
        // Replies carry the request's tag, and are version 1 plist packets.
        let packets = client.request(.unsupported("Bogus"), tag: 7).map(\.0)
        XCTAssertEqual(packets.map(\.tag), [7])
        XCTAssertEqual(packets.map(\.version), [1])
        XCTAssertEqual(packets.map(\.kind), [8])
    }

    func testListenReplyIsFollowedByEventsWithTagZero() throws {
        let harness = DaemonHarness()
        harness.plugIn()
        let replies = harness.client().request(.listen(ClientInfo(programName: "t")), tag: 7)
        XCTAssertEqual(replies.map(\.0.tag), [7, 0])
        XCTAssertEqual(String(decoding: replies[0].0.payload, as: UTF8.self), Self.listenReply)
    }

    func testReadBUIDHasRecordedShape() throws {
        let harness = DaemonHarness()
        let reply = harness.client().request(.readBUID)[0].1
        XCTAssertEqual(shape(reply), shape(try recorded(Self.readBUIDReply)))
        XCTAssertEqual((reply["BUID"] as? String)?.count, 36)
    }

    func testUSBDeviceEntryHasRecordedShapeAndSerialForms() throws {
        let harness = DaemonHarness()
        harness.plugIn(serial: "0000811000096C200EA1801E", product: 4776, location: 51_589_120)
        let list = try XCTUnwrap(harness.client().request(.listDevices)[0].1["DeviceList"] as? [[String: Any]])
        let entry = list[0]
        let fixture = try recorded(Self.usbDeviceEntry)
        XCTAssertEqual(shape(entry), shape(fixture))
        let ours = try XCTUnwrap(entry["Properties"] as? [String: Any])
        let theirs = try XCTUnwrap(fixture["Properties"] as? [String: Any])
        for key in ["ConnectionSpeed", "ConnectionType", "LocationID", "ProductID", "SerialNumber", "USBSerialNumber"] {
            XCTAssertEqual(ours[key] as? NSObject, theirs[key] as? NSObject, key)
        }
    }

    func testListenerEntryHasRecordedShape() throws {
        let harness = DaemonHarness()
        _ = harness.client().request(.listen(ClientInfo(programName: "tool", libraryVersion: 3, bundleID: "org.example.tool", connectionType: 1)))
        let list = try XCTUnwrap(harness.client().request(.listListeners)[0].1["ListenerList"] as? [[String: Any]])
        XCTAssertEqual(shape(list[0]), shape(try recorded(Self.listenerEntry)))
    }
}
