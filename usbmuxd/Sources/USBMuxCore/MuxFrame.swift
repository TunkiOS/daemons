import Foundation

/// Revision of the device-side framing.
public enum MuxVersion: UInt32, Sendable {
    /// Eight-byte frame header, window sizes in bytes.
    case v1 = 1
    /// Sixteen-byte header with magic and sequence numbers, scaled windows.
    case v2 = 2

    /// Size of the frame header.
    public var headerLength: Int { self == .v1 ? 8 : 16 }
    /// Right shift applied to byte counts to fit the 16-bit window field.
    public var windowShift: Int { self == .v1 ? 0 : 8 }
}

/// Protocol numbers in a device frame header.
public enum MuxProtocol {
    /// Version handshake.
    public static let version: UInt32 = 0
    /// Device text messages.
    public static let control: UInt32 = 1
    /// One-time session setup.
    public static let setup: UInt32 = 2
    /// Stream segments.
    public static let tcp: UInt32 = 6
}

/// A frame exchanged over the mux interface's bulk pipes.
public struct MuxFrame: Equatable {
    /// Magic value in version 2 headers.
    public static let magic: UInt32 = 0xfeed_face

    /// Which payload follows.
    public var protocolID: UInt32
    /// Sender's packet counter (version 2 only).
    public var sequence: UInt16
    /// Last counter received from the peer (version 2 only).
    public var acknowledgement: UInt16
    /// Bytes after the header.
    public var payload: Data

    /// Creates a frame.
    public init(protocolID: UInt32, sequence: UInt16 = 0, acknowledgement: UInt16 = 0, payload: Data = Data()) {
        self.protocolID = protocolID
        self.sequence = sequence
        self.acknowledgement = acknowledgement
        self.payload = payload
    }

    /// Serializes the frame; the version handshake always uses the short header.
    public func encoded(version: MuxVersion) -> Data {
        let short = protocolID == MuxProtocol.version || version == .v1
        let header = short ? 8 : 16
        var writer = ByteWriter(capacity: header + payload.count)
        writer.bigEndian(protocolID)
        writer.bigEndian(UInt32(header + payload.count))
        if !short {
            writer.bigEndian(Self.magic)
            writer.bigEndian(sequence)
            writer.bigEndian(acknowledgement)
        }
        writer.bytes(payload)
        return writer.data
    }
}

/// Failures splitting the device byte stream into frames.
public enum MuxFrameError: Error, Equatable {
    /// The length field is smaller than the header or beyond the limit.
    case invalidLength(UInt32)
    /// A version 2 header lacks the magic value.
    case badMagic(UInt32)
}

/// Reassembles device frames from arbitrary bulk-read chunks.
public struct MuxFrameParser {
    /// Largest frame accepted.
    public static let maximumLength = 1 << 20

    /// Header layout applied to frames other than the handshake.
    public var version: MuxVersion = .v1
    private var buffer = Data()

    /// Creates a parser that expects the short header until told otherwise.
    public init() {}

    /// Adds received bytes.
    public mutating func append(_ data: Data) { buffer.append(data) }

    /// Returns the next frame, or `nil` when more bytes are needed.
    public mutating func next() throws -> MuxFrame? {
        guard buffer.count >= 8 else { return nil }
        var reader = ByteReader(buffer.prefix(8))
        let protocolID = reader.bigEndianUInt32()
        let length = reader.bigEndianUInt32()
        let header = (protocolID == MuxProtocol.version || version == .v1) ? 8 : 16
        guard length >= UInt32(header), length <= UInt32(Self.maximumLength) else { throw MuxFrameError.invalidLength(length) }
        guard buffer.count >= Int(length) else { return nil }
        var frame = MuxFrame(protocolID: protocolID)
        if header == 16 {
            var extra = ByteReader(buffer.dropFirst(8).prefix(8))
            let magic = extra.bigEndianUInt32()
            guard magic == MuxFrame.magic else { throw MuxFrameError.badMagic(magic) }
            frame.sequence = extra.bigEndianUInt16()
            frame.acknowledgement = extra.bigEndianUInt16()
        }
        frame.payload = Data(buffer.dropFirst(header).prefix(Int(length) - header))
        buffer = Data(buffer.dropFirst(Int(length)))
        return frame
    }
}

/// A segment of the TCP-like stream protocol carried inside frames.
public struct MuxSegment: Equatable {
    /// Size of the segment header.
    public static let headerLength = 20

    /// Control bits of a segment.
    public struct Flags: OptionSet, Equatable {
        /// Raw wire value.
        public let rawValue: UInt8
        /// Creates flags from a raw wire value.
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        /// Connection request.
        public static let syn = Flags(rawValue: 0x02)
        /// Reset or refusal.
        public static let rst = Flags(rawValue: 0x04)
        /// The acknowledgement field is valid.
        public static let ack = Flags(rawValue: 0x10)
    }

    /// Sender's port.
    public var sourcePort: UInt16
    /// Receiver's port.
    public var destinationPort: UInt16
    /// Sequence number of the first payload byte.
    public var sequence: UInt32
    /// Next sequence number the sender expects.
    public var acknowledgement: UInt32
    /// Control bits.
    public var flags: Flags
    /// Sender's receive window in wire units.
    public var window: UInt16
    /// Stream bytes.
    public var payload: Data

    /// Creates a segment.
    public init(sourcePort: UInt16, destinationPort: UInt16, sequence: UInt32, acknowledgement: UInt32,
                flags: Flags, window: UInt16, payload: Data = Data()) {
        self.sourcePort = sourcePort
        self.destinationPort = destinationPort
        self.sequence = sequence
        self.acknowledgement = acknowledgement
        self.flags = flags
        self.window = window
        self.payload = payload
    }

    /// Serializes the header (data offset five words, zero checksum and
    /// urgent pointer) followed by the payload.
    public func encoded() -> Data {
        var writer = ByteWriter(capacity: Self.headerLength + payload.count)
        writer.bigEndian(sourcePort)
        writer.bigEndian(destinationPort)
        writer.bigEndian(sequence)
        writer.bigEndian(acknowledgement)
        writer.byte(0x50)
        writer.byte(flags.rawValue)
        writer.bigEndian(window)
        writer.bigEndian(UInt16(0))
        writer.bigEndian(UInt16(0))
        writer.bytes(payload)
        return writer.data
    }

    /// Parses a segment, returning `nil` when the data is shorter than its header.
    public init?(decoding data: Data) {
        guard data.count >= Self.headerLength else { return nil }
        var reader = ByteReader(data)
        sourcePort = reader.bigEndianUInt16()
        destinationPort = reader.bigEndianUInt16()
        sequence = reader.bigEndianUInt32()
        acknowledgement = reader.bigEndianUInt32()
        let offset = Int(reader.byte() >> 4) * 4
        flags = Flags(rawValue: reader.byte())
        window = reader.bigEndianUInt16()
        guard offset >= Self.headerLength, offset <= data.count else { return nil }
        payload = Data(data.dropFirst(offset))
    }
}
