import Testing
@testable import BluetoothIPC

@Test func serviceIdentifier() {
    #expect(BluetoothService.machService == "org.pureswift.bluetoothd")
    #expect(BluetoothService.legacyMachService == "org.puredarwin.bluetoothd")
}

import Foundation
import Socket

@Test func propertyListWireRoundTrip() throws {
    let link = UUID()
    let value = Data([0, 1, 255])
    let request = IPCRequest.write(connection: link, handle: 42, value: value, offset: 0, withResponse: true)
    var message = try BluetoothXPC.request(request, id: 7)
    #expect(message["request"] == .uint64(7))
    #expect(try BluetoothXPC.payload(IPCRequest.self, from: message) == request)
    guard case .data(let bytes)? = message["payload"] else { Issue.record("Missing payload"); return }
    let dictionary = try #require(PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: [String: Any]])
    #expect(dictionary["write"]?["value"] as? Data == value)
    #expect(dictionary["write"]?["connection"] as? String == link.uuidString)
    try BluetoothXPC.setPayload(IPCEvent.adapter(nil), on: &message)
    #expect(try BluetoothXPC.payload(IPCEvent.self, from: message) == .adapter(nil))
    try BluetoothXPC.setPayload(IPCResponse.success, on: &message)
    #expect(try BluetoothXPC.payload(IPCResponse.self, from: message) == .success)
}


// Exercise the daemon's existing ID-correlated wire protocol through a real
// native XPC connection, including events interleaved with replies.
@Test func nativeTransportSession() async throws {
    let listener = XPCTransportListener()
    let connections = await listener.connections()
    let transport = XPCTransportConnection(endpoint: try await listener.endpoint())
    let client = BluetoothClient(connection: transport)
    let clientEvents = await client.events()
    async let reply = client.request(.status)
    var peers = connections.makeAsyncIterator()
    let peer = try #require(await peers.next())
    var events = await peer.events().makeAsyncIterator()
    guard case .message(let incoming)? = await events.next() else {
        Issue.record("Expected a native request")
        await client.close(); await peer.close(); await listener.close()
        return
    }
    #expect(try BluetoothXPC.payload(IPCRequest.self, from: incoming.dictionary) == .status)
    let id = try #require(incoming.dictionary.bluetoothUnsigned("request"))
    var event: XPCMessageDictionary = ["version": .uint64(BluetoothService.version), "request": .uint64(0), "event": .bool(true)]
    try BluetoothXPC.setPayload(IPCEvent.adapter(nil), on: &event)
    try await peer.send(event)
    var result: XPCMessageDictionary = ["version": .uint64(BluetoothService.version), "request": .uint64(id)]
    try BluetoothXPC.setPayload(IPCResponse.adapter(nil), on: &result)
    try await peer.send(result)
    var received = clientEvents.makeAsyncIterator()
    #expect(await received.next() == .adapter(nil))
    #expect(try await reply == .adapter(nil))
    await client.close()
    await peer.close()
    await listener.close()
}

@Test func remoteDeviceDecodesWithoutConnectingState() throws {
    let current = IPCRemoteDeviceInfo(peer: "11:22:33:44:55:66", name: nil, alias: nil, appearance: nil, identifier: nil,
                                      rssi: nil, services: [], bonded: false, connected: false, connecting: true,
                                      systemHID: false, wakeAllowed: false)
    let encoded = try JSONEncoder().encode(current)
    #expect(try JSONDecoder().decode(IPCRemoteDeviceInfo.self, from: encoded) == current)
    var legacy = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    legacy.removeValue(forKey: "connecting")
    legacy.removeValue(forKey: "addressType")
    legacy.removeValue(forKey: "deviceType")
    let decoded = try JSONDecoder().decode(IPCRemoteDeviceInfo.self, from: JSONSerialization.data(withJSONObject: legacy))
    #expect(!decoded.connecting && decoded.addressType == "public" && decoded.deviceType == "le")
}
