import Foundation
import Testing
import Bluetooth
@testable import BluetoothHost

private let serialPort = UUID(uuidString: "00001101-0000-1000-8000-00805F9B34FB")!
private let custom = UUID(uuidString: "4A2C7F10-93D5-4E6B-8A01-5C6D7E8F9012")!

private func bytes(_ text: String) -> Data {
    let digits = text.filter { !$0.isWhitespace }
    return Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(digits.dropFirst($0).prefix(2), radix: 16)! })
}
private func record(_ service: UUID, name: String = "Service", channel: UInt8 = 5) -> ServiceRecord {
    ServiceRecord(attributes: [
        1: .sequence([.service(service)]),
        4: .sequence([.sequence([.service(0x0100)]), .sequence([.service(0x0003), .unsigned(Data([channel]))])]),
        5: .sequence([.service(0x1002)]),
        0x100: .text(Data(name.utf8)),
    ])
}

@Suite struct ServiceRecordTests {
    @Test func valuesAreEncodedAsTheProtocolSays() {
        let cases: [(SDPElement, String)] = [
            (.null, "00"), (.unsigned(Data([1, 2])), "09 0102"), (.signed(Data([0xff])), "10 ff"), (.service(0x1101), "19 1101"),
            (.unsigned(Data(1...16)), "0c 0102030405060708090a0b0c0d0e0f10"), (.text(Data("ab".utf8)), "25 02 6162"), (.boolean(true), "28 01"),
            (.url(Data("x".utf8)), "45 01 78"), (.sequence([.null, .alternative([])]), "35 03 00 3d00"),
        ]
        for (element, text) in cases {
            #expect(element.data == bytes(text))
            #expect(SDPElement(bytes(text)) == element)
        }
        for count in [255, 256, 65536] {
            let element = SDPElement.text(Data(count: count))
            #expect(element.data.count == count + (count == 255 ? 2 : count == 256 ? 3 : 5) && SDPElement(element.data) == element)
        }
        #expect(SDPElement.service(serialPort) == .service(0x1101) && SDPElement.service(custom).service == custom)
        #expect(SDPElement.uuid(bytes("00001101")).service == serialPort)
    }

    @Test func brokenValuesAreRefused() {
        for text in ["", "09 01", "0d 01", "18 01", "1b 0102030405060708", "21 6162", "25 03 6162", "27 ffffffff 00", "29 0000", "35 02 09 01", "48", "00 00"] {
            #expect(SDPElement(bytes(text)) == nil, "\(text)")
        }
        // Lists may nest only so deep.
        var deep = SDPElement.null
        for _ in 0..<15 { deep = .sequence([deep]) }
        #expect(SDPElement(deep.data) == deep)
        #expect(SDPElement(SDPElement.sequence([deep]).data) == nil)
        for text in ["35 03 09 0001", "35 04 08 01 08 02", "00"] { #expect(ServiceRecord(data: bytes(text)) == nil) }
    }

    @Test func recordsTellHowTheServiceIsReached() {
        let serial = record(serialPort)
        #expect(serial.rfcommChannel == 5 && serial.psm == nil)
        #expect(ServiceRecord(data: serial.data) == serial)
        #expect(serial.services == [serialPort, SDPElement.service(0x0100).service!, SDPElement.service(3).service!, SDPElement.service(0x1002).service!])
        let layer = SDPElement.sequence([.uuid(bytes("00000100 00001000 80000080 5f9b34fb")), .unsigned(Data([0x10, 1]))])
        #expect(ServiceRecord(attributes: [4: .alternative([.sequence([layer])])]).psm == 0x1001)
        #expect(ServiceRecord(attributes: [4: .sequence([.sequence([.service(3), .unsigned(Data([31]))])])]).rfcommChannel == nil)
    }
}

@Suite struct ServiceDatabaseTests {
    @Test func aSearchFindsHandles() throws {
        var database = ServiceDatabase()
        for index in 0..<20 { #expect(try database.add(record(index == 3 ? custom : serialPort)) == 0x10000 + UInt32(index)) }
        #expect(database.answer(bytes("02 0007 0008 3503191101 0001 00"), mtu: 672) == bytes("03 0007 0009 0001 0001 00010000 00"))
        // The whole answer takes more packets than one: 7 of the 19 handles in each.
        var continuation = Data([0]), handles = Data(), parts = 0
        repeat {
            let parameters = bytes("3503191101 0064") + continuation
            let answer = try #require(database.answer(bytes("02 0001") + Data(bigEndian: UInt16(parameters.count)) + parameters, mtu: 48))
            #expect(answer.count <= 48 && answer[0] == 3 && answer[5..<7] == bytes("0013"))
            let end = 9 + Int(answer[8]) * 4
            handles += answer[9..<end]
            continuation = Data(answer[end...])
            parts += 1
        } while continuation != Data([0]) && parts < 10
        #expect(parts == 3 && handles.count == 19 * 4)
        #expect(database.answer(bytes("02 0001 0008 3503191102 0064 00"), mtu: 672) == bytes("03 0001 0005 0000 0000 00"))
    }

    @Test func attributesAreGivenByRange() throws {
        var database = ServiceDatabase()
        let handle = try database.add(record(serialPort, name: "A"))
        #expect(handle == 0x10000)
        #expect(database.answer(bytes("04 0002 000f 00010000 ffff 3506 090000 090100 00"), mtu: 672)
                == bytes("05 0002 0013 0010 350e 090000 0a00010000 090100 250141 00"))
        #expect(database.answer(bytes("06 0003 0012 3503191101 ffff 3508 0a00000001 090100 00"), mtu: 672)
                == bytes("07 0003 001d 001a 3518 3516 090000 0a00010000 090001 3503191101 090100 250141 00"))
        #expect(database.answer(bytes("06 0003 000f 3503191101 ffff 3505 0a02000300 00"), mtu: 672) == bytes("07 0003 0005 0002 3500 00"))
    }

    @Test func badRequestsHaveErrors() throws {
        var database = ServiceDatabase()
        _ = try database.add(record(serialPort, name: String(repeating: "x", count: 100)))
        func code(_ text: String) -> UInt8? {
            guard let answer = database.answer(bytes(text), mtu: 48), answer.count == 7, answer.prefix(5) == bytes("01 0001 0002") else { return nil }
            return answer[6]
        }
        #expect(code("04 0001 000c 00020000 ffff 3503 090000 00") == 2)
        #expect(code("09 0001 0000") == 3)
        #expect(code("02 0001 0008 3503191101 0000 00") == 3)
        #expect(code("02 0001 0008 3503090001 0001 00") == 3)
        #expect(code("04 0001 000e 00010000 ffff 3505 0a00050001 00") == 3)
        #expect(code("04 0001 000c 00010000 0006 3503 090000 00") == 3)
        #expect(code("02 0001 0009 3503191101 0001 00") == 4)
        #expect(code("02 0001 0009 3503191101 0001 01 00") == 5)
        #expect(database.answer(bytes("02 0001"), mtu: 48) == nil)
        // An answer in parts doesn't go on once the records have changed.
        let query = "3503191101 ffff 3505 0a0000ffff"
        let first = try #require(database.answer(bytes("06 0001 000f \(query) 00"), mtu: 48))
        let mark = Data(first.suffix(9))
        #expect(first.count == 48 && mark[0] == 8)
        let next = bytes("06 0001 0017 \(query)") + mark
        #expect(database.answer(next, mtu: 48)?.first == 7)
        _ = try database.add(record(custom))
        #expect(database.answer(next, mtu: 48) == bytes("01 0001 0002 0005"))
    }

    @Test func recordsAreLimited() throws {
        var database = ServiceDatabase()
        #expect(throws: BluetoothHostError.invalidParameter) { try database.add(ServiceRecord(attributes: [:])) }
        #expect(throws: BluetoothHostError.insufficientResources) { try database.add(record(custom, name: String(repeating: "x", count: ServiceRecord.longest))) }
        for _ in 0..<64 { _ = try database.add(record(custom)) }
        #expect(throws: BluetoothHostError.insufficientResources) { try database.add(record(custom)) }
        let removed = database.remove(0x10000), again = database.remove(0x10000)
        #expect(removed && !again)
    }
}

/// Two hosts, each with a controller that gives its packets to the other.
@Suite(.timeLimit(.minutes(1))) struct ServiceDiscoveryTests {
    private struct Host {
        let fixture: ClassicFixture
        let l2cap: ClassicL2CAP
        let discovery: ServiceDiscovery
        init(_ directory: URL) async throws {
            fixture = try await ClassicFixture()
            let security = ClassicSecurity(adapter: fixture.classic, store: try BondStore(path: directory.appendingPathComponent(UUID().uuidString)))
            l2cap = ClassicL2CAP(adapter: fixture.classic, security: security)
            discovery = ServiceDiscovery(l2cap: l2cap)
            await security.open()
            await l2cap.open()
            try await discovery.open()
        }
    }

    @Test func oneHostReadsTheRecordsOfAnother() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let here = try await Host(directory), there = try await Host(directory)
        await here.fixture.fake.completePackets(to: there.fixture.fake)
        await there.fixture.fake.completePackets(to: here.fixture.fake)
        let hereAddress = BluetoothAddress(rawValue: "AA:BB:CC:DD:EE:01")!, thereAddress = BluetoothAddress(rawValue: "AA:BB:CC:DD:EE:02")!
        let handle = try await there.discovery.publish(record(serialPort, name: String(repeating: "long ", count: 600)))
        _ = try await there.discovery.publish(record(custom, channel: 9))

        try await there.fixture.classic.setVisibility(discoverable: false, connectable: true)
        await there.fixture.fake.request(hereAddress)
        _ = try await there.fixture.wait(0x0409)
        await there.fixture.fake.connected(hereAddress, handle: 0x20)
        while await there.fixture.classic.connectedLinks().isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let discovery = here.discovery
        let asking = Task { try await discovery.records(of: nil, on: thereAddress) }
        _ = try await here.fixture.wait(0x0405)
        await here.fixture.fake.connected(thereAddress, handle: 0x20)

        let all = try await asking.value
        #expect(all.map(\.rfcommChannel) == [5, 9])
        #expect(all[0].attributes[0x100] == .text(Data(String(repeating: "long ", count: 600).utf8)))
        #expect(try await discovery.records(of: custom, on: thereAddress).map(\.rfcommChannel) == [9])
        try await there.discovery.unpublish(handle)
        #expect(try await discovery.records(of: serialPort, on: thereAddress).isEmpty)
        await #expect(throws: BluetoothHostError.invalidHandle) { try await there.discovery.unpublish(handle) }
    }
}
