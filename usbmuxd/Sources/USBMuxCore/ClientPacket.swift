import Foundation

/// One message on the client socket: a 16-byte little-endian header
/// (total length, protocol version, message type, tag) followed by a payload.
public struct ClientPacket: Equatable, Sendable {
    /// Size of the fixed header that precedes every payload.
    public static let headerLength = 16
    /// Largest packet this implementation accepts, header included.
    public static let maximumLength = 1 << 20

    /// Header protocol version of the binary dialect.
    public static let binaryVersion: UInt32 = 0
    /// Header protocol version of the property-list dialect.
    public static let plistVersion: UInt32 = 1

    /// Message type numbers used in the header.
    public enum Kind {
        /// Result code reply.
        public static let result: UInt32 = 1
        /// Binary request to open a tunnel.
        public static let connect: UInt32 = 2
        /// Binary request to receive device events.
        public static let listen: UInt32 = 3
        /// Binary device attach event.
        public static let deviceAdd: UInt32 = 4
        /// Binary device detach event.
        public static let deviceRemove: UInt32 = 5
        /// Binary pairing event.
        public static let devicePaired: UInt32 = 6
        /// Property-list message in either direction.
        public static let plist: UInt32 = 8
    }

    /// Protocol version from the header.
    public var version: UInt32
    /// Message type from the header.
    public var kind: UInt32
    /// Correlation tag; replies copy the request's tag, events use zero.
    public var tag: UInt32
    /// Bytes after the header.
    public var payload: Data

    /// Creates a packet from its parts.
    public init(version: UInt32, kind: UInt32, tag: UInt32, payload: Data = Data()) {
        self.version = version
        self.kind = kind
        self.tag = tag
        self.payload = payload
    }

    /// The packet serialized for the wire.
    public func encoded() -> Data {
        var writer = ByteWriter(capacity: Self.headerLength + payload.count)
        writer.littleEndian(UInt32(Self.headerLength + payload.count))
        writer.littleEndian(version)
        writer.littleEndian(kind)
        writer.littleEndian(tag)
        writer.bytes(payload)
        return writer.data
    }
}

/// Failures while splitting a client byte stream into packets.
public enum ClientPacketError: Error, Equatable {
    /// The length field is smaller than a header or larger than the limit.
    case invalidLength(UInt32)
}

/// Incrementally reassembles packets from arbitrary chunks of a client stream.
public struct ClientPacketParser {
    private var buffer = Data()

    /// Creates an empty parser.
    public init() {}

    /// Number of buffered bytes that do not yet form a whole packet.
    public var bufferedCount: Int { buffer.count }

    /// Adds received bytes.
    public mutating func append(_ data: Data) { buffer.append(data) }

    /// Removes and returns every buffered byte, used when a connection leaves packet mode.
    public mutating func takeRemaining() -> Data {
        defer { buffer = Data() }
        return buffer
    }

    /// Returns the next whole packet, or `nil` when more bytes are needed.
    public mutating func next() throws -> ClientPacket? {
        guard buffer.count >= 4 else { return nil }
        var reader = ByteReader(buffer.prefix(4))
        let length = reader.littleEndianUInt32()
        guard length >= UInt32(ClientPacket.headerLength), length <= UInt32(ClientPacket.maximumLength) else {
            throw ClientPacketError.invalidLength(length)
        }
        guard buffer.count >= Int(length) else { return nil }
        var header = ByteReader(buffer.prefix(ClientPacket.headerLength))
        _ = header.littleEndianUInt32()
        let version = header.littleEndianUInt32()
        let kind = header.littleEndianUInt32()
        let tag = header.littleEndianUInt32()
        let payload = Data(buffer[buffer.startIndex + ClientPacket.headerLength ..< buffer.startIndex + Int(length)])
        buffer = Data(buffer.dropFirst(Int(length)))
        return ClientPacket(version: version, kind: kind, tag: tag, payload: payload)
    }
}
