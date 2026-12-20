import BluetoothHost
import BluetoothTransportDarwin
import Foundation
import Darwin

private actor ControllerBonds {
    private let directory: URL
    private var stores: [String: BondStore] = [:]
    private var legacyAddress: String?

    init(directory: URL) throws {
        self.directory = directory
        let marker = directory.appendingPathComponent("legacy-controller")
        if FileManager.default.fileExists(atPath: marker.path) {
            legacyAddress = try String(contentsOf: marker, encoding: .utf8)
        }
    }

    func store(address: String) throws -> BondStore {
        if let store = stores[address] { return store }
        let marker = directory.appendingPathComponent("legacy-controller")
        let store: BondStore
        if legacyAddress == nil || legacyAddress == address {
            store = try BondStore(path: directory.appendingPathComponent("bluetoothd-keys.json"), legacyPath: directory.appendingPathComponent("keys"))
            if legacyAddress == nil {
                try Data(address.utf8).write(to: marker, options: Data.WritingOptions.atomic)
                legacyAddress = address
            }
        } else {
            let file = "controller-" + address.replacingOccurrences(of: ":", with: "-") + ".json"
            store = try BondStore(path: directory.appendingPathComponent(file))
        }
        stores[address] = store
        return store
    }
}

@main struct BluetoothDaemon {
    static func main() async {
        guard geteuid() == 0 else {
            fputs("bluetoothd must run as root\n", stderr)
            exit(1)
        }
        let directory = URL(fileURLWithPath: "/var/db/bluetooth", isDirectory: true)
        do {
            let bonds = try ControllerBonds(directory: directory)
            let policy = try BluetoothAdminPolicy(path: directory.appendingPathComponent("admin-policy.json"))
            let registry = try BluetoothAdapterRegistry(settingsURL: directory.appendingPathComponent("controllers.json"), policy: policy) { identifier in
                let controller = HCIController(transport: USBHCITransport(registryID: identifier))
                let adapter = LEAdapter(controller: controller)
                do {
                    let info = try await adapter.open()
                    let store = try await bonds.store(address: info.address.description)
                    let host = BluetoothHost(adapter: adapter, store: store, policy: policy) { definition, output in
                        try DarwinHIDDevice(definition: definition, output: output)
                    }
                    try await host.adoptOpenedController()
                    BluetoothLogging.shared.log(.info, "controller \(info.address), ready")
                    return host
                } catch {
                    await adapter.close()
                    throw error
                }
            }
            let service = try DaemonService(registry: registry)
            service.start()
            while !Task.isCancelled {
                await registry.refresh(transportIDs: USBHCITransport.controllers())
                try? await Task.sleep(for: .seconds(2))
            }
            await registry.close()
            withExtendedLifetime(service) {}
        } catch {
            BluetoothLogging.shared.log(.error, "bluetoothd: unable to start: \(error)")
            exit(1)
        }
    }
}
