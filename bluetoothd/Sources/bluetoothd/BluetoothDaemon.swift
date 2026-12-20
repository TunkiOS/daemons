import BluetoothHost
import BluetoothTransportDarwin
import Foundation
import Darwin

@main struct BluetoothDaemon {
    static func main() async {
        guard geteuid() == 0 else {
            fputs("bluetoothd must run as root\n", stderr)
            exit(1)
        }
        let directory = URL(fileURLWithPath: "/var/db/bluetooth", isDirectory: true)
        do {
            let store = try BondStore(path: directory.appendingPathComponent("bluetoothd-keys.json"), legacyPath: directory.appendingPathComponent("keys"))
            let controller = HCIController(transport: USBHCITransport())
            let adapter = LEAdapter(controller: controller)
            let host = BluetoothHost(adapter: adapter, store: store) { definition, output in
                try DarwinHIDDevice(definition: definition, output: output)
            }
            let service = DaemonService(host: host)
            service.start()
            // The launchd service remains available when the controller is
            // unplugged. Relinquish and reopen the transport on each loss.
            while !Task.isCancelled {
                if await host.status() == nil {
                    do {
                        let info = try await host.open()
                        print("controller \(info.address), ready")
                    } catch { print("controller unavailable: \(error)") }
                }
                try? await Task.sleep(for: .seconds(2))
            }
            await host.close()
            withExtendedLifetime(service) {}
        } catch {
            print("bluetoothd: unable to open bond store: \(error)")
            exit(1)
        }
    }
}
