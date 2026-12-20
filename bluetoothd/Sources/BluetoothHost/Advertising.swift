import Foundation

/// Parameters for a controller-managed LE advertising set.
public struct LEAdvertisingParameters: Codable, Equatable, Sendable {
    public var connectable: Bool
    public var scannable: Bool
    public var legacy: Bool
    public var intervalMin: UInt32
    public var intervalMax: UInt32
    public var primaryPHY: UInt8
    public var secondaryPHY: UInt8
    public var sid: UInt8
    public var includeTransmitPower: Bool

    public init(connectable: Bool = false, scannable: Bool = false, legacy: Bool = false,
                intervalMin: UInt32 = 160, intervalMax: UInt32 = 160, primaryPHY: UInt8 = 1,
                secondaryPHY: UInt8 = 1, sid: UInt8 = 0, includeTransmitPower: Bool = false) {
        self.connectable = connectable; self.scannable = scannable; self.legacy = legacy
        self.intervalMin = intervalMin; self.intervalMax = intervalMax
        self.primaryPHY = primaryPHY; self.secondaryPHY = secondaryPHY; self.sid = sid
        self.includeTransmitPower = includeTransmitPower
    }

    func command(handle: UInt8, addressType: UInt8 = 0) throws -> Data {
        guard (32...0x00ff_ffff).contains(intervalMin), (intervalMin...0x00ff_ffff).contains(intervalMax),
              [1, 3].contains(primaryPHY), (1...3).contains(secondaryPHY), sid <= 15,
              legacy || !(connectable && scannable), !legacy || (primaryPHY == 1 && secondaryPHY == 1 && !includeTransmitPower) else {
            throw BluetoothHostError.invalidParameter
        }
        var properties: UInt16 = 0
        if connectable { properties |= 1 }
        if scannable { properties |= 2 }
        if legacy { properties |= 0x10 }
        if includeTransmitPower { properties |= 0x40 }
        var data = Data([handle]) + Data(littleEndian: properties)
        data += Data(Data(littleEndian: intervalMin).prefix(3))
        data += Data(Data(littleEndian: intervalMax).prefix(3))
        data += Data([7, addressType, 0]) + Data(repeating: 0, count: 6)
        data += Data([0, 0x7f, primaryPHY, 0, secondaryPHY, sid, 0])
        return data
    }
}

/// Parameters for an advertising set's periodic advertising train.
public struct LEPeriodicAdvertisingParameters: Codable, Equatable, Sendable {
    public var intervalMin: UInt16
    public var intervalMax: UInt16
    public var includeTransmitPower: Bool
    public init(intervalMin: UInt16 = 80, intervalMax: UInt16 = 80, includeTransmitPower: Bool = false) {
        self.intervalMin = intervalMin; self.intervalMax = intervalMax; self.includeTransmitPower = includeTransmitPower
    }

    func command(handle: UInt8) throws -> Data {
        guard intervalMin >= 6, intervalMax >= intervalMin else { throw BluetoothHostError.invalidParameter }
        return Data([handle]) + Data(littleEndian: intervalMin) + Data(littleEndian: intervalMax) + Data(littleEndian: UInt16(includeTransmitPower ? 0x40 : 0))
    }
}
