import XCTest
@testable import USBMuxCore

final class PairRecordStoreTests: XCTestCase {
    var directory: URL!

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("lockdown-\(UUID().uuidString)")
    }

    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    func testBUIDIsCreatedOnceAndPersisted() throws {
        let store = PairRecordStore(directory: directory)
        let first = try store.buid()
        XCTAssertNotNil(UUID(uuidString: first))
        XCTAssertEqual(try store.buid(), first)
        XCTAssertEqual(try PairRecordStore(directory: directory).buid(), first)
        let file = try Data(contentsOf: directory.appendingPathComponent("SystemConfiguration.plist"))
        let contents = try XCTUnwrap(ClientMessage.decodeDictionary(file))
        XCTAssertEqual(contents["SystemBUID"] as? String, first)
    }

    func testExistingConfigurationKeysSurviveBUIDCreation() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try ClientMessage.plist(["Other": "kept"]).write(to: directory.appendingPathComponent("SystemConfiguration.plist"))
        _ = try PairRecordStore(directory: directory).buid()
        let file = try Data(contentsOf: directory.appendingPathComponent("SystemConfiguration.plist"))
        XCTAssertEqual(ClientMessage.decodeDictionary(file)?["Other"] as? String, "kept")
    }

    func testSaveReadDelete() throws {
        let store = PairRecordStore(directory: directory)
        XCTAssertNil(try store.read("00008110-00096C200EA1801E"))
        try store.save("00008110-00096C200EA1801E", data: Data("record".utf8))
        XCTAssertEqual(try store.read("00008110-00096C200EA1801E"), Data("record".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("00008110-00096C200EA1801E.plist").path))
        try store.save("00008110-00096C200EA1801E", data: Data("newer".utf8))
        XCTAssertEqual(try store.read("00008110-00096C200EA1801E"), Data("newer".utf8))
        XCTAssertTrue(try store.delete("00008110-00096C200EA1801E"))
        XCTAssertFalse(try store.delete("00008110-00096C200EA1801E"))
        XCTAssertNil(try store.read("00008110-00096C200EA1801E"))
    }

    func testRecordsAreOwnerOnly() throws {
        let store = PairRecordStore(directory: directory)
        try store.save("abc", data: Data([1]))
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("abc.plist").path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testRejectsIdentifiersThatEscapeTheDirectory() {
        let store = PairRecordStore(directory: directory)
        for bad in ["", "../etc/passwd", "a/b", ".hidden", "SystemConfiguration", "a b", String(repeating: "a", count: 200)] {
            XCTAssertThrowsError(try store.save(bad, data: Data()), bad) { XCTAssertEqual($0 as? PairRecordError, .invalidIdentifier(bad)) }
            XCTAssertThrowsError(try store.read(bad))
            XCTAssertThrowsError(try store.delete(bad))
        }
    }
}
