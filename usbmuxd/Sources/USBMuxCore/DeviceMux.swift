import Foundation

/// One tunnel to a device port, as seen by the daemon.
public final class MuxConnection {
    /// Receives stream events: establishment, data and closure.
    public var onEvent: ((MuxStream.Event) -> Void)?
    /// Called when queued outbound bytes have dropped to zero after being non-zero.
    public var onDrain: (() -> Void)?

    fileprivate let stream: MuxStream
    fileprivate weak var mux: DeviceMux?

    fileprivate init(stream: MuxStream, mux: DeviceMux) {
        self.stream = stream
        self.mux = mux
    }

    /// Port on the device this connection targets.
    public var port: UInt16 { stream.remotePort }
    /// Bytes accepted by ``write(_:)`` that the device has not yet had room for.
    public var queuedByteCount: Int { stream.queuedByteCount }

    /// Sends bytes to the device, queueing what the device's window cannot take yet.
    public func write(_ data: Data) {
        mux?.transmit(stream.write(data), for: stream)
    }

    /// Tells the stream that the user has finished with `count` received bytes,
    /// letting the device send more.
    public func consumed(_ count: Int) {
        mux?.transmit(stream.consumed(count), for: stream)
    }

    /// Resets the stream and tells the device.
    public func close() {
        mux?.finish(stream, stream.reset())
    }
}

/// Speaks the device-side mux protocol over a ``USBMuxLink``: the version
/// handshake, framing, and any number of multiplexed streams.
public final class DeviceMux {
    /// Progress of the connection to the device.
    public enum State: Equatable {
        /// Waiting for the device's version reply.
        case handshaking
        /// Streams may be opened.
        case ready
        /// The link failed or the handshake was rejected.
        case closed
    }

    /// Called once when the handshake succeeds.
    public var onReady: (() -> Void)?
    /// Called once when the mux stops working, whatever the reason.
    public var onClose: (() -> Void)?
    /// Current state.
    public private(set) var state: State = .handshaking
    /// Framing revision in use; meaningful once ``state`` is `ready`.
    public private(set) var version: MuxVersion = .v1

    private let link: USBMuxLink
    private var parser = MuxFrameParser()
    private var streams: [UInt16: (stream: MuxStream, connection: MuxConnection)] = [:]
    private var nextPort: UInt16 = 1
    private var transmitCount: UInt16 = 0
    private var lastReceived: UInt16 = 0
    private var sending = false

    /// Bytes each stream can buffer from the device before it must wait.
    public var streamReceiveCapacity = 131_072

    /// Wraps a link; call ``start()`` to begin the handshake.
    public init(link: USBMuxLink) {
        self.link = link
        link.onReceive = { [weak self] data in self?.receive(data) }
        link.onClose = { [weak self] in self?.fail() }
    }

    /// Sends the version proposal (major 2, minor 0).
    public func start() {
        var proposal = ByteWriter(capacity: 12)
        proposal.bigEndian(UInt32(2))
        proposal.bigEndian(UInt32(0))
        proposal.bigEndian(UInt32(0))
        link.send(MuxFrame(protocolID: MuxProtocol.version, payload: proposal.data).encoded(version: .v1))
    }

    /// Opens a stream to `port` on the device, or returns `nil` when not ready.
    public func connect(port: UInt16) -> MuxConnection? {
        guard state == .ready else { return nil }
        var local = nextPort
        var attempts = 0
        while streams[local] != nil || local == 0 {
            local = local &+ 1
            attempts += 1
            if attempts > Int(UInt16.max) { return nil }
        }
        nextPort = local &+ 1
        let capacity = version == .v1 ? min(streamReceiveCapacity, Int(UInt16.max)) : streamReceiveCapacity
        let stream = MuxStream(localPort: local, remotePort: port, receiveCapacity: capacity)
        let connection = MuxConnection(stream: stream, mux: self)
        streams[local] = (stream, connection)
        transmit([stream.open()], for: stream)
        return connection
    }

    /// Resets every stream and releases the link.
    public func close() {
        guard state != .closed else { return }
        link.close()
        fail()
    }

    private func fail() {
        guard state != .closed else { return }
        state = .closed
        link.onReceive = nil
        link.onClose = nil
        let open = streams.values
        streams = [:]
        for entry in open {
            let output = entry.stream.deviceLost()
            for event in output.events { entry.connection.onEvent?(event) }
        }
        onClose?()
    }

    fileprivate func transmit(_ segments: [MuxSegment], for stream: MuxStream) {
        guard state != .closed else { return }
        for var segment in segments {
            segment.window = UInt16(clamping: stream.advertisedWindowBytes >> version.windowShift)
            sendFrame(MuxFrame(protocolID: MuxProtocol.tcp, payload: segment.encoded()))
        }
    }

    fileprivate func finish(_ stream: MuxStream, _ output: MuxStream.Output) {
        let entry = streams[stream.localPort]
        transmit(output.segments, for: stream)
        if output.events.contains(where: { if case .closed = $0 { return true } else { return false } }) {
            streams[stream.localPort] = nil
        }
        for event in output.events { entry?.connection.onEvent?(event) }
    }

    private func sendFrame(_ frame: MuxFrame) {
        var frame = frame
        frame.sequence = transmitCount
        frame.acknowledgement = lastReceived
        transmitCount &+= 1
        link.send(frame.encoded(version: version))
    }

    private func receive(_ data: Data) {
        guard state != .closed else { return }
        parser.append(data)
        do {
            while state != .closed, let frame = try parser.next() {
                handle(frame)
            }
        } catch {
            close()
        }
    }

    private func handle(_ frame: MuxFrame) {
        switch (state, frame.protocolID) {
        case (.handshaking, MuxProtocol.version):
            guard frame.payload.count >= 4 else { return close() }
            var reader = ByteReader(frame.payload)
            guard let negotiated = MuxVersion(rawValue: reader.bigEndianUInt32()) else { return close() }
            version = negotiated
            parser.version = negotiated
            state = .ready
            if negotiated == .v2 { sendFrame(MuxFrame(protocolID: MuxProtocol.setup, payload: Data([0x07]))) }
            onReady?()
        case (.ready, MuxProtocol.tcp):
            lastReceived = frame.sequence
            guard let segment = MuxSegment(decoding: frame.payload),
                  let entry = streams[segment.destinationPort], entry.stream.remotePort == segment.sourcePort else { return }
            let window = Int(segment.window) << version.windowShift
            let queuedBefore = entry.stream.queuedByteCount
            finish(entry.stream, entry.stream.receive(segment, peerWindowBytes: window))
            // Output queued behind a full window may have drained.
            if queuedBefore > 0, entry.stream.queuedByteCount == 0, entry.stream.state == .established {
                entry.connection.onDrain?()
            }
        default:
            break // Control text and unknown protocols carry nothing the daemon needs.
        }
    }
}
