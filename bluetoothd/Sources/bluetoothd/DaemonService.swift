import Foundation
import Socket
import Bluetooth
import BluetoothGATT
import BluetoothHost
import BluetoothIPC

private enum Received: Sendable {
    case native(UInt64, IPCRequest)
    case cancel(UInt64)
    case legacy(String, String?, Int64, Int64?)
    case invalid(UInt64)
    case closed
}

private final class PeerConnection: Sendable {
    let connection: XPCTransportConnection
    let privileged: Bool
    private let outgoing: AsyncStream<XPCMessageDictionary>.Continuation
    private let sender: Task<Void, Never>

    init(_ connection: XPCTransportConnection, privileged: Bool) {
        self.connection = connection
        self.privileged = privileged
        let (stream, continuation) = AsyncStream.makeStream(of: XPCMessageDictionary.self, bufferingPolicy: .bufferingOldest(256))
        outgoing = continuation
        sender = Task {
            do {
                for await message in stream { try await connection.send(message) }
            } catch { }
            await connection.close()
        }
    }

    private func enqueue(_ message: XPCMessageDictionary) {
        if case .dropped = outgoing.yield(message) { outgoing.finish() }
    }

    func close() async {
        outgoing.finish()
        await sender.value
    }

    func sendLine(_ line: String, done: Bool = false) {
        var message = XPCMessageDictionary()
        if !line.isEmpty { message["line"] = .string(line) }
        if done { message["done"] = .bool(true) }
        enqueue(message)
    }

    func send<T: Encodable>(_ payload: T, id: UInt64 = 0, event: Bool = false, failed: Bool = false) {
        var message: XPCMessageDictionary = ["version": .uint64(BluetoothService.version), "request": .uint64(id)]
        if event { message["event"] = .bool(true) }
        if failed { message["failed"] = .bool(true) }
        do {
            try BluetoothXPC.setPayload(payload, on: &message)
            enqueue(message)
        } catch {
            if !failed, !event {
                send(IPCError(domain: "ipc", code: 1, message: "Response too large"), id: id, failed: true)
            }
        }
    }

    static func decode(_ message: XPCMessageDictionary) -> Received? {
        if message["version"] != nil {
            let id = message.bluetoothUnsigned("request") ?? 0
            guard message.bluetoothUnsigned("version") == BluetoothService.version else { return .invalid(id) }
            if let cancel = message.bluetoothUnsigned("cancel") { return .cancel(cancel) }
            guard id != 0, let request = try? BluetoothXPC.payload(IPCRequest.self, from: message) else { return .invalid(id) }
            return .native(id, request)
        }
        guard let command = message.bluetoothString("command") else { return nil }
        return .legacy(command, message.bluetoothString("address"), message.bluetoothInteger("seconds") ?? 10, message.bluetoothInteger("passkey"))
    }
}

/// Two launchd aliases, each accepting independent Bluetooth client sessions.
final class DaemonService: Sendable {
    private let listeners: [XPCTransportListener]
    private let registry: BluetoothAdapterRegistry
    private let isPrivileged: @Sendable (XPCTransportConnection) async -> Bool

    /// Administrative requests are for clients that run as root.
    convenience init(registry: BluetoothAdapterRegistry) throws {
        self.init(registry: registry, listeners: try [BluetoothService.machService, BluetoothService.legacyMachService].map {
            try XPCTransportListener(machService: $0)
        }) { await $0.effectiveUserID == 0 }
    }

    init(registry: BluetoothAdapterRegistry, listeners: [XPCTransportListener], isPrivileged: @escaping @Sendable (XPCTransportConnection) async -> Bool) {
        (self.registry, self.listeners, self.isPrivileged) = (registry, listeners, isPrivileged)
    }

    func start() {
        for listener in listeners {
            Task { [registry, isPrivileged] in
                for await connection in await listener.connections() {
                    Task {
                        let events = await connection.events()
                        let peer = PeerConnection(connection, privileged: await isPrivileged(connection))
                        let session = PeerSession(peer: peer, registry: registry)
                        await session.start()
                        for await event in events {
                            guard case .message(let message) = event else { break }
                            if let decoded = PeerConnection.decode(message.dictionary) { await session.receive(decoded) }
                        }
                        await session.close()
                        await peer.close()
                    }
                }
            }
        }
    }
}

private actor PeerSession {
    private let peer: PeerConnection
    private let registry: BluetoothAdapterRegistry
    private var host: BluetoothHost?
    private var owner = UUID()
    private var selectedAdapter: String?
    private var registryTask: Task<Void, Never>?
    private var managerCallbackEnabled = true
    private var deviceCallbackEnabled = false
    private var connectionCallbackEnabled = false
    private var adminCallbackEnabled = false
    private var switching = false
    private struct RequestTask {
        let task: Task<Void, Never>
        let usesHost: Bool
    }
    private var requests: [UInt64: RequestTask] = [:]
    private var eventTask: Task<Void, Never>?
    private var classicEventTask: Task<Void, Never>?
    private var classicCallbackEnabled = false
    private var legacyTask: Task<Void, Never>?
    private var legacyScan = false
    private var closed = false
    private var serverTransactions: [UUID: CheckedContinuation<Data?, any Error>] = [:]
    private var pairingTransactions: [UUID: CheckedContinuation<PairingAnswer, Never>] = [:]
    private var classicPairings: [UUID: CheckedContinuation<ClassicPairingAnswer, Never>] = [:]

    init(peer: PeerConnection, registry: BluetoothAdapterRegistry) { self.peer = peer; self.registry = registry }

    func start() async {
        // Negotiate the native protocol before handling a legacy probe.
        peer.send(IPCEvent.adapter(nil), event: true)
        let events = await registry.events()
        await updateAdapters(await registry.snapshot())
        registryTask = Task { [weak self] in
            for await snapshot in events { await self?.updateAdapters(snapshot) }
        }
    }

    private func updateAdapters(_ snapshot: [ManagedBluetoothAdapter]) async {
        guard !closed else { return }
        if managerCallbackEnabled { peer.send(IPCEvent.adapters(snapshot.map(Self.managedAdapter)), event: true) }
        // Existing leases stay on their selected controller even if another
        // controller becomes the default. Only rebind after loss or selection.
        if let host, await host.status() != nil { return }
        let next = await registry.host(for: selectedAdapter)
        try? await bind(next)
    }

    private func bind(_ next: BluetoothHost?) async throws {
        guard !closed, !switching else { throw BluetoothHostError.busy }
        if host === next { return }
        switching = true
        defer { switching = false }
        let previous = host
        let previousOwner = owner
        host = nil
        eventTask?.cancel()
        eventTask = nil
        classicEventTask?.cancel()
        classicEventTask = nil
        let operations = requests.values.filter(\.usesHost).map(\.task)
        for operation in operations { operation.cancel() }
        legacyTask?.cancel()
        for continuation in serverTransactions.values { continuation.resume(throwing: ATTError.unlikelyError) }
        serverTransactions.removeAll()
        for continuation in pairingTransactions.values { continuation.resume(returning: .reject) }
        pairingTransactions.removeAll()
        refuseClassicPairings()
        for operation in operations { await operation.value }
        await legacyTask?.value
        await previous?.unregister(previousOwner)
        guard !closed else { return }
        owner = UUID()
        host = next
        if let next {
            let boundOwner = owner
            let events = await next.register(boundOwner), classicEvents = await next.classicHost.register(boundOwner)
            await next.setDeviceCallback(owner: boundOwner, enabled: deviceCallbackEnabled)
            await next.setConnectionCallback(owner: boundOwner, enabled: connectionCallbackEnabled)
            await next.setAdminCallback(owner: boundOwner, enabled: adminCallbackEnabled)
            await next.classicHost.observe(owner: boundOwner, enabled: classicCallbackEnabled, allDevices: peer.privileged)
            peer.send(IPCEvent.adapter(await next.status().map(Self.adapter)), event: true)
            eventTask = Task { [weak self] in
                for await event in events { await self?.event(event, owner: boundOwner) }
            }
            classicEventTask = Task { [weak self] in
                for await event in classicEvents { await self?.classicEvent(event, owner: boundOwner) }
            }
        } else { peer.send(IPCEvent.adapter(nil), event: true) }
    }

    private static func usesHost(_ request: IPCRequest) -> Bool {
        switch request {
        case .status, .listAdapters, .selectAdapter, .setAdapterEnabled, .setDefaultAdapter, .getAllowedServices, .setAllowedServices, .isServiceAllowed, .getLogLevel, .setLogLevel, .getDebugLogging, .setDebugLogging, .setManagerCallback, .setTabletMode, .getTabletMode: false
        default: true
        }
    }

    func receive(_ received: Received) {
        guard !closed else { return }
        switch received {
        case .native(let id, let request):
            guard requests[id] == nil, requests.count < 128 else {
                peer.send(IPCError(domain: "ipc", code: 5, message: "Duplicate or excessive request"), id: id, failed: true)
                return
            }
            let task = Task<Void, Never> { [weak self] in await self?.perform(id, request) }
            requests[id] = RequestTask(task: task, usesHost: Self.usesHost(request))
        case .cancel(let id): requests[id]?.task.cancel()
        case .legacy(let command, let address, let seconds, let passkey):
            guard peer.privileged else { peer.sendLine("error: only root may use bluetoothd\n", done: true); return }
            guard legacyTask == nil else { peer.sendLine("error: operation in progress\n", done: true); return }
            legacyTask = Task { [weak self] in await self?.legacy(command, address: address, seconds: seconds, passkey: passkey) }
        case .invalid(let id): peer.send(IPCError(domain: "ipc", code: 2, message: "Invalid request or protocol version"), id: id, failed: true)
        case .closed: Task { await close() }
        }
    }

    private func perform(_ id: UInt64, _ request: IPCRequest) async {
        defer { requests.removeValue(forKey: id) }
        do {
            try Task.checkCancellation()
            let response = try await execute(request)
            if !closed { peer.send(response, id: id) }
        } catch {
            if !closed { peer.send(Self.error(error), id: id, failed: true) }
        }
    }

    private func execute(_ request: IPCRequest) async throws -> IPCResponse {
        switch request {
        case .status: return .adapter(await host?.status().map(Self.adapter))
        case .listAdapters: return .adapters(await registry.snapshot().map(Self.managedAdapter))
        case .selectAdapter(let identifier):
            let next = await registry.host(for: identifier)
            if identifier != nil, next == nil { throw BluetoothHostError.unavailable }
            try await bind(next)
            selectedAdapter = identifier
            return .adapter(await next?.status().map(Self.adapter))
        case .setAdapterEnabled(let identifier, let enabled):
            try requirePrivilege(); try await registry.setEnabled(enabled, identifier: identifier)
            return .success
        case .setDefaultAdapter(let identifier):
            try requirePrivilege(); try await registry.setDefault(identifier)
            return .success
        case .setManagerCallback(let enabled):
            managerCallbackEnabled = enabled
            if enabled { peer.send(IPCEvent.adapters(await registry.snapshot().map(Self.managedAdapter)), event: true) }
            return .success
        case .getTabletMode: return .tabletMode(await registry.tabletMode)
        case .setTabletMode(let enabled):
            try requirePrivilege()
            try await registry.setTabletMode(enabled)
            return .success
        case .getLogLevel: return .logLevel(BluetoothLogging.shared.level.rawValue)
        case .getDebugLogging: return .debugLogging(BluetoothLogging.shared.level == .debug)
        case .setLogLevel(let level):
            try requirePrivilege()
            guard let value = BluetoothLogLevel(rawValue: level) else { throw BluetoothHostError.invalidParameter }
            BluetoothLogging.shared.setLevel(value)
            return .success
        case .setDebugLogging(let enabled):
            try requirePrivilege()
            BluetoothLogging.shared.setDebug(enabled)
            return .success
        case .getAllowedServices:
            return .allowedServices(await registry.policy.allowedServices().map(\.rawValue))
        case .setAllowedServices(let services):
            try requirePrivilege()
            try await registry.setAllowedServices(try services.map(Self.uuid))
            return .success
        case .isServiceAllowed(let uuid):
            return .serviceAllowed(try await registry.policy.isAllowed(Self.uuid(uuid)))
        default: break
        }
        guard let host, !switching else { throw BluetoothHostError.unavailable }
        let owner = self.owner
        func gatt(_ id: UUID) async throws -> HostGATTClient { try await host.client(owner: owner, connection: id) }
        switch request {
        case .status, .listAdapters, .selectAdapter, .setAdapterEnabled, .setDefaultAdapter, .getAllowedServices, .setAllowedServices, .isServiceAllowed, .getLogLevel, .setLogLevel, .getDebugLogging, .setDebugLogging, .setManagerCallback, .setTabletMode, .getTabletMode: throw BluetoothHostError.invalidParameter
        case .startScan(let services, let duplicates):
            try await host.startScan(owner: owner, services: try services.map(Self.uuid), duplicates: duplicates)
        case .filteredScan(let filter, let active, let duplicates):
            try await host.startScan(owner: owner, filter: Self.scanFilter(filter), duplicates: duplicates, active: active)
        case .stopScan: try await host.stopScan(owner: owner)
        case .startTimedDiscovery(let filter, let active, let duplicates, let duration):
            try await host.startScan(owner: owner, filter: Self.scanFilter(filter), duplicates: duplicates, active: active, durationMilliseconds: duration)
        case .scannerHardwareOffload:
            // Monitoring is implemented in the host, without vendor offload.
            return .scannerHardwareOffload(false)
        case .controllerModalias:
            guard let transport = await host.status()?.transport else { throw BluetoothHostError.unavailable }
            return .controllerModalias(String(format: "usb:v%04Xp%04Xd%04X", transport.vendor, transport.product, transport.release))
        case .discoveryStatus:
            let status = await host.discoveryStatus(owner: owner)
            return .discoveryStatus(discovering: status.discovering, ownerActive: status.ownerActive, remainingMilliseconds: status.remainingMilliseconds)
        case .startAdvertisementMonitor(let filter, let patterns, let active, let high, let low, let timeout, let period):
            let values = try patterns.map { try LEAdvertisementPattern(type: $0.type, offset: $0.offset, content: $0.content) }
            return .advertisementMonitor(try await host.startAdvertisementMonitor(owner: owner, filter: Self.scanFilter(filter),
                                                                                   patterns: values, active: active, highThreshold: high,
                                                                                   lowThreshold: low, timeout: timeout, samplingPeriod: period))
        case .stopAdvertisementMonitor(let id): try await host.stopAdvertisementMonitor(owner: owner, id: id)
        case .connect(let peer): return .link(Self.link(try await host.connect(owner: owner, peer: try BluetoothPeer(peer))))
        case .startBackgroundConnection(let peer): try await host.startBackgroundConnection(owner: owner, peer: BluetoothPeer(peer))
        case .stopBackgroundConnection(let peer): try await host.stopBackgroundConnection(owner: owner, peer: BluetoothPeer(peer))
        case .disconnect(let id): try await host.disconnect(owner: owner, connection: id)
        case .pair(let peer, let passkey, let authenticated, let systemHID):
            try requirePrivilege()
            if let passkey, passkey >= 1_000_000 { throw BluetoothHostError.invalidParameter }
            let options = PairingOptions(io: .keyboardDisplay, authenticated: authenticated, fixedPasskey: passkey) { [weak self] prompt in
                if case .enterPasskey = prompt, let passkey { return .passkey(passkey) }
                return await self?.pairingPrompt(prompt) ?? .reject
            }
            return .link(Self.link(try await host.pair(owner: owner, peer: try BluetoothPeer(peer), options: options, systemHID: systemHID)))
        case .removeBond(let peer): try requirePrivilege(); try await host.removeBond(try BluetoothPeer(peer))
        case .bondState(let peer): try requirePrivilege(); return .bondState(await host.bondState(peer: try BluetoothPeer(peer)).rawValue)
        case .listBonds: try requirePrivilege(); return .peers(await host.bondedPeers().map(\.description))
        case .exchangeMTU(let id): return .mtu(try await host.exchangeMTU(owner: owner, connection: id))
        case .readRSSI(let id): return .rssi(try await host.readRSSI(owner: owner, connection: id))
        case .refreshDevice(let id): try await host.refreshDevice(owner: owner, connection: id)
        case .discoverServices(let id, let primary, let uuid):
            let services = try await host.services(owner: owner, connection: id, primary: primary, uuid: uuid.map(Self.uuid))
            return .services(services.map(Self.service))
        case .discoverIncludedServices(let id, let service): return .services(try await gatt(id).includedServices(in: Self.service(service)).map(Self.service))
        case .discoverCharacteristics(let id, let service):
            let result = try await gatt(id).characteristics(in: Self.service(service))
            return .characteristics(result.map { IPCCharacteristic(uuid: $0.uuid.rawValue, declarationHandle: $0.declarationHandle, valueHandle: $0.valueHandle, endHandle: $0.endHandle, properties: $0.properties) })
        case .discoverDescriptors(let id, let characteristic):
            let value = RemoteGATTCharacteristic(uuid: try Self.uuid(characteristic.uuid), declarationHandle: characteristic.declarationHandle, valueHandle: characteristic.valueHandle, endHandle: characteristic.endHandle, properties: characteristic.properties)
            return .descriptors(try await host.descriptors(owner: owner, connection: id, characteristic: value).map { IPCDescriptor(uuid: $0.uuid.rawValue, handle: $0.handle) })
        case .read(let id, let handle, let offset): return .data(try await gatt(id).read(handle: handle, offset: offset))
        case .readByType(let id, let uuid, let start, let end): return .values(try await gatt(id).readByType(uuid: Self.uuid(uuid), start: start, end: end).map { IPCValue(handle: $0.handle, value: $0.value) })
        case .readMultiple(let id, let handles, let variableLength): return .data(try await gatt(id).readMultiple(handles: handles, variableLength: variableLength))
        case .write(let id, let handle, let value, let offset, let withResponse): try await host.write(owner: owner, connection: id, handle: handle, value: value, offset: offset, withResponse: withResponse)
        case .beginReliableWrite(let id): try await host.beginReliableWrite(owner: owner, connection: id)
        case .prepareReliableWrite(let id, let write): try await host.prepareReliableWrite(owner: owner, connection: id, write: .init(handle: write.handle, offset: write.offset, value: write.value))
        case .endReliableWrite(let id, let execute): try await host.endReliableWrite(owner: owner, connection: id, execute: execute)
        case .reliableWrite(let id, let writes): try await gatt(id).reliableWrite(writes.map { RemoteGATTWrite(handle: $0.handle, offset: $0.offset, value: $0.value) })
        case .signedWrite(let id, let handle, let value): try await gatt(id).signedWrite(handle: handle, value: value)
        case .subscribe(let id, let descriptor, let notifications, let indications): try await host.subscribe(owner: owner, connection: id, descriptor: descriptor, notifications: notifications, indications: indications)
        case .publish(let service, let dynamic):
            let handler: GATTServerHandler?
            if dynamic {
                handler = { @Sendable [weak self] request in
                    guard let self else { throw ATTError.unlikelyError }
                    return try await self.serverRequest(request)
                }
            } else { handler = nil }
            let registration = try await host.publish(owner: owner, service: Self.definition(service), handler: handler)
            return .registration(IPCRegistration(handle: registration.handle, endHandle: registration.endHandle, characteristics: registration.characteristics, descriptors: registration.descriptors, includedServices: registration.includedServices))
        case .unpublish(let handle): try await host.unpublish(owner: owner, handle: handle)
        case .clearServices: try await host.clearServices(owner: owner)
        case .advertise(let data, let scanResponse, let connectable): try await host.advertise(owner: owner, data: data, scanResponse: scanResponse, connectable: connectable)
        case .stopAdvertising: try await host.stopAdvertising(owner: owner)
        case .notify(let connection, let handle, let value, let confirm): try await host.notify(owner: owner, handle: handle, value: value, connection: connection, confirm: confirm)
        case .respond(let transaction, let status, let value):
            guard let continuation = serverTransactions.removeValue(forKey: transaction) else { throw BluetoothHostError.invalidHandle }
            if status == 0 { continuation.resume(returning: value) }
            else { continuation.resume(throwing: ATTError(rawValue: status)) }
        case .listenLEChannel(let psm, let secure): try await host.listenChannel(owner: owner, psm: psm, secure: secure)
        case .publishLEChannel(let secure): return .psm(try await host.publishChannel(owner: owner, secure: secure))
        case .unlistenLEChannel(let psm): try await host.unlistenChannel(owner: owner, psm: psm)
        case .setLEChannelAcceptance(let psm, let manual): try await host.setChannelAcceptance(owner: owner, psm: psm, manual: manual)
        case .answerLEChannel(let channel, let accepted): try await host.answerChannel(owner: owner, channel: channel, accepted: accepted)
        case .openLEChannel(let connection, let psm, let secure): return .channel(try await host.openChannel(owner: owner, connection: connection, psm: psm, secure: secure))
        case .leChannelInfo(let channel):
            let info = try await host.channelInfo(owner: owner, identifier: channel)
            return .leChannelInfo(psm: info.psm, localMTU: info.localMTU, remoteMTU: info.remoteMTU)
        case .sendLEChannel(let channel, let data): try await host.sendChannel(owner: owner, identifier: channel, data: data)
        case .receiveLEChannel(let channel): return .data(try await host.receiveChannel(owner: owner, identifier: channel))
        case .closeLEChannel(let channel): try await host.closeChannel(owner: owner, identifier: channel)
        case .createAdvertisingSet(let parameters, let data, let scanResponse): return .advertisingSet(try await host.createAdvertisingSet(owner: owner, parameters: Self.advertising(parameters), data: data, scanResponse: scanResponse))
        case .setAdvertisingData(let handle, let data, let scanResponse): try await host.setAdvertisingData(owner: owner, handle: handle, data: data, scanResponse: scanResponse)
        case .updateAdvertisingParameters(let handle, let parameters): try await host.updateAdvertisingParameters(owner: owner, handle: handle, parameters: Self.advertising(parameters))
        case .enableAdvertisingSet(let handle, let enabled, let duration, let maximumEvents): try await host.enableAdvertisingSet(owner: owner, handle: handle, enabled: enabled, duration: duration, maximumEvents: maximumEvents)
        case .configurePeriodicAdvertising(let handle, let intervalMin, let intervalMax, let includePower, let data): try await host.configurePeriodicAdvertising(owner: owner, handle: handle, parameters: .init(intervalMin: intervalMin, intervalMax: intervalMax, includeTransmitPower: includePower), data: data)
        case .enablePeriodicAdvertising(let handle, let enabled): try await host.enablePeriodicAdvertising(owner: owner, handle: handle, enabled: enabled)
        case .removeAdvertisingSet(let handle): try await host.removeAdvertisingSet(owner: owner, handle: handle)
        case .advertisingAddress(let handle): return .advertisingAddress(try await host.advertisingAddress(owner: owner, handle: handle)?.description)
        case .configurePrivacy(let enabled): try requirePrivilege(); try await host.configurePrivacy(enabled: enabled)
        case .scanSuspendMode: return .scanSuspended(await host.scanSuspended())
        case .suspend: try requirePrivilege(); try await host.suspend()
        case .resume: try requirePrivilege(); try await host.resume()
        case .monitorBattery(let id): return .batteries(try await host.monitorBattery(owner: owner, connection: id).map(Self.battery))
        case .batteryInfo(let peer): return .batteries(await host.batteryInfo(peer: try BluetoothPeer(peer)).map(Self.battery))
        case .reportBattery(let peer, let source, let percentage):
            try requirePrivilege(); try await host.reportBattery(owner: owner, peer: BluetoothPeer(peer), source: source, percentage: percentage)
        case .setBatteryCallback(let enabled): await host.setBatteryCallback(owner: owner, enabled: enabled)
        case .registerBatteryProvider: try requirePrivilege(); await host.registerBatteryProvider(owner: owner)
        case .unregisterBatteryProvider: try requirePrivilege(); await host.unregisterBatteryProvider(owner: owner)
        case .removeBatteryInfo(let peer, let source):
            try requirePrivilege(); await host.removeBatteryInfo(owner: owner, peer: try BluetoothPeer(peer), source: source)
        case .refreshBatteryProviders: await host.refreshBatteryProviders()
        case .devicePolicyEffect(let device):
            let effect = try await host.devicePolicyEffect(peer: BluetoothPeer(device))
            return .devicePolicyEffect(effect.map(Self.policyEffect))
        case .setAdminCallback(let enabled):
            adminCallbackEnabled = enabled
            await host.setAdminCallback(owner: owner, enabled: enabled)
        case .getLocalName: return .localName(await host.localName())
        case .localServiceUUIDs: return .localServiceUUIDs(await host.database.serviceUUIDs().map(\.rawValue))
        case .setLocalName(let name): try requirePrivilege(); try await host.setLocalName(name)
        case .getRemoteDevice(let device):
            try requirePrivilege()
            return .remoteDevice(Self.deviceInfo(try await host.remoteDevice(peer: BluetoothPeer(device))))
        case .listRemoteDevices:
            try requirePrivilege()
            return .remoteDevices(await host.remoteDevices().map(Self.deviceInfo))
        case .setRemoteAlias(let device, let alias):
            try requirePrivilege()
            try await host.setRemoteAlias(peer: BluetoothPeer(device), alias: alias)
        case .refreshRemoteDevice(let connection):
            return .remoteDevice(Self.deviceInfo(try await host.refreshRemoteDevice(owner: owner, connection: connection)))
        case .setDeviceCallback(let enabled):
            try requirePrivilege()
            deviceCallbackEnabled = enabled
            await host.setDeviceCallback(owner: owner, enabled: enabled)
        case .setConnectionCallback(let enabled):
            try requirePrivilege()
            connectionCallbackEnabled = enabled
            await host.setConnectionCallback(owner: owner, enabled: enabled)
        case .connectHIDProfile(let device):
            try requirePrivilege()
            return .link(Self.link(try await host.connectHIDProfile(peer: BluetoothPeer(device))))
        case .disconnectHIDProfile(let device):
            try requirePrivilege()
            try await host.disconnectHIDProfile(peer: BluetoothPeer(device))
        case .readHIDReport(let device, let service, let type, let id):
            try requirePrivilege()
            return .data(try await host.readHIDReport(peer: BluetoothPeer(device), service: service, type: type, id: id))
        case .writeHIDReport(let device, let service, let type, let id, let value):
            try requirePrivilege()
            try await host.writeHIDReport(peer: BluetoothPeer(device), service: service, type: type, id: id, value: value)
        case .controllerDiagnostics:
            try requirePrivilege()
            let value = await host.adapter.controller.statistics()
            return .diagnostics(IPCControllerDiagnostics(commandsSent: value.commandsSent, aclSent: value.aclSent,
                                                          eventsReceived: value.eventsReceived, aclReceived: value.aclReceived,
                                                          resets: value.resets, overflows: value.overflows, capturePath: value.tracePath))
        case .setHCICapture(let enabled):
            try requirePrivilege()
            let path = enabled ? URL(fileURLWithPath: "/var/db/bluetooth/traces/\(UUID().uuidString).btsnoop") : nil
            return .capturePath(try await host.adapter.controller.setTrace(path: path))
        case .updateConnection(let connection, let intervalMin, let intervalMax, let latency, let timeout): try await host.adapter.updateConnection(host.link(owner: owner, connection: connection), intervalMin: intervalMin, intervalMax: intervalMax, latency: latency, timeout: timeout)
        case .readPHY(let connection):
            let phy = try await host.adapter.readPHY(host.link(owner: owner, connection: connection))
            return .phy(tx: phy[0], rx: phy[1])
        case .setPHY(let connection, let tx, let rx, let options): try await host.adapter.setPHY(host.link(owner: owner, connection: connection), tx: tx, rx: rx, options: options)
        case .setDataLength(let connection, let octets, let time): try await host.adapter.setDataLength(host.link(owner: owner, connection: connection), octets: octets, time: time)
        case .openEnhancedBearers(let connection, let count): return .enhancedBearers(try await host.openEnhancedBearers(owner: owner, connection: connection, count: count))
        case .registerPairingAgent(let io, let authenticated):
            try requirePrivilege()
            guard let capabilities = PairingIO(rawValue: io) else { throw BluetoothHostError.invalidParameter }
            let options = PairingOptions(io: capabilities, authenticated: authenticated) { [weak self] prompt in
                await self?.pairingPrompt(prompt) ?? .reject
            }
            try await host.configurePairing(owner: owner, options: options)
        case .unregisterPairingAgent:
            try requirePrivilege()
            try await host.configurePairing(owner: owner, options: nil)
        case .pairingAnswer(let transaction, let accepted, let passkey):
            guard let continuation = pairingTransactions.removeValue(forKey: transaction) else { throw BluetoothHostError.invalidHandle }
            if accepted, let passkey, passkey < 1_000_000 { continuation.resume(returning: .passkey(passkey)) }
            else { continuation.resume(returning: accepted ? .accept : .reject) }
        case .classicController, .setClassicDiscoverable, .setClassicCallback, .listClassicDevices, .refreshClassicDevice, .startClassicInquiry, .stopClassicInquiry,
             .connectClassic, .disconnectClassic, .pairClassic, .cancelClassicPairing, .unpairClassic, .registerClassicPairingAgent, .unregisterClassicPairingAgent,
             .classicPairingAnswer, .findClassicRecords, .publishClassicRecord, .unpublishClassicRecord, .openClassicChannel, .listenClassicChannel,
             .unlistenClassicChannel, .sendClassicChannel, .receiveClassicChannel, .closeClassicChannel:
            return try await executeClassic(request, host.classicHost, owner)
        }
        return .success
    }

    // MARK: Bluetooth Classic

    private func executeClassic(_ request: IPCRequest, _ classic: ClassicHost, _ owner: UUID) async throws -> IPCResponse {
        switch request {
        case .classicController: return .classicController(await classic.controller().map(Self.classicController))
        case .setClassicDiscoverable(let enabled): try requirePrivilege(); try await classic.setDiscoverable(owner: owner, enabled)
        case .setClassicCallback(let enabled):
            classicCallbackEnabled = enabled
            await classic.observe(owner: owner, enabled: enabled, allDevices: peer.privileged)
        case .listClassicDevices: return .classicDevices(await classic.devices(owner: owner, all: peer.privileged).map(Self.classicDevice))
        case .refreshClassicDevice(let device): return .classicDevice(Self.classicDevice(try await classic.refresh(owner: owner, Self.address(device))))
        case .startClassicInquiry(let duration): try await classic.startInquiry(owner: owner, duration: duration.map { .milliseconds($0) })
        case .stopClassicInquiry: await classic.stopInquiry(owner: owner)
        case .connectClassic(let device): try await classic.connect(owner: owner, Self.address(device))
        case .disconnectClassic(let device): try await classic.disconnect(owner: owner, Self.address(device))
        case .pairClassic(let device, let io, let authenticated):
            try requirePrivilege()
            try await classic.pair(owner: owner, Self.address(device), options: classicPairingOptions(io, authenticated))
        case .cancelClassicPairing(let device): try requirePrivilege(); await classic.cancelPairing(try Self.address(device))
        case .unpairClassic(let device): try requirePrivilege(); try await classic.unpair(Self.address(device))
        case .registerClassicPairingAgent(let io, let authenticated):
            try requirePrivilege()
            try await classic.setAgent(owner: owner, classicPairingOptions(io, authenticated))
        case .unregisterClassicPairingAgent: try requirePrivilege(); try await classic.setAgent(owner: owner, nil)
        case .classicPairingAnswer(let transaction, let accepted, let passkey, let pin):
            guard let continuation = classicPairings.removeValue(forKey: transaction) else { throw BluetoothHostError.invalidHandle }
            let answer: ClassicPairingAnswer = if !accepted { .reject } else if let passkey { .passkey(passkey) } else if let pin { .pin(pin) } else { .accept }
            continuation.resume(returning: answer)
        case .findClassicRecords(let device, let service):
            return .classicRecords(try await classic.records(owner: owner, of: service.map(Self.uuid), on: Self.address(device)).map(\.data))
        case .publishClassicRecord(let data):
            guard let record = ServiceRecord(data: data) else { throw BluetoothHostError.invalidParameter }
            return .classicRecord(try await classic.publish(owner: owner, record))
        case .unpublishClassicRecord(let record): try await classic.unpublish(owner: owner, record)
        case .openClassicChannel(let device, let transport, let number, let service, let secure):
            // What is typed on a keyboard goes over these.
            if transport == .l2cap, number == 0x11 || number == 0x13 { try requirePrivilege() }
            return .classicChannel(Self.classicChannel(try await classic.openChannel(owner: owner, Self.address(device), Self.classicTransport(transport),
                                                                                     number: number, service: service.map(Self.uuid), encrypted: secure)))
        case .listenClassicChannel(let transport, let number, let secure):
            // The numbers of the protocols that Bluetooth defines.
            if transport == .l2cap, (1...0x1000).contains(number) { try requirePrivilege() }
            return .classicChannelNumber(try await classic.listen(owner: owner, Self.classicTransport(transport), number: number, encrypted: secure))
        case .unlistenClassicChannel(let transport, let number): try await classic.stopListening(owner: owner, Self.classicTransport(transport), number: number)
        case .sendClassicChannel(let channel, let data): try await classic.send(owner: owner, channel: channel, data)
        case .receiveClassicChannel(let channel): return .data(try await classic.receive(owner: owner, channel: channel))
        case .closeClassicChannel(let channel): try await classic.closeChannel(owner: owner, channel)
        default: throw BluetoothHostError.invalidParameter
        }
        return .success
    }

    private func classicPairingOptions(_ io: UInt8, _ authenticated: Bool) throws -> ClassicPairingOptions {
        guard let capabilities = PairingIO(rawValue: io) else { throw BluetoothHostError.invalidParameter }
        return ClassicPairingOptions(io: capabilities, requiresAuthentication: authenticated) { [weak self] in await self?.classicPairingPrompt($0) ?? .reject }
    }

    /// Ask the client. The host cancels this when the pairing ends or there is no answer in time.
    private func classicPairingPrompt(_ prompt: ClassicPairingPrompt) async -> ClassicPairingAnswer {
        guard !closed, classicPairings.count < 8 else { return .reject }
        let id = UUID()
        let (device, kind, number, pin): (BluetoothAddress, String, UInt32?, String?) = switch prompt {
        case .authorize(let device): (device, "authorize", nil, nil)
        case .confirmNumber(let device, let number): (device, "confirm", number, nil)
        case .enterPasskey(let device): (device, "passkey", nil, nil)
        case .enterPIN(let device): (device, "pin", nil, nil)
        case .showPasskey(let device, let number): (device, "displayPasskey", number, nil)
        case .showPIN(let device, let pin): (device, "displayPIN", nil, pin)
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume(returning: .reject); return }
                classicPairings[id] = continuation
                peer.send(IPCEvent.classicPairingPrompt(transaction: id, peer: device.rawValue, kind: kind, number: number, pin: pin), event: true)
            }
        } onCancel: { Task { await self.endClassicPairing(id) } }
    }
    private func endClassicPairing(_ id: UUID) {
        guard let continuation = classicPairings.removeValue(forKey: id) else { return }
        continuation.resume(returning: .reject)
        if !closed { peer.send(IPCEvent.classicPairingEnded(transaction: id), event: true) }
    }
    private func refuseClassicPairings() { for id in Array(classicPairings.keys) { endClassicPairing(id) } }

    private func classicEvent(_ event: ClassicHostEvent, owner: UUID) {
        guard !closed, owner == self.owner else { return }
        let message: IPCEvent = switch event {
        case .controllerChanged(let state): .classicControllerChanged(state.map(Self.classicController))
        case .deviceFound(let device): .classicDeviceFound(Self.classicDevice(device))
        case .deviceChanged(let device): .classicDeviceChanged(Self.classicDevice(device))
        case .deviceRemoved(let address): .classicDeviceRemoved(peer: address.rawValue)
        case .inquiryFinished(let error): .classicInquiryFinished(error: error.map(Self.error))
        case .channelOpened(let channel): .classicChannelOpened(Self.classicChannel(channel))
        }
        peer.send(message, event: true)
    }

    private static func address(_ text: String) throws -> BluetoothAddress {
        guard let address = BluetoothAddress(rawValue: text.uppercased()) else { throw BluetoothHostError.invalidParameter }
        return address
    }
    private static func classicTransport(_ value: IPCClassicTransport) -> ClassicTransport { value == .rfcomm ? .rfcomm : .l2cap }
    private static func classicController(_ value: ClassicControllerState) -> IPCClassicController {
        IPCClassicController(address: value.address.rawValue, name: value.name, deviceClass: value.deviceClass, discoverable: value.discoverable, connectable: value.connectable)
    }
    private static func classicDevice(_ value: ClassicDevice) -> IPCClassicDevice {
        IPCClassicDevice(peer: value.address.rawValue, name: value.name, deviceClass: value.deviceClass, rssi: value.rssi, services: value.services.map(\.rawValue),
                         paired: value.paired, connected: value.connected)
    }
    private static func classicChannel(_ value: ClassicChannelInfo) -> IPCClassicChannel {
        IPCClassicChannel(identifier: value.identifier, peer: value.address.rawValue, transport: value.transport == .rfcomm ? .rfcomm : .l2cap, number: value.number,
                          incomingMTU: value.incomingMTU, outgoingMTU: value.outgoingMTU)
    }

    private func requirePrivilege() throws { guard peer.privileged else { throw BluetoothHostError.unauthorized } }

    private func serverRequest(_ request: GATTServerRequest) async throws -> Data? {
        guard !closed, serverTransactions.count < 64 else { throw ATTError.insufficientResources }
        let id = UUID()
        let event: IPCEvent
        switch request {
        case .read(let peer, let handle, let offset, let maximum): event = .serverRead(transaction: id, peer: peer.description, handle: handle, offset: offset, maximumLength: maximum)
        case .write(let peer, let writes, let prepared): event = .serverWrite(transaction: id, peer: peer.description, writes: writes.map { IPCValue(handle: $0.handle, value: $0.value) }, prepared: prepared)
        case .subscription(let address, let handle, let configuration):
            peer.send(IPCEvent.subscription(peer: address.description, handle: handle, configuration: configuration), event: true)
            return nil
        }
        return try await withCheckedThrowingContinuation { continuation in
            serverTransactions[id] = continuation
            peer.send(event, event: true)
            Task { [weak self] in try? await Task.sleep(for: .seconds(20)); await self?.expireServer(id) }
        }
    }

    private func expireServer(_ id: UUID) { serverTransactions.removeValue(forKey: id)?.resume(throwing: ATTError.unlikelyError) }

    private func pairingPrompt(_ prompt: PairingPrompt) async -> PairingAnswer {
        guard !closed, pairingTransactions.count < 8 else { return .reject }
        let id = UUID()
        let event: IPCEvent
        switch prompt {
        case .authorize(let peer): event = .pairingPrompt(transaction: id, peer: peer.description, kind: "authorize", number: nil)
        case .showPasskey(let peer, let number): event = .pairingPrompt(transaction: id, peer: peer.description, kind: "display", number: number)
        case .enterPasskey(let peer): event = .pairingPrompt(transaction: id, peer: peer.description, kind: "input", number: nil)
        case .confirmNumber(let peer, let number): event = .pairingPrompt(transaction: id, peer: peer.description, kind: "confirm", number: number)
        }
        return await withCheckedContinuation { continuation in
            pairingTransactions[id] = continuation
            peer.send(event, event: true)
            Task { [weak self] in try? await Task.sleep(for: .seconds(25)); await self?.expirePairing(id) }
        }
    }

    private func expirePairing(_ id: UUID) { pairingTransactions.removeValue(forKey: id)?.resume(returning: .reject) }

    private func event(_ event: BluetoothHostEvent, owner: UUID) {
        guard !closed, owner == self.owner else { return }
        switch event {
        case .adapter(let adapter): peer.send(IPCEvent.adapter(adapter.map(Self.adapter)), event: true)
        case .advertisement(let advertisement):
            if legacyScan {
                let rssi = advertisement.rssi.map(String.init) ?? "127"
                let hid = advertisement.serviceUUIDs.contains { $0.bit128 == BluetoothUUID.bit16(0x1812).bit128 } ? "HID " : ""
                peer.sendLine("\(advertisement.peer) \(rssi) dBm \(hid)\(advertisement.localName ?? "")\n")
            }
            peer.send(IPCEvent.advertisement(peer: advertisement.peer.description, data: advertisement.data, rssi: advertisement.rssi, name: advertisement.localName, eventType: advertisement.eventType, sid: advertisement.sid), event: true)
        case .discoveryChanged(let discovering): peer.send(IPCEvent.discoveryChanged(discovering), event: true)
        case .discoveryFinished: peer.send(IPCEvent.discoveryFinished, event: true)
        case .advertisementFound(let id, let report):
            peer.send(IPCEvent.advertisementFound(id: id, peer: report.peer.description, data: report.data, rssi: report.rssi,
                                                  name: report.localName, eventType: report.eventType, sid: report.sid), event: true)
        case .advertisementLost(let id, let report):
            peer.send(IPCEvent.advertisementLost(id: id, peer: report.peer.description, data: report.data, rssi: report.rssi,
                                                 name: report.localName, eventType: report.eventType, sid: report.sid), event: true)
        case .connected(let link): peer.send(IPCEvent.connected(Self.link(link)), event: true)
        case .disconnected(let id, let reason): peer.send(IPCEvent.disconnected(connection: id, reason: reason), event: true)
        case .linkUpdated(let id, let update): peer.send(IPCEvent.linkUpdated(connection: id, update: Self.linkUpdate(update)), event: true)
        case .mtuChanged(let id, let mtu): peer.send(IPCEvent.mtuChanged(connection: id, mtu: mtu), event: true)
        case .bondStateChanged(let device, let state): peer.send(IPCEvent.bondStateChanged(peer: device.description, state: state.rawValue), event: true)
        case .deviceKeyMissing(let device): peer.send(IPCEvent.deviceKeyMissing(peer: device.description), event: true)
        case .security(let id, let value): peer.send(IPCEvent.security(connection: id, encrypted: value.encrypted, authenticated: value.authenticated, secureConnections: value.secureConnections, keySize: value.keySize), event: true)
        case .value(let id, let value): peer.send(IPCEvent.value(connection: id, handle: value.handle, data: value.value, indication: value.indication), event: true)
        case .databaseChanged(let id): peer.send(IPCEvent.databaseChanged(connection: id), event: true)
        case .incomingChannel(let connection, let channel, let psm): peer.send(IPCEvent.incomingChannel(connection: connection, channel: channel, psm: psm), event: true)
        case .advertisingStopped(let handle, let status, let completedEvents): peer.send(IPCEvent.advertisingStopped(handle: handle, status: status, completedEvents: completedEvents), event: true)
        case .suspended(let value): peer.send(IPCEvent.suspended(value), event: true)
        case .battery(let value): peer.send(IPCEvent.battery(Self.battery(value)), event: true)
        case .batteryInfoChanged(let identity, let readings):
            peer.send(IPCEvent.batteryInfoChanged(peer: identity.description, readings: readings.map(Self.battery)), event: true)
        case .refreshBatteryInfo: peer.send(IPCEvent.refreshBatteryInfo, event: true)
        case .localNameChanged(let name): peer.send(IPCEvent.localNameChanged(name), event: true)
        case .remoteDeviceChanged(let device): peer.send(IPCEvent.remoteDeviceChanged(Self.deviceInfo(device)), event: true)
        case .remoteDeviceCleared(let device): peer.send(IPCEvent.remoteDeviceCleared(peer: device.description), event: true)
        case .connectionObserved(let link): peer.send(IPCEvent.connectionObserved(Self.link(link)), event: true)
        case .disconnectionObserved(let link, let reason):
            peer.send(IPCEvent.disconnectionObserved(link: Self.link(link), reason: reason), event: true)
        case .connectionFailed(let device, let error):
            peer.send(IPCEvent.connectionFailed(peer: device.description, error: Self.error(error)), event: true)
        case .allowedServicesChanged(let services):
            peer.send(IPCEvent.allowedServicesChanged(services.map(\.rawValue)), event: true)
        case .devicePolicyEffectChanged(let identity, let effect):
            peer.send(IPCEvent.devicePolicyEffectChanged(peer: identity.description, effect: Self.policyEffect(effect)), event: true)
        }
    }

    private func legacy(_ command: String, address: String?, seconds: Int64, passkey: Int64?) async {
        defer { legacyTask = nil; legacyScan = false; peer.sendLine("", done: true) }
        do {
            guard let host, !switching else { peer.sendLine("error: no controller\n"); return }
            let owner = self.owner
            switch command {
            case "status":
                if let status = await host.legacyStatus() { peer.sendLine(status + "\n") }
                else { peer.sendLine("error: no controller\n") }
            case "scan":
                guard (1...120).contains(seconds) else { throw BluetoothHostError.invalidParameter }
                legacyScan = true
                try await host.startScan(owner: owner)
                do { try await Task.sleep(for: .seconds(seconds)) }
                catch { try? await host.stopScan(owner: owner); throw error }
                try await host.stopScan(owner: owner)
                peer.sendLine("scan done, \(seconds) seconds\n")
            case "list": for line in await host.legacyBondList() { peer.sendLine(line + "\n") }
            case "remove":
                guard let address else { throw BluetoothHostError.invalidParameter }
                try await host.removeBond(BluetoothPeer(address))
                peer.sendLine("removed \(address)\n")
            case "pair":
                guard let address, passkey.map({ (0..<1_000_000).contains($0) }) ?? true else { throw BluetoothHostError.invalidParameter }
                let connection = peer
                let options = PairingOptions(io: .displayOnly, authenticated: true, fixedPasskey: passkey.map(UInt32.init)) { prompt in
                    switch prompt {
                    case .authorize: return .accept
                    case .showPasskey(_, let number): connection.sendLine(String(format: "passkey %06u: type it on the keyboard, then Enter\n", number)); return .accept
                    case .enterPasskey: if let passkey { return .passkey(UInt32(passkey)) }; return .reject
                    case .confirmNumber(_, let number): return passkey == Int64(number) ? .accept : .reject
                    }
                }
                peer.sendLine("connecting\n")
                _ = try await host.pair(owner: owner, peer: BluetoothPeer(address), options: options, systemHID: true)
                peer.sendLine("paired \(address)\n")
            default: throw BluetoothHostError.unsupported
            }
        } catch { peer.sendLine("error: \(Self.error(error).message)\n") }
    }

    func close() async {
        guard !closed else { return }
        closed = true
        for request in requests.values { request.task.cancel() }
        requests.removeAll()
        legacyTask?.cancel()
        legacyTask = nil
        eventTask?.cancel()
        eventTask = nil
        classicEventTask?.cancel()
        classicEventTask = nil
        registryTask?.cancel()
        registryTask = nil
        for continuation in serverTransactions.values { continuation.resume(throwing: ATTError.unlikelyError) }
        serverTransactions.removeAll()
        for continuation in pairingTransactions.values { continuation.resume(returning: .reject) }
        pairingTransactions.removeAll()
        refuseClassicPairings()
        await host?.unregister(owner)
    }

    private static func advertising(_ value: IPCAdvertisingParameters) -> LEAdvertisingParameters {
        .init(connectable: value.connectable, scannable: value.scannable, legacy: value.legacy, intervalMin: value.intervalMin, intervalMax: value.intervalMax, primaryPHY: value.primaryPHY, secondaryPHY: value.secondaryPHY, sid: value.sid, includeTransmitPower: value.includeTransmitPower)
    }
    private static func scanFilter(_ filter: IPCScanFilter) throws -> LEScanFilter {
        try LEScanFilter(services: filter.services.map(Self.uuid), peer: filter.peer.map(BluetoothPeer.init), namePrefix: filter.namePrefix,
                         manufacturer: filter.manufacturer, manufacturerData: filter.manufacturerData, manufacturerMask: filter.manufacturerMask,
                         serviceDataUUID: filter.serviceDataUUID.map(Self.uuid), serviceData: filter.serviceData, serviceDataMask: filter.serviceDataMask)
    }

    private static func deviceInfo(_ device: BluetoothRemoteDeviceInfo) -> IPCRemoteDeviceInfo {
        let identifier = device.identifier.map { IPCPnPIdentifier(vendorSource: $0.vendorSource, vendor: $0.vendor,
                                                                  product: $0.product, version: $0.version) }
        return IPCRemoteDeviceInfo(peer: device.peer.description, name: device.name, alias: device.alias,
                                   appearance: device.appearance, identifier: identifier, rssi: device.rssi,
                                   services: device.services.map(\.rawValue), bonded: device.bonded, connected: device.connected,
                                   connecting: device.connecting, systemHID: device.systemHID, wakeAllowed: device.wakeAllowed)
    }

    private static func policyEffect(_ effect: BluetoothDevicePolicyEffect) -> IPCDevicePolicyEffect {
        IPCDevicePolicyEffect(blockedServices: effect.blockedServices.map(\.rawValue), affected: effect.affected)
    }

    private static func uuid(_ string: String) throws -> BluetoothUUID {
        guard let value = BluetoothUUID(rawValue: string) else { throw BluetoothHostError.invalidParameter }
        return value
    }
    private static func adapter(_ value: LEControllerInfo) -> IPCAdapter {
        IPCAdapter(identifier: value.transport.identifier, address: value.address.description, vendor: value.transport.vendor, product: value.transport.product, features: value.features,
                   supportedStates: value.supportedStates, supportedRoles: value.supportedRoles, advertisingSets: value.advertisingSets,
                   maximumAdvertisingDataLength: value.maximumAdvertisingDataLength)
    }
    private static func battery(_ value: BluetoothBatteryInfo) -> IPCBatteryInfo {
        IPCBatteryInfo(peer: value.peer.description, source: value.source, percentage: value.percentage)
    }
    private static func managedAdapter(_ value: ManagedBluetoothAdapter) -> IPCManagedAdapter {
        IPCManagedAdapter(identifier: value.identifier, adapter: adapter(value.info), available: value.available,
                          enabled: value.enabled, ready: value.ready, isDefault: value.isDefault)
    }
    private static func linkUpdate(_ update: LELinkUpdate) -> IPCLinkUpdate {
        switch update {
        case .parameters(let status, let interval, let latency, let timeout):
            return .parameters(status: status, interval: interval, latency: latency, timeout: timeout)
        case .phy(let status, let tx, let rx): return .phy(status: status, tx: tx, rx: rx)
        case .dataLength(let txOctets, let txTime, let rxOctets, let rxTime):
            return .dataLength(txOctets: txOctets, txTime: txTime, rxOctets: rxOctets, rxTime: rxTime)
        case .subrate(let status, let factor, let latency, let continuation, let timeout):
            return .subrate(status: status, factor: factor, latency: latency, continuation: continuation, timeout: timeout)
        }
    }
    private static func link(_ value: LELink) -> IPCLink { IPCLink(identifier: value.identifier, peer: value.peer.description, central: value.central) }
    private static func service(_ value: RemoteGATTService) -> IPCService { IPCService(uuid: value.uuid.rawValue, handle: value.handle, endHandle: value.endHandle, primary: value.primary) }
    private static func service(_ value: IPCService) throws -> RemoteGATTService { RemoteGATTService(uuid: try uuid(value.uuid), handle: value.handle, endHandle: value.endHandle, primary: value.primary) }
    private static func definition(_ value: IPCServiceDefinition) throws -> GATTServiceDefinition {
        try GATTServiceDefinition(uuid: uuid(value.uuid), primary: value.primary, characteristics: value.characteristics.map { characteristic in
            try GATTCharacteristicDefinition(uuid: uuid(characteristic.uuid), properties: characteristic.properties, permissions: characteristic.permissions, value: characteristic.value,
                descriptors: characteristic.descriptors.map { try GATTDescriptorDefinition(uuid: uuid($0.uuid), permissions: $0.permissions, value: $0.value) })
        }, includedServices: value.includedServices)
    }
    private static func error(_ error: any Error) -> IPCError {
        if let error = error as? IPCError { return error }
        if let error = error as? ATTErrorResponse { return IPCError(domain: "att", code: Int(error.error.rawValue), message: error.error.description) }
        if let error = error as? ATTError { return IPCError(domain: "att", code: Int(error.rawValue), message: error.description) }
        if let error = error as? SMPFailure { return IPCError(domain: "smp", code: Int(error.reason), message: "Pairing failed") }
        if case BluetoothHostError.controllerStatus(let status) = error { return IPCError(domain: "hci", code: Int(status), message: "Controller status \(status)") }
        return IPCError(domain: "host", code: 1, message: String(describing: error))
    }
}
