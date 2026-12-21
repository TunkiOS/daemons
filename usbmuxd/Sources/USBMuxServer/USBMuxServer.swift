import Dispatch
import Foundation
import USBMuxCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Failures starting the listening socket.
public enum USBMuxServerError: Error, Equatable {
    /// The path does not fit in a unix socket address.
    case pathTooLong(String)
    /// A system call failed with this `errno`.
    case system(call: String, errno: Int32)
}

/// Hosts a ``USBMuxDaemon`` behind a unix-domain stream socket.
///
/// All daemon work happens on `queue`, which callers also use to feed devices
/// into the daemon.
public final class USBMuxServer {
    /// Serial queue that serializes all access to the daemon.
    public let queue: DispatchQueue
    /// The core being served.
    public let daemon: USBMuxDaemon
    /// Filesystem path of the listening socket.
    public let socketPath: String
    /// Permission bits applied to the socket file.
    public let socketMode: mode_t

    private var listener: DispatchSourceRead?

    /// Creates a server; call ``start()`` to begin accepting clients.
    public init(daemon: USBMuxDaemon, socketPath: String, socketMode: mode_t = 0o666,
                queue: DispatchQueue = DispatchQueue(label: "org.pureswift.usbmuxd")) {
        self.daemon = daemon
        self.socketPath = socketPath
        self.socketMode = socketMode
        self.queue = queue
    }

    /// Replaces any stale socket file at the path, binds, and starts accepting.
    public func start() throws {
        var address = sockaddr_un()
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard socketPath.utf8.count < capacity else { throw USBMuxServerError.pathTooLong(socketPath) }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw USBMuxServerError.system(call: "socket", errno: errno) }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: Array(socketPath.utf8) + [0])
        }
        unlink(socketPath)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0 else {
            let code = errno
            close(descriptor)
            throw USBMuxServerError.system(call: "bind", errno: code)
        }
        chmod(socketPath, socketMode)
        guard listen(descriptor, 64) == 0 else {
            let code = errno
            close(descriptor)
            throw USBMuxServerError.system(call: "listen", errno: code)
        }
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptClients(on: descriptor) }
        source.setCancelHandler { close(descriptor) }
        listener = source
        source.resume()
    }

    private func acceptClients(on descriptor: Int32) {
        while true {
            let client = accept(descriptor, nil, nil)
            guard client >= 0 else { return }
            let channel = SocketChannel(descriptor: client, queue: queue)
            channel.session = daemon.accept(channel)
        }
    }

    /// Stops accepting, removes the socket file, and shuts the daemon's device links.
    public func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            unlink(socketPath)
            daemon.shutdown()
        }
    }
}
