import Foundation
import USBMuxCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Small client for the daemon's socket: list devices, watch events, read the BUID.
@main
struct USBMuxControl {
    static let usage = """
        usage: usbmuxctl [--socket PATH] list | buid | listeners | events [seconds]
        """

    /// A blocking client connection speaking the plist dialect.
    final class Connection {
        let descriptor: Int32
        var parser = ClientPacketParser()
        var tag: UInt32 = 0

        init(path: String) throws {
            descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }

        func send(_ request: ClientRequest) {
            tag += 1
            let body = ClientMessage.encodeRequest(request, info: ClientInfo(programName: "usbmuxctl", clientVersion: "1", libraryVersion: 3))
            let data = ClientPacket(version: ClientPacket.plistVersion, kind: ClientPacket.Kind.plist, tag: tag, payload: body).encoded()
            _ = data.withUnsafeBytes { write(descriptor, $0.baseAddress, data.count) }
        }

        func receive(timeout: TimeInterval) -> [String: Any]? {
            while true {
                if let packet = try? parser.next() { return ClientMessage.decodeDictionary(packet.payload) }
                var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                guard poll(&poller, 1, Int32(timeout * 1000)) > 0 else { return nil }
                var buffer = [UInt8](repeating: 0, count: 65_536)
                let count = read(descriptor, &buffer, buffer.count)
                guard count > 0 else { return nil }
                parser.append(Data(buffer[0..<count]))
            }
        }
    }

    static func main() {
        var arguments = Array(CommandLine.arguments.dropFirst())
        var path = ProcessInfo.processInfo.environment["USBMUXD_SOCKET"] ?? "/var/run/usbmuxd"
        if arguments.first == "--socket", arguments.count >= 2 {
            path = arguments[1]
            arguments.removeFirst(2)
        }
        guard let command = arguments.first else { print(USBMuxControl.usage); exit(EXIT_FAILURE) }
        do {
            let connection = try Connection(path: path)
            switch command {
            case "list":
                connection.send(.listDevices)
                let list = connection.receive(timeout: 5)?["DeviceList"] as? [[String: Any]] ?? []
                for entry in list {
                    let properties = entry["Properties"] as? [String: Any] ?? [:]
                    print(entry["DeviceID"] ?? "?", properties["ConnectionType"] ?? "?", properties["SerialNumber"] ?? "?")
                }
            case "buid":
                connection.send(.readBUID)
                print(connection.receive(timeout: 5)?["BUID"] as? String ?? "no reply")
            case "listeners":
                connection.send(.listListeners)
                for entry in connection.receive(timeout: 5)?["ListenerList"] as? [[String: Any]] ?? [] {
                    print(entry["ID String"] ?? "?")
                }
            case "events":
                let seconds = arguments.count > 1 ? Double(arguments[1]) ?? 10 : 10
                connection.send(.listen(ClientInfo()))
                let deadline = Date().addingTimeInterval(seconds)
                while Date() < deadline, let message = connection.receive(timeout: deadline.timeIntervalSinceNow) {
                    if let type = message["MessageType"] as? String, type != "Result" {
                        print(type, message["DeviceID"] ?? "")
                    }
                }
            default:
                print(USBMuxControl.usage)
                exit(EXIT_FAILURE)
            }
        } catch {
            FileHandle.standardError.write(Data("usbmuxctl: \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }
}
