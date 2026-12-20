import Foundation
import Bluetooth
import Crypto

/// Pairing input/output capabilities sent to the remote security manager.
public enum PairingIO: UInt8, Codable, Sendable {
    case displayOnly = 0, displayYesNo, keyboardOnly, noInputNoOutput, keyboardDisplay

    var display: Bool { self == .displayOnly || self == .displayYesNo || self == .keyboardDisplay }
    var keyboard: Bool { self == .keyboardOnly || self == .keyboardDisplay }
    var confirms: Bool { self == .displayYesNo || self == .keyboardDisplay }
}

/// Interactive pairing policy, supplied by an authorized pairing agent.
public enum PairingPrompt: Sendable {
    case authorize(BluetoothPeer)
    case showPasskey(BluetoothPeer, UInt32)
    case enterPasskey(BluetoothPeer)
    case confirmNumber(BluetoothPeer, UInt32)
}

public enum PairingAnswer: Sendable {
    case accept, reject, passkey(UInt32)
}

public typealias PairingAgent = @Sendable (PairingPrompt) async -> PairingAnswer

public struct PairingOptions: Sendable {
    public var io: PairingIO
    public var authenticated: Bool
    public var bonding: Bool
    public var preferSecureConnections: Bool
    public var fixedPasskey: UInt32?
    public var agent: PairingAgent
    var deferBond = false

    public init(io: PairingIO = .displayOnly, authenticated: Bool = true, bonding: Bool = true,
                preferSecureConnections: Bool = true, fixedPasskey: UInt32? = nil, agent: @escaping PairingAgent) {
        self.io = io
        self.authenticated = authenticated
        self.bonding = bonding
        self.preferSecureConnections = preferSecureConnections
        self.fixedPasskey = fixedPasskey
        self.agent = agent
    }
}

/// An SMP failure reason as exchanged on the fixed security channel.
public struct SMPFailure: Error, Equatable, Sendable {
    public let reason: UInt8
    public init(_ reason: UInt8) { self.reason = reason }
}

/// Security manager of one LE link, including legacy and Secure Connections
/// authentication, encrypted key distribution and bonded reconnects.
public actor SecurityManager {
    private struct Features {
        let packet: Data
        var io: PairingIO { PairingIO(rawValue: packet[1])! }
        var authentication: UInt8 { packet[3] }
        var keySize: UInt8 { packet[4] }
        var initiatorDistribution: UInt8 { packet[5] }
        var responderDistribution: UInt8 { packet[6] }
        init(_ packet: Data) throws {
            guard packet.count == 7, (packet[0] == 1 || packet[0] == 2), PairingIO(rawValue: packet[1]) != nil,
                  packet[2] == 0, (7...16).contains(packet[4]), packet[5] & 0xf0 == 0, packet[6] & 0xf0 == 0 else { throw SMPFailure(0x0a) }
            self.packet = packet
        }
    }
    private enum Method { case justWorks, numeric, passkey }
    private enum Stage { case response, publicKey, confirm, random, dhKey, encryption, keys }
    private struct Pairing {
        let options: PairingOptions
        let explicit: Bool
        var request: Features
        var response: Features?
        var stage: Stage
        var secure = false
        var method: Method = .justWorks
        var passkey: UInt32 = 0
        var round = 0
        var random = Data()
        var peerRandom = Data()
        var peerConfirm = Data()
        var privateKey: P256.KeyAgreement.PrivateKey?
        var publicX = Data()
        var peerX = Data()
        var secret = Data()
        var macKey = Data()
        var transportKey: LELongTermKey?
        var bond: BluetoothBond
        var expected: [UInt8] = []
        var localDistribution: UInt8 = 0
        var localSent = false
        var distributedPeerKey: Data?
        var peerIdentityKey: Data?
        var encrypted = false
        var keySize: UInt8 { min(request.keySize, response?.keySize ?? 16) }
        var authenticated: Bool { method != .justWorks }
        var bonding: Bool { request.authentication & (response?.authentication ?? 0) & 3 != 0 }
    }

    public let link: LELink
    private let local: BluetoothPeer
    private let store: BondStore
    private let transmit: @Sendable (Data) async throws -> Void
    private let startEncryption: @Sendable (LELongTermKey) async throws -> Void
    private let replyKey: @Sendable (Data?) async throws -> Void
    private let changed: @Sendable (LinkSecurity) async -> Void
    private let bondingChanged: @Sendable (Bool) async -> Void
    private let keyMissing: @Sendable () async -> Void
    /// Whether a bond is being negotiated or awaits deferred persistence.
    public private(set) var isBonding = false
    private var pairing: Pairing?
    private var deferredBond: BluetoothBond?
    private var defaultOptions: PairingOptions?
    private var pendingOptions: PairingOptions?
    private var waiter: CheckedContinuation<LinkSecurity, any Error>?
    private var timer: Task<Void, Never>?
    private var reconnectKey: LELongTermKey?
    private var incoming: [Data] = []
    private var processing = false
    private var closed = false
    public private(set) var security = LinkSecurity()

    public init(link: LELink, local: BluetoothPeer, store: BondStore,
                transmit: @escaping @Sendable (Data) async throws -> Void,
                startEncryption: @escaping @Sendable (LELongTermKey) async throws -> Void,
                replyKey: @escaping @Sendable (Data?) async throws -> Void,
                changed: @escaping @Sendable (LinkSecurity) async -> Void,
                bondingChanged: @escaping @Sendable (Bool) async -> Void = { _ in },
                keyMissing: @escaping @Sendable () async -> Void = {}) {
        self.link = link
        self.local = link.localAddress ?? local
        self.store = store
        self.transmit = transmit
        self.startEncryption = startEncryption
        self.replyKey = replyKey
        self.changed = changed
        self.bondingChanged = bondingChanged
        self.keyMissing = keyMissing
    }

    /// Register policy for peer-initiated pairing; absence rejects new bonds.
    public func setPairingOptions(_ options: PairingOptions?) { defaultOptions = options }

    /// Re-encrypt an existing bond without granting permission to replace it.
    public func reconnect() async throws -> LinkSecurity {
        guard !closed, waiter == nil, pairing == nil else { throw BluetoothHostError.busy }
        guard let bond = await store.bond(for: link.peer), let key = link.central ? bond.peerKey : bond.localKey else { throw BluetoothHostError.unauthorized }
        if security.encrypted { return security }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiter = continuation
                reconnectKey = key
                armTimer()
                Task { [weak self] in
                    guard let self else { return }
                    do {
                        if self.link.central { try await self.startEncryption(key) }
                        else { try await self.transmit(Data([0x0b, key.security.authenticated ? 0x05 : 0x01])) }
                    } catch { await self.fail(error, notify: false) }
                }
            }
        } onCancel: { Task { await self.fail(CancellationError(), notify: false) } }
    }

    /// Start an explicitly authorized pairing transaction.
    public func pair(options: PairingOptions) async throws -> LinkSecurity {
        guard !closed, waiter == nil, pairing == nil, deferredBond == nil else { throw BluetoothHostError.busy }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiter = continuation
                armTimer()
                Task { [weak self] in await self?.begin(options) }
            }
        } onCancel: { Task { await self.fail(CancellationError(), notify: true) } }
    }

    private func begin(_ options: PairingOptions) async {
        do {
            guard !closed, waiter != nil else { throw CancellationError() }
            if link.central {
                let request = try features(options, opcode: 1)
                pairing = Pairing(options: options, explicit: true, request: request, stage: .response, bond: .init(peer: link.peer))
                await reportBonding(options.bonding)
                guard pairing != nil, !closed else { return }
                try await transmit(request.packet)
            } else {
                pendingOptions = options
                await reportBonding(options.bonding)
                guard pendingOptions != nil, !closed else { return }
                try await transmit(Data([0x0b, auth(options)]))
            }
        } catch { await fail(error, notify: true) }
    }

    private func auth(_ options: PairingOptions) -> UInt8 {
        (options.bonding ? 1 : 0) | (options.authenticated ? 4 : 0) | (options.preferSecureConnections ? 8 : 0)
    }

    private func features(_ options: PairingOptions, opcode: UInt8, request: Features? = nil) throws -> Features {
        let keys: UInt8 = options.bonding ? 7 : 0
        return try Features(Data([opcode, options.io.rawValue, 0, auth(options), 16,
                                  (request?.initiatorDistribution ?? keys) & keys, (request?.responderDistribution ?? keys) & keys]))
    }

    /// Queue received SMP packets in wire order, independent of the HCI event pump.
    public func receive(_ bytes: Data) {
        guard !closed, !bytes.isEmpty else { return }
        guard incoming.count < 64 else { Task { await fail(SMPFailure(0x08), notify: true) }; return }
        incoming.append(bytes)
        if !processing {
            processing = true
            Task { [weak self] in await self?.process() }
        }
    }

    private func process() async {
        while !closed, !incoming.isEmpty {
            let bytes = incoming.removeFirst()
            do { try await handle(bytes) }
            catch { await fail(error, notify: !(bytes.first == 5)) }
        }
        processing = false
    }

    private func handle(_ bytes: Data) async throws {
        guard let code = bytes.first else { throw SMPFailure(0x0a) }
        switch code {
        case 1:
            guard !link.central, pairing == nil else { throw SMPFailure(0x08) }
            let request = try Features(bytes)
            let explicit = pendingOptions != nil
            guard let options = pendingOptions ?? defaultOptions else { throw SMPFailure(0x05) }
            pendingOptions = nil
            if !explicit {
                guard await store.bond(for: link.peer) == nil,
                      case .accept = await options.agent(.authorize(link.peer)) else { throw SMPFailure(0x05) }
            }
            let response = try features(options, opcode: 2, request: request)
            pairing = Pairing(options: options, explicit: explicit, request: request, response: response, stage: .response, bond: .init(peer: link.peer))
            armTimer()
            await reportBonding(options.bonding && request.authentication & 1 != 0)
            guard pairing != nil, !closed else { return }
            try await transmit(response.packet)
            try await negotiate()
        case 2:
            guard link.central, var state = pairing, state.stage == .response else { throw SMPFailure(0x08) }
            let response = try Features(bytes)
            guard response.initiatorDistribution & ~state.request.initiatorDistribution == 0,
                  response.responderDistribution & ~state.request.responderDistribution == 0 else { throw SMPFailure(0x0a) }
            state.response = response
            pairing = state
            try await negotiate()
        case 3: try await confirm(bytes)
        case 4: try await random(bytes)
        case 5: throw SMPFailure(bytes.count == 2 ? bytes[1] : 0x0a)
        case 6...10: try await distributed(bytes)
        case 0x0b:
            guard bytes.count == 2, link.central, pairing == nil else { throw SMPFailure(0x08) }
            if let bond = await store.bond(for: link.peer), let key = bond.peerKey,
               bytes[1] & 4 == 0 || key.security.authenticated {
                reconnectKey = key
                armTimer()
                try await startEncryption(key)
            } else {
                guard let options = defaultOptions, await store.bond(for: link.peer) == nil,
                      case .accept = await options.agent(.authorize(link.peer)) else { throw SMPFailure(0x05) }
                pairing = Pairing(options: options, explicit: false, request: try features(options, opcode: 1), stage: .response, bond: .init(peer: link.peer))
                armTimer()
                await reportBonding(options.bonding)
                guard let request = pairing?.request, !closed else { return }
                try await transmit(request.packet)
            }
        case 0x0c: try await publicKey(bytes)
        case 0x0d: try await dhCheck(bytes)
        case 0x0e: break // Keypress notifications carry no key material.
        default: throw SMPFailure(0x07)
        }
    }

    private func negotiate() async throws {
        guard var state = pairing, let response = state.response else { throw SMPFailure(0x08) }
        state.secure = state.request.authentication & response.authentication & 8 != 0
        let localIO = link.central ? state.request.io : response.io
        let remoteIO = link.central ? response.io : state.request.io
        let mitm = (state.request.authentication | response.authentication) & 4 != 0
        if mitm, state.secure, localIO.confirms, remoteIO.confirms { state.method = .numeric }
        else if mitm, (localIO.keyboard && (remoteIO.display || remoteIO.keyboard)) || (remoteIO.keyboard && localIO.display) {
            state.method = .passkey
            if localIO.display && remoteIO.keyboard && (localIO != .keyboardDisplay || link.central) {
                state.passkey = state.options.fixedPasskey ?? UInt32.random(in: 0..<1_000_000)
                guard state.passkey < 1_000_000 else { throw SMPFailure(1) }
                guard case .accept = await state.options.agent(.showPasskey(link.peer, state.passkey)) else { throw SMPFailure(1) }
            } else {
                guard case .passkey(let value) = await state.options.agent(.enterPasskey(link.peer)), value < 1_000_000 else { throw SMPFailure(1) }
                state.passkey = value
            }
        } else {
            guard !state.options.authenticated else { throw SMPFailure(3) }
            state.method = .justWorks
        }
        guard pairing != nil, !closed else { throw CancellationError() }
        state.random = SMPAlgorithms.random(count: 16)
        if state.secure {
            state.privateKey = P256.KeyAgreement.PrivateKey()
            state.stage = .publicKey
            pairing = state
            if link.central { try await sendPublicKey() }
        } else {
            state.stage = .confirm
            pairing = state
            if link.central { try await sendConfirm() }
        }
    }

    private func sendPublicKey() async throws {
        guard var state = pairing, let key = state.privateKey else { throw SMPFailure(8) }
        let raw = key.publicKey.x963Representation
        guard raw.count == 65 else { throw SMPFailure(8) }
        state.publicX = Data(raw[1..<33].reversed())
        let y = Data(raw[33..<65].reversed())
        pairing = state
        try await transmit(Data([0x0c]) + state.publicX + y)
    }

    private func publicKey(_ bytes: Data) async throws {
        guard bytes.count == 65, var state = pairing, state.secure, state.stage == .publicKey, let localKey = state.privateKey else { throw SMPFailure(0x0a) }
        let x = Data(bytes[1..<33]), y = Data(bytes[33..<65])
        let raw = Data([4]) + Data(x.reversed()) + Data(y.reversed())
        guard let remote = try? P256.KeyAgreement.PublicKey(x963Representation: raw), remote.x963Representation != localKey.publicKey.x963Representation else { throw SMPFailure(0x0b) }
        state.peerX = x
        let secret = try localKey.sharedSecretFromKeyAgreement(with: remote)
        state.secret = secret.withUnsafeBytes { Data($0.reversed()) }
        state.stage = .confirm
        pairing = state
        if !link.central { try await sendPublicKey() }
        if state.method == .passkey {
            if link.central { try await sendConfirm() }
        } else if !link.central {
            pairing?.stage = .random
            try await sendConfirm()
        }
    }

    private func passkey(_ state: Pairing) -> Data { Data(littleEndian: state.passkey) + Data(repeating: 0, count: 12) }

    private func confirmValue(_ state: Pairing, localValue: Bool, nonce: Data) throws -> Data {
        if state.secure {
            let z: UInt8 = state.method == .passkey ? 0x80 | UInt8((state.passkey >> state.round) & 1) : 0
            return try SMPAlgorithms.f4(u: localValue ? state.publicX : state.peerX, v: localValue ? state.peerX : state.publicX, nonce: nonce, z: z)
        }
        guard let response = state.response else { throw SMPFailure(8) }
        let onAir = link.onAirPeer ?? link.peer
        let initiator = link.central ? local : onAir, responder = link.central ? onAir : local
        return try SMPAlgorithms.c1(key: passkey(state), random: nonce, request: state.request.packet, response: response.packet,
                                    initiatorType: initiator.type, responderType: responder.type,
                                    initiator: Data(initiator.address.littleEndian), responder: Data(responder.address.littleEndian))
    }

    private func sendConfirm() async throws {
        guard let state = pairing else { throw SMPFailure(8) }
        try await transmit(Data([3]) + confirmValue(state, localValue: true, nonce: state.random))
    }

    private func confirm(_ bytes: Data) async throws {
        guard bytes.count == 17, var state = pairing, state.stage == .confirm else { throw SMPFailure(0x0a) }
        state.peerConfirm = Data(bytes.dropFirst())
        state.stage = .random
        pairing = state
        if link.central { try await transmit(Data([4]) + state.random) }
        else { try await sendConfirm() }
    }

    private func random(_ bytes: Data) async throws {
        guard bytes.count == 17, var state = pairing, state.stage == .random else { throw SMPFailure(0x0a) }
        state.peerRandom = Data(bytes.dropFirst())
        if !state.secure || state.method == .passkey || link.central {
            let expected = try confirmValue(state, localValue: false, nonce: state.peerRandom)
            guard SMPAlgorithms.equal(expected, state.peerConfirm) else { throw SMPFailure(4) }
        }
        pairing = state
        if !link.central { try await transmit(Data([4]) + state.random) }
        if state.secure, state.method == .passkey, state.round < 19 {
            state.round += 1
            state.random = SMPAlgorithms.random(count: 16)
            state.peerRandom = Data()
            state.peerConfirm = Data()
            state.stage = .confirm
            pairing = state
            if link.central { try await sendConfirm() }
            return
        }
        let na = link.central ? state.random : state.peerRandom, nb = link.central ? state.peerRandom : state.random
        let security = LinkSecurity(encrypted: true, authenticated: state.authenticated, secureConnections: state.secure, keySize: state.keySize)
        if !state.secure {
            let key = try SMPAlgorithms.s1(key: passkey(state), responderRandom: nb, initiatorRandom: na)
            state.transportKey = try LELongTermKey(key: shortened(key, size: state.keySize), security: security)
            state.stage = .encryption
            pairing = state
            if link.central { try await startEncryption(state.transportKey!) }
            return
        }
        if state.method == .numeric {
            let number = try SMPAlgorithms.numericComparison(u: link.central ? state.publicX : state.peerX, v: link.central ? state.peerX : state.publicX, nonce1: na, nonce2: nb)
            guard case .accept = await state.options.agent(.confirmNumber(link.peer, number)) else { throw SMPFailure(0x0c) }
        }
        guard pairing != nil, !closed else { throw CancellationError() }
        let keys = try SMPAlgorithms.f5(secret: state.secret, initiatorNonce: na, responderNonce: nb,
                                        initiator: address(link.central ? local : (link.onAirPeer ?? link.peer)), responder: address(link.central ? (link.onAirPeer ?? link.peer) : local))
        state.macKey = keys.macKey
        let ltk = try LELongTermKey(key: shortened(keys.ltk, size: state.keySize), security: security)
        state.transportKey = ltk
        state.bond.localKey = ltk
        state.bond.peerKey = ltk
        state.stage = .dhKey
        pairing = state
        if link.central { try await transmit(Data([0x0d]) + checkValue(state, central: true)) }
    }

    private func address(_ peer: BluetoothPeer) -> Data { Data(peer.address.littleEndian) + Data([peer.type & 1]) }
    private func shortened(_ key: Data, size: UInt8) -> Data { Data(key.prefix(Int(size))) + Data(repeating: 0, count: 16 - Int(size)) }

    private func checkValue(_ state: Pairing, central: Bool) throws -> Data {
        guard let response = state.response else { throw SMPFailure(8) }
        let onAir = link.onAirPeer ?? link.peer
        let initiator = link.central ? local : onAir, responder = link.central ? onAir : local
        let na = link.central ? state.random : state.peerRandom, nb = link.central ? state.peerRandom : state.random
        let io = central ? Data(state.request.packet[1...3]) : Data(response.packet[1...3])
        return try SMPAlgorithms.f6(key: state.macKey, nonce1: central ? na : nb, nonce2: central ? nb : na,
                                    r: passkey(state), io: io, address1: address(central ? initiator : responder), address2: address(central ? responder : initiator))
    }

    private func dhCheck(_ bytes: Data) async throws {
        guard bytes.count == 17, var state = pairing, state.stage == .dhKey, let key = state.transportKey else { throw SMPFailure(0x0a) }
        let expected = try checkValue(state, central: !link.central)
        guard SMPAlgorithms.equal(Data(bytes.dropFirst()), expected) else { throw SMPFailure(0x0b) }
        state.stage = .encryption
        pairing = state
        if link.central { try await startEncryption(key) }
        else { try await transmit(Data([0x0d]) + checkValue(state, central: false)) }
    }

    /// Handle the controller's LTK request for the peripheral role.
    public func longTermKeyRequested(random: Data, ediv: UInt16) async {
        do {
            let key: LELongTermKey?
            if let state = pairing, state.stage == .encryption, let transport = state.transportKey,
               ediv == transport.ediv, random == transport.random { key = transport }
            else if let bond = await store.bond(for: link.peer), let local = bond.localKey,
                    ediv == local.ediv, random == local.random { key = local; reconnectKey = local }
            else { key = nil }
            try await replyKey(key?.key)
            if key == nil { await keyMissing() }
        } catch { await fail(error, notify: false) }
    }

    /// Handle Encryption Change/Key Refresh after HCI verifies the key.
    public func encryptionChanged(enabled: Bool, status: UInt8) async {
        guard !closed else { return }
        guard enabled, status == 0 else {
            security = LinkSecurity()
            await changed(security)
            if status == 0x06 { await keyMissing() }
            await fail(BluetoothHostError.controllerStatus(status), notify: false)
            return
        }
        if var state = pairing, state.stage == .encryption, let key = state.transportKey {
            security = key.security
            state.encrypted = true
            state.stage = .keys
            let response = state.response!
            var remote = link.central ? response.responderDistribution : response.initiatorDistribution
            var own = link.central ? response.initiatorDistribution : response.responderDistribution
            if !state.bonding { own = 0; remote = 0 }
            if state.secure { own &= ~1; remote &= ~1 }
            state.localDistribution = own & 7
            state.expected = expectedKeys(remote & 7)
            pairing = state
            await changed(security)
            do {
                if !link.central || state.expected.isEmpty { try await distribute() }
                try await maybeComplete()
            } catch { await fail(error, notify: true) }
        } else if let key = reconnectKey {
            reconnectKey = nil
            security = key.security
            await changed(security)
            complete(security)
        } else { await changed(security) }
    }

    private func expectedKeys(_ distribution: UInt8) -> [UInt8] {
        var result: [UInt8] = []
        if distribution & 1 != 0 { result += [6, 7] }
        if distribution & 2 != 0 { result += [8, 9] }
        if distribution & 4 != 0 { result += [10] }
        return result
    }

    private func distribute() async throws {
        guard var state = pairing, !state.localSent, state.encrypted else { return }
        var messages: [Data] = []
        if state.localDistribution & 1 != 0 {
            let key = try LELongTermKey(key: shortened(SMPAlgorithms.random(count: 16), size: state.keySize), ediv: UInt16.random(in: .min ... .max), random: SMPAlgorithms.random(count: 8), security: security)
            state.bond.localKey = key
            messages += [Data([6]) + key.key, Data([7]) + Data(littleEndian: key.ediv) + key.random]
        }
        if state.localDistribution & 2 != 0 {
            let irk = await store.identityKey()
            state.bond.localIRK = irk
            messages += [Data([8]) + irk, Data([9, local.type & 1]) + Data(local.address.littleEndian)]
        }
        if state.localDistribution & 4 != 0 {
            let csrk = SMPAlgorithms.random(count: 16)
            state.bond.localCSRK = csrk
            messages.append(Data([10]) + csrk)
        }
        state.localSent = true
        pairing = state
        for message in messages { try await transmit(message) }
    }

    private func distributed(_ bytes: Data) async throws {
        guard let code = bytes.first, var state = pairing, state.stage == .keys, state.encrypted, state.expected.first == code else { throw SMPFailure(0x08) }
        switch code {
        case 6:
            guard bytes.count == 17 else { throw SMPFailure(0x0a) }
            state.distributedPeerKey = Data(bytes.dropFirst())
        case 7:
            guard bytes.count == 11, let key = state.distributedPeerKey else { throw SMPFailure(0x0a) }
            state.bond.peerKey = try LELongTermKey(key: shortened(key, size: state.keySize), ediv: bytes.uint16(at: 1), random: Data(bytes.dropFirst(3)), security: security)
        case 8:
            guard bytes.count == 17 else { throw SMPFailure(0x0a) }
            state.peerIdentityKey = Data(bytes.dropFirst())
        case 9:
            guard bytes.count == 8, bytes[1] <= 1, let irk = state.peerIdentityKey,
                  let identity = BluetoothAddress(data: Data(bytes.dropFirst(2)))?.littleEndian else { throw SMPFailure(0x0a) }
            let peer = try BluetoothPeer(address: identity, type: bytes[1])
            state.bond.peer = peer
            state.bond.peerIRK = irk
        case 10:
            guard bytes.count == 17 else { throw SMPFailure(0x0a) }
            state.bond.peerCSRK = Data(bytes.dropFirst())
        default: throw SMPFailure(0x07)
        }
        state.expected.removeFirst()
        pairing = state
        if state.expected.isEmpty, link.central { try await distribute() }
        try await maybeComplete()
    }

    private func maybeComplete() async throws {
        guard let state = pairing, state.stage == .keys, state.localSent, state.expected.isEmpty else { return }
        if state.bonding {
            if let existing = await store.bond(for: state.bond.peer), existing != state.bond {
                // A remote identity cannot authorize replacement of some other
                // bond merely by being announced during a new pairing.
                guard state.explicit, let previous = await store.bond(for: link.peer), previous.peer == existing.peer else { throw SMPFailure(0x05) }
            }
            if state.options.deferBond { deferredBond = state.bond }
            else { try await store.save(state.bond, replacing: state.explicit) }
        }
        pairing = nil
        complete(security)
        if deferredBond == nil { await reportBonding(false) }
    }

    /// Commit a new system HID bond only after the HID profile has initialized.
    func commitDeferredHIDBond() async throws {
        guard !closed, security.encrypted, var bond = deferredBond else { throw BluetoothHostError.unauthorized }
        bond.systemHID = true
        try await store.save(bond, replacing: true)
        deferredBond = nil
        await reportBonding(false)
    }

    func discardDeferredBond() async {
        deferredBond = nil
        await reportBonding(false)
    }

    private func reportBonding(_ active: Bool) async {
        guard isBonding != active else { return }
        isBonding = active
        await bondingChanged(active)
    }

    private func armTimer() {
        timer?.cancel()
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            await self?.fail(BluetoothHostError.timedOut, notify: true)
        }
    }

    private func complete(_ result: LinkSecurity) {
        timer?.cancel()
        timer = nil
        waiter?.resume(returning: result)
        waiter = nil
        pendingOptions = nil
    }

    private func fail(_ error: any Error, notify: Bool) async {
        let wasActive = pairing != nil || waiter != nil || pendingOptions != nil
        pairing = nil
        pendingOptions = nil
        reconnectKey = nil
        timer?.cancel()
        timer = nil
        waiter?.resume(throwing: error)
        waiter = nil
        if deferredBond == nil { await reportBonding(false) }
        if notify, !closed, wasActive || processing { try? await transmit(Data([5, (error as? SMPFailure)?.reason ?? 8])) }
    }

    public func close() async {
        closed = true
        deferredBond = nil
        incoming.removeAll()
        await fail(BluetoothHostError.disconnected, notify: false)
    }
}
