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
    let decoded = try JSONDecoder().decode(IPCRemoteDeviceInfo.self, from: JSONSerialization.data(withJSONObject: legacy))
    #expect(!decoded.connecting)
}

/// The platform layer builds these by hand, so their form in a property list is fixed.
@Test func classicRequestsAndEventsKeepTheirForm() throws {
    func form<Value: Codable & Equatable>(_ value: Value) throws -> [String: [String: Any]] {
        var message: XPCMessageDictionary = [:]
        try BluetoothXPC.setPayload(value, on: &message)
        #expect(try BluetoothXPC.payload(Value.self, from: message) == value)
        guard case .data(let bytes)? = message["payload"] else { throw IPCError(domain: "test", code: 1, message: "Missing payload") }
        return try #require(PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: [String: Any]])
    }
    let open = try #require(try form(IPCRequest.openClassicChannel(peer: "11:22:33:44:55:66", transport: .rfcomm, number: 0, service: "1101", secure: true))["openClassicChannel"])
    #expect(open["peer"] as? String == "11:22:33:44:55:66" && open["transport"] as? String == "rfcomm" && open["number"] as? Int == 0)
    #expect(open["service"] as? String == "1101" && open["secure"] as? Bool == true)
    // What there is nothing to say of is left out.
    #expect(try #require(try form(IPCRequest.startClassicInquiry(durationMilliseconds: nil))["startClassicInquiry"]).isEmpty)
    #expect(try form(IPCRequest.classicController)["classicController"]?.isEmpty == true)
    let channel = IPCClassicChannel(identifier: UUID(), peer: "11:22:33:44:55:66", transport: .l2cap, number: 0x1001, incomingMTU: 1024, outgoingMTU: 672)
    let opened = try #require(try form(IPCEvent.classicChannelOpened(channel))["classicChannelOpened"]?["_0"] as? [String: Any])
    #expect(opened["identifier"] as? String == channel.identifier.uuidString && opened["transport"] as? String == "l2cap" && opened["outgoingMTU"] as? Int == 672)
    #expect(try form(IPCResponse.classicRecords([Data([0x35, 0])]))["classicRecords"]?["_0"] as? [Data] == [Data([0x35, 0])])
}
