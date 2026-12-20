import BluetoothIPC
import Foundation
import Socket
import Darwin

private enum LegacySession {
    static func send(_ request: XPCMessageDictionary, timeout: Double) async -> Int32 {
        do {
            let connection = try XPCTransportConnection(machService: BluetoothService.machService)
            let events = await connection.events()
            try await connection.send(request)
            let result = await withTaskGroup(of: Int32.self) { group in
                group.addTask {
                    var failed = false
                    for await event in events {
                        guard case .message(let incoming) = event else { return 1 }
                        let message = incoming.dictionary
                        if let line = message.bluetoothString("line") {
                            failed = failed || line.hasPrefix("error:")
                            print(line, terminator: "")
                        }
                        if message.bluetoothBoolean("done") { return failed ? 1 : 0 }
                    }
                    return 1
                }
                group.addTask {
                    do { try await Task.sleep(for: .seconds(timeout)) }
                    catch { return 1 }
                    print("error: bluetoothd did not respond")
                    return 1
                }
                let first = await group.next() ?? 1
                group.cancelAll()
                return first
            }
            await connection.close()
            return result
        } catch {
            print("error: bluetoothd did not respond")
            return 1
        }
    }
}

@main struct BluetoothUtility {
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard let command = arguments.first else { usage() }
        var request: XPCMessageDictionary = ["command": .string(command)]
        var timeout: Double = 35
        switch command {
        case "scan":
            guard arguments.count <= 2 else { usage() }
            let seconds = arguments.count == 2 ? Int64(arguments[1]) : 10
            guard let seconds, (1...120).contains(seconds) else { usage() }
            request["seconds"] = .int64(seconds)
            timeout = Double(seconds) + 10
        case "pair", "remove":
            guard arguments.count >= 2, arguments.count <= (command == "pair" ? 3 : 2) else { usage() }
            request["address"] = .string(arguments[1])
            if arguments.count == 3 {
                guard let passkey = Int64(arguments[2]), (0..<1_000_000).contains(passkey) else { usage() }
                request["passkey"] = .int64(passkey)
            }
            if command == "pair" { timeout = 90 }
        case "list", "status": guard arguments.count == 1 else { usage() }
        default: usage()
        }
        exit(await LegacySession.send(request, timeout: timeout))
    }

    private static func usage() -> Never {
        print("usage: btutil scan [seconds] | pair <address> [passkey] | remove <address> | list | status")
        exit(2)
    }
}
