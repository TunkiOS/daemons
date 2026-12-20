import Testing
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
