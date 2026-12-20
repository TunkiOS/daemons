import Foundation
import Testing
@testable import BluetoothHost

private actor FakeController: HCITransport {
    var packets: [HCIPacket] = []
    var input: [HCIPacket] = []
    var waiter: CheckedContinuation<HCIPacket, any Error>?
    var opened = false
    func open() async throws -> HCITransportInfo { opened = true; return .init(identifier: 42, vendor: 1, product: 2, release: 3) }
    func receive() async throws -> HCIPacket {
        if !input.isEmpty { return input.removeFirst() }
        guard opened else { throw BluetoothHostError.disconnected }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }
    func send(_ packet: HCIPacket) async throws {
        packets.append(packet)
        switch packet {
        case .command(let bytes):
            let opcode = bytes.uint16(at: 0)
            enqueue(.event(Data([0x0e, 4, 1]) + Data(littleEndian: opcode) + Data([0])))
        case .acl(let bytes):
            let handle = bytes.uint16(at: 0) & 0x0fff
            enqueue(.event(Data([0x13, 5, 1]) + Data(littleEndian: handle) + Data([1, 0])))
        default: break
        }
    }
    func enqueue(_ packet: HCIPacket) {
        if let waiter { self.waiter = nil; waiter.resume(returning: packet) }
        else { input.append(packet) }
    }
    func close() async { opened = false; waiter?.resume(throwing: BluetoothHostError.disconnected); waiter = nil }
}

@Test func schedulerAndACLReassembly() async throws {
    let fake = FakeController()
    let controller = HCIController(transport: fake)
    _ = try await controller.open()
    _ = try await controller.command(opcode: 0x0c03)
    try await controller.configureACL(length: 8, count: 1)
    let payload = Data(repeating: 0x12, count: 20)
    try await controller.sendL2CAP(handle: 1, channel: 4, payload: payload)
    let packets = await fake.packets.compactMap { packet -> Data? in if case .acl(let value) = packet { value } else { nil } }
    #expect(packets.count == 3)
    var reassembler = L2CAPReassembler()
    for (index, bytes) in packets.enumerated() {
        let result = try reassembler.receive(ACLPacket(data: bytes))
        if index == 2 { #expect(result?.payload == payload); #expect(result?.channel == 4) }
        else { #expect(result == nil) }
    }
    await controller.close()
}
