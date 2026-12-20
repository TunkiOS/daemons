import Foundation
import Testing
import Bluetooth
@testable import BluetoothHost

private func hex(_ value: String) -> Data {
    let chars = Array(value)
    return Data(stride(from: 0, to: chars.count, by: 2).map { UInt8(String(chars[$0...($0 + 1)]), radix: 16)! })
}

@Test func cmacAndBluetoothLegacyVectors() throws {
    let key = hex("2b7e151628aed2a6abf7158809cf4f3c")
    #expect(try SMPAlgorithms.cmac(key: key, message: Data()) == hex("bb1d6929e95937287fa37d129b756746"))
    #expect(try SMPAlgorithms.cmac(key: key, message: hex("6bc1bee22e409f96e93d7e117393172a")) == hex("070a16b46b4d4144f79bdd9dd04a287c"))
    let zero = Data(repeating: 0, count: 16)
    let confirm = try SMPAlgorithms.c1(key: zero, random: Data(hex("5783d52156ad6f0e6388274ec6702ee0").reversed()),
                                       request: Data(hex("07071000000101").reversed()), response: Data(hex("05000800000302").reversed()),
                                       initiatorType: 1, responderType: 0, initiator: Data(hex("a1a2a3a4a5a6").reversed()), responder: Data(hex("b1b2b3b4b5b6").reversed()))
    #expect(confirm == Data(hex("1e1e3fef878988ead2a74dc5bef13b86").reversed()))
    let stk = try SMPAlgorithms.s1(key: zero, responderRandom: Data(hex("000f0e0d0c0b0a091122334455667788").reversed()), initiatorRandom: Data(hex("010203040506070899aabbccddeeff00").reversed()))
    #expect(stk == Data(hex("9a1fe1f0e8b0f49b5b4216ae796da062").reversed()))
}

private actor BondEventRecorder {
    var transitions: [Bool] = []
    var missingKeys = 0
    func record(_ active: Bool) { transitions.append(active) }
    func missing() { missingKeys += 1 }
}

private actor PairLoopback {
    var initiator: SecurityManager?
    var responder: SecurityManager?
    var expected: Data?
    func install(_ initiator: SecurityManager, _ responder: SecurityManager) { self.initiator = initiator; self.responder = responder }
    func toResponder(_ data: Data) async { await responder?.receive(data) }
    func toInitiator(_ data: Data) async { await initiator?.receive(data) }
    func encrypt(_ key: LELongTermKey) async {
        expected = key.key
        await responder?.longTermKeyRequested(random: key.random, ediv: key.ediv)
    }
    func reply(_ key: Data?) async {
        let verified = key != nil && key == expected
        await responder?.encryptionChanged(enabled: verified, status: verified ? 0 : 5)
        await initiator?.encryptionChanged(enabled: verified, status: verified ? 0 : 5)
    }
}

@Test(arguments: [false, true], [false, true]) func pairedSecurityManagers(secure: Bool, deferred: Bool) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let initiatorStore = try BondStore(path: directory.appendingPathComponent("a.json"))
    let responderStore = try BondStore(path: directory.appendingPathComponent("b.json"))
    let local = try BluetoothPeer("11:22:33:44:55:66")
    let remote = try BluetoothPeer("12:23:34:45:56:67")
    let loop = PairLoopback()
    let events = BondEventRecorder()
    let a = SecurityManager(link: .init(identifier: UUID(), handle: 1, peer: remote, central: true, interval: 24, latency: 0, supervisionTimeout: 200), local: local, store: initiatorStore,
                            transmit: { await loop.toResponder($0) }, startEncryption: { await loop.encrypt($0) }, replyKey: { _ in }, changed: { _ in },
                            bondingChanged: { await events.record($0) }, keyMissing: { await events.missing() })
    let b = SecurityManager(link: .init(identifier: UUID(), handle: 1, peer: local, central: false, interval: 24, latency: 0, supervisionTimeout: 200), local: remote, store: responderStore,
                            transmit: { await loop.toInitiator($0) }, startEncryption: { _ in }, replyKey: { await loop.reply($0) }, changed: { _ in })
    await loop.install(a, b)
    let options = PairingOptions(io: secure ? .displayYesNo : .noInputNoOutput, authenticated: secure, preferSecureConnections: secure) { _ in .accept }
    await b.setPairingOptions(options)
    var initiatingOptions = options
    initiatingOptions.deferBond = deferred
    let security = try await a.pair(options: initiatingOptions)
    #expect(security.encrypted)
    #expect(security.secureConnections == secure)
    #expect(security.authenticated == secure)
    if deferred {
        #expect(await a.isBonding)
        #expect(await events.transitions == [true])
        #expect(await initiatorStore.bond(for: remote) == nil)
        if !secure {
            await a.discardDeferredBond()
            #expect(await events.transitions == [true, false])
            #expect(await initiatorStore.bond(for: remote) == nil)
            await a.close(); await b.close()
            return
        }
        try await a.commitDeferredHIDBond()
        #expect(await initiatorStore.bond(for: remote)?.systemHID == true)
    }
    let central = try #require(await initiatorStore.bond(for: remote))
    let peripheral = try #require(await responderStore.bond(for: local))
    #expect(central.peerKey?.key == peripheral.localKey?.key)
    #expect(central.peerIRK == peripheral.localIRK)
    await a.longTermKeyRequested(random: Data(repeating: 0xff, count: 8), ediv: 0xffff)
    #expect(await events.missingKeys == 1)
    await a.close(); await b.close()
    #expect(await events.transitions == [true, false])
}

@Test func signedWritesPersistAndRejectReplay() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("keys.json")
    let store = try BondStore(path: path)
    let peer = try BluetoothPeer("11:22:33:44:55:66")
    let key = Data(hex("611B64EBFBCD1FD372EC9196DF425E50").reversed())
    var bond = BluetoothBond(peer: peer)
    bond.localCSRK = key
    bond.peerCSRK = key
    bond.localSignCounter = 1
    try await store.save(bond, replacing: false)
    let message = hex("D212001337")
    let signed = try await store.sign(peer: peer, message: message)
    #expect(signed == hex("01000000F1871E933C900FF2"))
    let signature = Data(signed.suffix(8))
    _ = try await store.acceptSignature(peer: peer, counter: 1, message: message + signed.prefix(4), signature: signature)
    let reopened = try BondStore(path: path)
    #expect(await reopened.bond(for: peer)?.localSignCounter == 2)
    await #expect(throws: BluetoothHostError.unauthorized) {
        try await reopened.acceptSignature(peer: peer, counter: 1, message: message + signed.prefix(4), signature: signature)
    }
}

@Test func importsLegacyBondAndCCCD() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let legacy = directory.appendingPathComponent("keys")
    let peer = try BluetoothPeer("11:22:33:44:55:66")
    var record = Data(repeating: 0, count: 80)
    record.replaceSubrange(1..<7, with: Data(peer.address.littleEndian))
    record[7] = 16
    record.replaceSubrange(24..<40, with: Data(repeating: 0x11, count: 16))
    record[40] = 1
    record.replaceSubrange(41..<57, with: Data(repeating: 0x22, count: 16))
    record[57] = 1
    record[74] = 6
    var cccd = Data(repeating: 0, count: 16)
    cccd.replaceSubrange(1..<7, with: Data(peer.address.littleEndian))
    cccd[8] = 0x12
    cccd[10] = 1
    let bytes = Data("PDBTKEY1".utf8) + Data([80, 0, 0, 0, 16, 0, 0, 0, 2]) + record + Data([3]) + cccd
    try bytes.write(to: legacy)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: legacy.path)
    let target = directory.appendingPathComponent("new.json")
    let store = try BondStore(path: target, legacyPath: legacy)
    let imported = try #require(await store.bond(for: peer))
    #expect(imported.systemHID == true)
    #expect(imported.peerKey?.key == Data(repeating: 0x11, count: 16))
    #expect(imported.localKey == imported.peerKey)
    #expect(imported.peerIRK == Data(repeating: 0x22, count: 16))
    #expect(await store.subscriptions(for: peer) == [.init(peer: peer, characteristic: 0x12, configuration: 1)])
    #expect(try Data(contentsOf: legacy) == bytes)
    let reopened = try BondStore(path: target)
    #expect(await reopened.bond(for: peer) == imported)
}
