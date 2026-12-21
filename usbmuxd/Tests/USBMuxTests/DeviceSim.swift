import Dispatch
import Foundation
@testable import USBMuxCore

/// An in-memory ``USBMuxLink`` whose far end is a ``DeviceSim``.
final class FakeLink: USBMuxLink {
    var onReceive: ((Data) -> Void)?
    var onClose: (() -> Void)?
    var onSend: ((Data) -> Void)?
    private(set) var closed = false

    func send(_ data: Data) { onSend?(data) }
    func close() { closed = true }
    func unplug() { onClose?() }
}

/// A scripted device speaking the mux protocol, standing in for USB hardware.
///
/// Frames from the host are processed as soon as they are sent. Replies wait
/// in an outbox until ``flush()`` (or, with a `queue`, until the queue runs),
/// which keeps the host's call stack from re-entering itself.
final class DeviceSim {
    struct Conn {
        var hostPort: UInt16
        var devicePort: UInt16
        var sendNext: UInt32 = 0
        var receiveNext: UInt32 = 0
        var acknowledged: UInt32 = 0
        var hostWindow = 0
        var pendingEcho = Data()
    }

    let link = FakeLink()
    var version: MuxVersion
    var refusedPorts: Set<UInt16> = []
    var echo = false
    var answersHandshake = true
    var maxSegment = 8192
    var queue: DispatchQueue?

    private(set) var conns: [UInt16: Conn] = [:]
    private(set) var received: [UInt16: Data] = [:]
    private(set) var resets: [UInt16] = []
    private(set) var violations = 0
    private(set) var sawSetup = false
    private(set) var hostFrames: [MuxFrame] = []
    private var parser = MuxFrameParser()
    private var outbox: [Data] = []
    private let lock = NSLock()
    private var transmitCount: UInt16 = 0

    init(version: MuxVersion = .v2) {
        self.version = version
        link.onSend = { [weak self] data in self?.hostSent(data) }
    }

    // MARK: Host to device

    private func hostSent(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        parser.append(data)
        while let frame = try? parser.next() {
            hostFrames.append(frame)
            switch frame.protocolID {
            case MuxProtocol.version:
                guard answersHandshake else { continue }
                var reply = ByteWriter()
                reply.bigEndian(version.rawValue)
                reply.bigEndian(UInt32(0))
                reply.bigEndian(UInt32(0))
                enqueue(MuxFrame(protocolID: MuxProtocol.version, payload: reply.data), shortHeader: true)
                parser.version = version
            case MuxProtocol.setup: sawSetup = true
            case MuxProtocol.tcp:
                if let segment = MuxSegment(decoding: frame.payload) { handle(segment) }
            default: break
            }
        }
    }

    private func handle(_ segment: MuxSegment) {
        let host = segment.sourcePort
        let window = Int(segment.window) << version.windowShift
        if segment.flags.contains(.syn) {
            if refusedPorts.contains(segment.destinationPort) {
                send(MuxSegment(sourcePort: segment.destinationPort, destinationPort: host, sequence: 0, acknowledgement: 0,
                                flags: [.rst, .ack], window: 0))
                return
            }
            var conn = Conn(hostPort: host, devicePort: segment.destinationPort)
            conn.hostWindow = window
            conns[host] = conn
            send(MuxSegment(sourcePort: conn.devicePort, destinationPort: host, sequence: 0, acknowledgement: 0,
                            flags: [.syn, .ack], window: .max))
            return
        }
        guard var conn = conns[host] else { return }
        if segment.flags.contains(.rst) {
            resets.append(host)
            conns[host] = nil
            return
        }
        if segment.flags.contains(.ack) {
            conn.acknowledged = segment.acknowledgement
            conn.hostWindow = window
        }
        if !segment.payload.isEmpty {
            if segment.sequence != conn.receiveNext { violations += 1 }
            conn.receiveNext = segment.sequence &+ UInt32(segment.payload.count)
            received[host, default: Data()].append(segment.payload)
            if echo { conn.pendingEcho.append(segment.payload) }
            conns[host] = conn
            send(MuxSegment(sourcePort: conn.devicePort, destinationPort: host, sequence: conn.sendNext,
                            acknowledgement: conn.receiveNext, flags: .ack, window: .max))
        }
        conns[host] = conn
        pumpEcho(host)
    }

    private func pumpEcho(_ host: UInt16) {
        guard var conn = conns[host] else { return }
        while !conn.pendingEcho.isEmpty {
            let room = conn.hostWindow - Int(conn.sendNext &- conn.acknowledged)
            let size = min(maxSegment, conn.pendingEcho.count, room)
            guard size > 0 else { break }
            let chunk = Data(conn.pendingEcho.prefix(size))
            conn.pendingEcho = Data(conn.pendingEcho.dropFirst(size))
            send(MuxSegment(sourcePort: conn.devicePort, destinationPort: host, sequence: conn.sendNext,
                            acknowledgement: conn.receiveNext, flags: .ack, window: .max, payload: chunk))
            conn.sendNext &+= UInt32(size)
        }
        conns[host] = conn
    }

    // MARK: Device to host

    private func send(_ segment: MuxSegment) {
        enqueue(MuxFrame(protocolID: MuxProtocol.tcp, payload: segment.encoded()), shortHeader: false)
    }

    private func enqueue(_ frame: MuxFrame, shortHeader: Bool) {
        var frame = frame
        frame.sequence = transmitCount
        transmitCount &+= 1
        outbox.append(frame.encoded(version: shortHeader ? .v1 : version))
        if let queue { queue.async { [self] in flush() } }
    }

    /// Delivers every pending reply to the host.
    func flush() {
        lock.lock()
        let pending = outbox
        outbox = []
        lock.unlock()
        for data in pending { link.onReceive?(data) }
    }

    /// Sends bytes on an established connection, as the device application would.
    func sendData(toHostPort host: UInt16, _ bytes: Data) {
        lock.lock(); defer { lock.unlock() }
        guard var conn = conns[host] else { return }
        send(MuxSegment(sourcePort: conn.devicePort, destinationPort: host, sequence: conn.sendNext,
                        acknowledgement: conn.receiveNext, flags: .ack, window: .max, payload: bytes))
        conn.sendNext &+= UInt32(bytes.count)
        conns[host] = conn
    }

    /// Sends an arbitrary segment, for malformed-traffic tests.
    func sendRaw(_ segment: MuxSegment) {
        lock.lock(); defer { lock.unlock() }
        send(segment)
    }

    /// Resets the connection from the device side.
    func reset(hostPort host: UInt16) {
        lock.lock(); defer { lock.unlock() }
        guard let conn = conns[host] else { return }
        send(MuxSegment(sourcePort: conn.devicePort, destinationPort: host, sequence: conn.sendNext,
                        acknowledgement: conn.receiveNext, flags: [.rst, .ack], window: 0))
        conns[host] = nil
    }

    /// Host ports with an open connection.
    var openHostPorts: [UInt16] {
        lock.lock(); defer { lock.unlock() }
        return conns.keys.sorted()
    }

    func receivedBytes(hostPort: UInt16) -> Data {
        lock.lock(); defer { lock.unlock() }
        return received[hostPort] ?? Data()
    }
}
