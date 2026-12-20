import Foundation
import Bluetooth

/// The device-level effect of the service allowlist on known remote services.
public struct BluetoothDevicePolicyEffect: Equatable, Sendable {
    public let blockedServices: [BluetoothUUID]
    public let affected: Bool
}

/// A persistent service allowlist shared across local controllers.
public actor BluetoothAdminPolicy {
    private let path: URL?
    private var allowed: Set<BluetoothUUID> = []

    public init() { path = nil }

    public init(path: URL) throws {
        self.path = path
        if FileManager.default.fileExists(atPath: path.path) {
            let strings = try JSONDecoder().decode([String].self, from: Data(contentsOf: path))
            allowed = try Set(strings.map {
                guard let uuid = BluetoothUUID(rawValue: $0) else { throw BluetoothHostError.invalidParameter }
                return uuid.bit128
            })
        }
    }

    public func allowedServices() -> [BluetoothUUID] {
        allowed.sorted { $0.rawValue < $1.rawValue }
    }

    public func isAllowed(_ service: BluetoothUUID) -> Bool {
        allowed.isEmpty || allowed.contains(service.bit128)
    }

    /// Persist before changing the policy in memory.
    public func setAllowedServices(_ services: [BluetoothUUID]) throws -> Bool {
        let next = Set(services.map(\.bit128))
        guard next != allowed else { return false }
        if let path {
            let directory = path.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(next.map(\.rawValue).sorted()).write(to: path, options: Data.WritingOptions.atomic)
        }
        allowed = next
        return true
    }

    public func effect(services: Set<BluetoothUUID>) -> BluetoothDevicePolicyEffect {
        let blocked = Set(services.map(\.bit128)).filter { !isAllowed($0) }
        return BluetoothDevicePolicyEffect(
            blockedServices: blocked.sorted { $0.rawValue < $1.rawValue },
            affected: blocked.contains(BluetoothUUID.bit16(0x1812).bit128)
        )
    }
}
