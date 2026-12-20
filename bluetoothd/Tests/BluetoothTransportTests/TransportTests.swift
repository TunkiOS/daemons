import Testing
import BluetoothTransportDarwin

@Test func enumerateControllers() {
    let controllers = USBHCITransport.controllers()
    #expect(Set(controllers).count == controllers.count)
}
