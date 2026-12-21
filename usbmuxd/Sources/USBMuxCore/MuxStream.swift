import Foundation

/// The host side of one TCP-like stream to a port on the device.
///
/// This is a pure state machine: callers feed it received segments and write
/// requests, and it returns the segments to transmit plus events for the
/// layer above. Sequence numbers count payload bytes only; SYN and RST do not
/// consume sequence space. The transport is reliable and ordered, so nothing
/// is retransmitted and a segment that does not continue the byte stream
/// resets the stream.
public final class MuxStream {
    /// Lifecycle of the stream.
    public enum State: Equatable {
        /// SYN sent, waiting for the device to accept or refuse.
        case synSent
        /// Both directions are open.
        case established
        /// Finished; see the close reason delivered with the event.
        case closed
    }

    /// Why a stream ended.
    public enum CloseReason: Equatable {
        /// The host closed it.
        case local
        /// The device refused the connection.
        case refused
        /// The device reset an established stream.
        case reset
        /// A segment broke the stream rules and the host reset it.
        case protocolError
        /// The device went away.
        case deviceLost
    }

    /// Something the layer above should react to.
    public enum Event: Equatable {
        /// The device accepted the connection.
        case established
        /// Bytes arrived from the device.
        case data(Data)
        /// The stream ended.
        case closed(CloseReason)
    }

    /// Segments to transmit and events to deliver after an input.
    public struct Output: Equatable {
        /// Segments for the device, in order.
        public var segments: [MuxSegment] = []
        /// Events for the stream's user, in order.
        public var events: [Event] = []
        /// Creates an empty output.
        public init() {}
    }

    /// Port on the host side of the stream.
    public let localPort: UInt16
    /// Port on the device.
    public let remotePort: UInt16
    /// Current lifecycle state.
    public private(set) var state: State = .synSent
    /// Bytes the host can buffer before the device must wait.
    public let receiveCapacity: Int
    /// Largest payload placed in one segment.
    public let maximumSegmentSize: Int

    private var sendNext: UInt32 = 0
    private var sendUnacknowledged: UInt32 = 0
    private var receiveNext: UInt32 = 0
    private var peerWindow = 0
    private var delivered = 0
    private var lastAdvertised = 0
    private var queued = Data()

    /// Bytes accepted from the user but not yet put on the wire.
    public var queuedByteCount: Int { queued.count }
    /// Bytes sent and not yet acknowledged.
    public var inFlightByteCount: Int { Int(sendNext &- sendUnacknowledged) }
    /// Bytes handed to the user and not yet reported consumed.
    public var unconsumedByteCount: Int { delivered }

    /// Creates a stream; call ``open()`` to produce the SYN.
    public init(localPort: UInt16, remotePort: UInt16, receiveCapacity: Int = 131_072, maximumSegmentSize: Int = 16_384) {
        self.localPort = localPort
        self.remotePort = remotePort
        self.receiveCapacity = receiveCapacity
        self.maximumSegmentSize = maximumSegmentSize
        lastAdvertised = receiveCapacity
    }

    private var advertisedWindow: Int { max(0, receiveCapacity - delivered) }

    private func segment(_ flags: MuxSegment.Flags, payload: Data = Data()) -> MuxSegment {
        MuxSegment(sourcePort: localPort, destinationPort: remotePort, sequence: sendNext,
                   acknowledgement: receiveNext, flags: flags, window: 0, payload: payload)
    }

    /// The connection request.
    ///
    /// Outgoing segments leave the `window` field zero: windows are tracked in
    /// bytes, and the mux layer fills the field using
    /// ``advertisedWindowBytes`` and the negotiated scale when it transmits.
    public func open() -> MuxSegment { segment(.syn) }

    /// Receive window to announce, in bytes.
    public var advertisedWindowBytes: Int { advertisedWindow }

    private func acknowledgement() -> MuxSegment {
        lastAdvertised = advertisedWindow
        return segment(.ack)
    }

    private func close(_ reason: CloseReason, reset: Bool, into output: inout Output) {
        guard state != .closed else { return }
        state = .closed
        queued = Data()
        if reset { output.segments.append(segment([.rst, .ack])) }
        output.events.append(.closed(reason))
    }

    /// Whether `value` lies in the closed range `[low, high]` of wrapping sequence space.
    private func within(_ value: UInt32, _ low: UInt32, _ high: UInt32) -> Bool {
        value &- low <= high &- low
    }

    /// Processes a segment from the device.
    ///
    /// `peerWindowBytes` is the segment's window already scaled to bytes.
    public func receive(_ incoming: MuxSegment, peerWindowBytes: Int) -> Output {
        var output = Output()
        switch state {
        case .closed:
            return output
        case .synSent:
            if incoming.flags.contains(.rst) {
                close(.refused, reset: false, into: &output)
            } else if incoming.flags.isSuperset(of: [.syn, .ack]) {
                state = .established
                peerWindow = peerWindowBytes
                output.events.append(.established)
                output.segments.append(acknowledgement())
                output.segments += transmit()
            } else {
                close(.protocolError, reset: true, into: &output)
            }
        case .established:
            if incoming.flags.contains(.rst) {
                close(.reset, reset: false, into: &output)
                return output
            }
            guard !incoming.flags.contains(.syn) else {
                close(.protocolError, reset: true, into: &output)
                return output
            }
            if incoming.flags.contains(.ack) {
                guard within(incoming.acknowledgement, sendUnacknowledged, sendNext) else {
                    close(.protocolError, reset: true, into: &output)
                    return output
                }
                sendUnacknowledged = incoming.acknowledgement
                peerWindow = peerWindowBytes
            }
            if !incoming.payload.isEmpty {
                let count = incoming.payload.count
                if incoming.sequence != receiveNext {
                    // A repeated byte range is dropped; a gap breaks the stream.
                    if incoming.sequence &+ UInt32(count) <= receiveNext, receiveNext &- incoming.sequence < 1 << 31 {
                        output.segments.append(acknowledgement())
                        return output
                    }
                    close(.protocolError, reset: true, into: &output)
                    return output
                }
                guard count <= advertisedWindow else {
                    close(.protocolError, reset: true, into: &output)
                    return output
                }
                receiveNext &+= UInt32(count)
                delivered += count
                output.events.append(.data(incoming.payload))
                output.segments.append(acknowledgement())
            }
            output.segments += transmit()
        }
        return output
    }

    /// Queues bytes for the device and returns the segments that fit the peer's window.
    public func write(_ data: Data) -> [MuxSegment] {
        guard state != .closed, !data.isEmpty else { return [] }
        queued.append(data)
        return state == .established ? transmit() : []
    }

    private func transmit() -> [MuxSegment] {
        var segments: [MuxSegment] = []
        while !queued.isEmpty {
            let room = peerWindow - inFlightByteCount
            let size = min(maximumSegmentSize, queued.count, room)
            guard size > 0 else { break }
            let chunk = Data(queued.prefix(size))
            queued = Data(queued.dropFirst(size))
            segments.append(segment(.ack, payload: chunk))
            sendNext &+= UInt32(size)
            lastAdvertised = advertisedWindow
        }
        return segments
    }

    /// Reports that the user has finished with `count` delivered bytes,
    /// returning a window update when enough space has opened up.
    public func consumed(_ count: Int) -> [MuxSegment] {
        delivered = max(0, delivered - count)
        guard state == .established, advertisedWindow - lastAdvertised >= receiveCapacity / 2 else { return [] }
        return [acknowledgement()]
    }

    /// Abandons the stream from the host side.
    public func reset() -> Output {
        var output = Output()
        close(.local, reset: true, into: &output)
        return output
    }

    /// Ends the stream because the device disappeared; nothing is transmitted.
    public func deviceLost() -> Output {
        var output = Output()
        close(.deviceLost, reset: false, into: &output)
        return output
    }
}
