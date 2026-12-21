import Foundation

/// The daemon's view of one accepted client connection.
public protocol ClientChannel: AnyObject {
    /// Process identifier of the peer, or zero when unknown.
    var processID: Int { get }
    /// Writes bytes to the client; `completion` runs once they have left the daemon's buffers.
    func send(_ data: Data, completion: (() -> Void)?)
    /// Stops or resumes delivery of client bytes, to push back on a fast sender.
    func setReadingPaused(_ paused: Bool)
    /// Closes the connection.
    func close()
}

/// State machine for one client: packet requests first, then optionally a raw
/// tunnel to a device port.
public final class ClientSession {
    private enum Mode {
        case packets
        case connecting(MuxConnection, tag: UInt32, version: UInt32)
        case tunnel(MuxConnection)
        case closed
    }

    /// Client sends beyond this many bytes waiting for the device pause reading.
    static let pauseThreshold = 256 * 1024

    private weak var daemon: USBMuxDaemon!
    private let channel: ClientChannel
    private var parser = ClientPacketParser()
    private var mode = Mode.packets
    private var early = Data()
    private var paused = false

    /// Sequence number the daemon gave this client, used in listener names.
    public let number: Int
    /// Metadata from the client's Listen request, when it made one.
    public private(set) var listenerInfo: ClientInfo?
    /// Header version of the client's last packet, which events mimic.
    private var dialect = ClientPacket.plistVersion

    init(daemon: USBMuxDaemon, channel: ClientChannel, number: Int) {
        self.daemon = daemon
        self.channel = channel
        self.number = number
    }

    /// Whether the client subscribed to device events.
    public var isListening: Bool { listenerInfo != nil }
    /// Process identifier of the peer.
    public var processID: Int { channel.processID }

    // MARK: Input

    /// Handles bytes read from the client.
    public func receive(_ data: Data) {
        switch mode {
        case .packets:
            parser.append(data)
            drain()
        case .connecting:
            early.append(data)
        case let .tunnel(connection):
            connection.write(data)
            applyBackPressure(connection)
        case .closed:
            break
        }
    }

    /// Handles the client closing its end.
    public func channelDidClose() {
        switch mode {
        case let .connecting(connection, _, _), let .tunnel(connection):
            mode = .closed
            connection.onEvent = nil
            connection.close()
        default:
            mode = .closed
        }
        daemon.sessionEnded(self)
    }

    private func drain() {
        while case .packets = mode {
            do {
                guard let packet = try parser.next() else { return }
                handle(packet)
            } catch {
                terminate()
                return
            }
        }
    }

    private func terminate() {
        mode = .closed
        channel.close()
        daemon.sessionEnded(self)
    }

    // MARK: Replies

    private func reply(_ code: ResultCode, to packet: ClientPacket) {
        if packet.version == ClientPacket.binaryVersion {
            var writer = ByteWriter(capacity: 4)
            writer.littleEndian(UInt32(code.rawValue))
            send(ClientPacket(version: packet.version, kind: ClientPacket.Kind.result, tag: packet.tag, payload: writer.data))
        } else {
            send(ClientPacket(version: packet.version, kind: ClientPacket.Kind.plist, tag: packet.tag, payload: ClientMessage.result(code)))
        }
    }

    private func reply(plist: [String: Any], to packet: ClientPacket) {
        send(ClientPacket(version: packet.version, kind: ClientPacket.Kind.plist, tag: packet.tag, payload: ClientMessage.plist(plist)))
    }

    private func send(_ packet: ClientPacket) { channel.send(packet.encoded(), completion: nil) }

    func deliver(attached device: AttachedDevice) {
        if dialect == ClientPacket.binaryVersion {
            send(ClientPacket(version: dialect, kind: ClientPacket.Kind.deviceAdd, tag: 0, payload: ClientMessage.binaryAttach(device)))
        } else {
            send(ClientPacket(version: dialect, kind: ClientPacket.Kind.plist, tag: 0,
                              payload: ClientMessage.plist(ClientMessage.attachedDictionary(device))))
        }
    }

    func deliver(detached id: Int) {
        if dialect == ClientPacket.binaryVersion {
            var writer = ByteWriter(capacity: 4)
            writer.littleEndian(UInt32(id))
            send(ClientPacket(version: dialect, kind: ClientPacket.Kind.deviceRemove, tag: 0, payload: writer.data))
        } else {
            send(ClientPacket(version: dialect, kind: ClientPacket.Kind.plist, tag: 0, payload: ClientMessage.detached(deviceID: id)))
        }
    }

    func deliver(paired id: Int) {
        if dialect == ClientPacket.binaryVersion {
            var writer = ByteWriter(capacity: 4)
            writer.littleEndian(UInt32(id))
            send(ClientPacket(version: dialect, kind: ClientPacket.Kind.devicePaired, tag: 0, payload: writer.data))
        } else {
            send(ClientPacket(version: dialect, kind: ClientPacket.Kind.plist, tag: 0, payload: ClientMessage.paired(deviceID: id)))
        }
    }

    // MARK: Requests

    private func handle(_ packet: ClientPacket) {
        guard packet.version == ClientPacket.binaryVersion || packet.version == ClientPacket.plistVersion else {
            return reply(.badVersion, to: packet)
        }
        dialect = packet.version
        let request: ClientRequest
        if packet.version == ClientPacket.binaryVersion {
            switch packet.kind {
            case ClientPacket.Kind.listen: request = .listen(ClientInfo())
            case ClientPacket.Kind.connect:
                guard let decoded = ClientMessage.decodeBinaryConnect(packet.payload) else { return reply(.malformedRequest, to: packet) }
                request = decoded
            default: return reply(.badCommand, to: packet)
            }
        } else {
            guard packet.kind == ClientPacket.Kind.plist, let decoded = try? ClientMessage.decodeRequest(plist: packet.payload) else {
                return reply(.badCommand, to: packet)
            }
            request = decoded
        }
        perform(request, packet: packet)
    }

    private func perform(_ request: ClientRequest, packet: ClientPacket) {
        switch request {
        case let .listen(info):
            reply(.ok, to: packet)
            listenerInfo = info
            for device in daemon.attachedDevices { deliver(attached: device) }
        case .listDevices:
            reply(plist: ["DeviceList": daemon.attachedDevices.map(ClientMessage.attachedDictionary)], to: packet)
        case .listListeners:
            reply(plist: ["ListenerList": daemon.listenerDescriptions()], to: packet)
        case .readBUID:
            guard let buid = try? daemon.store.buid() else { return reply(.invalidArgument, to: packet) }
            reply(plist: ["BUID": buid], to: packet)
        case let .connect(deviceID, port):
            connect(deviceID: deviceID, port: port, packet: packet)
        case let .readPairRecord(id):
            guard let id else { return reply(.invalidArgument, to: packet) }
            do {
                guard let data = try daemon.store.read(id) else { return reply(.badDevice, to: packet) }
                reply(plist: ["PairRecordData": data], to: packet)
            } catch { reply(.invalidArgument, to: packet) }
        case let .savePairRecord(id, data, deviceID):
            guard let id, let data, (try? daemon.store.save(id, data: data)) != nil else { return reply(.invalidArgument, to: packet) }
            reply(.ok, to: packet)
            if let deviceID, daemon.device(withID: deviceID) != nil { daemon.broadcast(paired: deviceID) }
        case let .deletePairRecord(id):
            guard let id else { return reply(.invalidArgument, to: packet) }
            do {
                reply(try daemon.store.delete(id) ? .ok : .badDevice, to: packet)
            } catch { reply(.invalidArgument, to: packet) }
        case .unsupported:
            reply(.badCommand, to: packet)
        }
    }

    private func connect(deviceID: Int?, port: UInt16?, packet: ClientPacket) {
        guard let deviceID, let port else { return reply(.malformedRequest, to: packet) }
        guard let connection = daemon.openConnection(deviceID: deviceID, port: port) else { return reply(.badDevice, to: packet) }
        // Bytes after the request in the same read already belong to the tunnel.
        early = parser.takeRemaining()
        mode = .connecting(connection, tag: packet.tag, version: packet.version)
        connection.onEvent = { [weak self] event in self?.connectionEvent(event) }
        connection.onDrain = { [weak self] in
            guard let self, self.paused else { return }
            self.paused = false
            self.channel.setReadingPaused(false)
        }
    }

    private func connectionEvent(_ event: MuxStream.Event) {
        switch (mode, event) {
        case let (.connecting(connection, tag, version), .established):
            mode = .tunnel(connection)
            send(ClientPacket(version: version, kind: version == 0 ? ClientPacket.Kind.result : ClientPacket.Kind.plist,
                              tag: tag, payload: version == 0 ? Data([0, 0, 0, 0]) : ClientMessage.result(.ok)))
            if !early.isEmpty {
                connection.write(early)
                early = Data()
            }
            applyBackPressure(connection)
        case let (.connecting(_, tag, version), .closed(reason)):
            let code: ResultCode = reason == .refused ? .connectionRefused : .badDevice
            let packet = ClientPacket(version: version, kind: version == 0 ? ClientPacket.Kind.result : ClientPacket.Kind.plist, tag: tag)
            reply(code, to: packet)
            terminate()
        case let (.tunnel(connection), .data(bytes)):
            channel.send(bytes) { [weak connection] in connection?.consumed(bytes.count) }
        case (.tunnel, .closed):
            terminate()
        default:
            break
        }
    }

    private func applyBackPressure(_ connection: MuxConnection) {
        if connection.queuedByteCount > Self.pauseThreshold, !paused {
            paused = true
            channel.setReadingPaused(true)
        }
    }
}
