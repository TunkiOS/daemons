import Foundation

/// Appends fixed-width integers to a `Data` value in a chosen byte order.
struct ByteWriter {
    private(set) var data = Data()

    init(capacity: Int = 0) { data.reserveCapacity(capacity) }

    mutating func littleEndian(_ value: UInt32) {
        for shift in stride(from: 0, to: 32, by: 8) { data.append(UInt8(truncatingIfNeeded: value >> UInt32(shift))) }
    }

    mutating func littleEndian(_ value: UInt16) {
        data.append(UInt8(truncatingIfNeeded: value))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
    }

    mutating func bigEndian(_ value: UInt32) {
        for shift in stride(from: 24, through: 0, by: -8) { data.append(UInt8(truncatingIfNeeded: value >> UInt32(shift))) }
    }

    mutating func bigEndian(_ value: UInt16) {
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value))
    }

    mutating func byte(_ value: UInt8) { data.append(value) }

    mutating func bytes(_ value: Data) { data.append(value) }

    /// Appends `text` as UTF-8, truncated or zero padded to exactly `length` bytes.
    mutating func fixedString(_ text: String, length: Int) {
        var raw = Array(text.utf8.prefix(length))
        raw.append(contentsOf: [UInt8](repeating: 0, count: length - raw.count))
        data.append(contentsOf: raw)
    }
}

/// Reads fixed-width integers from a byte slice. Callers check lengths first.
struct ByteReader {
    private let bytes: [UInt8]
    private(set) var offset = 0

    init(_ data: Data) { bytes = [UInt8](data) }

    var remaining: Int { bytes.count - offset }

    mutating func littleEndianUInt32() -> UInt32 {
        defer { offset += 4 }
        return (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[offset + $1]) << UInt32(8 * $1) }
    }

    mutating func littleEndianUInt16() -> UInt16 {
        defer { offset += 2 }
        return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    mutating func bigEndianUInt32() -> UInt32 {
        defer { offset += 4 }
        return (0..<4).reduce(UInt32(0)) { $0 << 8 | UInt32(bytes[offset + $1]) }
    }

    mutating func bigEndianUInt16() -> UInt16 {
        defer { offset += 2 }
        return UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }

    mutating func byte() -> UInt8 {
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func data(count: Int) -> Data {
        defer { offset += count }
        return Data(bytes[offset..<offset + count])
    }
}
