import Dispatch
import Foundation
import USBMuxCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

private func closeDescriptor(_ descriptor: Int32) { _ = close(descriptor) }

/// A connected, non-blocking unix socket serving one ``ClientSession``.
///
/// All methods run on the server's queue.
final class SocketChannel: ClientChannel {
    private let descriptor: Int32
    private let queue: DispatchQueue
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var readSuspended = false
    private var writeSuspended = true
    private var pending: [(data: Data, completion: (() -> Void)?)] = []
    private var pendingOffset = 0
    private var closing = false
    private var finished = false
    weak var session: ClientSession?
    let processID: Int

    init(descriptor: Int32, queue: DispatchQueue) {
        self.descriptor = descriptor
        self.queue = queue
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        var one: Int32 = 1
        #if canImport(Darwin)
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var pid: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        // SOL_LOCAL (0), LOCAL_PEERPID (2)
        processID = getsockopt(descriptor, 0, 2, &pid, &length) == 0 ? Int(pid) : 0
        #else
        processID = 0
        #endif
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.readable() }
        readSource = source
        source.resume()
    }

    private func readable() {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        let count = read(descriptor, &buffer, buffer.count)
        if count > 0 {
            session?.receive(Data(buffer[0..<count]))
        } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
            peerClosed()
        }
    }

    private func peerClosed() {
        let owner = session
        finish()
        owner?.channelDidClose()
    }

    func send(_ data: Data, completion: (() -> Void)?) {
        guard !finished, !data.isEmpty else { completion?(); return }
        pending.append((data, completion))
        flush()
    }

    private func flush() {
        while let first = pending.first {
            let written = first.data.withUnsafeBytes { raw in
                write(descriptor, raw.baseAddress!.advanced(by: pendingOffset), first.data.count - pendingOffset)
            }
            if written < 0 {
                if errno == EAGAIN || errno == EINTR { return armWriter() }
                return peerClosed()
            }
            pendingOffset += written
            if pendingOffset < first.data.count { return armWriter() }
            pending.removeFirst()
            pendingOffset = 0
            first.completion?()
        }
        if closing { finish() }
    }

    private func armWriter() {
        if writeSource == nil {
            let source = DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: queue)
            source.setEventHandler { [weak self] in self?.flush() }
            writeSource = source
        }
        if writeSuspended {
            writeSuspended = false
            writeSource?.resume()
        }
    }

    func setReadingPaused(_ paused: Bool) {
        guard !finished, paused != readSuspended else { return }
        readSuspended = paused
        if paused { readSource?.suspend() } else { readSource?.resume() }
    }

    /// Stops reading and closes once queued output has been written.
    func close() {
        guard !finished else { return }
        closing = true
        if pending.isEmpty { finish() } else { setReadingPaused(true) }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        let fd = descriptor
        if let source = readSource {
            if readSuspended { source.resume() }
            source.setCancelHandler { closeDescriptor(fd) }
            source.cancel()
        } else {
            closeDescriptor(fd)
        }
        if let source = writeSource {
            if writeSuspended { source.resume() }
            source.cancel()
        }
        readSource = nil
        writeSource = nil
        pending.removeAll()
    }
}
