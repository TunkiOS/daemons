import Foundation
import Bluetooth

// The encoding of service records (Bluetooth Core Specification, volume 3,
// part B). It is read here, and not with BluetoothSDP, because the bytes are a
// device's: lists nest only so deep, and a value keeps its exact bytes.

/// A value of a service record.
indirect enum SDPElement: Equatable, Sendable {
    /// How deep lists may be in each other.
    private static let deepest = 16

    case null
    /// Big-endian, of 1, 2, 4, 8 or 16 bytes.
    case unsigned(Data)
    case signed(Data)
    /// Big-endian, of 2, 4 or 16 bytes.
    case uuid(Data)
    case text(Data)
    case boolean(Bool)
    case sequence([SDPElement])
    case alternative([SDPElement])
    case url(Data)

    /// Read bytes that are one element and nothing more.
    init?(_ data: Data) {
        guard let (element, rest) = Self.read(data), rest.isEmpty else { return nil }
        self = element
    }

    /// Read the element that some bytes begin with, and give the rest.
    static func read(_ data: Data, depth: Int = 0) -> (element: SDPElement, rest: Data)? {
        guard depth < deepest, let first = data.first else { return nil }
        let type = first >> 3, size = Int(first & 7)
        var rest = data.dropFirst()
        let length: Int
        if size < 5 { length = type == 0 ? 0 : 1 << size }
        else {
            let digits = 1 << (size - 5)
            guard rest.count >= digits else { return nil }
            length = rest.prefix(digits).reduce(0) { $0 << 8 | Int($1) }
            rest = rest.dropFirst(digits)
        }
        guard length <= rest.count else { return nil }
        let value = Data(rest.prefix(length))
        rest = rest.dropFirst(length)
        let element: SDPElement
        switch (type, size) {
        case (0, 0): element = .null
        case (1, 0...4): element = .unsigned(value)
        case (2, 0...4): element = .signed(value)
        case (3, 1), (3, 2), (3, 4): element = .uuid(value)
        case (4, 5...7): element = .text(value)
        case (5, 0): element = .boolean(value.first != 0)
        case (8, 5...7): element = .url(value)
        case (6, 5...7), (7, 5...7):
            var members: [SDPElement] = [], inner = value
            while !inner.isEmpty {
                guard let (member, next) = read(inner, depth: depth + 1) else { return nil }
                members.append(member)
                inner = next
            }
            element = type == 6 ? .sequence(members) : .alternative(members)
        default: return nil
        }
        return (element, rest)
    }

    var data: Data {
        func fixed(_ type: UInt8, _ value: Data) -> Data { Data([type << 3 | UInt8(value.count.trailingZeroBitCount)]) + value }
        func variable(_ type: UInt8, _ value: Data) -> Data {
            if value.count <= 0xff { return Data([type << 3 | 5, UInt8(value.count)]) + value }
            if value.count <= 0xffff { return Data([type << 3 | 6]) + Data(bigEndian: UInt16(value.count)) + value }
            return Data([type << 3 | 7]) + Data(bigEndian: UInt32(value.count)) + value
        }
        func joined(_ members: [SDPElement]) -> Data { members.reduce(into: Data()) { $0 += $1.data } }
        switch self {
        case .null: return Data([0])
        case .unsigned(let value): return fixed(1, value)
        case .signed(let value): return fixed(2, value)
        case .uuid(let value): return fixed(3, value)
        case .text(let value): return variable(4, value)
        case .boolean(let value): return Data([5 << 3, value ? 1 : 0])
        case .sequence(let members): return variable(6, joined(members))
        case .alternative(let members): return variable(7, joined(members))
        case .url(let value): return variable(8, value)
        }
    }

    /// The number that an unsigned value is.
    var number: UInt64? {
        guard case .unsigned(let value) = self, value.count <= 8 else { return nil }
        return value.reduce(0) { $0 << 8 | UInt64($1) }
    }
    /// The service that an identifier names, in its long form.
    var service: UUID? {
        guard case .uuid(let value) = self else { return nil }
        var bytes = [UInt8](withUnsafeBytes(of: Self.base.uuid) { Data($0) })
        if value.count == 16 { bytes = [UInt8](value) } else { bytes.replaceSubrange((4 - value.count)..<4, with: value) }
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
    /// The identifiers in a value, at any depth.
    var services: Set<UUID> {
        switch self {
        case .uuid: Set([service].compactMap { $0 })
        case .sequence(let members), .alternative(let members): members.reduce(into: []) { $0.formUnion($1.services) }
        default: []
        }
    }
    private static let base = UUID(uuidString: "00000000-0000-1000-8000-00805F9B34FB")!

    static func service(_ uuid: UUID) -> SDPElement {
        let bytes = withUnsafeBytes(of: uuid.uuid) { Data($0) }, base = withUnsafeBytes(of: base.uuid) { Data($0) }
        // The base identifier's own services are shorter.
        guard bytes.dropFirst(4) == base.dropFirst(4) else { return .uuid(bytes) }
        return .uuid(Data(bytes[0] == 0 && bytes[1] == 0 ? bytes[2..<4] : bytes[0..<4]))
    }
    static func service(_ number: UInt16) -> SDPElement { .uuid(Data(bigEndian: number)) }
}

extension Data {
    init<Value: FixedWidthInteger>(bigEndian value: Value) { self = Swift.withUnsafeBytes(of: value.bigEndian) { Data($0) } }
}

/// What a service tells of itself: values by the number of their attribute.
public struct ServiceRecord: Equatable, Sendable {
    /// The most bytes that a record may have.
    static let longest = 16 * 1024
    var attributes: [UInt16: SDPElement]

    init(attributes: [UInt16: SDPElement]) { self.attributes = attributes }

    /// Read a record from its SDP encoding.
    public init?(data: Data) {
        guard case .sequence(let members)? = SDPElement(data) else { return nil }
        self.init(members)
    }
    init?(_ members: [SDPElement]) {
        guard members.count.isMultiple(of: 2) else { return nil }
        attributes = [:]
        for index in stride(from: 0, to: members.count, by: 2) {
            guard case .unsigned(let number) = members[index], number.count == 2 else { return nil }
            attributes[UInt16(number[0]) << 8 | UInt16(number[1])] = members[index + 1]
        }
    }

    public var data: Data { element().data }

    /// The attributes in some ranges, by ascending number as the protocol wants them.
    func element(in ranges: [ClosedRange<UInt16>] = [0...UInt16.max]) -> SDPElement {
        .sequence(attributes.sorted { $0.key < $1.key }.filter { attribute in ranges.contains { $0.contains(attribute.key) } }
            .flatMap { [.unsigned(Data(bigEndian: $0.key)), $0.value] })
    }

    /// Every service that the record names, as searches look for them.
    var services: Set<UUID> { attributes.values.reduce(into: []) { $0.formUnion($1.services) } }

    /// The RFCOMM channel that the service is reached by.
    public var rfcommChannel: UInt8? { number(of: 0x0003, in: 1...30).map { UInt8($0) } }
    /// The L2CAP service multiplexer that the service is reached by.
    public var psm: UInt16? { number(of: 0x0100, in: 1...0xffff).map { UInt16($0) } }

    /// The number that a protocol has in the record's protocols (attribute 4).
    private func number(of name: UInt16, in range: ClosedRange<UInt64>) -> UInt64? {
        guard let protocols = attributes[4], let wanted = SDPElement.service(name).service else { return nil }
        // Either one stack of protocols, or a choice of them.
        let stacks: [SDPElement] = if case .alternative(let choices) = protocols { choices } else { [protocols] }
        for case .sequence(let layers) in stacks {
            for case .sequence(let layer) in layers where layer.count >= 2 && layer[0].service == wanted {
                if let number = layer[1].number, range.contains(number) { return number }
            }
        }
        return nil
    }
}
