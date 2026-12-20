import BluetoothIPC
import Foundation
import XPC
import Darwin
import Dispatch

private final class LegacySession: @unchecked Sendable {
    let connection = xpc_connection_create_mach_service(BluetoothService.machService, nil, 0)
    let complete = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var failed = false

    func send(_ request: xpc_object_t, timeout: Double) -> Int32 {
        xpc_connection_set_event_handler(connection) { [self] message in
            if xpc_get_type(message) == XPC_TYPE_ERROR {
                lock.lock(); failed = true; lock.unlock()
                complete.signal()
            } else if xpc_get_type(message) == XPC_TYPE_DICTIONARY {
                if let line = xpc_dictionary_get_string(message, "line") {
                    let value = String(cString: line)
                    if value.hasPrefix("error:") { lock.lock(); failed = true; lock.unlock() }
                    print(value, terminator: "")
                }
                if xpc_dictionary_get_bool(message, "done") { complete.signal() }
            }
        }
        xpc_connection_resume(connection)
        xpc_connection_send_message(connection, request)
        let result = complete.wait(timeout: .now() + timeout)
        xpc_connection_cancel(connection)
        if result == .timedOut { print("error: bluetoothd did not respond"); return 1 }
        lock.lock(); defer { lock.unlock() }
        return failed ? 1 : 0
    }
}

@main struct BluetoothUtility {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard let command = arguments.first else { usage() }
        let request = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(request, "command", command)
        var timeout: Double = 35
        switch command {
        case "scan":
            guard arguments.count <= 2 else { usage() }
            let seconds = arguments.count == 2 ? Int64(arguments[1]) : 10
            guard let seconds, (1...120).contains(seconds) else { usage() }
            xpc_dictionary_set_int64(request, "seconds", seconds)
            timeout = Double(seconds) + 10
        case "pair", "remove":
            guard arguments.count >= 2, arguments.count <= (command == "pair" ? 3 : 2) else { usage() }
            xpc_dictionary_set_string(request, "address", arguments[1])
            if arguments.count == 3 {
                guard let passkey = Int64(arguments[2]), (0..<1_000_000).contains(passkey) else { usage() }
                xpc_dictionary_set_int64(request, "passkey", passkey)
            }
            if command == "pair" { timeout = 90 }
        case "list", "status": guard arguments.count == 1 else { usage() }
        default: usage()
        }
        exit(LegacySession().send(request, timeout: timeout))
    }

    private static func usage() -> Never {
        print("usage: btutil scan [seconds] | pair <address> [passkey] | remove <address> | list | status")
        exit(2)
    }
}
