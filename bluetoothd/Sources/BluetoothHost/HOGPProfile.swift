import Foundation
import Bluetooth

/// HID-over-GATT profile consuming the general GATT client interface.
public actor HOGPProfile {
    private struct Report: Sendable {
        let id: UInt8
        let type: UInt8 // HID Report Reference: input 1, output 2, feature 3.
        let handle: UInt16
        let properties: UInt8
        let cccd: UInt16?
    }
    private struct Device: Sendable {
        let device: any HIDDevice
        let reports: [Report]
    }

    private let peer: BluetoothPeer
    private let client: HostGATTClient
    private let factory: HIDDeviceFactory
    private let subscriptions: RemoteSubscriptions?
    private let owner: UUID?
    private var devices: [Device] = []
    private var serviceChangedHandle: UInt16?
    private var refreshing = false
    public private(set) var deviceName: String?

    public init(peer: BluetoothPeer, client: HostGATTClient, factory: @escaping HIDDeviceFactory) {
        self.peer = peer
        self.client = client
        self.factory = factory
        self.subscriptions = nil
        self.owner = nil
    }

    init(peer: BluetoothPeer, client: HostGATTClient, factory: @escaping HIDDeviceFactory,
         subscriptions: RemoteSubscriptions, owner: UUID) {
        self.peer = peer; self.client = client; self.factory = factory
        self.subscriptions = subscriptions; self.owner = owner
    }

    private func subscribe(descriptor: UInt16, notifications: Bool, indications: Bool) async throws {
        if let subscriptions, let owner {
            try await subscriptions.subscribe(owner: owner, descriptor: descriptor,
                                              configuration: (notifications ? 1 : 0) | (indications ? 2 : 0))
        } else { try await client.subscribe(descriptor: descriptor, notifications: notifications, indications: indications) }
    }

    /// Discover and subscribe to HID services on an encrypted link.
    public func connect() async throws {
        guard devices.isEmpty else { return }
        _ = try? await client.bearer.exchangeMTU()
        let services = try await client.services()
        let hid = services.filter { $0.uuid.bit128 == BluetoothUUID.bit16(0x1812).bit128 }
        guard !hid.isEmpty, hid.count <= 4 else { throw BluetoothHostError.unsupported }
        var name = peer.address.description
        var vendor: UInt16 = 0, product: UInt16 = 0, version: UInt16 = 0
        for service in services {
            if service.uuid == .bit16(0x1800) {
                if let characteristic = try? await client.characteristics(in: service).first(where: { $0.uuid == .bit16(0x2a00) }),
                   let data = try? await client.read(handle: characteristic.valueHandle), let value = String(data: data, encoding: .utf8) {
                    name = value
                }
            } else if service.uuid == .bit16(0x180a) {
                if let characteristic = try? await client.characteristics(in: service).first(where: { $0.uuid == .bit16(0x2a50) }),
                   let data = try? await client.read(handle: characteristic.valueHandle), data.count == 7 {
                    vendor = data.uint16(at: 1); product = data.uint16(at: 3); version = data.uint16(at: 5)
                }
            }
        }
        deviceName = name
        do {
            for service in hid {
                let characteristics = try await client.characteristics(in: service)
                guard let descriptor = characteristics.first(where: { $0.uuid == .bit16(0x2a4b) }) else { throw BluetoothHostError.unsupported }
                let map = try await client.read(handle: descriptor.valueHandle, maximumLength: 4096)
                guard !map.isEmpty, map.count <= 4096 else { throw BluetoothHostError.invalidPacket }
                if let mode = characteristics.first(where: { $0.uuid == .bit16(0x2a4e) }) {
                    try await client.write(handle: mode.valueHandle, value: Data([1]), withResponse: mode.properties & 0x08 != 0)
                }
                var reports: [Report] = []
                for characteristic in characteristics where characteristic.uuid == .bit16(0x2a4d) {
                    let descriptors = try await client.descriptors(in: characteristic)
                    await subscriptions?.remember(characteristic, descriptors: descriptors)
                    guard let reference = descriptors.first(where: { $0.uuid == .bit16(0x2908) }) else { continue }
                    let value = try await client.read(handle: reference.handle)
                    guard value.count == 2, (1...3).contains(value[1]) else { throw BluetoothHostError.invalidPacket }
                    let cccd = descriptors.first(where: { $0.uuid == .bit16(0x2902) })?.handle
                    reports.append(Report(id: value[0], type: value[1], handle: characteristic.valueHandle, properties: characteristic.properties, cccd: cccd))
                }
                guard reports.contains(where: { $0.type == 1 && $0.cccd != nil }) else { throw BluetoothHostError.unsupported }
                let definition = HIDDeviceDefinition(peer: peer, reportMap: map, name: name, vendor: vendor, product: product, version: version)
                let outputReports = reports
                let client = self.client
                let device = try await factory(definition) { type, reportID, value in
                    let reportType = type + 1
                    guard let report = outputReports.first(where: { $0.type == reportType && $0.id == reportID }), value.count <= 512 else {
                        throw BluetoothHostError.invalidHandle
                    }
                    let data = reportID != 0 && value.first == reportID ? Data(value.dropFirst()) : value
                    try await client.write(handle: report.handle, value: data, withResponse: report.properties & 0x08 != 0)
                }
                devices.append(Device(device: device, reports: reports))
                for report in reports where report.type == 1 {
                    if let cccd = report.cccd {
                        try await subscribe(descriptor: cccd, notifications: report.properties & 0x10 != 0, indications: report.properties & 0x10 == 0 && report.properties & 0x20 != 0)
                    }
                }
            }
            if let gatt = services.first(where: { $0.uuid == .bit16(0x1801) }),
               let changed = try await client.characteristics(in: gatt).first(where: { $0.uuid == .bit16(0x2a05) }) {
                let descriptors = try await client.descriptors(in: changed)
                await subscriptions?.remember(changed, descriptors: descriptors)
                if let cccd = descriptors.first(where: { $0.uuid == .bit16(0x2902) }) {
                    serviceChangedHandle = changed.valueHandle
                    try await subscribe(descriptor: cccd.handle, notifications: false, indications: true)
                }
            }
        } catch { await close(); throw error }
    }

    private func report(service: Int, type: UInt8, id: UInt8) throws -> Report {
        guard devices.indices.contains(service), let report = devices[service].reports.first(where: { $0.type == type && $0.id == id }) else {
            throw BluetoothHostError.invalidHandle
        }
        return report
    }

    /// Read the on-air value of an individual HID report characteristic.
    public func readReport(service: Int, type: UInt8, id: UInt8) async throws -> Data {
        let report = try report(service: service, type: type, id: id)
        guard report.properties & 0x02 != 0 else { throw BluetoothHostError.unsupported }
        return try await client.read(handle: report.handle)
    }

    /// Write a HID output or feature report. The report ID is a separate argument.
    public func writeReport(service: Int, type: UInt8, id: UInt8, value: Data) async throws {
        let report = try report(service: service, type: type, id: id)
        guard type == 2 || type == 3, report.properties & 0x0c != 0 else { throw BluetoothHostError.unsupported }
        guard value.count <= 512 else { throw BluetoothHostError.invalidParameter }
        try await client.write(handle: report.handle, value: value, withResponse: report.properties & 0x08 != 0)
    }

    /// Forward a report or invalidate and rebuild the profile after Service Changed.
    public func value(_ update: GATTValueUpdate, forwardInput: Bool = true) async throws {
        if update.handle == serviceChangedHandle {
            guard !refreshing else { return }
            refreshing = true
            defer { refreshing = false }
            await close()
            try await connect()
            return
        }
        guard forwardInput, update.value.count <= 512 else { return }
        for device in devices {
            guard let report = device.reports.first(where: { $0.type == 1 && $0.handle == update.handle }) else { continue }
            let value = report.id == 0 ? update.value : Data([report.id]) + update.value
            try? await device.device.input(report: value)
        }
    }

    public func close() async {
        let current = devices
        devices.removeAll()
        serviceChangedHandle = nil
        for device in current { await device.device.close() }
    }
}
