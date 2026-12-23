import Foundation
import Testing
import Bluetooth
@testable import BluetoothHost

/// Answers prompts as told, and remembers them.
private actor User {
    private(set) var prompts: [ClassicPairingPrompt] = []
    private var answers: [ClassicPairingAnswer]
    /// Prompts that ended without an answer.
    private(set) var withdrawn = 0
    init(_ answers: ClassicPairingAnswer...) { self.answers = answers }
    func ask(_ prompt: ClassicPairingPrompt) async -> ClassicPairingAnswer {
        prompts.append(prompt)
        if !answers.isEmpty { return answers.removeFirst() }
        try? await Task.sleep(for: .seconds(60))
        withdrawn += 1
        return .accept
    }
    nonisolated func options(_ io: PairingIO = .displayYesNo, requiresAuthentication: Bool = false) -> ClassicPairingOptions {
        ClassicPairingOptions(io: io, requiresAuthentication: requiresAuthentication) { await self.ask($0) }
    }
}

private let device = BluetoothAddress(rawValue: "AA:BB:CC:DD:EE:01")!
private let key = Data(1...16), otherKey = Data(21...36)
private let handle: UInt16 = 0x20

private func eventually(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<500 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}

/// A host with a fake controller, whose events are those of a device that pairs.
private final class Bench {
    let fixture: ClassicFixture
    let store: BondStore
    let security: ClassicSecurity
    let directory: URL
    var fake: ClassicController { fixture.fake }
    var address: Data { Data(device.littleEndian) }

    init(patience: Duration = .seconds(30)) async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = try BondStore(path: directory.appendingPathComponent("keys.json"))
        fixture = try await ClassicFixture(ClassicController(features: 1 << 48 | 1 << 51 | 1 << 63))
        security = ClassicSecurity(adapter: fixture.classic, store: store, patience: patience)
        await security.open()
    }
    deinit { try? FileManager.default.removeItem(at: directory) }

    /// Begin to pair, up to the authentication.
    func pair(_ user: User, _ options: ClassicPairingOptions? = nil) async throws -> Task<Void, any Error> {
        let security = security, options = options ?? user.options()
        let task = Task { try await security.pair(device, options: options) }
        _ = try await fixture.wait(0x0405)
        await fake.connected(device, handle: handle)
        #expect(try await fixture.wait(0x0411).last == Data(littleEndian: handle))
        return task
    }
    /// A device connects by itself.
    func connectIncoming() async throws -> ClassicLink {
        try await fixture.classic.setVisibility(discoverable: false, connectable: true)
        await fake.request(device)
        _ = try await fixture.wait(0x0409)
        await fake.connected(device, handle: handle)
        #expect(await eventually { await self.fixture.classic.connectedLinks().count == 1 })
        return await fixture.classic.connectedLinks()[0]
    }
    func disconnected() async { await fake.event(0x05, Data([0]) + Data(littleEndian: handle) + Data([0x16])) }
    /// Both sides' capabilities, with the device's first if it began.
    func exchangeCapabilities(_ capability: UInt8, requirements: UInt8 = 5, incoming: Bool = false) async throws {
        let response = address + Data([capability, 0, requirements])
        if incoming { await fake.event(0x32, response) }
        await fake.event(0x31, address)
        _ = try await fixture.wait(0x042b)
        if !incoming { await fake.event(0x32, response) }
    }
    func confirm(_ number: UInt32) async { await fake.event(0x33, address + Data(littleEndian: number)) }
    func finish(status: UInt8 = 0, kind: UInt8 = 8, key: Data = key, authentication: Bool = true) async {
        await fake.event(0x36, Data([status]) + address)
        if status == 0 { await fake.event(0x18, address + key + Data([kind])) }
        if authentication { await fake.event(0x06, Data([status]) + Data(littleEndian: handle)) }
    }
    func encrypted(_ kind: UInt8 = 2, status: UInt8 = 0) async { await fake.event(0x08, Data([status]) + Data(littleEndian: handle) + Data([kind])) }
}

@Suite(.timeLimit(.minutes(1))) struct ClassicSecurityTests {
    @Test func theControllerIsAskedForSimplePairing() async throws {
        let bench = try await Bench()
        #expect(await bench.fake.sent(0x0c56) == [Data([1])])
        #expect(await bench.fake.sent(0x1004) == [Data([2])])
        #expect(await bench.fake.sent(0x0c7a) == [Data([1])])
        let old = try await ClassicFixture()
        #expect(await old.fake.sent(0x0c56).isEmpty)
        #expect(await old.fake.sent(0x0c7a).isEmpty)
    }

    @Test func pairingComparesNumbersAndKeepsTheKey() async throws {
        let bench = try await Bench(), user = User(.accept)
        var events = await bench.security.events().makeAsyncIterator()
        let pairing = try await bench.pair(user)
        await #expect(throws: BluetoothHostError.busy) { try await bench.security.pair(device, options: user.options()) }
        await bench.fake.event(0x17, bench.address)
        #expect(try await bench.fixture.wait(0x040c) == [bench.address])
        try await bench.exchangeCapabilities(1)
        #expect(await bench.fake.sent(0x042b) == [bench.address + Data([1, 0, 5])])
        await bench.confirm(123_456)
        #expect(try await bench.fixture.wait(0x042c) == [bench.address])
        #expect(await user.prompts == [.confirmNumber(device, 123_456)])
        await bench.finish()
        #expect(try await bench.fixture.wait(0x0413) == [Data(littleEndian: handle) + Data([1])])
        await bench.encrypted()
        try await pairing.value

        let bond = try #require(await bench.store.classicBond(for: device))
        #expect(bond.key == key && bond.kind == 8 && bond.authenticated)
        guard case .paired(device) = await events.next() else { Issue.record("not told"); return }
        guard case .security(let link, let state) = await events.next() else { Issue.record("not encrypted"); return }
        #expect(state == LinkSecurity(encrypted: true, authenticated: true, secureConnections: true, keySize: 16))
        #expect(await bench.security.security(of: link) == state)
        // It is there after a restart.
        let reopened = try BondStore(path: bench.directory.appendingPathComponent("keys.json"))
        #expect(await reopened.classicBonds() == [bond])

        try await bench.security.unpair(device)
        #expect(await bench.store.classicBonds().isEmpty)
        #expect(await bench.fake.sent(0x0406).count == 1)
        guard case .unpaired(device) = await events.next() else { Issue.record("not told of the end"); return }
    }

    @Test func aDeviceWithoutADisplayPairsWithoutQuestions() async throws {
        let bench = try await Bench(), user = User()
        let pairing = try await bench.pair(user)
        try await bench.exchangeCapabilities(3, requirements: 4)
        await bench.confirm(1)
        _ = try await bench.fixture.wait(0x042c)
        await bench.finish(kind: 4)
        _ = try await bench.fixture.wait(0x0413)
        await bench.encrypted(1)
        try await pairing.value
        #expect(await user.prompts.isEmpty)
        #expect(await bench.store.classicBond(for: device)?.authenticated == false)
    }

    @Test func authenticationCanBeRequired() async throws {
        let bench = try await Bench(), user = User()
        let pairing = try await bench.pair(user, user.options(requiresAuthentication: true))
        try await bench.exchangeCapabilities(3, requirements: 4)
        await bench.confirm(1)
        _ = try await bench.fixture.wait(0x042d)
        await bench.finish(status: 5)
        await #expect(throws: BluetoothHostError.unauthorized) { try await pairing.value }
        #expect(await bench.store.classicBonds().isEmpty)
        #expect(await bench.fake.sent(0x0406).count == 1)
    }

    @Test func passkeysAreEnteredAndShown() async throws {
        let bench = try await Bench(), user = User(.passkey(42))
        let entering = try await bench.pair(user, user.options(.keyboardOnly))
        try await bench.exchangeCapabilities(0)
        await bench.fake.event(0x34, bench.address)
        #expect(try await bench.fixture.wait(0x042e) == [bench.address + Data(littleEndian: UInt32(42))])
        await bench.finish(kind: 5)
        _ = try await bench.fixture.wait(0x0413)
        await bench.encrypted(1)
        try await entering.value
        #expect(await user.prompts == [.enterPasskey(device)])

        let other = try await Bench(), viewer = User()
        let showing = try await other.pair(viewer)
        try await other.exchangeCapabilities(2)
        await other.fake.event(0x3b, other.address + Data(littleEndian: UInt32(7)))
        #expect(await eventually { await viewer.prompts == [.showPasskey(device, 7)] })
        await other.finish(kind: 5)
        _ = try await other.fixture.wait(0x0413)
        await other.encrypted(1)
        try await showing.value
        // What was shown is taken away.
        #expect(await eventually { await viewer.withdrawn == 1 })
    }

    @Test func oldDevicesPairWithAPIN() async throws {
        let bench = try await Bench(), user = User(.pin("0000"))
        let pairing = try await bench.pair(user)
        await bench.fake.event(0x16, bench.address)
        #expect(try await bench.fixture.wait(0x040d) == [bench.address + Data([4]) + Data("0000".utf8) + Data(count: 12)])
        await bench.fake.event(0x18, bench.address + key + Data([0]))
        await bench.fake.event(0x06, Data([0]) + Data(littleEndian: handle))
        _ = try await bench.fixture.wait(0x0413)
        await bench.encrypted(1)
        try await pairing.value
        #expect(await bench.store.classicBond(for: device)?.kind == 0)
    }

    @Test func refusalsEndThePairing() async throws {
        for answer in [ClassicPairingAnswer.reject, .pin(""), .pin(String(repeating: "1", count: 17)), .accept] {
            let bench = try await Bench(), user = User(answer)
            let pairing = try await bench.pair(user)
            await bench.fake.event(0x16, bench.address)
            #expect(try await bench.fixture.wait(0x040e) == [bench.address])
            await bench.fake.event(0x06, Data([6]) + Data(littleEndian: handle))
            await #expect(throws: BluetoothHostError.unauthorized) { try await pairing.value }
        }
        // Nobody answers.
        let bench = try await Bench(patience: .milliseconds(50)), user = User()
        let pairing = try await bench.pair(user)
        try await bench.exchangeCapabilities(1)
        await bench.confirm(5)
        _ = try await bench.fixture.wait(0x042d)
        await bench.finish(status: 5)
        await #expect(throws: BluetoothHostError.unauthorized) { try await pairing.value }
        #expect(await bench.store.classicBonds().isEmpty)
    }

    @Test func pairingIsCancelled() async throws {
        let bench = try await Bench(), user = User()
        let pairing = try await bench.pair(user)
        try await bench.exchangeCapabilities(1)
        await bench.confirm(5)
        #expect(await eventually { await user.prompts.count == 1 })
        await bench.security.cancelPairing(device)
        await #expect(throws: CancellationError.self) { try await pairing.value }
        #expect(try await bench.fixture.wait(0x0406).first == Data(littleEndian: handle) + Data([0x13]))
        #expect(await eventually { await user.withdrawn == 1 })
        #expect(await bench.fake.sent(0x042c).isEmpty)

        // And while the device is still being paged.
        let other = try await Bench()
        let security = other.security
        let paging = Task { try await security.pair(device, options: user.options()) }
        _ = try await other.fixture.wait(0x0405)
        await other.security.cancelPairing(device)
        _ = try await other.fixture.wait(0x0408)
        await #expect(throws: CancellationError.self) { try await paging.value }
    }

    @Test func lostLinksAndControllersEndThePairing() async throws {
        let bench = try await Bench(), user = User()
        let pairing = try await bench.pair(user)
        await bench.disconnected()
        await #expect(throws: BluetoothHostError.disconnected) { try await pairing.value }
        let other = try await Bench()
        let second = try await other.pair(user)
        await other.fixture.controller.close()
        await #expect(throws: BluetoothHostError.disconnected) { try await second.value }
    }

    @Test func devicesPairOnlyWithAnAgent() async throws {
        let bench = try await Bench()
        _ = try await bench.connectIncoming()
        await bench.fake.event(0x32, bench.address + Data([1, 0, 5]))
        await bench.fake.event(0x31, bench.address)
        #expect(try await bench.fixture.wait(0x0434) == [bench.address + Data([0x18])])
        await bench.fake.event(0x16, bench.address)
        _ = try await bench.fixture.wait(0x040e)
        // A key out of nowhere isn't taken.
        await bench.fake.event(0x18, bench.address + key + Data([4]))
        _ = try await bench.fixture.wait(0x0406)
        #expect(await bench.store.classicBonds().isEmpty)
    }

    @Test func aDeviceThatPairsIsAskedAbout() async throws {
        let bench = try await Bench(), user = User(.accept)
        await bench.security.setAgent(user.options())
        _ = try await bench.connectIncoming()
        try await bench.exchangeCapabilities(3, requirements: 4, incoming: true)
        await bench.confirm(9)
        _ = try await bench.fixture.wait(0x042c)
        // Nothing to compare, but this host didn't ask for it.
        #expect(await user.prompts == [.authorize(device)])
        await bench.finish(kind: 7, authentication: false)
        #expect(await eventually { await bench.store.classicBond(for: device)?.kind == 7 })
    }

    @Test func aKeyForOneConnectionIsntKept() async throws {
        let bench = try await Bench(), user = User(.accept)
        await bench.security.setAgent(user.options())
        let link = try await bench.connectIncoming()
        try await bench.exchangeCapabilities(1, requirements: 1, incoming: true)
        await bench.confirm(9)
        _ = try await bench.fixture.wait(0x042c)
        await bench.finish(authentication: false)
        await bench.encrypted()
        #expect(await eventually { await bench.security.security(of: link).authenticated })
        #expect(await bench.store.classicBonds().isEmpty)
        await bench.fake.event(0x17, bench.address)
        #expect(try await bench.fixture.wait(0x040b) == [bench.address + key])
        await bench.disconnected()
        #expect(await eventually { await bench.security.security(of: link) == LinkSecurity() })
        await bench.fake.event(0x17, bench.address)
        _ = try await bench.fixture.wait(0x040c)
    }

    @Test func aDeviceCantReplaceItsKey() async throws {
        let bench = try await Bench(), user = User(.accept)
        await bench.security.setAgent(user.options())
        let bond = try ClassicBond(address: device, key: key, kind: 8)
        try await bench.store.saveClassic(bond, replacing: false)
        _ = try await bench.connectIncoming()
        await bench.fake.event(0x32, bench.address + Data([3, 0, 4]))
        await bench.fake.event(0x31, bench.address)
        _ = try await bench.fixture.wait(0x0434)
        await bench.finish(kind: 4, key: otherKey, authentication: false)
        _ = try await bench.fixture.wait(0x0406)
        #expect(await user.prompts.isEmpty)
        #expect(await bench.store.classicBonds() == [bond])
    }

    @Test func pairedDevicesAreEncryptedWithTheirKey() async throws {
        let bench = try await Bench(), user = User()
        try await bench.store.saveClassic(ClassicBond(address: device, key: key, kind: 5), replacing: false)
        let link = try await bench.connectIncoming(), security = bench.security
        async let first = security.secure(link)
        async let second = security.secure(link)
        _ = try await bench.fixture.wait(0x0411)
        await bench.fake.event(0x17, bench.address)
        #expect(try await bench.fixture.wait(0x040b) == [bench.address + key])
        await bench.fake.event(0x06, Data([0]) + Data(littleEndian: handle))
        _ = try await bench.fixture.wait(0x0413)
        await bench.encrypted(1)
        let states = try await [first, second]
        #expect(states == Array(repeating: LinkSecurity(encrypted: true, authenticated: true, keySize: 16), count: 2))
        #expect(await bench.fake.sent(0x0411).count == 1)
        // Pairing again has nothing left to do.
        try await security.pair(device, options: user.options())
        #expect(await bench.fake.sent(0x0411).count == 1)
    }

    @Test func aDeviceThatLostItsKeyPairsAnew() async throws {
        let bench = try await Bench(), user = User(.accept)
        try await bench.store.saveClassic(ClassicBond(address: device, key: key, kind: 5), replacing: false)
        let pairing = try await bench.pair(user)
        await bench.fake.event(0x17, bench.address)
        _ = try await bench.fixture.wait(0x040b)
        await bench.fake.event(0x06, Data([6]) + Data(littleEndian: handle))
        _ = try await bench.fixture.wait(0x0411, count: 2)
        await bench.fake.event(0x17, bench.address)
        _ = try await bench.fixture.wait(0x040c)
        try await bench.exchangeCapabilities(1)
        await bench.confirm(1)
        _ = try await bench.fixture.wait(0x042c)
        await bench.finish(key: otherKey)
        _ = try await bench.fixture.wait(0x0413)
        await bench.encrypted()
        try await pairing.value
        #expect(await bench.store.classicBond(for: device)?.key == otherKey)
    }

    @Test func unpairedDevicesAndShortKeysArentSecure() async throws {
        let bench = try await Bench()
        let link = try await bench.connectIncoming(), security = bench.security
        await #expect(throws: BluetoothHostError.unauthorized) { _ = try await security.secure(link) }
        try await bench.store.saveClassic(ClassicBond(address: device, key: key, kind: 5), replacing: false)
        await bench.fake.shorten(keySize: 1)
        let securing = Task { try await security.secure(link) }
        _ = try await bench.fixture.wait(0x0411)
        await bench.fake.event(0x06, Data([0]) + Data(littleEndian: handle))
        _ = try await bench.fixture.wait(0x0413)
        await bench.encrypted(1)
        await #expect(throws: BluetoothHostError.unauthorized) { _ = try await securing.value }
        #expect(await security.security(of: link) == LinkSecurity())
        #expect(try await bench.fixture.wait(0x0406).count == 1)
    }

    @Test func keysThatArentSecretAreRefused() async throws {
        #expect(throws: BluetoothHostError.invalidParameter) { try ClassicBond(address: device, key: key, kind: 3) }
        #expect(throws: BluetoothHostError.invalidParameter) { try ClassicBond(address: device, key: Data(count: 15), kind: 4) }
        let bench = try await Bench(), user = User(.accept)
        let pairing = try await bench.pair(user)
        try await bench.exchangeCapabilities(1)
        await bench.confirm(1)
        _ = try await bench.fixture.wait(0x042c)
        await bench.finish(kind: 3)
        await #expect(throws: BluetoothHostError.unauthorized) { try await pairing.value }
        #expect(await bench.store.classicBonds().isEmpty)
    }
}
