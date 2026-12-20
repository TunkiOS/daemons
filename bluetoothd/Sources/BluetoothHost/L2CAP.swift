import Foundation

/// One complete L2CAP packet reconstructed from ACL fragments.
public struct L2CAPPacket: Equatable, Sendable {
    public let handle: UInt16
    public let channel: UInt16
    public let payload: Data
}

/// Reassembles ACL fragments independently for each connection.
public struct L2CAPReassembler: Sendable {
    private struct Partial: Sendable {
        let channel: UInt16
        let length: Int
        var payload: Data
    }
    private var partials: [UInt16: Partial] = [:]

    public init() {}

    /// Consume one fragment. A malformed or conflicting fragment invalidates
    /// the current SDU for the affected connection.
    public mutating func receive(_ packet: ACLPacket) throws -> L2CAPPacket? {
        do {
            if packet.boundary == 1 {
                guard var partial = partials.removeValue(forKey: packet.handle), !packet.payload.isEmpty,
                      partial.payload.count + packet.payload.count <= partial.length else {
                    throw BluetoothHostError.invalidPacket
                }
                partial.payload += packet.payload
                if partial.payload.count == partial.length {
                    return L2CAPPacket(handle: packet.handle, channel: partial.channel, payload: partial.payload)
                }
                partials[packet.handle] = partial
                return nil
            }
            guard partials.removeValue(forKey: packet.handle) == nil, packet.payload.count >= 4 else {
                throw BluetoothHostError.invalidPacket
            }
            let length = Int(packet.payload.uint16(at: 0))
            let channel = packet.payload.uint16(at: 2)
            let payload = Data(packet.payload.dropFirst(4))
            guard channel != 0, payload.count <= length else { throw BluetoothHostError.invalidPacket }
            if payload.count == length {
                return L2CAPPacket(handle: packet.handle, channel: channel, payload: payload)
            }
            guard packet.boundary != 3 else { throw BluetoothHostError.invalidPacket }
            partials[packet.handle] = Partial(channel: channel, length: length, payload: payload)
            return nil
        } catch {
            partials.removeValue(forKey: packet.handle)
            throw error
        }
    }

    /// Discard partial packets for a link that no longer exists.
    public mutating func disconnect(_ handle: UInt16) { partials.removeValue(forKey: handle) }
    public mutating func reset() { partials.removeAll() }
}

/// Fixed channel numbers used by the LE host protocols.
public enum L2CAPChannel {
    public static let attribute: UInt16 = 0x0004
    public static let signaling: UInt16 = 0x0005
    public static let securityManager: UInt16 = 0x0006
}

/// A command on the LE L2CAP signaling channel.
public struct L2CAPSignal: Equatable, Sendable {
    public let code: UInt8
    public let identifier: UInt8
    public let parameters: Data

    public init(code: UInt8, identifier: UInt8, parameters: Data = Data()) throws {
        guard identifier != 0, parameters.count <= Int(UInt16.max) else { throw BluetoothHostError.invalidParameter }
        self.code = code
        self.identifier = identifier
        self.parameters = parameters
    }

    public var data: Data {
        Data([code, identifier]) + Data(littleEndian: UInt16(parameters.count)) + parameters
    }

    public static func decode(_ data: Data) throws -> [Self] {
        var offset = 0
        var commands: [Self] = []
        while offset < data.count {
            guard data.count - offset >= 4 else { throw BluetoothHostError.invalidPacket }
            let length = Int(data.uint16(at: offset + 2))
            guard length <= data.count - offset - 4 else { throw BluetoothHostError.invalidPacket }
            let start = data.startIndex + offset
            commands.append(try Self(code: data[start], identifier: data[start + 1], parameters: Data(data[(start + 4)..<(start + 4 + length)])))
            offset += 4 + length
        }
        return commands
    }
}
