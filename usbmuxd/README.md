# usbmuxd

PureDarwin's USB multiplexing daemon. It lets programs built on libusbmuxd and libimobiledevice reach services on attached iOS devices: it listens on the unix socket `/var/run/usbmuxd` (mode 0666), tracks devices that expose the vendor-specific USB mux interface, and tunnels client connections to device ports. Pairing records live in `/var/db/lockdown`.

This is an independent implementation written from published protocol descriptions and black-box observation of the macOS daemon. No code from the GPL `usbmuxd` or the LGPL `libusbmuxd` and `libimobiledevice` projects was read or used. The launchd label is `org.pureswift.usbmuxd`. Licensed under MIT like the rest of this repository.

## Build

Swift 6.2 or later. The package builds with Swift language mode 5.

```sh
swift test --package-path usbmuxd
swift build --package-path usbmuxd
cmake -S usbmuxd -B build -G Ninja -DCMAKE_BUILD_TYPE=Release -DUSBMUXD_PURE_DARWIN=ON
cmake --build build
cmake --install build --prefix /path/to/image-root
```

The CMake build has no third-party dependencies. It installs `/usr/sbin/usbmuxd` and `/usr/bin/usbmuxctl`. With `USBMUXD_PURE_DARWIN=ON` it also installs `/System/Library/LaunchDaemons/org.pureswift.usbmuxd.plist` (RunAtLoad and KeepAlive, like `bluetoothd`) and an empty `/var/db/lockdown`.

## Running

```
usbmuxd [--socket PATH] [--lockdown-dir PATH] [--no-usb] [--foreground]
```

The socket path defaults to `$USBMUXD_SOCKET`, else `/var/run/usbmuxd`; the pair record directory to `$USBMUXD_LOCKDOWN_DIR`, else `/var/db/lockdown`. `--no-usb` serves clients without touching USB, which is how the daemon is exercised on a machine with no device. `usbmuxctl` is a small client (`list`, `buid`, `listeners`, `events [seconds]`); it honors the same `--socket` flag and environment variable.

## Layout

| Target | Role |
| --- | --- |
| `USBMuxCore` | Portable logic, no platform I/O: client packet framing, plist messages, the client session state machine, device frame and stream framing, the TCP-like stream state machine, the device mux, the pair record store and the daemon that ties them together. Everything is driven by callbacks on one serial queue. |
| `USBMuxServer` | Unix-socket front end: accept, non-blocking reads and writes with back pressure, hosting the core on a dispatch queue. |
| `CDarwinUSB`, `USBMuxTransportDarwin` | IOKit access: hotplug matching on vendor 0x05ac, selecting the interface with class 0xff, subclass 0xfe, protocol 2, and blocking bulk reads and writes on their own threads. |
| `usbmuxd`, `usbmuxctl` | The daemon and the client tool. |

The core talks to hardware only through the `USBMuxLink` and `USBDeviceProvider` protocols. The tests drive it with an in-memory `DeviceSim` that plays the device's side of the mux protocol.

## Client protocol

Every message has a 16-byte little-endian header (total length, version, type, tag). Header version 1 carries XML property lists (type 8); version 0 is the older binary form (Listen, Connect, results, and attach, detach and pair events).

| Request (`MessageType`) | Reply |
| --- | --- |
| `Listen` | `Result` 0, then an `Attached` event per present device (tag 0), then `Attached`, `Detached` and `Paired` as they happen |
| `ListDevices` | `{DeviceList: [Attached...]}` |
| `ListListeners` | `{ListenerList: [...]}` |
| `ReadBUID` | `{BUID}` |
| `Connect` (`DeviceID`, `PortNumber`) | `Result` 0 and the socket becomes a raw tunnel; 2 unknown device, 3 refused, 5 missing fields |
| `ReadPairRecord`, `SavePairRecord`, `DeletePairRecord` | `{PairRecordData}` or `Result` (2 no such record, 22 bad identifier) |
| anything else | `Result` 1 |

`PortNumber` is the port with its two bytes swapped. Records are stored verbatim as `<UDID>.plist`; the system BUID is the `SystemBUID` key of `SystemConfiguration.plist`.

## Device protocol

Frames on the bulk pipes have a big-endian header: protocol number and total length, plus, from version 2, a magic value and two 16-bit packet counters. The host proposes version 2 and accepts a reply of 1 or 2. Protocol 6 frames carry a segment with a 20-byte TCP-style header: ports, byte sequence and acknowledgement numbers, flags (SYN 0x02, RST 0x04, ACK 0x10), a 16-bit window and no checksum. Each client connection opens one stream; the host advertises a receive window that shrinks while the client is slow to take data, and it stops sending when the device's window is full. A segment out of order, beyond the window or with an impossible acknowledgement resets the stream.

## Validation

The suite (100 tests, `swift test --package-path usbmuxd`) covers framing, message round trips, the stream state machine (reset while connecting, reset when established, out-of-order and duplicate data, window limits and updates), the device mux, the pair record store, daemon flows with fake clients and a fake device (Listen, ListDevices, Connect, pairing, version 0 and 1, device loss, back pressure), and the same flows over a real unix socket, including a 2 MiB transfer through the window. `RecordedFixtureTests` compares replies with ones recorded from macOS's own daemon through its socket (Result numbers, tags, byte-identical result payloads, device and listener entry shapes).

### Not verified

- **Real USB hardware.** `CDarwinUSB` and `USBMuxTransportDarwin` compile and link, and the daemon starts with them, but nothing has been exercised against a device with a mux interface. The device protocol is covered only by tests against the simulator written from the same understanding of it.
- **A PureDarwin run.** The daemon has been built and run on macOS only.
- **Protocol points taken from public descriptions that could not be observed here:** the layout of version 2 headers and the segment header; the window scale of 8 bits in version 2; that SYN and RST consume no sequence numbers; the one-byte setup frame (protocol 2, payload 0x07) sent after a version 2 handshake; the interface triple 0xff/0xfe/2; the byte-swapped `PortNumber`; the binary attach layout; the reply key `PairRecordData`; the `Paired` event and the `SystemBUID` key. A mismatch in any of these would show up first with a real device or client library.
- The recording was taken from a Mac with one paired device, so successful Connect and pair record reads were not observed.
- No retransmission, idle timeout or handshake timeout; USB is treated as reliable and a stuck zero window is not probed.
