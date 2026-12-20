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

/// Match bytes at an offset within a single advertising data element.
public struct LEAdvertisementPattern: Sendable {
    public let type: UInt8
    public let offset: UInt8
    public let content: Data

    public init(type: UInt8, offset: UInt8, content: Data) throws {
        guard !content.isEmpty, Int(offset) + content.count <= 254 else { throw BluetoothHostError.invalidParameter }
        self.type = type
        self.offset = offset
        self.content = content
    }

    func matches(_ element: AdvertisementElement) -> Bool {
        let start = Int(offset)
        return element.type == type && element.value.count >= start + content.count &&
            element.value.dropFirst(start).prefix(content.count).elementsEqual(content)
    }
}

/// A software monitor with independent RSSI thresholds and disappearance timeouts.
struct AdvertisementMonitor: Sendable {
    struct Observation: Sendable {
        var report: Advertisement
        var deadline: ContinuousClock.Instant
        var sampledAt: ContinuousClock.Instant
    }

    let filter: LEScanFilter
    let patterns: [LEAdvertisementPattern]
    let highThreshold: Int8
    let lowThreshold: Int8
    let timeout: Duration
    let samplingPeriod: Duration
    var observations: [AdvertisementCache.Key: Observation] = [:]

    init(filter: LEScanFilter, patterns: [LEAdvertisementPattern], highThreshold: Int8,
         lowThreshold: Int8, timeout: UInt8, samplingPeriod: UInt8) throws {
        guard highThreshold >= lowThreshold, highThreshold <= 20, lowThreshold >= -127,
              timeout > 0, patterns.count <= 32 else { throw BluetoothHostError.invalidParameter }
        self.filter = filter
        self.patterns = patterns
        self.highThreshold = highThreshold
        self.lowThreshold = lowThreshold
        self.timeout = .seconds(timeout)
        self.samplingPeriod = .milliseconds(samplingPeriod)
    }

    mutating func observe(_ report: Advertisement, identity: BluetoothPeer, now: ContinuousClock.Instant) -> Bool {
        guard let rssi = report.rssi, filter.matches(report, identity: identity) else { return false }
        if !patterns.isEmpty {
            guard let elements = try? AdvertisementElement.decode(report.data),
                  patterns.contains(where: { pattern in elements.contains(where: pattern.matches) }) else { return false }
        }
        let key = AdvertisementCache.Key(report)
        if var previous = observations[key] {
            guard previous.sampledAt.duration(to: now) >= samplingPeriod else { return false }
            previous.report = report
            previous.sampledAt = now
            if rssi > lowThreshold { previous.deadline = now.advanced(by: timeout) }
            observations[key] = previous
            return false
        }
        guard rssi >= highThreshold, observations.count < 128 else { return false }
        observations[key] = Observation(report: report, deadline: now.advanced(by: timeout), sampledAt: now)
        return true
    }

    mutating func expire(now: ContinuousClock.Instant) -> [Advertisement] {
        let expired = observations.filter { $0.value.deadline <= now }
        for key in expired.keys { observations.removeValue(forKey: key) }
        return expired.values.map(\.report)
    }

    mutating func resume(now: ContinuousClock.Instant) {
        for key in observations.keys {
            observations[key]?.deadline = now.advanced(by: timeout)
        }
    }
}
