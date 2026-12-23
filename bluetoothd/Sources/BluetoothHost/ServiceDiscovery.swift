import Foundation
import Bluetooth

/// This host's service records, and the answers to requests for them.
struct ServiceDatabase: Sendable {
    /// Why a request has no answer, by the protocol's own numbers.
    private enum Failure: UInt16, Error { case handle = 2, syntax = 3, size = 4, continuation = 5 }
    private static let mostRecords = 64

    private(set) var records: [UInt32: ServiceRecord] = [:]
    private var nextHandle: UInt32 = 0x1_0000
    /// Counts the changes, so that an answer in parts isn't made of two different ones.
    private var generation: UInt32 = 0

    /// Add a record and give its handle, which replaces any that it has.
    mutating func add(_ record: ServiceRecord) throws -> UInt32 {
        guard record.attributes[1]?.services.isEmpty == false else { throw BluetoothHostError.invalidParameter }
        guard records.count < Self.mostRecords, record.data.count <= ServiceRecord.longest else { throw BluetoothHostError.insufficientResources }
        let handle = nextHandle
        var record = record
        record.attributes[0] = .unsigned(Data(bigEndian: handle))
        records[handle] = record
        nextHandle += 1
        generation &+= 1
        return handle
    }
    mutating func remove(_ handle: UInt32) -> Bool {
        generation &+= 1
        return records.removeValue(forKey: handle) != nil
    }

    /// Answer a request, in a packet of up to `mtu` bytes. What isn't a request has no answer.
    func answer(_ request: Data, mtu: Int) -> Data? {
        let request = Data(request)
        guard request.count >= 5 else { return nil }
        let transaction = Data(request[1..<3])
        func packet(_ code: UInt8, _ parameters: Data) -> Data { Data([code]) + transaction + Data(bigEndian: UInt16(parameters.count)) + parameters }
        do {
            guard Int(request[3]) << 8 | Int(request[4]) == request.count - 5 else { throw Failure.size }
            let parameters = Data(request.dropFirst(5))
            switch request[0] {
            case 2: return packet(3, try search(parameters, room: mtu - 5))
            case 4: return packet(5, try attributes(parameters, room: mtu - 5))
            case 6: return packet(7, try searchAttributes(parameters, room: mtu - 5))
            default: throw Failure.syntax
            }
        } catch { return packet(1, Data(bigEndian: ((error as? Failure) ?? .syntax).rawValue)) }
    }

    /// Reads the parameters of a request from its beginning.
    private struct Reader {
        var rest: Data
        mutating func number(_ count: Int) throws -> Int {
            guard rest.count >= count else { throw Failure.syntax }
            defer { rest = Data(rest.dropFirst(count)) }
            return rest.prefix(count).reduce(0) { $0 << 8 | Int($1) }
        }
        mutating func list() throws -> [SDPElement] {
            guard case (.sequence(let members), let next)? = SDPElement.read(rest), !members.isEmpty else { throw Failure.syntax }
            rest = Data(next)
            return members
        }
        mutating func services() throws -> Set<UUID> {
            let members = try list()
            guard members.count <= 12 else { throw Failure.syntax }
            return Set(try members.map { member in
                guard let service = member.service else { throw Failure.syntax }
                return service
            })
        }
        mutating func ranges() throws -> [ClosedRange<UInt16>] {
            try list().map { member in
                guard case .unsigned(let value) = member else { throw Failure.syntax }
                let bytes = [UInt8](value).map { UInt16($0) }
                if bytes.count == 2 { let one = bytes[0] << 8 | bytes[1]; return one...one }
                guard bytes.count == 4 else { throw Failure.syntax }
                let first = bytes[0] << 8 | bytes[1], last = bytes[2] << 8 | bytes[3]
                guard first <= last else { throw Failure.syntax }
                return first...last
            }
        }
        /// Where an answer goes on, by what the part before it ended with.
        mutating func continuation(_ generation: UInt32) throws -> Int {
            let length = try number(1)
            guard length == rest.count else { throw Failure.syntax }
            if length == 0 { return 0 }
            guard length == 8, try number(4) == Int(generation) else { throw Failure.continuation }
            return try number(4)
        }
    }

    private func matching(_ services: Set<UUID>) -> [(key: UInt32, value: ServiceRecord)] {
        records.filter { services.isSubset(of: $0.value.services) }.sorted { $0.key < $1.key }
    }
    /// What a part of an answer ends with.
    private func mark(_ next: Int?) -> Data {
        next.map { Data([8]) + Data(bigEndian: generation) + Data(bigEndian: UInt32($0)) } ?? Data([0])
    }

    private func search(_ parameters: Data, room: Int) throws -> Data {
        var reader = Reader(rest: parameters)
        let services = try reader.services(), most = try reader.number(2), start = try reader.continuation(generation)
        guard most > 0 else { throw Failure.syntax }
        let handles = matching(services).prefix(most).map(\.key)
        guard start == 0 || start < handles.count else { throw Failure.continuation }
        let part = handles[start...].prefix(max(1, (room - 13) / 4)), end = start + part.count
        return Data(bigEndian: UInt16(handles.count)) + Data(bigEndian: UInt16(part.count)) + part.reduce(into: Data()) { $0 += Data(bigEndian: $1) }
            + mark(end < handles.count ? end : nil)
    }
    private func attributes(_ parameters: Data, room: Int) throws -> Data {
        var reader = Reader(rest: parameters)
        let handle = UInt32(try reader.number(4)), most = try reader.number(2), ranges = try reader.ranges(), start = try reader.continuation(generation)
        guard let record = records[handle] else { throw Failure.handle }
        return try part(of: record.element(in: ranges).data, from: start, most: most, room: room)
    }
    private func searchAttributes(_ parameters: Data, room: Int) throws -> Data {
        var reader = Reader(rest: parameters)
        let services = try reader.services(), most = try reader.number(2), ranges = try reader.ranges(), start = try reader.continuation(generation)
        let lists = matching(services).map { $0.value.element(in: ranges) }.filter { $0 != .sequence([]) }
        return try part(of: SDPElement.sequence(lists).data, from: start, most: most, room: room)
    }
    private func part(of all: Data, from start: Int, most: Int, room: Int) throws -> Data {
        guard most >= 7 else { throw Failure.syntax }
        guard start < all.count else { throw Failure.continuation }
        let part = all.dropFirst(start).prefix(max(1, min(most, room - 11))), end = start + part.count
        return Data(bigEndian: UInt16(part.count)) + part + mark(end < all.count ? end : nil)
    }
}

/// Offers this host's services to BR/EDR devices, and asks for theirs.
public actor ServiceDiscovery {
    static let psm: UInt16 = 0x0001
    /// The most bytes that a device's records are read of.
    private static let longestAnswer = 1 << 20

    private let l2cap: ClassicL2CAP
    private let patience: Duration
    private var database = ServiceDatabase()

    public init(l2cap: ClassicL2CAP, patience: Duration = .seconds(30)) { (self.l2cap, self.patience) = (l2cap, patience) }

    /// Answer devices. Anybody may ask, without pairing: that is how a device finds what to pair for.
    public func open() async throws {
        try await l2cap.listen(psm: Self.psm, mtu: 672) { [weak self] channel in await self?.serve(channel) }
    }
    public func close() async { await l2cap.stopListening(psm: Self.psm) }

    public func publish(_ record: ServiceRecord) throws -> UInt32 { try database.add(record) }
    public func unpublish(_ handle: UInt32) throws {
        guard database.remove(handle) else { throw BluetoothHostError.invalidHandle }
    }

    private func serve(_ channel: ClassicChannel) async {
        while let request = try? await channel.receive() {
            guard let answer = database.answer(request, mtu: Int(await channel.remoteMTU)) else { break }
            do { try await channel.send(answer) } catch { break }
        }
        await channel.close()
    }

    /// Ask a device for its records of a service, or for all that are public.
    public func records(of service: UUID?, on address: BluetoothAddress) async throws -> [ServiceRecord] {
        let channel = try await l2cap.connect(address, psm: Self.psm, mtu: 672)
        do {
            let records = try await Self.records(of: service, patience: patience, channel)
            await channel.close()
            return records
        } catch {
            await channel.close()
            throw error
        }
    }

    private static func records(of service: UUID?, patience: Duration, _ channel: ClassicChannel) async throws -> [ServiceRecord] {
        // The public records are the ones in the root of the browse groups.
        let wanted = SDPElement.sequence([service.map { .service($0) } ?? .service(0x1002)])
        let query = wanted.data + Data(bigEndian: UInt16.max) + SDPElement.sequence([.unsigned(Data([0, 0, 0xff, 0xff]))]).data
        var found = Data(), continuation = Data()
        for transaction in UInt16(1)...UInt16.max {
            let parameters = query + Data([UInt8(continuation.count)]) + continuation
            try await channel.send(Data([6]) + Data(bigEndian: transaction) + Data(bigEndian: UInt16(parameters.count)) + parameters)
            let answer = try await receive(channel, patience)
            guard answer.count >= 8, answer[0] == 7, answer[1..<3] == Data(bigEndian: transaction), Int(answer[3]) << 8 | Int(answer[4]) == answer.count - 5 else { throw BluetoothHostError.invalidPacket }
            let end = 7 + (Int(answer[5]) << 8 | Int(answer[6]))
            guard end < answer.count, answer[end] <= 16, end + 1 + Int(answer[end]) == answer.count else { throw BluetoothHostError.invalidPacket }
            found += answer[7..<end]
            continuation = Data(answer[(end + 1)...])
            // Each part has something, so an answer that never ends gets too long.
            guard found.count <= longestAnswer, continuation.isEmpty || end > 7 else { throw BluetoothHostError.invalidPacket }
            guard continuation.isEmpty else { continue }
            guard case .sequence(let lists)? = SDPElement(found) else { throw BluetoothHostError.invalidPacket }
            return try lists.map { list in
                guard case .sequence(let members) = list, let record = ServiceRecord(members) else { throw BluetoothHostError.invalidPacket }
                return record
            }
        }
        throw BluetoothHostError.invalidPacket
    }

    private static func receive(_ channel: ClassicChannel, _ patience: Duration) async throws -> Data {
        try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask { try await channel.receive() }
            group.addTask { try await Task.sleep(for: patience); throw BluetoothHostError.timedOut }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }
}
