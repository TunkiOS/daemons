import Foundation

/// Numeric status carried by a result message.
public enum ResultCode: Int, Sendable {
    /// The request succeeded.
    case ok = 0
    /// The request type is not understood.
    case badCommand = 1
    /// No such device, or no such record for the device.
    case badDevice = 2
    /// The device refused the connection.
    case connectionRefused = 3
    /// A required field is missing from the request.
    case malformedRequest = 5
    /// The header version is not supported.
    case badVersion = 6
    /// An argument has an unusable value.
    case invalidArgument = 22
}

/// Who is on the other end of a client socket.
public struct ClientInfo: Equatable, Sendable {
    /// Name the client gave itself.
    public var programName: String
    /// Free-form client library version string.
    public var clientVersion: String
    /// Client library protocol revision.
    public var libraryVersion: Int
    /// Bundle identifier, when supplied.
    public var bundleID: String?
    /// Requested transport filter, if any.
    public var connectionType: Int?

    /// Creates client metadata.
    public init(programName: String = "", clientVersion: String = "", libraryVersion: Int = 0, bundleID: String? = nil, connectionType: Int? = nil) {
        self.programName = programName
        self.clientVersion = clientVersion
        self.libraryVersion = libraryVersion
        self.bundleID = bundleID
        self.connectionType = connectionType
    }
}

/// A decoded client request.
public enum ClientRequest: Equatable, Sendable {
    /// Subscribe to attach, detach and pairing events.
    case listen(ClientInfo)
    /// One-shot snapshot of attached devices.
    case listDevices
    /// Snapshot of connected listeners.
    case listListeners
    /// Fetch the system's backup unique identifier.
    case readBUID
    /// Open a tunnel to a device port; `port` is in host byte order.
    case connect(deviceID: Int?, port: UInt16?)
    /// Read a stored pair record.
    case readPairRecord(id: String?)
    /// Store a pair record, optionally announcing the pairing of a device.
    case savePairRecord(id: String?, data: Data?, deviceID: Int?)
    /// Remove a stored pair record.
    case deletePairRecord(id: String?)
    /// A message type this daemon does not implement.
    case unsupported(String)
}

/// Failures decoding or encoding message bodies.
public enum ClientMessageError: Error, Equatable {
    /// The payload is not a property-list dictionary with a message type.
    case malformed
}

/// Conversion between wire payloads and requests or replies.
public enum ClientMessage {
    /// The port on the wire is the value of a network-order 16-bit integer read
    /// as a host-order one, so decoding and encoding both swap the bytes.
    static func swapPort(_ value: UInt16) -> UInt16 { value.byteSwapped }

    /// Decodes a property-list request payload.
    public static func decodeRequest(plist payload: Data) throws -> ClientRequest {
        guard let object = try? PropertyListSerialization.propertyList(from: payload, options: [], format: nil),
              let dictionary = object as? [String: Any],
              let type = dictionary["MessageType"] as? String else { throw ClientMessageError.malformed }
        func integer(_ key: String) -> Int? { (dictionary[key] as? NSNumber)?.intValue }
        switch type {
        case "Listen":
            return .listen(ClientInfo(
                programName: dictionary["ProgName"] as? String ?? "",
                clientVersion: dictionary["ClientVersionString"] as? String ?? "",
                libraryVersion: integer("kLibUSBMuxVersion") ?? 0,
                bundleID: dictionary["BundleID"] as? String,
                connectionType: integer("ConnType")))
        case "ListDevices": return .listDevices
        case "ListListeners": return .listListeners
        case "ReadBUID": return .readBUID
        case "Connect":
            let port = integer("PortNumber").flatMap { UInt16(exactly: $0) }.map(swapPort)
            return .connect(deviceID: integer("DeviceID"), port: port)
        case "ReadPairRecord": return .readPairRecord(id: dictionary["PairRecordID"] as? String)
        case "SavePairRecord":
            return .savePairRecord(id: dictionary["PairRecordID"] as? String,
                                   data: dictionary["PairRecordData"] as? Data, deviceID: integer("DeviceID"))
        case "DeletePairRecord": return .deletePairRecord(id: dictionary["PairRecordID"] as? String)
        default: return .unsupported(type)
        }
    }

    /// Encodes a request, as a client library would send it.
    ///
    /// For `.listen` the client description comes from the request itself.
    public static func encodeRequest(_ request: ClientRequest, info defaultInfo: ClientInfo = ClientInfo()) -> Data {
        var info = defaultInfo
        if case let .listen(listenInfo) = request { info = listenInfo }
        var body: [String: Any] = [
            "ClientVersionString": info.clientVersion, "ProgName": info.programName,
            "kLibUSBMuxVersion": info.libraryVersion
        ]
        switch request {
        case .listen:
            body["MessageType"] = "Listen"
            if let type = info.connectionType { body["ConnType"] = type }
            if let bundle = info.bundleID { body["BundleID"] = bundle }
        case .listDevices: body["MessageType"] = "ListDevices"
        case .listListeners: body["MessageType"] = "ListListeners"
        case .readBUID: body["MessageType"] = "ReadBUID"
        case let .connect(deviceID, port):
            body["MessageType"] = "Connect"
            body["DeviceID"] = deviceID
            body["PortNumber"] = port.map { Int(swapPort($0)) }
        case let .readPairRecord(id):
            body["MessageType"] = "ReadPairRecord"
            body["PairRecordID"] = id
        case let .savePairRecord(id, data, deviceID):
            body["MessageType"] = "SavePairRecord"
            body["PairRecordID"] = id
            body["PairRecordData"] = data
            body["DeviceID"] = deviceID
        case let .deletePairRecord(id):
            body["MessageType"] = "DeletePairRecord"
            body["PairRecordID"] = id
        case let .unsupported(name): body["MessageType"] = name
        }
        return plist(body)
    }

    /// Serializes a dictionary as an XML property list.
    public static func plist(_ dictionary: [String: Any]) -> Data {
        (try? PropertyListSerialization.data(fromPropertyList: dictionary, format: .xml, options: 0)) ?? Data()
    }

    /// Parses any property-list payload into a dictionary.
    public static func decodeDictionary(_ payload: Data) -> [String: Any]? {
        (try? PropertyListSerialization.propertyList(from: payload, options: [], format: nil)) as? [String: Any]
    }

    /// Reply carrying only a status code.
    public static func result(_ code: ResultCode) -> Data {
        plist(["MessageType": "Result", "Number": code.rawValue])
    }

    /// Attach event, also the element type of a device list.
    public static func attachedDictionary(_ device: AttachedDevice) -> [String: Any] {
        ["MessageType": "Attached", "DeviceID": device.id, "Properties": device.properties]
    }

    /// Detach event payload.
    public static func detached(deviceID: Int) -> Data {
        plist(["MessageType": "Detached", "DeviceID": deviceID])
    }

    /// Pairing event payload.
    public static func paired(deviceID: Int) -> Data {
        plist(["MessageType": "Paired", "DeviceID": deviceID])
    }

    /// Payload for the binary attach event: device id, product id, a 256-byte
    /// serial field, two padding bytes and the location id.
    public static func binaryAttach(_ device: AttachedDevice) -> Data {
        var writer = ByteWriter(capacity: 268)
        writer.littleEndian(UInt32(device.id))
        writer.littleEndian(device.info.productID)
        writer.fixedString(device.info.serialNumber, length: 256)
        writer.littleEndian(UInt16(0))
        writer.littleEndian(device.info.locationID)
        return writer.data
    }

    /// Decoded binary connect request: device id, then the port as a
    /// swapped 16-bit value and two reserved bytes.
    public static func decodeBinaryConnect(_ payload: Data) -> ClientRequest? {
        guard payload.count >= 8 else { return nil }
        var reader = ByteReader(payload)
        let device = reader.littleEndianUInt32()
        let port = swapPort(reader.littleEndianUInt16())
        return .connect(deviceID: Int(device), port: port)
    }

    /// Encodes the binary connect payload.
    public static func encodeBinaryConnect(deviceID: Int, port: UInt16) -> Data {
        var writer = ByteWriter(capacity: 8)
        writer.littleEndian(UInt32(deviceID))
        writer.littleEndian(swapPort(port))
        writer.littleEndian(UInt16(0))
        return writer.data
    }
}
