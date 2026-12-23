import Foundation
import Bluetooth
import Darwin

/// A stored LE key and the controller's associated EDIV and random value.
public struct LELongTermKey: Codable, Equatable, Sendable {
    public let key: Data
    public let ediv: UInt16
    public let random: Data
    public let security: LinkSecurity

    public init(key: Data, ediv: UInt16 = 0, random: Data = Data(repeating: 0, count: 8), security: LinkSecurity) throws {
        guard key.count == 16, random.count == 8, (7...16).contains(security.keySize) else { throw BluetoothHostError.invalidParameter }
        self.key = key
        self.ediv = ediv
        self.random = random
        self.security = security
    }
}

/// Security material associated with a peer identity.
public struct BluetoothBond: Codable, Equatable, Sendable {
    public var peer: BluetoothPeer
    public var localKey: LELongTermKey?
    public var peerKey: LELongTermKey?
    public var peerIRK: Data?
    public var localIRK: Data?
    public var peerCSRK: Data?
    public var localCSRK: Data?
    public var peerSignCounter: UInt32?
    public var localSignCounter: UInt32 = 0
    public var systemHID: Bool?
    public var clientFeatures: UInt8?
    public var knownDatabaseHash: Data?

    public init(peer: BluetoothPeer) { self.peer = peer }
}

/// The link key that a BR/EDR device was paired with.
public struct ClassicBond: Codable, Equatable, Sendable {
    public let address: BluetoothAddress
    public let key: Data
    /// The kind of key, by the number that HCI has for it.
    public let kind: UInt8
    public var name: String?
    public var deviceClass: UInt32?

    public init(address: BluetoothAddress, key: Data, kind: UInt8, name: String? = nil, deviceClass: UInt32? = nil) throws {
        (self.address, self.key, self.kind, self.name, self.deviceClass) = (address, key, kind, name, deviceClass)
        guard isValid else { throw BluetoothHostError.invalidParameter }
    }

    /// Whether the pairing was safe from a device in between.
    public var authenticated: Bool { kind == 5 || kind == 8 }
    public var secureConnections: Bool { kind == 7 || kind == 8 }
    /// Keys of a PIN, or of simple pairing on either curve. Debug keys and unit keys, which aren't secret, are left out.
    fileprivate var isValid: Bool { key.count == 16 && [0, 4, 5, 7, 8].contains(kind) && (name?.utf8.count ?? 0) <= 248 }
}

/// Persistent bonded CCCD state.
public struct BondSubscription: Codable, Equatable, Sendable {
    public let peer: BluetoothPeer
    public let characteristic: UInt16
    public let configuration: UInt16
    public var databaseHash: Data? = nil
}

/// Versioned durable storage for pairing material. Existing bonds are never
/// evicted or replaced by unsolicited pairing traffic.
public actor BondStore {
    private struct Document: Codable, Sendable {
        var version = 1
        var identityKey: Data
        var bonds: [BluetoothBond] = []
        var subscriptions: [BondSubscription] = []
        var localName: String?
        var aliases: [String: String]?
        var classicBonds: [ClassicBond]?
    }

    private let path: URL
    private let legacyPath: URL?
    private var document: Document
    private let capacity: Int

    public init(path: URL, legacyPath: URL? = nil, capacity: Int = 64) throws {
        self.path = path
        self.legacyPath = legacyPath
        self.capacity = capacity
        if let bytes = try Self.readPrivateFile(path) {
            let document = try JSONDecoder().decode(Document.self, from: bytes)
            try Self.validate(document, capacity: capacity)
            self.document = document
        } else if let legacyPath, let raw = try Self.readPrivateFile(legacyPath) {
            let document = try Self.importLegacy(raw)
            try Self.validate(document, capacity: capacity)
            try Self.save(document, to: path)
            self.document = document
        } else {
            let value = Document(identityKey: SMPAlgorithms.random(count: 16))
            try Self.save(value, to: path)
            self.document = value
        }
    }

    public func identityKey() -> Data { document.identityKey }
    public func bonds() -> [BluetoothBond] { document.bonds }

    public func localName() -> String? { document.localName }

    public func setLocalName(_ name: String) throws {
        guard !name.isEmpty, name.utf8.count <= 248 else { throw BluetoothHostError.invalidParameter }
        var next = document
        next.localName = name
        try Self.save(next, to: path)
        document = next
    }

    public func alias(for peer: BluetoothPeer) -> String? {
        let identity = bond(for: peer)?.peer ?? peer
        return document.aliases?[identity.description]
    }

    public func aliasPeers() -> [BluetoothPeer] {
        (document.aliases ?? [:]).keys.compactMap { try? BluetoothPeer($0) }
    }

    public func setAlias(_ alias: String?, peer: BluetoothPeer) throws {
        guard (alias?.utf8.count ?? 0) <= 248 else { throw BluetoothHostError.invalidParameter }
        let identity = bond(for: peer)?.peer ?? peer
        var next = document
        var aliases = next.aliases ?? [:]
        if let alias, !alias.isEmpty {
            guard aliases[identity.description] != nil || aliases.count < 512 else { throw BluetoothHostError.insufficientResources }
            aliases[identity.description] = alias
        } else { aliases.removeValue(forKey: identity.description) }
        next.aliases = aliases
        try Self.save(next, to: path)
        document = next
    }

    public func bond(for peer: BluetoothPeer) -> BluetoothBond? {
        if let exact = document.bonds.first(where: { $0.peer.address == peer.address && $0.peer.type & 1 == peer.type & 1 }) { return exact }
        // Resolvable private address: the three high bytes hold prand and the
        // three low bytes hold the hash. Resolve only random private addresses.
        let address = Data(peer.address.littleEndian)
        guard peer.type & 1 == 1, address[5] & 0xc0 == 0x40 else { return nil }
        let hash = Data(address.prefix(3)), random = Data(address.suffix(3))
        return document.bonds.first { bond in
            guard let irk = bond.peerIRK, let computed = try? SMPAlgorithms.ah(key: irk, random: random) else { return false }
            return SMPAlgorithms.equal(hash, computed)
        }
    }

    public func save(_ bond: BluetoothBond, replacing: Bool) throws {
        var next = document
        if let index = next.bonds.firstIndex(where: { $0.peer.address == bond.peer.address && $0.peer.type & 1 == bond.peer.type & 1 }) {
            guard replacing || next.bonds[index] == bond else { throw BluetoothHostError.unauthorized }
            next.bonds[index] = bond
        } else {
            guard next.bonds.count < capacity else { throw BluetoothHostError.insufficientResources }
            next.bonds.append(bond)
        }
        try Self.validate(next, capacity: capacity)
        try Self.save(next, to: path)
        document = next
    }

    public func classicBonds() -> [ClassicBond] { document.classicBonds ?? [] }
    public func classicBond(for address: BluetoothAddress) -> ClassicBond? { document.classicBonds?.first { $0.address == address } }

    public func saveClassic(_ bond: ClassicBond, replacing: Bool) throws {
        var next = document
        var bonds = next.classicBonds ?? []
        if let index = bonds.firstIndex(where: { $0.address == bond.address }) {
            guard replacing || bonds[index] == bond else { throw BluetoothHostError.unauthorized }
            bonds[index] = bond
        } else {
            guard bonds.count < capacity else { throw BluetoothHostError.insufficientResources }
            bonds.append(bond)
        }
        next.classicBonds = bonds
        try Self.validate(next, capacity: capacity)
        try Self.save(next, to: path)
        document = next
    }

    /// Keep the name of a paired device.
    public func setClassicName(_ name: String, for address: BluetoothAddress) throws {
        guard let index = document.classicBonds?.firstIndex(where: { $0.address == address }), document.classicBonds?[index].name != name else { return }
        var next = document
        next.classicBonds?[index].name = name
        try Self.validate(next, capacity: capacity)
        try Self.save(next, to: path)
        document = next
    }

    /// Forget a device's link key. False if there was none.
    @discardableResult
    public func removeClassic(_ address: BluetoothAddress) throws -> Bool {
        guard classicBond(for: address) != nil else { return false }
        var next = document
        next.classicBonds?.removeAll { $0.address == address }
        try Self.save(next, to: path)
        document = next
        return true
    }

    public func markSystemHID(_ peer: BluetoothPeer) throws {
        guard let bond = bond(for: peer), let index = document.bonds.firstIndex(where: { $0.peer == bond.peer }) else { return }
        var next = document
        next.bonds[index].systemHID = true
        try Self.save(next, to: path)
        document = next
    }

    public func remove(_ peer: BluetoothPeer) throws {
        guard let existing = bond(for: peer) else { return }
        var next = document
        next.bonds.removeAll { $0.peer == existing.peer }
        next.subscriptions.removeAll { $0.peer == existing.peer }
        try Self.save(next, to: path)
        document = next
    }

    public func subscriptions(for peer: BluetoothPeer) -> [BondSubscription] {
        guard let bond = bond(for: peer) else { return [] }
        return document.subscriptions.filter { $0.peer == bond.peer }
    }

    public func saveSubscription(peer: BluetoothPeer, characteristic: UInt16, configuration: UInt16, databaseHash: Data? = nil) throws {
        guard let bond = bond(for: peer), characteristic != 0, configuration <= 3 else { throw BluetoothHostError.invalidParameter }
        var next = document
        next.subscriptions.removeAll { $0.peer == bond.peer && $0.characteristic == characteristic }
        if configuration != 0 {
            guard next.subscriptions.count < 1024 else { throw BluetoothHostError.insufficientResources }
            next.subscriptions.append(.init(peer: bond.peer, characteristic: characteristic, configuration: configuration, databaseHash: databaseHash))
        }
        try Self.save(next, to: path)
        document = next
    }

    public func saveClientState(peer: BluetoothPeer, features: UInt8? = nil, hash: Data? = nil) throws {
        guard let bond = bond(for: peer), let index = document.bonds.firstIndex(where: { $0.peer == bond.peer }) else { return }
        var next = document
        if let features { next.bonds[index].clientFeatures = features }
        if let hash { next.bonds[index].knownDatabaseHash = hash }
        try Self.save(next, to: path)
        document = next
    }

    /// Commit an incoming signed-write counter before accepting the write.
    public func acceptSignature(peer: BluetoothPeer, counter: UInt32, message: Data, signature: Data) throws -> LinkSecurity {
        guard let bond = bond(for: peer), let key = bond.peerCSRK,
              bond.peerSignCounter.map({ counter > $0 }) ?? true,
              signature.count == 8 else { throw BluetoothHostError.unauthorized }
        let mac = try SMPAlgorithms.cmac(key: Data(key.reversed()), message: Data(message.reversed()))
        guard SMPAlgorithms.equal(signature, Data(mac.prefix(8).reversed())) else { throw BluetoothHostError.unauthorized }
        var next = document
        guard let index = next.bonds.firstIndex(where: { $0.peer == bond.peer }) else { throw BluetoothHostError.unauthorized }
        next.bonds[index].peerSignCounter = counter
        try Self.save(next, to: path)
        document = next
        let keySecurity = bond.peerKey?.security ?? bond.localKey?.security ?? LinkSecurity()
        return LinkSecurity(encrypted: false, authenticated: keySecurity.authenticated, secureConnections: keySecurity.secureConnections, keySize: keySecurity.keySize)
    }

    public func sign(peer: BluetoothPeer, message: Data) throws -> Data {
        guard let bond = bond(for: peer), let key = bond.localCSRK, bond.localSignCounter < UInt32.max,
              let index = document.bonds.firstIndex(where: { $0.peer == bond.peer }) else { throw BluetoothHostError.unauthorized }
        let counter = Data(littleEndian: bond.localSignCounter)
        let mac = try SMPAlgorithms.cmac(key: Data(key.reversed()), message: Data((message + counter).reversed()))
        var next = document
        next.bonds[index].localSignCounter += 1
        try Self.save(next, to: path)
        document = next
        return counter + Data(mac.prefix(8).reversed())
    }

    private static func validate(_ document: Document, capacity: Int) throws {
        guard document.version == 1, document.identityKey.count == 16, document.bonds.count <= capacity,
              Set(document.bonds.map(\.peer)).count == document.bonds.count, document.subscriptions.count <= 1024 else { throw BluetoothHostError.invalidPacket }
        guard (document.localName?.utf8.count ?? 0) <= 248,
              (document.aliases?.count ?? 0) <= 512,
              (document.aliases ?? [:]).allSatisfy({ (try? BluetoothPeer($0.key)) != nil && $0.value.utf8.count <= 248 })
        else { throw BluetoothHostError.invalidPacket }
        let classic = document.classicBonds ?? []
        guard classic.count <= capacity, Set(classic.map(\.address)).count == classic.count, classic.allSatisfy(\.isValid) else { throw BluetoothHostError.invalidPacket }
        for bond in document.bonds {
            guard bond.peer.type <= 3 else { throw BluetoothHostError.invalidPacket }
            for key in [bond.peerKey, bond.localKey].compactMap({ $0 }) {
                guard key.key.count == 16, key.random.count == 8, (7...16).contains(key.security.keySize) else { throw BluetoothHostError.invalidPacket }
            }
            guard [bond.peerIRK, bond.localIRK, bond.peerCSRK, bond.localCSRK].compactMap({ $0 }).allSatisfy({ $0.count == 16 }) else { throw BluetoothHostError.invalidPacket }
        }
        for subscription in document.subscriptions {
            guard subscription.characteristic != 0, subscription.configuration <= 3 else { throw BluetoothHostError.invalidPacket }
        }
    }

    private static func readPrivateFile(_ url: URL) throws -> Data? {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0 {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_uid == geteuid(), metadata.st_mode & 0o077 == 0, metadata.st_size <= 1_048_576 else { throw BluetoothHostError.unauthorized }
        return try file.readToEnd() ?? Data()
    }

    private static func save(_ document: Document, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var metadata = stat()
        guard lstat(directory.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR,
              metadata.st_uid == geteuid(), metadata.st_mode & 0o077 == 0 else { throw BluetoothHostError.unauthorized }
        let temporary = directory.appendingPathComponent(".\(UUID().uuidString).tmp")
        let descriptor = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close(); _ = Darwin.unlink(temporary.path) }
        try file.write(contentsOf: JSONEncoder().encode(document))
        guard fsync(descriptor) == 0, Darwin.rename(temporary.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let parent = Darwin.open(directory.path, O_RDONLY | O_CLOEXEC)
        if parent >= 0 { _ = fsync(parent); Darwin.close(parent) }
    }

    // The legacy x86_64 Darwin store was serialized from native NimBLE record
    // layouts. Reject other layouts instead of interpreting unknown bytes.
    private static func importLegacy(_ bytes: Data) throws -> Document {
        guard bytes.count >= 16, bytes.prefix(8) == Data("PDBTKEY1".utf8), bytes.uint32(at: 8) == 80, bytes.uint32(at: 12) == 16 else {
            throw BluetoothHostError.invalidPacket
        }
        var bonds: [BluetoothPeer: BluetoothBond] = [:]
        var subscriptions: [BondSubscription] = []
        var identityKey: Data?
        var offset = 16
        while offset < bytes.count {
            let type = bytes[offset]
            offset += 1
            let length = type == 3 ? 16 : 80
            guard (1...3).contains(type), bytes.count - offset >= length else { throw BluetoothHostError.invalidPacket }
            let record = Data(bytes[offset..<(offset + length)])
            offset += length
            guard let address = BluetoothAddress(data: Data(record[1..<7]))?.littleEndian else { throw BluetoothHostError.invalidPacket }
            let peer = try BluetoothPeer(address: address, type: record[0])
            if type == 3 {
                let handle = record.uint16(at: 8), flags = record.uint16(at: 10)
                guard handle != 0, flags & ~UInt16(3) == 0 else { throw BluetoothHostError.invalidPacket }
                subscriptions.append(.init(peer: peer, characteristic: handle, configuration: flags))
                continue
            }
            var bond = bonds[peer] ?? BluetoothBond(peer: peer)
            bond.systemHID = true
            let security = LinkSecurity(encrypted: true, authenticated: record[74] & 2 != 0, secureConnections: record[74] & 4 != 0, keySize: record[7])
            let ltk = record[40] & 1 != 0 ? try LELongTermKey(key: Data(record[24..<40]), ediv: record.uint16(at: 8), random: Data(record[16..<24]), security: security) : nil
            let irk = record[57] & 1 != 0 ? Data(record[41..<57]) : nil
            let csrk = record[74] & 1 != 0 ? Data(record[58..<74]) : nil
            if type == 1 {
                bond.localKey = ltk
                bond.localIRK = irk
                bond.localCSRK = csrk
                if let irk { identityKey = identityKey ?? irk }
            } else {
                bond.peerKey = ltk
                bond.peerIRK = irk
                bond.peerCSRK = csrk
            }
            if security.secureConnections, let ltk {
                bond.localKey = bond.localKey ?? ltk
                bond.peerKey = bond.peerKey ?? ltk
            }
            bonds[peer] = bond
        }
        return Document(identityKey: identityKey ?? SMPAlgorithms.random(count: 16), bonds: Array(bonds.values), subscriptions: subscriptions)
    }
}
