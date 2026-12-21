import Foundation

/// Failures from the pair record store.
public enum PairRecordError: Error, Equatable {
    /// The identifier is empty or could escape the store's directory.
    case invalidIdentifier(String)
}

/// Directory-backed storage for pairing records and the system BUID.
///
/// Each record is a property list kept verbatim in `<identifier>.plist`. The
/// system BUID lives under the key `SystemBUID` in `SystemConfiguration.plist`.
public final class PairRecordStore {
    /// Where records are kept.
    public let directory: URL
    private let fileManager = FileManager.default

    /// File that holds system-wide settings.
    public static let configurationName = "SystemConfiguration"
    /// Dictionary key of the BUID inside the configuration file.
    public static let buidKey = "SystemBUID"

    /// Creates a store rooted at `directory`; the directory is made on first write.
    public init(directory: URL) { self.directory = directory }

    private func url(for identifier: String) throws -> URL {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_:")
        guard !identifier.isEmpty, identifier.count <= 128,
              identifier.unicodeScalars.allSatisfy(allowed.contains),
              identifier != Self.configurationName else { throw PairRecordError.invalidIdentifier(identifier) }
        return directory.appendingPathComponent(identifier).appendingPathExtension("plist")
    }

    private func ensureDirectory() throws {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
    }

    private func write(_ data: Data, to destination: URL) throws {
        try ensureDirectory()
        try data.write(to: destination, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
    }

    /// Returns the system BUID, creating and persisting one the first time.
    public func buid() throws -> String {
        let location = directory.appendingPathComponent(Self.configurationName).appendingPathExtension("plist")
        var configuration: [String: Any] = [:]
        if let data = try? Data(contentsOf: location),
           let existing = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] {
            if let value = existing[Self.buidKey] as? String, !value.isEmpty { return value }
            configuration = existing
        }
        let created = UUID().uuidString
        configuration[Self.buidKey] = created
        try write(try PropertyListSerialization.data(fromPropertyList: configuration, format: .xml, options: 0), to: location)
        return created
    }

    /// Reads a record, returning `nil` when none is stored.
    public func read(_ identifier: String) throws -> Data? {
        let location = try url(for: identifier)
        return try? Data(contentsOf: location)
    }

    /// Stores a record, replacing any existing one.
    public func save(_ identifier: String, data: Data) throws {
        try write(data, to: try url(for: identifier))
    }

    /// Removes a record; returns whether one existed.
    @discardableResult
    public func delete(_ identifier: String) throws -> Bool {
        let location = try url(for: identifier)
        guard fileManager.fileExists(atPath: location.path) else { return false }
        try fileManager.removeItem(at: location)
        return true
    }
}
