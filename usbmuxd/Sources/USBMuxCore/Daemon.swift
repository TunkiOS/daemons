import Foundation

/// The transport-independent heart of the daemon: it owns attached devices,
/// client sessions and the pair record store.
///
/// Not thread-safe. Every call, including channel and link callbacks, must
/// happen on one serial queue chosen by the host.
public final class USBMuxDaemon {
    private struct Entry {
        var device: AttachedDevice
        var mux: DeviceMux
    }

    /// Pair records and the system BUID.
    public let store: PairRecordStore

    private var entries: [Int: Entry] = [:]
    private var negotiating: [ObjectIdentifier: DeviceMux] = [:]
    private var sessions: [ObjectIdentifier: ClientSession] = [:]
    private var nextDeviceID = 1
    private var nextClientNumber = 1

    /// Creates a daemon with no devices and no clients.
    public init(store: PairRecordStore) { self.store = store }

    /// Devices that finished the handshake, ordered by identifier.
    public var attachedDevices: [AttachedDevice] {
        entries.values.map(\.device).sorted { $0.id < $1.id }
    }

    /// Number of connected clients.
    public var clientCount: Int { sessions.count }

    /// Looks up an attached device.
    public func device(withID id: Int) -> AttachedDevice? { entries[id]?.device }

    /// Starts talking to a newly discovered device; clients see it once the
    /// version handshake succeeds.
    public func attach(_ found: USBAttachedDevice) {
        let mux = DeviceMux(link: found.link)
        let key = ObjectIdentifier(mux)
        negotiating[key] = mux
        var assigned: Int?
        mux.onReady = { [weak self, weak mux] in
            guard let self, let mux else { return }
            negotiating[key] = nil
            let id = nextDeviceID
            nextDeviceID += 1
            assigned = id
            let device = AttachedDevice(id: id, info: found.info)
            entries[id] = Entry(device: device, mux: mux)
            for session in sessions.values where session.isListening { session.deliver(attached: device) }
        }
        mux.onClose = { [weak self] in
            guard let self else { return }
            negotiating[key] = nil
            guard let id = assigned, entries.removeValue(forKey: id) != nil else { return }
            for session in sessions.values where session.isListening { session.deliver(detached: id) }
        }
        mux.start()
    }

    /// Registers a client connection and returns the session that serves it.
    @discardableResult
    public func accept(_ channel: ClientChannel) -> ClientSession {
        let session = ClientSession(daemon: self, channel: channel, number: nextClientNumber)
        nextClientNumber += 1
        sessions[ObjectIdentifier(session)] = session
        return session
    }

    /// Closes all device links; used when shutting down.
    public func shutdown() {
        for mux in Array(negotiating.values) + entries.values.map(\.mux) { mux.close() }
    }

    func sessionEnded(_ session: ClientSession) { sessions[ObjectIdentifier(session)] = nil }

    func openConnection(deviceID: Int, port: UInt16) -> MuxConnection? {
        entries[deviceID]?.mux.connect(port: port)
    }

    func broadcast(paired deviceID: Int) {
        for session in sessions.values where session.isListening { session.deliver(paired: deviceID) }
    }

    func listenerDescriptions() -> [[String: Any]] {
        sessions.values.filter(\.isListening).sorted { $0.number < $1.number }.map { session in
            let info = session.listenerInfo ?? ClientInfo()
            var entry: [String: Any] = [
                "Blacklisted": false,
                "ConnType": info.connectionType ?? 0,
                "ID String": "\(session.number)-\(info.programName)[\(session.processID)]",
                "ProcessID": session.processID,
                "ProgName": info.programName,
                "kLibUSBMuxVersion": info.libraryVersion
            ]
            if let bundle = info.bundleID { entry["BundleID"] = bundle }
            return entry
        }
    }
}
