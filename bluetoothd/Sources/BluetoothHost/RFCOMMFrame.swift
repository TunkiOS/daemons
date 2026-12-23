import Foundation

// The frames of RFCOMM (Bluetooth RFCOMM with TS 07.10, and the parts of
// 3GPP TS 07.10 that it takes).

/// One frame, as it is in an L2CAP packet of its own.
struct RFCOMMFrame: Equatable, Sendable {
    enum Kind: UInt8, Sendable {
        case connect = 0x2f, acknowledge = 0x63, disconnected = 0x0f, disconnect = 0x43, data = 0xef
    }
    var kind: Kind
    /// A number for the channel and which side serves it. 0 is the multiplexer itself.
    var channel: UInt8
    /// The bit that tells commands from answers, which depends on who sends them.
    var isCommand: Bool
    /// Asks for an answer, or is one. In a data frame it says that credits are there.
    var final: Bool
    var credits: UInt8 = 0
    var payload = Data()

    /// The most bytes that a frame has besides its payload.
    static let overhead = 6

    init(_ kind: Kind, channel: UInt8, isCommand: Bool, final: Bool = true, credits: UInt8 = 0, payload: Data = Data()) {
        (self.kind, self.channel, self.isCommand, self.final, self.credits, self.payload) = (kind, channel, isCommand, final, credits, payload)
    }

    /// Read a frame, or give nil for what isn't one or was damaged.
    init?(_ data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count >= 4, bytes[0] & 1 == 1, let kind = Kind(rawValue: bytes[1] & ~0x10) else { return nil }
        var length = Int(bytes[2] >> 1), next = 3
        if bytes[2] & 1 == 0 {
            length |= Int(bytes[3]) << 7
            next = 4
        }
        guard Self.checksum(kind == .data ? bytes[..<2] : bytes[..<next]) == bytes[bytes.count - 1] else { return nil }
        self.init(kind, channel: bytes[0] >> 2, isCommand: bytes[0] & 2 != 0, final: bytes[1] & 0x10 != 0)
        if kind == .data, final, channel != 0 {
            guard bytes.count > next + 1 else { return nil }
            credits = bytes[next]
            next += 1
        }
        guard bytes.count == next + length + 1, kind == .data || length == 0 else { return nil }
        payload = Data(bytes[next..<(next + length)])
    }

    var data: Data {
        var bytes = [channel << 2 | (isCommand ? 2 : 0) | 1, kind.rawValue | (final ? 0x10 : 0)]
        if payload.count < 0x80 { bytes.append(UInt8(payload.count) << 1 | 1) } else { bytes += [UInt8(truncatingIfNeeded: payload.count << 1), UInt8(truncatingIfNeeded: payload.count >> 7)] }
        let check = Self.checksum(kind == .data ? bytes[..<2] : bytes[...])
        if kind == .data, final, channel != 0 { bytes.append(credits) }
        return Data(bytes) + payload + Data([check])
    }

    /// The complement of a cyclic code of 8 bits, whose polynomial is x⁸ + x² + x + 1, least significant bit first.
    static func checksum(_ bytes: ArraySlice<UInt8>) -> UInt8 {
        var value: UInt8 = 0xff
        for byte in bytes {
            value ^= byte
            for _ in 0..<8 { value = value & 1 == 1 ? value >> 1 ^ 0xe0 : value >> 1 }
        }
        return ~value
    }
}

/// A message between multiplexers, which goes in data frames of channel 0.
struct RFCOMMMessage: Equatable, Sendable {
    /// The types, without the bits that say how long they are and what is an answer.
    static let parameters: UInt8 = 0x80, test: UInt8 = 0x20, flowOn: UInt8 = 0xa0, flowOff: UInt8 = 0x60, status: UInt8 = 0xe0
    static let port: UInt8 = 0x90, lineStatus: UInt8 = 0x50, unsupported: UInt8 = 0x10

    var type: UInt8
    var isCommand: Bool
    var value = Data()

    init(_ type: UInt8, isCommand: Bool, _ value: Data = Data()) { (self.type, self.isCommand, self.value) = (type, isCommand, value) }

    /// All the messages of a frame, or nil if one is broken.
    static func read(_ data: Data) -> [RFCOMMMessage]? {
        var rest = [UInt8](data)[...], messages: [RFCOMMMessage] = []
        while let type = rest.popFirst() {
            guard type & 1 == 1 else { return nil }
            var length = 0, shift = 0
            while true {
                guard shift < 21, let part = rest.popFirst() else { return nil }
                length |= Int(part >> 1) << shift
                shift += 7
                if part & 1 == 1 { break }
            }
            guard rest.count >= length else { return nil }
            messages.append(RFCOMMMessage(type & 0xfc, isCommand: type & 2 != 0, Data(rest.prefix(length))))
            rest = rest.dropFirst(length)
        }
        return messages
    }
    var data: Data {
        var length = Data(), left = value.count
        repeat {
            length.append(UInt8(left & 0x7f) << 1 | (left < 0x80 ? 1 : 0))
            left >>= 7
        } while left > 0
        return Data([type | (isCommand ? 2 : 0) | 1]) + length + value
    }
}
