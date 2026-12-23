// swift-tools-version: 6.2
import PackageDescription

// Image builds unpack the exact revisions recorded in Package.resolved before
// entering the network-isolated build environment.
let dependencies: [Package.Dependency]
if let vendor = Context.environment["BLUETOOTHD_VENDOR_PATH"] {
    dependencies = [
        .package(path: vendor + "/Bluetooth", traits: ["DisableCoreBluetoothInterop"]),
        .package(path: vendor + "/swift-crypto"),
        .package(path: vendor + "/swift-system"),
        .package(path: vendor + "/socket")
    ]
} else {
    dependencies = [
        .package(url: "https://github.com/PureSwift/Bluetooth.git", exact: "8.2.2", traits: ["DisableCoreBluetoothInterop"]),
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "3.12.5"),
        .package(url: "https://github.com/apple/swift-system.git", exact: "1.8.1"),
        .package(url: "https://github.com/PureSwift/Socket.git", exact: "0.8.0")
    ]
}

let package = Package(
    name: "bluetoothd",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "bluetoothd", targets: ["bluetoothd"]),
        .executable(name: "btutil", targets: ["btutil"]),
        .library(name: "BluetoothIPC", targets: ["BluetoothIPC"])
    ],
    dependencies: dependencies,
    targets: [
        .target(name: "BluetoothHost", dependencies: [
            .product(name: "Bluetooth", package: "Bluetooth"),
            .product(name: "BluetoothGAP", package: "Bluetooth"),
            .product(name: "BluetoothHCI", package: "Bluetooth"),
            .product(name: "BluetoothGATT", package: "Bluetooth"),
            .product(name: "Crypto", package: "swift-crypto")
        ]),
        .target(name: "CDarwinHCI", linkerSettings: [.linkedFramework("IOKit")]),
        .target(name: "BluetoothTransportDarwin", dependencies: ["BluetoothHost", "CDarwinHCI", .product(name: "SystemPackage", package: "swift-system"), .product(name: "Socket", package: "Socket")], linkerSettings: [
            .linkedFramework("IOKit"), .linkedFramework("CoreFoundation")
        ]),
        .target(name: "BluetoothIPC", dependencies: [.product(name: "Socket", package: "Socket")]),
        .executableTarget(name: "bluetoothd", dependencies: ["BluetoothHost", "BluetoothTransportDarwin", "BluetoothIPC", .product(name: "Socket", package: "Socket"), .product(name: "Bluetooth", package: "Bluetooth"), .product(name: "BluetoothGATT", package: "Bluetooth")], linkerSettings: [
            .linkedFramework("IOKit"), .linkedFramework("CoreFoundation")
        ]),
        .executableTarget(name: "btutil", dependencies: ["BluetoothIPC", .product(name: "Socket", package: "Socket")]),
        .testTarget(name: "BluetoothHostTests", dependencies: ["BluetoothHost", "BluetoothIPC", "bluetoothd", .product(name: "Socket", package: "Socket")]),
        .testTarget(name: "BluetoothIPCTests", dependencies: ["BluetoothIPC", .product(name: "Socket", package: "Socket")]),
        .testTarget(name: "BluetoothTransportTests", dependencies: ["BluetoothTransportDarwin", .product(name: "SystemPackage", package: "swift-system"), .product(name: "Socket", package: "Socket")])
    ]
)
