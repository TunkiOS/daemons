import Testing
import Foundation
@testable import BluetoothHost

@Test func aclPacketRoundTrip() throws {
    let packet = try ACLPacket(handle: 1, boundary: 0, payload: Data([1, 2, 3]))
    #expect(try ACLPacket(data: packet.data) == packet)
}

private actor CreditChannelLoopback {
    var left: LECreditChannelManager?
    var right: LECreditChannelManager?
    var incoming: LECreditChannel?

    func install(_ left: LECreditChannelManager, _ right: LECreditChannelManager) {
        self.left = left
        self.right = right
    }

    func accept(_ channel: LECreditChannel) -> Bool {
        incoming = channel
        return true
    }

    func deliver(_ data: Data, channel: UInt16, toRight: Bool) async throws {
        guard let manager = toRight ? right : left else { throw BluetoothHostError.unavailable }
        if channel == L2CAPChannel.signaling {
            for signal in try L2CAPSignal.decode(data) {
                #expect(try await manager.receive(signal))
            }
        } else {
            #expect(try await manager.receive(channel: channel, data: data))
        }
    }
}

@Test(arguments: [false, true]) func creditChannelSegmentationAndFlowControl(enhanced: Bool) async throws {
    let loopback = CreditChannelLoopback()
    let left = LECreditChannelManager(send: { try await loopback.deliver($1, channel: $0, toRight: true) }, incoming: { _ in false })
    let right = LECreditChannelManager(send: { try await loopback.deliver($1, channel: $0, toRight: false) }, incoming: { await loopback.accept($0) })
    await loopback.install(left, right)
    let outbound = try await left.connect(psm: 0x27, mtu: 512, mps: 64, credits: 1, enhanced: enhanced)
    let inbound = try #require(await loopback.incoming)
    let payload = Data((0..<512).map { UInt8(truncatingIfNeeded: $0) })
    try await inbound.send(payload)
    #expect(try await outbound.receive() == payload)
    try await outbound.send(payload)
    #expect(try await inbound.receive() == payload)
    await outbound.close()
    await #expect(throws: BluetoothHostError.disconnected) { try await inbound.receive() }
    await left.close()
    await right.close()
}

@Test func scanResponseAndMaskedAdvertisingFilters() throws {
    let peer = try BluetoothPeer("11:22:33:44:55:66")
    let advertising = Advertisement(peer: peer, eventType: 0, rssi: -40, data: Data([3, 3, 0x12, 0x18, 5, 0xff, 0x4c, 0, 0xaa, 0x55]))
    let response = Advertisement(peer: peer, eventType: 4, rssi: -41, data: Data([4, 9, 72, 73, 68, 4, 0x16, 0x0f, 0x18, 42]))
    var cache = AdvertisementCache()
    _ = cache.process(advertising)
    let report = cache.process(response)
    let filter = try LEScanFilter(services: [.bit16(0x1812)], namePrefix: "HID", manufacturer: 0x004c,
                                  manufacturerData: Data([0xa0]), manufacturerMask: Data([0xf0]),
                                  serviceDataUUID: .bit16(0x180f), serviceData: Data([42]))
    #expect(report.localName == "HID")
    #expect(filter.matches(report))
    #expect(cache.process(advertising).data == report.data)
    #expect(!((try LEScanFilter(namePrefix: "Other")).matches(report)))
}

@Test func privateHCITraceUsesStandardPacketRecords() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("capture.btsnoop")
    let trace = try HCITrace(path: path)
    #expect(try trace.append(.command(Data([3, 12, 0])), incoming: false))
    #expect(try trace.append(.event(Data([0x0e, 4, 1, 3, 12, 0])), incoming: true))
    let bytes = try Data(contentsOf: path)
    #expect(bytes.prefix(16) == Data([98,116,115,110,111,111,112,0,0,0,0,1,0,0,3,234]))
    #expect(Data(bytes[16..<32]) == Data([0,0,0,4,0,0,0,4,0,0,0,2,0,0,0,0]))
    #expect(Data(bytes[40..<44]) == Data([1,3,12,0]))
    #expect(try (FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
}
