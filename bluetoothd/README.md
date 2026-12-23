# bluetoothd

PureDarwin's userspace Bluetooth host daemon. The daemon opens the USB HCI user client provided by the kernel driver and owns HCI, L2CAP, SMP, ATT and GATT in userspace. Bluetooth protocol types come from PureSwift/Bluetooth. The launchd label and primary Mach service are `org.pureswift.bluetoothd`. The previous `org.puredarwin.bluetoothd` Mach service remains an alias for existing clients.

## Build

Use Swift 6.2 or later, CMake 3.29 or later and Ninja. The package builds and tests on macOS. Running the daemon requires PureDarwin and its USB HCI driver.

```sh
swift test --package-path bluetoothd
swift build --package-path bluetoothd
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release -DBLUETOOTHD_PURE_DARWIN=ON
cmake --build build
cmake --install build --prefix /path/to/image-root
```

The CMake build compiles the daemon and its dependencies directly. For a cross build, set the CMake toolchain's target triples, SDK and compiler flags. Set `BLUETOOTHD_VENDOR_PATH` to the pinned dependency source directory for offline builds. The Bluetooth assigned-number generator runs with the native Swift compiler (`BLUETOOTHD_HOST_SWIFT_COMPILER` and `BLUETOOTHD_HOST_SWIFT_FLAGS`), or supply pre-generated files using `BLUETOOTH_GENERATED_DIR`.

The standalone installation contains `/usr/sbin/bluetoothd`, `/usr/bin/btutil`, and shared Bluetooth, BluetoothGAP, BluetoothGATT, BluetoothHCI, BluetoothSDP, Socket and SystemPackage dylibs under `/usr/lib`. The corresponding Swift modules install under `/usr/lib/swift`. System images set `BLUETOOTHD_SYSTEM_LIBRARY_ROOTS` to the installed dependency package prefixes. In that mode CMake links the packaged libraries directly and installs only the daemon and utility. Set `BLUETOOTHD_PURE_DARWIN=ON` to install the launchd configuration and system library install names. Sign the daemon with `Resources/bluetoothd.entitlements` when preparing the system image.

## LE host interfaces

- GATT clients discover primary and secondary services, included services, characteristics and descriptors by handle, with reads, offsets, writes, reliable writes, signed writes and notifications and indications. Remote CCCD writes aggregate per-session subscriptions; discover the CCCD before subscribing.
- GATT servers publish services with descriptors, permissions and dynamic read/write callbacks. Local database changes signal Service Changed. The host also implements LE credit-based L2CAP channels and Enhanced ATT.
- The adapter registry tracks USB controllers by address, supports default selection, independent per-controller bonding, administrative enable/disable and hotplug. The host supports active and passive filtered scanning, background and direct connections, controller-supported extended and periodic advertising, privacy, suspend/resume, battery service and provider reporting, MTU, PHY and data length negotiation. The IOKit notification receive right is owned by Swift System and its wakeups are delivered by Socket.
- SMP supports LE legacy pairing, LE Secure Connections, passkeys, numeric comparison, bonding, key distribution and encrypted reconnect. Bonds are stored privately in `/var/db/bluetooth/bluetoothd-keys.json`, with import from the previous daemon's `keys` file.
- System LE HID devices use the HID over GATT profile and the Darwin HID user device interface. The legacy `btutil status`, `scan`, `pair`, `remove` and `list` commands are retained. Administrative requests require root.

## Bluetooth Classic

`ClassicAdapter` uses BR/EDR on the controller that the LE adapter has opened, if it isn't an LE-only one: inquiry, device names, connections in both directions, and the local name, class of device and visibility. A device can connect only while the host is connectable. On controllers with separate packet buffers, BR/EDR and LE traffic don't wait for each other.

`ClassicSecurity` pairs with these devices and encrypts their links: Secure Simple Pairing with numeric comparison, passkeys or neither, with the P-256 curve where both controllers have it, and PINs for older devices. Link keys are stored with the LE bonds, in a list of their own. A pairing that a device begins needs an agent to accept it and never replaces a stored key; without an answer in 30 seconds it is refused. Links with encryption keys shorter than 7 bytes are ended. Out-of-band pairing, and deriving keys between LE and BR/EDR, aren't supported.

`ClassicL2CAP` opens and accepts channels in basic mode, optionally on encrypted links only; retransmission and streaming modes, flow specifications and extended channels aren't supported. A channel has 30 seconds to open, and one whose packets nobody receives is closed at 1 MB. `ServiceDiscovery` publishes this host's service records, which devices may read without pairing, and reads the records of a device, by service or all the public ones. A record may have 16 KB.

`RFCOMM` carries streams of bytes to devices' services and from this host's, over one multiplexer for each device. It needs credit-based flow control, which devices have since RFCOMM 1.1, and refuses those without it. A service requires an encrypted link unless it says otherwise. There is no serial port behind a channel: port settings and line states are answered, and have no effect.

`ClassicHost` shares all this between XPC clients, whose requests and events have `Classic` in their names. What a client asks for is its own and ends with its session: inquiries, connections, service records, channels, discoverability. The computer is connectable while a client offers a service or listens, or has made it discoverable. A connection that the daemon made ends 10 seconds after its last use. Devices are paged one at a time, so requests may wait for each other.

Pairing, discoverability, the list of all paired devices, and the L2CAP channels of input devices (0x11 and 0x13) are for clients that run as root. Other clients see the devices they are using. If an administrator has set allowed services, a channel opens only when the device has a record of an allowed service for it.

The `BluetoothIPC` Swift product uses Socket 0.8.0 for native XPC connections and defines the versioned interface, including request, response and asynchronous event types. See `Sources/BluetoothIPC/Protocol.swift` for the operation definitions.

## Validation

The [feature inventory](Documentation/FlossParity.json) records the pinned Linux service methods, their corresponding native operations, and the remaining Phase 1 and Phase 2 work. Hardware validation is tracked separately.

The test suite exercises simulated HCI transport, protocol framing, interoperating ATT peers, GATT procedures, cryptographic vectors and SMP exchanges without using the host machine's Bluetooth controller. System-image integration, real controller testing, bonded HID reconnect across reboot, third-party GATT interoperability and the remaining LE administration, observability and policy surface remain acceptance requirements for deployment. The rest of Bluetooth Classic, and LE Audio, are deferred to Phase 2.
