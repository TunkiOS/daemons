import Foundation

/// Public service and wire protocol identifiers.
public enum BluetoothService {
    public static let machService = "org.pureswift.bluetoothd"
    public static let legacyMachService = "org.puredarwin.bluetoothd"
    public static let version: UInt64 = 1
    public static let maximumPayload = 1_048_576
}

/// A discovered service in a particular connection's current attribute database.
public struct IPCService: Codable, Sendable, Equatable {
    public let uuid: String
    public let handle: UInt16
    public let endHandle: UInt16
    public let primary: Bool
    public init(uuid: String, handle: UInt16, endHandle: UInt16, primary: Bool) {
        self.uuid = uuid; self.handle = handle; self.endHandle = endHandle; self.primary = primary
    }
}

public struct IPCCharacteristic: Codable, Sendable, Equatable {
    public let uuid: String
    public let declarationHandle: UInt16
    public let valueHandle: UInt16
    public let endHandle: UInt16
    public let properties: UInt8
    public init(uuid: String, declarationHandle: UInt16, valueHandle: UInt16, endHandle: UInt16, properties: UInt8) {
        self.uuid = uuid; self.declarationHandle = declarationHandle; self.valueHandle = valueHandle
        self.endHandle = endHandle; self.properties = properties
    }
}

public struct IPCDescriptor: Codable, Sendable, Equatable {
    public let uuid: String
    public let handle: UInt16
    public init(uuid: String, handle: UInt16) { self.uuid = uuid; self.handle = handle }
}

public struct IPCValue: Codable, Sendable, Equatable {
    public let handle: UInt16
    public let value: Data
    public init(handle: UInt16, value: Data) { self.handle = handle; self.value = value }
}

public struct IPCWrite: Codable, Sendable, Equatable {
    public let handle: UInt16
    public let offset: UInt16
    public let value: Data
    public init(handle: UInt16, offset: UInt16 = 0, value: Data) { self.handle = handle; self.offset = offset; self.value = value }
}

public struct IPCDescriptorDefinition: Codable, Sendable, Equatable {
    public let uuid: String
    public let permissions: UInt8
    public let value: Data
    public init(uuid: String, permissions: UInt8 = 1, value: Data = Data()) {
        self.uuid = uuid; self.permissions = permissions; self.value = value
    }
}

public struct IPCCharacteristicDefinition: Codable, Sendable, Equatable {
    public let uuid: String
    public let properties: UInt8
    public let permissions: UInt8
    public let value: Data
    public let descriptors: [IPCDescriptorDefinition]
    public init(uuid: String, properties: UInt8, permissions: UInt8, value: Data = Data(), descriptors: [IPCDescriptorDefinition] = []) {
        self.uuid = uuid; self.properties = properties; self.permissions = permissions; self.value = value; self.descriptors = descriptors
    }
}

public struct IPCServiceDefinition: Codable, Sendable, Equatable {
    public let uuid: String
    public let primary: Bool
    public let characteristics: [IPCCharacteristicDefinition]
    public let includedServices: [UInt16]
    public init(uuid: String, primary: Bool = true, characteristics: [IPCCharacteristicDefinition], includedServices: [UInt16] = []) {
        self.uuid = uuid; self.primary = primary; self.characteristics = characteristics; self.includedServices = includedServices
    }
}

public struct IPCRegistration: Codable, Sendable, Equatable {
    public let handle: UInt16
    public let endHandle: UInt16
    public let characteristics: [UInt16]
    public let descriptors: [[UInt16]]
    public let includedServices: [UInt16]
    public init(handle: UInt16, endHandle: UInt16, characteristics: [UInt16], descriptors: [[UInt16]], includedServices: [UInt16]) {
        self.handle = handle; self.endHandle = endHandle; self.characteristics = characteristics; self.descriptors = descriptors; self.includedServices = includedServices
    }
}

public struct IPCAdapter: Codable, Sendable, Equatable {
    public let identifier: UInt64
    public let address: String
    public let vendor: UInt16
    public let product: UInt16
    public let features: UInt64
    public let supportedStates: UInt64?
    public let supportedRoles: [String]?
    public let advertisingSets: UInt8?
    public let maximumAdvertisingDataLength: UInt16?
    public init(identifier: UInt64, address: String, vendor: UInt16, product: UInt16, features: UInt64,
                supportedStates: UInt64? = nil, supportedRoles: [String]? = nil,
                advertisingSets: UInt8? = nil, maximumAdvertisingDataLength: UInt16? = nil) {
        self.identifier = identifier; self.address = address; self.vendor = vendor; self.product = product; self.features = features
        self.supportedStates = supportedStates; self.supportedRoles = supportedRoles
        self.advertisingSets = advertisingSets; self.maximumAdvertisingDataLength = maximumAdvertisingDataLength
    }
}

/// Stable controller identity and the current state of a managed adapter.
public struct IPCManagedAdapter: Codable, Equatable, Sendable {
    public let identifier: String
    public let adapter: IPCAdapter
    public let available: Bool
    public let enabled: Bool
    public let ready: Bool
    public let isDefault: Bool
    public init(identifier: String, adapter: IPCAdapter, available: Bool, enabled: Bool, ready: Bool, isDefault: Bool) {
        self.identifier = identifier; self.adapter = adapter; self.available = available
        self.enabled = enabled; self.ready = ready; self.isDefault = isDefault
    }
}

public struct IPCLink: Codable, Sendable, Equatable {
    public let identifier: UUID
    public let peer: String
    public let central: Bool
    public init(identifier: UUID, peer: String, central: Bool) { self.identifier = identifier; self.peer = peer; self.central = central }
}

/// LE discovery filters evaluated independently for every scan session.
public struct IPCScanFilter: Codable, Equatable, Sendable {
    public var services: [String]
    public var peer: String?
    public var namePrefix: String?
    public var manufacturer: UInt16?
    public var manufacturerData: Data?
    public var manufacturerMask: Data?
    public var serviceDataUUID: String?
    public var serviceData: Data?
    public var serviceDataMask: Data?
    public init(services: [String] = [], peer: String? = nil, namePrefix: String? = nil, manufacturer: UInt16? = nil,
                manufacturerData: Data? = nil, manufacturerMask: Data? = nil, serviceDataUUID: String? = nil,
                serviceData: Data? = nil, serviceDataMask: Data? = nil) {
        self.services = services; self.peer = peer; self.namePrefix = namePrefix; self.manufacturer = manufacturer
        self.manufacturerData = manufacturerData; self.manufacturerMask = manufacturerMask; self.serviceDataUUID = serviceDataUUID
        self.serviceData = serviceData; self.serviceDataMask = serviceDataMask
    }
}

/// Match bytes at a given offset in an advertising data element.
public struct IPCAdvertisementPattern: Codable, Equatable, Sendable {
    public let type: UInt8
    public let offset: UInt8
    public let content: Data

    public init(type: UInt8, offset: UInt8, content: Data) {
        self.type = type
        self.offset = offset
        self.content = content
    }
}

/// How devices of Bluetooth Classic (BR/EDR) see this computer.
public struct IPCClassicController: Codable, Equatable, Sendable {
    public let address: String
    public let name: String
    public let deviceClass: UInt32
    public let discoverable: Bool
    public let connectable: Bool
    public init(address: String, name: String, deviceClass: UInt32, discoverable: Bool, connectable: Bool) {
        self.address = address; self.name = name; self.deviceClass = deviceClass
        self.discoverable = discoverable; self.connectable = connectable
    }
}

/// What is known of a Classic device. The signal strength is the last inquiry's.
public struct IPCClassicDevice: Codable, Equatable, Sendable {
    public let peer: String
    public let name: String?
    public let deviceClass: UInt32?
    public let rssi: Int8?
    public let services: [String]
    public let paired: Bool
    public let connected: Bool
    public init(peer: String, name: String?, deviceClass: UInt32?, rssi: Int8?, services: [String], paired: Bool, connected: Bool) {
        self.peer = peer; self.name = name; self.deviceClass = deviceClass; self.rssi = rssi
        self.services = services; self.paired = paired; self.connected = connected
    }
}

public enum IPCClassicTransport: String, Codable, Sendable { case rfcomm, l2cap }

/// An open Classic channel. RFCOMM is a stream of bytes; L2CAP keeps packets apart.
public struct IPCClassicChannel: Codable, Equatable, Sendable {
    public let identifier: UUID
    public let peer: String
    public let transport: IPCClassicTransport
    /// The RFCOMM channel or the L2CAP service multiplexer.
    public let number: UInt16
    public let incomingMTU: UInt16
    public let outgoingMTU: UInt16
    public init(identifier: UUID, peer: String, transport: IPCClassicTransport, number: UInt16, incomingMTU: UInt16, outgoingMTU: UInt16) {
        self.identifier = identifier; self.peer = peer; self.transport = transport; self.number = number
        self.incomingMTU = incomingMTU; self.outgoingMTU = outgoingMTU
    }
}

/// Operations available through the versioned native XPC service.
public enum IPCRequest: Codable, Sendable, Equatable {
    case status
    case listAdapters
    case selectAdapter(identifier: String?)
    case setAdapterEnabled(identifier: String, enabled: Bool)
    case setDefaultAdapter(identifier: String)
    case startScan(services: [String], duplicates: Bool)
    case filteredScan(filter: IPCScanFilter, active: Bool, duplicates: Bool)
    case stopScan
    case startTimedDiscovery(filter: IPCScanFilter, active: Bool, duplicates: Bool, durationMilliseconds: UInt32)
    case discoveryStatus
    case scannerHardwareOffload
    case controllerModalias
    case startAdvertisementMonitor(filter: IPCScanFilter, patterns: [IPCAdvertisementPattern], active: Bool,
                                   highThreshold: Int8, lowThreshold: Int8, timeout: UInt8, samplingPeriod: UInt8)
    case stopAdvertisementMonitor(id: UUID)
    case connect(peer: String)
    case startBackgroundConnection(peer: String)
    case stopBackgroundConnection(peer: String)
    case disconnect(connection: UUID)
    case pair(peer: String, passkey: UInt32?, authenticated: Bool, systemHID: Bool)
    case removeBond(peer: String)
    case listBonds
    case bondState(peer: String)
    case exchangeMTU(connection: UUID)
    case readRSSI(connection: UUID)
    case refreshDevice(connection: UUID)
    case discoverServices(connection: UUID, primary: Bool, uuid: String?)
    case discoverIncludedServices(connection: UUID, service: IPCService)
    case discoverCharacteristics(connection: UUID, service: IPCService)
    case discoverDescriptors(connection: UUID, characteristic: IPCCharacteristic)
    case read(connection: UUID, handle: UInt16, offset: UInt16)
    case readByType(connection: UUID, uuid: String, start: UInt16, end: UInt16)
    case readMultiple(connection: UUID, handles: [UInt16], variableLength: Bool)
    case write(connection: UUID, handle: UInt16, value: Data, offset: UInt16, withResponse: Bool)
    case reliableWrite(connection: UUID, writes: [IPCWrite])
    case beginReliableWrite(connection: UUID)
    case prepareReliableWrite(connection: UUID, write: IPCWrite)
    case endReliableWrite(connection: UUID, execute: Bool)
    case signedWrite(connection: UUID, handle: UInt16, value: Data)
    case subscribe(connection: UUID, descriptor: UInt16, notifications: Bool, indications: Bool)
    case publish(service: IPCServiceDefinition, dynamic: Bool)
    case unpublish(handle: UInt16)
    case clearServices
    case advertise(data: Data, scanResponse: Data, connectable: Bool)
    case stopAdvertising
    case notify(connection: UUID, handle: UInt16, value: Data, confirm: Bool)
    case respond(transaction: UUID, status: UInt8, value: Data?)
    case registerPairingAgent(io: UInt8, authenticated: Bool)
    case unregisterPairingAgent
    case pairingAnswer(transaction: UUID, accepted: Bool, passkey: UInt32?)
    case listenLEChannel(psm: UInt16, secure: Bool)
    case publishLEChannel(secure: Bool)
    case unlistenLEChannel(psm: UInt16)
    case setLEChannelAcceptance(psm: UInt16, manual: Bool)
    case answerLEChannel(channel: UUID, accepted: Bool)
    case openLEChannel(connection: UUID, psm: UInt16, secure: Bool)
    case leChannelInfo(channel: UUID)
    case sendLEChannel(channel: UUID, data: Data)
    case receiveLEChannel(channel: UUID)
    case closeLEChannel(channel: UUID)
    case createAdvertisingSet(parameters: IPCAdvertisingParameters, data: Data, scanResponse: Data)
    case setAdvertisingData(handle: UInt8, data: Data, scanResponse: Bool)
    case updateAdvertisingParameters(handle: UInt8, parameters: IPCAdvertisingParameters)
    case enableAdvertisingSet(handle: UInt8, enabled: Bool, duration: UInt16, maximumEvents: UInt8)
    case configurePeriodicAdvertising(handle: UInt8, intervalMin: UInt16, intervalMax: UInt16, includeTransmitPower: Bool, data: Data)
    case enablePeriodicAdvertising(handle: UInt8, enabled: Bool)
    case removeAdvertisingSet(handle: UInt8)
    case advertisingAddress(handle: UInt8)
    case configurePrivacy(enabled: Bool)
    case suspend
    case resume
    case scanSuspendMode
    case monitorBattery(connection: UUID)
    case batteryInfo(peer: String)
    case reportBattery(peer: String, source: String, percentage: UInt8)
    case setBatteryCallback(enabled: Bool)
    case registerBatteryProvider
    case unregisterBatteryProvider
    case removeBatteryInfo(peer: String, source: String)
    case refreshBatteryProviders
    case getAllowedServices
    case setAllowedServices(services: [String])
    case isServiceAllowed(uuid: String)
    case devicePolicyEffect(peer: String)
    case setAdminCallback(enabled: Bool)
    case getLocalName
    case localServiceUUIDs
    case setLocalName(name: String)
    case getRemoteDevice(peer: String)
    case listRemoteDevices
    case setRemoteAlias(peer: String, alias: String?)
    case refreshRemoteDevice(connection: UUID)
    case setDeviceCallback(enabled: Bool)
    case setManagerCallback(enabled: Bool)
    case setTabletMode(enabled: Bool)
    case getTabletMode
    case setConnectionCallback(enabled: Bool)
    case connectHIDProfile(peer: String)
    case disconnectHIDProfile(peer: String)
    case readHIDReport(peer: String, service: Int, type: UInt8, id: UInt8)
    case writeHIDReport(peer: String, service: Int, type: UInt8, id: UInt8, value: Data)
    case controllerDiagnostics
    case getLogLevel
    case setLogLevel(level: UInt8)
    case getDebugLogging
    case setDebugLogging(enabled: Bool)
    case setHCICapture(enabled: Bool)
    case updateConnection(connection: UUID, intervalMin: UInt16, intervalMax: UInt16, latency: UInt16, timeout: UInt16)
    case readPHY(connection: UUID)
    case setPHY(connection: UUID, tx: UInt8, rx: UInt8, options: UInt16)
    case setDataLength(connection: UUID, octets: UInt16, time: UInt16)
    case openEnhancedBearers(connection: UUID, count: Int)

    // Bluetooth Classic. Everything a client asks for ends with its session.
    case classicController
    /// Root only. Turning it off does so for every client.
    case setClassicDiscoverable(enabled: Bool)
    /// Events of the controller, and of the devices that `listClassicDevices` has.
    case setClassicCallback(enabled: Bool)
    /// The paired and connected devices. A client that isn't root's gets the ones it uses.
    case listClassicDevices
    /// Asks a device for its name.
    case refreshClassicDevice(peer: String)
    case startClassicInquiry(durationMilliseconds: UInt32?)
    case stopClassicInquiry
    case connectClassic(peer: String)
    case disconnectClassic(peer: String)
    /// Root only, as is all of pairing. The capabilities are those of `registerPairingAgent`.
    case pairClassic(peer: String, io: UInt8, authenticated: Bool)
    case cancelClassicPairing(peer: String)
    case unpairClassic(peer: String)
    case registerClassicPairingAgent(io: UInt8, authenticated: Bool)
    case unregisterClassicPairingAgent
    case classicPairingAnswer(transaction: UUID, accepted: Bool, passkey: UInt32?, pin: String?)
    /// The records of a service, or all that are public, in the encoding of service discovery.
    case findClassicRecords(peer: String, service: String?)
    case publishClassicRecord(record: Data)
    case unpublishClassicRecord(record: UInt32)
    /// With a number of 0, an RFCOMM channel is the one that the device's record of `service` has.
    case openClassicChannel(peer: String, transport: IPCClassicTransport, number: UInt16, service: String?, secure: Bool)
    /// With a number of 0, the daemon chooses. L2CAP numbers below 0x1001 are for root.
    case listenClassicChannel(transport: IPCClassicTransport, number: UInt16, secure: Bool)
    case unlistenClassicChannel(transport: IPCClassicTransport, number: UInt16)
    /// Requests run side by side, so a client waits for one to be answered before it sends the next.
    case sendClassicChannel(channel: UUID, data: Data)
    case receiveClassicChannel(channel: UUID)
    case closeClassicChannel(channel: UUID)
}

/// Successful responses are typed independently of error domains.
public enum IPCResponse: Codable, Sendable, Equatable {
    case success
    case adapter(IPCAdapter?)
    case adapters([IPCManagedAdapter])
    case link(IPCLink)
    case peers([String])
    case bondState(String)
    case services([IPCService])
    case characteristics([IPCCharacteristic])
    case descriptors([IPCDescriptor])
    case data(Data)
    case values([IPCValue])
    case mtu(UInt16)
    case rssi(Int8?)
    case registration(IPCRegistration)
    case channel(UUID)
    case psm(UInt16)
    case leChannelInfo(psm: UInt16, localMTU: UInt16, remoteMTU: UInt16)
    case advertisingSet(UInt8)
    case advertisingAddress(String?)
    case scannerHardwareOffload(Bool)
    case scanSuspended(Bool)
    case controllerModalias(String)
    case advertisementMonitor(UUID)
    case discoveryStatus(discovering: Bool, ownerActive: Bool, remainingMilliseconds: UInt64?)
    case phy(tx: UInt8, rx: UInt8)
    case enhancedBearers(Int)
    case batteries([IPCBatteryInfo])
    case allowedServices([String])
    case serviceAllowed(Bool)
    case devicePolicyEffect(IPCDevicePolicyEffect?)
    case localName(String)
    case localServiceUUIDs([String])
    case remoteDevice(IPCRemoteDeviceInfo)
    case remoteDevices([IPCRemoteDeviceInfo])
    case diagnostics(IPCControllerDiagnostics)
    case logLevel(UInt8)
    case debugLogging(Bool)
    case tabletMode(Bool)
    case capturePath(String?)
    case classicController(IPCClassicController?)
    case classicDevices([IPCClassicDevice])
    case classicDevice(IPCClassicDevice)
    case classicRecords([Data])
    /// What `unpublishClassicRecord` takes.
    case classicRecord(UInt32)
    case classicChannel(IPCClassicChannel)
    case classicChannelNumber(UInt16)
}

/// Unsolicited controller updates for a link.
public enum IPCLinkUpdate: Codable, Sendable, Equatable {
    case parameters(status: UInt8, interval: UInt16, latency: UInt16, timeout: UInt16)
    case phy(status: UInt8, tx: UInt8, rx: UInt8)
    case dataLength(txOctets: UInt16, txTime: UInt16, rxOctets: UInt16, rxTime: UInt16)
    case subrate(status: UInt8, factor: UInt16, latency: UInt16, continuation: UInt16, timeout: UInt16)
}

public enum IPCEvent: Codable, Sendable, Equatable {
    case adapter(IPCAdapter?)
    case adapters([IPCManagedAdapter])
    case advertisement(peer: String, data: Data, rssi: Int8?, name: String?, eventType: UInt16, sid: UInt8?)
    case advertisementFound(id: UUID, peer: String, data: Data, rssi: Int8?, name: String?, eventType: UInt16, sid: UInt8?)
    case advertisementLost(id: UUID, peer: String, data: Data, rssi: Int8?, name: String?, eventType: UInt16, sid: UInt8?)
    case discoveryChanged(Bool)
    case discoveryFinished
    case connected(IPCLink)
    case disconnected(connection: UUID, reason: UInt8)
    case linkUpdated(connection: UUID, update: IPCLinkUpdate)
    case mtuChanged(connection: UUID, mtu: UInt16)
    case bondStateChanged(peer: String, state: String)
    case deviceKeyMissing(peer: String)
    case security(connection: UUID, encrypted: Bool, authenticated: Bool, secureConnections: Bool, keySize: UInt8)
    case value(connection: UUID, handle: UInt16, data: Data, indication: Bool)
    case databaseChanged(connection: UUID)
    case serverRead(transaction: UUID, peer: String, handle: UInt16, offset: UInt16, maximumLength: Int)
    case serverWrite(transaction: UUID, peer: String, writes: [IPCValue], prepared: Bool)
    case subscription(peer: String, handle: UInt16, configuration: UInt16)
    case pairingPrompt(transaction: UUID, peer: String, kind: String, number: UInt32?)
    case incomingChannel(connection: UUID, channel: UUID, psm: UInt16)
    case advertisingStopped(handle: UInt8, status: UInt8, completedEvents: UInt8)
    case suspended(Bool)
    case battery(IPCBatteryInfo)
    case batteryInfoChanged(peer: String, readings: [IPCBatteryInfo])
    case refreshBatteryInfo
    case allowedServicesChanged([String])
    case devicePolicyEffectChanged(peer: String, effect: IPCDevicePolicyEffect)
    case localNameChanged(String)
    case remoteDeviceChanged(IPCRemoteDeviceInfo)
    case remoteDeviceCleared(peer: String)
    case connectionObserved(IPCLink)
    case disconnectionObserved(link: IPCLink, reason: UInt8)
    case connectionFailed(peer: String, error: IPCError)
    // The following come only to clients that made a Classic request.
    case classicControllerChanged(IPCClassicController?)
    case classicDeviceFound(IPCClassicDevice)
    case classicDeviceChanged(IPCClassicDevice)
    /// A device was unpaired.
    case classicDeviceRemoved(peer: String)
    /// An inquiry ended other than by `stopClassicInquiry`.
    case classicInquiryFinished(error: IPCError?)
    /// `authorize` and `confirm` take an acceptance, `passkey` and `pin` a value. For `displayPasskey` and `displayPIN` only a refusal matters.
    case classicPairingPrompt(transaction: UUID, peer: String, kind: String, number: UInt32?, pin: String?)
    /// A prompt is over without an answer.
    case classicPairingEnded(transaction: UUID)
    case classicChannelOpened(IPCClassicChannel)
}

/// Privileged HCI traffic statistics and capture state.
public struct IPCControllerDiagnostics: Codable, Equatable, Sendable {
    public let commandsSent: UInt64
    public let aclSent: UInt64
    public let eventsReceived: UInt64
    public let aclReceived: UInt64
    public let resets: UInt64
    public let overflows: UInt64
    public let capturePath: String?
    public init(commandsSent: UInt64, aclSent: UInt64, eventsReceived: UInt64, aclReceived: UInt64,
                resets: UInt64, overflows: UInt64, capturePath: String?) {
        self.commandsSent = commandsSent; self.aclSent = aclSent; self.eventsReceived = eventsReceived
        self.aclReceived = aclReceived; self.resets = resets; self.overflows = overflows; self.capturePath = capturePath
    }
}

public struct IPCPnPIdentifier: Codable, Sendable, Equatable {
    public let vendorSource: UInt8
    public let vendor: UInt16
    public let product: UInt16
    public let version: UInt16

    public init(vendorSource: UInt8, vendor: UInt16, product: UInt16, version: UInt16) {
        self.vendorSource = vendorSource
        self.vendor = vendor
        self.product = product
        self.version = version
    }
}

public struct IPCRemoteDeviceInfo: Codable, Sendable, Equatable {
    public let peer: String
    public let name: String?
    public let alias: String?
    public let appearance: UInt16?
    public let identifier: IPCPnPIdentifier?
    public let rssi: Int8?
    public let services: [String]
    public let bonded: Bool
    public let connected: Bool
    /// A connection procedure is pending and no link exists yet.
    public let connecting: Bool
    public let systemHID: Bool
    public let wakeAllowed: Bool

    public init(peer: String, name: String?, alias: String?, appearance: UInt16?, identifier: IPCPnPIdentifier?,
                rssi: Int8?, services: [String], bonded: Bool, connected: Bool, connecting: Bool = false, systemHID: Bool, wakeAllowed: Bool) {
        self.peer = peer
        self.name = name
        self.alias = alias
        self.appearance = appearance
        self.identifier = identifier
        self.rssi = rssi
        self.services = services
        self.bonded = bonded
        self.connected = connected
        self.connecting = connecting
        self.systemHID = systemHID
        self.wakeAllowed = wakeAllowed
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        peer = try values.decode(String.self, forKey: .peer)
        name = try values.decodeIfPresent(String.self, forKey: .name)
        alias = try values.decodeIfPresent(String.self, forKey: .alias)
        appearance = try values.decodeIfPresent(UInt16.self, forKey: .appearance)
        identifier = try values.decodeIfPresent(IPCPnPIdentifier.self, forKey: .identifier)
        rssi = try values.decodeIfPresent(Int8.self, forKey: .rssi)
        services = try values.decode([String].self, forKey: .services)
        bonded = try values.decode(Bool.self, forKey: .bonded)
        connected = try values.decode(Bool.self, forKey: .connected)
        // Clients built before the connecting state existed omit this key.
        connecting = try values.decodeIfPresent(Bool.self, forKey: .connecting) ?? false
        systemHID = try values.decode(Bool.self, forKey: .systemHID)
        wakeAllowed = try values.decode(Bool.self, forKey: .wakeAllowed)
    }
}

public struct IPCDevicePolicyEffect: Codable, Sendable, Equatable {
    public let blockedServices: [String]
    public let affected: Bool

    public init(blockedServices: [String], affected: Bool) {
        self.blockedServices = blockedServices
        self.affected = affected
    }
}

public struct IPCBatteryInfo: Codable, Sendable, Equatable {
    public let peer: String
    public let source: String
    public let percentage: UInt8
    public init(peer: String, source: String, percentage: UInt8) {
        self.peer = peer; self.source = source; self.percentage = percentage
    }
}

/// A structured host or ATT error returned for a particular request.
public struct IPCError: Codable, Error, Sendable, Equatable {
    public let domain: String
    public let code: Int
    public let message: String
    public init(domain: String, code: Int, message: String) { self.domain = domain; self.code = code; self.message = message }
}

/// Parameters for a controller-managed advertising set.
public struct IPCAdvertisingParameters: Codable, Sendable, Equatable {
    public var connectable: Bool
    public var scannable: Bool
    public var legacy: Bool
    public var intervalMin: UInt32
    public var intervalMax: UInt32
    public var primaryPHY: UInt8
    public var secondaryPHY: UInt8
    public var sid: UInt8
    public var includeTransmitPower: Bool
    public init(connectable: Bool = false, scannable: Bool = false, legacy: Bool = false, intervalMin: UInt32 = 160, intervalMax: UInt32 = 160, primaryPHY: UInt8 = 1, secondaryPHY: UInt8 = 1, sid: UInt8 = 0, includeTransmitPower: Bool = false) {
        self.connectable = connectable; self.scannable = scannable; self.legacy = legacy
        self.intervalMin = intervalMin; self.intervalMax = intervalMax; self.primaryPHY = primaryPHY
        self.secondaryPHY = secondaryPHY; self.sid = sid; self.includeTransmitPower = includeTransmitPower
    }
}
