import Testing
import Foundation
import Socket
import BluetoothTransportDarwin
import SystemPackage
import IOKit
import Darwin

@Test func enumerateControllers() {
    let controllers = USBHCITransport.controllers()
    #expect(Set(controllers).count == controllers.count)
}

@Test func queueNotificationUsesOwnedMachReceiveRight() throws {
    let name = IODataQueueAllocateNotificationPort()
    try #require(name != 0)
    do {
        let port = Mach.Port<Mach.ReceiveRight>(name: name)
        var refs: mach_port_urefs_t = 0
        let status = port.withBorrowedName(body: { mach_port_get_refs(mach_task_self_, $0, mach_port_right_t(MACH_PORT_RIGHT_RECEIVE), &refs) })
        #expect(status == KERN_SUCCESS)
        #expect(refs == 1)
    }
    var refs: mach_port_urefs_t = 0
    #expect(mach_port_get_refs(mach_task_self_, name, mach_port_right_t(MACH_PORT_RIGHT_RECEIVE), &refs) == KERN_INVALID_NAME)
}


@Test func queueNotificationWakesSocketReceive() async throws {
    let name = IODataQueueAllocateNotificationPort()
    try #require(name != 0)
    let port = MachMessagePort(receiveRight: Mach.Port<Mach.ReceiveRight>(name: name))
    let sender = try await port.makeSendRight()
    async let receive = port.receive(maximumPayloadSize: 64)
    try MachMessage(id: 1, data: Data()).send(using: sender)
    let message = try await receive
    #expect(message.id == 1)
    #expect(message.data.isEmpty)
    await port.close()
}
