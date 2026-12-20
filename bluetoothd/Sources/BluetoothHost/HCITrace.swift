import Foundation
import Darwin

/// Counters retained for the lifetime of an HCI controller owner.
public struct HCIDiagnostics: Codable, Sendable, Equatable {
    public internal(set) var commandsSent: UInt64 = 0
    public internal(set) var aclSent: UInt64 = 0
    public internal(set) var eventsReceived: UInt64 = 0
    public internal(set) var aclReceived: UInt64 = 0
    public internal(set) var resets: UInt64 = 0
    public internal(set) var overflows: UInt64 = 0
    public internal(set) var tracePath: String?
}

/// Bounded, private H4 packet trace in the BTSnoop capture format.
final class HCITrace {
    private let file: FileHandle
    private var length = 16
    let path: URL
    private static let limit = 32 * 1024 * 1024

    init(path: URL) throws {
        self.path = path
        let directory = path.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var metadata = stat()
        guard lstat(directory.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR,
              metadata.st_uid == geteuid(), metadata.st_mode & 0o077 == 0 else { throw BluetoothHostError.unauthorized }
        let descriptor = Darwin.open(path.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        self.file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try file.write(contentsOf: Data("btsnoop\0".utf8) + Self.network(UInt32(1)) + Self.network(UInt32(1002)))
    }

    /// Append one framed packet. False indicates that the size limit was reached.
    func append(_ packet: HCIPacket, incoming: Bool) throws -> Bool {
        let data = packet.h4
        let flags: UInt32
        switch packet {
        case .command: flags = 2
        case .event: flags = 3
        case .acl: flags = incoming ? 1 : 0
        case .gone, .overflow: return true
        }
        guard length + 24 + data.count <= Self.limit else { return false }
        let size = UInt32(data.count)
        let timestamp = UInt64(max(0, Date().timeIntervalSince1970 * 1_000_000)) + 0x00dcddb30f2f8000
        let header = Self.network(size) + Self.network(size) + Self.network(flags) + Self.network(UInt32(0)) + Self.network(timestamp)
        try file.write(contentsOf: header + data)
        length += 24 + data.count
        return true
    }

    private static func network<T: FixedWidthInteger>(_ value: T) -> Data {
        var bigEndian = value.bigEndian
        return Swift.withUnsafeBytes(of: &bigEndian) { Data($0) }
    }
}
