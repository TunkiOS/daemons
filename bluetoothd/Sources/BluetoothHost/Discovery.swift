import Foundation
import Bluetooth

/// An application-level LE advertising filter. Filtering remains independent
/// for each scan registration, including when hardware filters are unavailable.
public struct LEScanFilter: Sendable {
    public var services: Set<BluetoothUUID>
    public var peer: BluetoothPeer?
    public var namePrefix: String?
    public var manufacturer: UInt16?
    public var manufacturerData: Data?
    public var manufacturerMask: Data?
    public var serviceDataUUID: BluetoothUUID?
    public var serviceData: Data?
    public var serviceDataMask: Data?

    public init(services: [BluetoothUUID] = [], peer: BluetoothPeer? = nil, namePrefix: String? = nil,
                manufacturer: UInt16? = nil, manufacturerData: Data? = nil, manufacturerMask: Data? = nil,
                serviceDataUUID: BluetoothUUID? = nil, serviceData: Data? = nil, serviceDataMask: Data? = nil) throws {
        guard services.count <= 128, (namePrefix?.utf8.count ?? 0) <= 248,
              (manufacturerData?.count ?? 0) <= 254, (serviceData?.count ?? 0) <= 254,
              manufacturerData == nil || manufacturer != nil, serviceData == nil || serviceDataUUID != nil,
              manufacturerMask == nil || manufacturerMask?.count == manufacturerData?.count,
              serviceDataMask == nil || serviceDataMask?.count == serviceData?.count else { throw BluetoothHostError.invalidParameter }
        self.services = Set(services.map(\.bit128)); self.peer = peer; self.namePrefix = namePrefix
        self.manufacturer = manufacturer; self.manufacturerData = manufacturerData; self.manufacturerMask = manufacturerMask
        self.serviceDataUUID = serviceDataUUID; self.serviceData = serviceData; self.serviceDataMask = serviceDataMask
    }

    public func matches(_ report: Advertisement, identity: BluetoothPeer? = nil) -> Bool {
        if let peer, report.peer != peer && identity != peer { return false }
        if let namePrefix, report.localName?.hasPrefix(namePrefix) != true { return false }
        if !services.isEmpty, services.isDisjoint(with: report.serviceUUIDs.map(\.bit128)) { return false }
        if manufacturer == nil, serviceDataUUID == nil { return true }
        guard let elements = try? AdvertisementElement.decode(report.data) else { return false }
        if let manufacturer, !elements.contains(where: {
            $0.type == 0xff && $0.value.count >= 2 && $0.value.uint16(at: 0) == manufacturer && Self.matches(Data($0.value.dropFirst(2)), prefix: manufacturerData, mask: manufacturerMask)
        }) { return false }
        if let serviceDataUUID, !elements.contains(where: { element in
            let length: Int
            switch element.type { case 0x16: length = 2; case 0x20: length = 4; case 0x21: length = 16; default: return false }
            guard element.value.count >= length, let uuid = BluetoothUUID(data: Data(element.value.prefix(length)))?.littleEndian, uuid.bit128 == serviceDataUUID.bit128 else { return false }
            return Self.matches(Data(element.value.dropFirst(length)), prefix: serviceData, mask: serviceDataMask)
        }) { return false }
        return true
    }

    private static func matches(_ data: Data, prefix: Data?, mask: Data?) -> Bool {
        guard let prefix else { return true }
        guard data.count >= prefix.count else { return false }
        let mask = mask ?? Data(repeating: 0xff, count: prefix.count)
        return zip(zip(data.prefix(prefix.count), prefix), mask).allSatisfy { ($0.0.0 & $0.1) == ($0.0.1 & $0.1) }
    }
}

/// Recombines an active scan response with its matching advertisement and
/// retains a bounded inventory for UUID and manufacturer-data filters.
struct AdvertisementCache: Sendable {
    struct Key: Hashable, Sendable {
        let peer: BluetoothPeer
        let sid: UInt8?
        let extended: Bool
        init(_ report: Advertisement) { peer = report.peer; sid = report.sid; extended = report.extended }
    }
    private var advertising: [Key: Advertisement] = [:]
    private var responses: [Key: Data] = [:]
    private var order: [Key] = []

    mutating func process(_ report: Advertisement) -> Advertisement {
        let key = Key(report)
        if report.scanResponse {
            guard let original = advertising[key] else { return report }
            responses[key] = report.data
            return Advertisement(peer: report.peer, eventType: report.eventType, rssi: report.rssi ?? original.rssi,
                                 data: original.data + report.data, sid: report.sid, extended: report.extended)
        }
        if advertising[key] == nil {
            if order.count >= 512 {
                let oldest = order.removeFirst()
                advertising.removeValue(forKey: oldest); responses.removeValue(forKey: oldest)
            }
            order.append(key)
        }
        advertising[key] = report
        guard let response = responses[key] else { return report }
        return Advertisement(peer: report.peer, eventType: report.eventType, rssi: report.rssi,
                             data: report.data + response, sid: report.sid, extended: report.extended)
    }

    mutating func clear() { advertising.removeAll(); responses.removeAll(); order.removeAll() }
}
