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
