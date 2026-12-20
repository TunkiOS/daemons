// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "bluetoothd",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "bluetoothd", targets: ["bluetoothd"]),
        .executable(name: "btutil", targets: ["btutil"]),
        .library(name: "BluetoothIPC", targets: ["BluetoothIPC"])
    ],
    dependencies: [
        .package(
            url: "https://github.com/PureSwift/Bluetooth.git",
            exact: "8.2.2",
            traits: ["DisableCoreBluetoothInterop"]
        ),
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "3.12.5")
    ],
    targets: [
        .target(name: "BluetoothHost", dependencies: [
            .product(name: "Bluetooth", package: "Bluetooth"),
            .product(name: "BluetoothGAP", package: "Bluetooth"),
            .product(name: "BluetoothHCI", package: "Bluetooth"),
            .product(name: "BluetoothGATT", package: "Bluetooth"),
            .product(name: "Crypto", package: "swift-crypto"),
            .product(name: "_CryptoExtras", package: "swift-crypto")
        ]),
        .target(name: "CDarwinHCI", linkerSettings: [.linkedFramework("IOKit")]),
        .target(name: "BluetoothTransportDarwin", dependencies: ["BluetoothHost", "CDarwinHCI"], linkerSettings: [
            .linkedFramework("IOKit"), .linkedFramework("CoreFoundation")
        ]),
        .target(name: "BluetoothIPC"),
        .executableTarget(name: "bluetoothd", dependencies: ["BluetoothHost", "BluetoothTransportDarwin", "BluetoothIPC", .product(name: "Bluetooth", package: "Bluetooth"), .product(name: "BluetoothGATT", package: "Bluetooth")], linkerSettings: [
            .linkedFramework("IOKit"), .linkedFramework("CoreFoundation")
        ]),
        .executableTarget(name: "btutil", dependencies: ["BluetoothIPC"]),
        .testTarget(name: "BluetoothHostTests", dependencies: ["BluetoothHost"]),
        .testTarget(name: "BluetoothIPCTests", dependencies: ["BluetoothIPC"]),
        .testTarget(name: "BluetoothTransportTests", dependencies: ["BluetoothTransportDarwin"])
    ]
)
