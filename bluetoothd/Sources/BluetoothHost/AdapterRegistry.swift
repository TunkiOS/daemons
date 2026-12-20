import Foundation
import Bluetooth

/// Stable controller identity, availability and lifecycle state.
public struct ManagedBluetoothAdapter: Sendable, Equatable {
    public let identifier: String
    public let info: LEControllerInfo
    public let available: Bool
    public let enabled: Bool
    public let ready: Bool
    public let isDefault: Bool
}

/// Owns independent hosts and bonds for every attached controller. The public
/// adapter identifier is its controller address, not its transient registry ID.
public actor BluetoothAdapterRegistry {
    public typealias OpenHost = @Sendable (UInt64) async throws -> BluetoothHost
    private struct Settings: Codable {
        var preferred: String?
        var disabled: Set<String> = []
    }
    private struct Record {
        var info: LEControllerInfo
        var transportID: UInt64?
        var host: BluetoothHost?
    }
    private let openHost: OpenHost
    public let policy: BluetoothAdminPolicy
    private let settingsURL: URL?
    private var settings: Settings
    private var records: [String: Record] = [:]
    private var physicalIDs: Set<UInt64> = []
    private var retry: [UInt64: (attempt: Int, deadline: ContinuousClock.Instant)] = [:]
    private var listeners: [UUID: AsyncStream<[ManagedBluetoothAdapter]>.Continuation] = [:]
    private var previousSnapshot: [ManagedBluetoothAdapter] = []
    private var updating = false
    public private(set) var tabletMode = false

    public init(settingsURL: URL? = nil, policy: BluetoothAdminPolicy = BluetoothAdminPolicy(), openHost: @escaping OpenHost) throws {
        self.policy = policy
        self.settingsURL = settingsURL
        self.openHost = openHost
        if let settingsURL, FileManager.default.fileExists(atPath: settingsURL.path) {
            self.settings = try JSONDecoder().decode(Settings.self, from: Data(contentsOf: settingsURL))
        } else { self.settings = Settings() }
    }

    public func snapshot() -> [ManagedBluetoothAdapter] {
        let defaultID = defaultIdentifier()
        return records.keys.sorted().compactMap { identifier in
            guard let record = records[identifier] else { return nil }
            return ManagedBluetoothAdapter(identifier: identifier, info: record.info, available: record.transportID != nil,
                                           enabled: !settings.disabled.contains(identifier), ready: record.host != nil, isDefault: identifier == defaultID)
        }
    }

    public func events() -> AsyncStream<[ManagedBluetoothAdapter]> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: [ManagedBluetoothAdapter].self, bufferingPolicy: .bufferingNewest(1))
        listeners[id] = continuation
        continuation.yield(snapshot())
        continuation.onTermination = { [weak self] _ in Task { await self?.removeListener(id) } }
        return stream
    }

    private func removeListener(_ id: UUID) { listeners.removeValue(forKey: id) }

    private func publish() {
        let value = snapshot()
        guard value != previousSnapshot else { return }
        previousSnapshot = value
        for listener in listeners.values { listener.yield(value) }
    }

    public func host(for identifier: String?) -> BluetoothHost? {
        guard let identifier = identifier ?? defaultIdentifier() else { return nil }
        return records[identifier]?.host
    }

    public func defaultIdentifier() -> String? {
        if let preferred = settings.preferred, records[preferred]?.host != nil { return preferred }
        return records.keys.sorted().first { records[$0]?.host != nil }
    }

    /// Refresh the physical inventory after device arrival or removal. Unknown
    /// controllers are probed once and failures are retried with bounded backoff.
    public func refresh(transportIDs: [UInt64]) async {
        guard !updating else { return }
        updating = true
        defer { updating = false; publish() }
        physicalIDs = Set(transportIDs)
        retry = retry.filter { physicalIDs.contains($0.key) }
        for identifier in Array(records.keys) {
            guard var record = records[identifier], let transportID = record.transportID else { continue }
            if !physicalIDs.contains(transportID) {
                await record.host?.close()
                record.host = nil
                record.transportID = nil
                records[identifier] = record
            } else if let host = record.host, await host.status() == nil {
                await host.close()
                record.host = nil
                records[identifier] = record
            }
        }
        for transportID in physicalIDs.sorted() {
            if let identifier = records.first(where: { $0.value.transportID == transportID })?.key,
               settings.disabled.contains(identifier) || records[identifier]?.host != nil { continue }
            if let delay = retry[transportID], delay.deadline > ContinuousClock.now { continue }
            do {
                let host = try await openHost(transportID)
                guard let info = await host.status(), info.transport.identifier == transportID else {
                    await host.close()
                    throw BluetoothHostError.unavailable
                }
                let identifier = info.address.description
                if let previous = records[identifier], let previousID = previous.transportID, previousID != transportID, physicalIDs.contains(previousID) {
                    await host.close()
                    throw BluetoothHostError.busy
                }
                try await host.setTabletMode(tabletMode)
                let enabled = !settings.disabled.contains(identifier)
                if !enabled { await host.powerOff() }
                records[identifier] = Record(info: info, transportID: transportID, host: enabled ? host : nil)
                if enabled, settings.preferred == nil {
                    var next = settings
                    next.preferred = identifier
                    try save(next)
                }
                retry.removeValue(forKey: transportID)
            } catch {
                let attempt = min((retry[transportID]?.attempt ?? -1) + 1, 7)
                retry[transportID] = (attempt, ContinuousClock.now.advanced(by: .seconds(1 << attempt)))
                BluetoothLogging.shared.log(.warning, "Bluetooth controller \(transportID) unavailable: \(error)")
            }
        }
    }

    public func setEnabled(_ enabled: Bool, identifier: String) async throws {
        guard !updating else { throw BluetoothHostError.busy }
        guard var record = records[identifier] else { throw BluetoothHostError.invalidHandle }
        var next = settings
        if enabled { next.disabled.remove(identifier) }
        else { next.disabled.insert(identifier) }
        try save(next)
        if !enabled {
            let host = record.host
            record.host = nil
            records[identifier] = record
            await host?.powerOff()
        } else if let transportID = record.transportID { retry.removeValue(forKey: transportID) }
        await refresh(transportIDs: Array(physicalIDs))
        publish()
    }

    public func setDefault(_ identifier: String) throws {
        guard records[identifier] != nil else { throw BluetoothHostError.invalidHandle }
        var next = settings
        next.preferred = identifier
        try save(next)
        publish()
    }

    private func save(_ next: Settings) throws {
        if let settingsURL {
            try FileManager.default.createDirectory(at: settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(next).write(to: settingsURL, options: Data.WritingOptions.atomic)
        }
        settings = next
    }

    public func setTabletMode(_ enabled: Bool) async throws {
        tabletMode = enabled
        var failure: (any Error)?
        for host in records.values.compactMap(\.host) {
            do { try await host.setTabletMode(enabled) }
            catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }

    public func setAllowedServices(_ services: [BluetoothUUID]) async throws {
        guard try await policy.setAllowedServices(services) else { return }
        for host in records.values.compactMap(\.host) { await host.applyAdminPolicy() }
    }

    public func close() async {
        for record in records.values { await record.host?.close() }
        records.removeAll()
        physicalIDs.removeAll()
        publish()
        for listener in listeners.values { listener.finish() }
        listeners.removeAll()
    }
}
