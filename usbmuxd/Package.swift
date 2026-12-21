// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "usbmuxd",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "usbmuxd", targets: ["usbmuxd"]),
        .executable(name: "usbmuxctl", targets: ["usbmuxctl"]),
        .library(name: "USBMuxCore", targets: ["USBMuxCore"]),
        .library(name: "USBMuxServer", targets: ["USBMuxServer"])
    ],
    targets: [
        // Portable protocol, session and stream logic. No platform I/O.
        .target(name: "USBMuxCore"),
        // Unix-socket front end that hosts the core on a dispatch queue.
        .target(name: "USBMuxServer", dependencies: ["USBMuxCore"]),
        // IOKit bulk-pipe access. Compiles on macOS; needs hardware to exercise.
        .target(name: "CDarwinUSB", linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreFoundation")]),
        .target(name: "USBMuxTransportDarwin", dependencies: ["USBMuxCore", "CDarwinUSB"]),
        .executableTarget(name: "usbmuxd", dependencies: ["USBMuxCore", "USBMuxServer", "USBMuxTransportDarwin"]),
        .executableTarget(name: "usbmuxctl", dependencies: ["USBMuxCore"]),
        .testTarget(name: "USBMuxTests", dependencies: ["USBMuxCore", "USBMuxServer"])
    ],
    swiftLanguageModes: [.v5]
)
