import Testing
import BluetoothIPC

@Test func serviceIdentifier() {
    #expect(BluetoothService.machService == "org.pureswift.bluetoothd")
    #expect(BluetoothService.legacyMachService == "org.puredarwin.bluetoothd")
}

import Foundation
import XPC

@Test func propertyListWireRoundTrip() throws {
    let link = UUID()
    let value = Data([0, 1, 255])
    let request = IPCRequest.write(connection: link, handle: 42, value: value, offset: 0, withResponse: true)
    let message = try BluetoothXPC.request(request, id: 7)
    #expect(xpc_dictionary_get_uint64(message, "request") == 7)
    #expect(try BluetoothXPC.payload(IPCRequest.self, from: message) == request)
    var length = 0
    let bytes = try #require(xpc_dictionary_get_data(message, "payload", &length))
    let dictionary = try #require(PropertyListSerialization.propertyList(from: Data(bytes: bytes, count: length), format: nil) as? [String: [String: Any]])
    #expect(dictionary["write"]?["value"] as? Data == value)
    #expect(dictionary["write"]?["connection"] as? String == link.uuidString)
    try BluetoothXPC.setPayload(IPCEvent.adapter(nil), on: message)
    #expect(try BluetoothXPC.payload(IPCEvent.self, from: message) == .adapter(nil))
    try BluetoothXPC.setPayload(IPCResponse.success, on: message)
    #expect(try BluetoothXPC.payload(IPCResponse.self, from: message) == .success)
}
