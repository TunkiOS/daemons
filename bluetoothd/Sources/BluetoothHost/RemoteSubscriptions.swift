import Foundation
import Bluetooth

/// Maintains logical client subscriptions independently of the physical remote
/// CCCD. A descriptor write is serialized and only the aggregate configuration
/// is written when the first or last individual subscription changes.
actor RemoteSubscriptions {
    private struct Entry {
        let characteristic: UInt16
        let serviceChanged: Bool
        var owners: [UUID: UInt16] = [:]
        var physical: UInt16 = 0
        var configuration: UInt16 { owners.values.reduce(0, |) }
    }
    private let write: @Sendable (UInt16, UInt16) async throws -> Void
    private var entries: [UInt16: Entry] = [:]
    private var active: Set<UInt16> = []
    private var waiters: [UInt16: [CheckedContinuation<Void, Never>]] = [:]
    private var closed = false
    private var generation = UUID()

    init(write: @escaping @Sendable (UInt16, UInt16) async throws -> Void) { self.write = write }

    func remember(_ characteristic: RemoteGATTCharacteristic, descriptors: [RemoteGATTDescriptor]) {
        for descriptor in descriptors where descriptor.uuid.bit128 == BluetoothUUID.bit16(0x2902).bit128 {
            if entries[descriptor.handle] == nil {
                entries[descriptor.handle] = Entry(characteristic: characteristic.valueHandle,
                                                  serviceChanged: characteristic.uuid.bit128 == BluetoothUUID.bit16(0x2a05).bit128)
            }
        }
    }

    func subscribe(owner: UUID, descriptor: UInt16, configuration: UInt16) async throws {
        guard configuration <= 3 else { throw BluetoothHostError.invalidParameter }
        await acquire(descriptor)
        defer { release(descriptor) }
        try Task.checkCancellation()
        guard !closed, var entry = entries[descriptor] else { throw BluetoothHostError.invalidHandle }
        let epoch = generation
        if configuration == 0 { entry.owners.removeValue(forKey: owner) }
        else { entry.owners[owner] = configuration }
        let desired = entry.configuration
        if entry.physical != desired {
            try await write(descriptor, desired)
            entry.physical = desired
        }
        guard !closed, generation == epoch else { throw BluetoothHostError.disconnected }
        entries[descriptor] = entry
    }

    func unsubscribe(owner: UUID) async {
        for descriptor in Array(entries.keys) where entries[descriptor]?.owners[owner] != nil {
            await acquire(descriptor)
            defer { release(descriptor) }
            guard !closed, var entry = entries[descriptor] else { continue }
            let epoch = generation
            entry.owners.removeValue(forKey: owner)
            let desired = entry.configuration
            if entry.physical != desired {
                do { try await write(descriptor, desired); entry.physical = desired }
                catch { /* Logical ownership must still be released. */ }
            }
            if !closed, generation == epoch { entries[descriptor] = entry }
        }
    }

    /// Maintain the host's own Service Changed indication lease alongside application leases.
    func observeServiceChanged(owner: UUID, service: RemoteGATTService, client: HostGATTClient) async throws {
        guard !closed, !entries.values.contains(where: { $0.serviceChanged && $0.owners[owner] == 2 }) else { return }
        let epoch = generation
        for characteristic in try await client.characteristics(in: service)
            where characteristic.uuid.bit128 == BluetoothUUID.bit16(0x2a05).bit128 && characteristic.properties & 0x20 != 0 {
            let descriptors = try await client.descriptors(in: characteristic)
            guard !closed, generation == epoch else { throw BluetoothHostError.disconnected }
            remember(characteristic, descriptors: descriptors)
            guard let descriptor = descriptors.first(where: { $0.uuid.bit128 == BluetoothUUID.bit16(0x2902).bit128 }) else { continue }
            try await subscribe(owner: owner, descriptor: descriptor.handle, configuration: 2)
        }
    }

    func contains(descriptor: UInt16) -> Bool { entries[descriptor] != nil }

    func recipients(handle: UInt16) -> Set<UUID> {
        Set(entries.values.filter { $0.characteristic == handle }.flatMap { $0.owners.keys })
    }

    func isServiceChanged(handle: UInt16) -> Bool {
        entries.values.contains { $0.characteristic == handle && $0.serviceChanged }
    }

    func invalidate() {
        generation = UUID()
        entries.removeAll()
    }

    func close() {
        closed = true
        invalidate()
    }

    private func acquire(_ descriptor: UInt16) async {
        if active.insert(descriptor).inserted { return }
        await withCheckedContinuation { waiters[descriptor, default: []].append($0) }
    }

    private func release(_ descriptor: UInt16) {
        if var queue = waiters[descriptor], !queue.isEmpty {
            let next = queue.removeFirst()
            if queue.isEmpty { waiters.removeValue(forKey: descriptor) }
            else { waiters[descriptor] = queue }
            next.resume()
        } else { active.remove(descriptor) }
    }
}
