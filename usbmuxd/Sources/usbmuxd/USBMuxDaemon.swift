import Dispatch
import Foundation
import USBMuxCore
import USBMuxServer
import USBMuxTransportDarwin

/// Command line entry point of the USB multiplexing daemon.
@main
struct USBMuxDaemonMain {
    static let usage = """
        usage: usbmuxd [--socket PATH] [--lockdown-dir PATH] [--no-usb] [--foreground]

          --socket PATH        client socket (default $USBMUXD_SOCKET or /var/run/usbmuxd)
          --lockdown-dir PATH  pair record directory (default $USBMUXD_LOCKDOWN_DIR or /var/db/lockdown)
          --no-usb             serve clients without watching USB, for testing
          --foreground         accepted for compatibility; the daemon never detaches
        """

    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(EXIT_FAILURE)
    }

    static func main() {
        let environment = ProcessInfo.processInfo.environment
        var socketPath = environment["USBMUXD_SOCKET"] ?? "/var/run/usbmuxd"
        var lockdown = environment["USBMUXD_LOCKDOWN_DIR"] ?? "/var/db/lockdown"
        var watchUSB = true
        var arguments = CommandLine.arguments.dropFirst()
        while let argument = arguments.popFirst() {
            switch argument {
            case "--socket":
                guard let value = arguments.popFirst() else { fail(usage) }
                socketPath = value
            case "--lockdown-dir":
                guard let value = arguments.popFirst() else { fail(usage) }
                lockdown = value
            case "--no-usb": watchUSB = false
            case "--foreground", "-f": break
            case "--help", "-h":
                print(usage)
                exit(EXIT_SUCCESS)
            default: fail("unknown argument \(argument)\n" + usage)
            }
        }

        let daemon = USBMuxDaemon(store: PairRecordStore(directory: URL(fileURLWithPath: lockdown)))
        let server = USBMuxServer(daemon: daemon, socketPath: socketPath)
        do {
            try server.start()
        } catch {
            fail("usbmuxd: cannot listen on \(socketPath): \(error)")
        }

        let provider = DarwinUSBProvider(queue: server.queue)
        if watchUSB {
            server.queue.async {
                do {
                    try provider.start { daemon.attach($0) }
                } catch {
                    FileHandle.standardError.write(Data("usbmuxd: USB monitoring unavailable: \(error)\n".utf8))
                }
            }
        }

        var sources: [DispatchSourceSignal] = []
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler {
                provider.stop()
                server.stop()
                exit(EXIT_SUCCESS)
            }
            source.resume()
            sources.append(source)
        }
        dispatchMain()
    }
}
