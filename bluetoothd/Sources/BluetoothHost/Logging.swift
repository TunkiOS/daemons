import Foundation

/// Standard syslog severity ordering. A configured level includes all more severe messages.
public enum BluetoothLogLevel: UInt8, Sendable {
    case emergency = 0
    case alert
    case critical
    case error
    case warning
    case notice
    case info
    case debug
}

/// Shared daemon logging policy. Packet capture remains a separate operation.
public final class BluetoothLogging: @unchecked Sendable {
    public static let shared = BluetoothLogging()

    private let lock = NSLock()
    private var current: BluetoothLogLevel = .info
    private var ordinaryLevel: BluetoothLogLevel = .info
    private let output: @Sendable (String) -> Void

    public init(output: @escaping @Sendable (String) -> Void = { print($0) }) {
        self.output = output
    }

    public var level: BluetoothLogLevel {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    public func setLevel(_ value: BluetoothLogLevel) {
        lock.lock()
        defer { lock.unlock() }
        current = value
        if value != .debug { ordinaryLevel = value }
    }

    public func setDebug(_ enabled: Bool) {
        lock.lock()
        defer { lock.unlock() }
        current = enabled ? .debug : ordinaryLevel
    }

    public func log(_ level: BluetoothLogLevel, _ message: @autoclosure () -> String) {
        guard level.rawValue <= self.level.rawValue else { return }
        output(message())
    }
}
