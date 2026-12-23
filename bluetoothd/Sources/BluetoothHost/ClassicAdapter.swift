import Foundation
import Bluetooth

/// BR/EDR capabilities of a controller.
public struct ClassicControllerInfo: Equatable, Sendable {
    public let address: BluetoothAddress
    public let features: UInt64

    public var inquiryRSSI: Bool { features & (1 << 30) != 0 }
    public var extendedInquiry: Bool { features & (1 << 48) != 0 }
    public var secureSimplePairing: Bool { features & (1 << 51) != 0 }
    var extendedFeatures: Bool { features & (1 << 63) != 0 }
}

/// A device's answer to an inquiry.
public struct ClassicInquiryResult: Equatable, Sendable {
    public let address: BluetoothAddress
    /// The 24-bit class of device.
    public let deviceClass: UInt32
    public let rssi: Int8?
    public let pageScanRepetitionMode: UInt8
    public let clockOffset: UInt16
    /// The extended inquiry response, in the format of advertising data.
    public let data: Data

    public var localName: String? { AdvertisementElement.localName(in: data) }
    public var serviceUUIDs: [BluetoothUUID] { AdvertisementElement.serviceUUIDs(in: data) }

    /// Decode the results of an inquiry result event, of any of its three kinds.
    static func decode(_ event: HCIEvent) -> [Self] {
        guard let count = event.parameters.first, count > 0 else { return [] }
        let data = event.parameters
        // The kinds differ in where the class begins, and in what follows the clock offset.
        let length = event.code == 0x2f ? 254 : 14
        let classOffset = event.code == 0x02 ? 9 : 8
        guard [0x02, 0x22, 0x2f].contains(event.code), data.count == 1 + Int(count) * length, event.code != 0x2f || count == 1 else { return [] }
        return (0..<Int(count)).compactMap { index in
            let entry = Data(data[(1 + index * length)..<(1 + (index + 1) * length)])
            guard let address = BluetoothAddress(data: Data(entry[0..<6]))?.littleEndian else { return nil }
            let rssi = event.code == 0x02 ? nil : Int8(bitPattern: entry[13])
            return Self(address: address, deviceClass: entry.uint24(at: classOffset), rssi: rssi == 127 ? nil : rssi,
                        pageScanRepetitionMode: entry[6], clockOffset: entry.uint16(at: classOffset + 3) & 0x7fff,
                        data: Data(entry.dropFirst(14)))
        }
    }
}

/// A BR/EDR connection and its controller-assigned handle.
public struct ClassicLink: Equatable, Sendable {
    public let identifier: UUID
    public let handle: UInt16
    public let address: BluetoothAddress
    /// Whether the other device made the connection.
    public let incoming: Bool
    /// The class that an incoming connection told.
    public let deviceClass: UInt32?
}

/// Inquiry results, link events and controller changes.
public enum ClassicAdapterEvent: Sendable {
    case ready(ClassicControllerInfo)
    case found(ClassicInquiryResult)
    /// The inquiry ended other than by a request to stop it.
    case inquiryFinished((any Error)?)
    case connected(ClassicLink)
    case disconnected(ClassicLink, reason: UInt8)
    case l2cap(L2CAPPacket)
    case hci(HCIEvent)
    case unavailable(BluetoothHostError)
}

/// Controls BR/EDR on a controller that `LEAdapter` has opened.
public actor ClassicAdapter {
    private enum PageResult: Sendable { case link(ClassicLink), name(String) }
    private enum PageKind { case connection, name }
    /// A connection or a name request. Both page the device, so there is one at a time.
    private struct Page {
        let id: UUID
        let kind: PageKind
        let address: BluetoothAddress
        let continuation: CheckedContinuation<PageResult, any Error>
        let timer: Task<Void, Never>
    }

    /// Events of inquiries, names, connections and pairing, besides those of LE.
    static let eventMask: UInt64 = [1, 2, 3, 4, 5, 6, 7, 8, 18, 22, 23, 24, 34, 47, 49, 50, 51, 52, 54, 59].reduce(LEAdapter.eventMask) { $0 | (1 << ($1 - 1)) }
    /// The most an inquiry command takes, in units of 1.28 seconds.
    private static let longestInquiry = 48

    public let controller: HCIController
    public private(set) var info: ClassicControllerInfo?
    private var opening = false
    private var receiver: Task<Void, Never>?
    private var listeners: [UUID: AsyncStream<ClassicAdapterEvent>.Continuation] = [:]
    private var links: [UInt16: ClassicLink] = [:]
    private var reassembler = L2CAPReassembler()
    private var page: Page?
    private var accepting: [BluetoothAddress: UInt32] = [:]
    private var inquiry: (id: UUID, deadline: ContinuousClock.Instant?)?
    private var inquiryRunning = false
    /// What an inquiry told of a device: its class, and how to page it.
    private var pageHints: [BluetoothAddress: (mode: UInt8, clock: UInt16, deviceClass: UInt32)] = [:]
    private var name = ""
    private var deviceClass: UInt32 = 0
    private var discoverable = false
    private var connectable = false
    private var suspended = false

    public init(controller: HCIController) { self.controller = controller }

    public func events() -> AsyncStream<ClassicAdapterEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: ClassicAdapterEvent.self, bufferingPolicy: .bufferingOldest(512))
        listeners[id] = continuation
        if let info { continuation.yield(.ready(info)) }
        continuation.onTermination = { [weak self] _ in Task { await self?.removeListener(id) } }
        return stream
    }

    private func removeListener(_ id: UUID) { listeners.removeValue(forKey: id) }
    private func emit(_ event: ClassicAdapterEvent) {
        for (id, continuation) in listeners {
            if case .dropped = continuation.yield(event) {
                continuation.finish()
                listeners.removeValue(forKey: id)
            }
        }
    }

    /// Discover the BR/EDR features of an open controller. An LE-only controller is unsupported, and stays usable for LE.
    public func open() async throws -> ClassicControllerInfo {
        guard !opening, info == nil else { throw BluetoothHostError.busy }
        opening = true
        defer { opening = false }
        let featureBytes = try await controller.command(opcode: 0x1003)
        guard featureBytes.count == 8 else { throw BluetoothHostError.unsupported }
        let features = UInt64(featureBytes.uint32(at: 0)) | (UInt64(featureBytes.uint32(at: 4)) << 32)
        guard features & (1 << 37) == 0 else { throw BluetoothHostError.unsupported }
        let addressBytes = try await controller.command(opcode: 0x1009)
        guard let address = BluetoothAddress(data: addressBytes)?.littleEndian else { throw BluetoothHostError.invalidPacket }
        if await controller.hasClassicBuffers() {
            let buffer = try await controller.command(opcode: 0x1005)
            guard buffer.count == 7 else { throw BluetoothHostError.invalidPacket }
            try await controller.configureClassicACL(length: Int(buffer.uint16(at: 0)), count: Int(buffer.uint16(at: 3)))
        }
        let value = ClassicControllerInfo(address: address, features: features)
        receiver?.cancel()
        let stream = await controller.events()
        receiver = Task { [weak self] in
            for await event in stream { await self?.receive(event) }
            if !Task.isCancelled { await self?.reset(.queueOverflow) }
        }
        do {
            _ = try await controller.command(opcode: 0x0c01, parameters: Data(littleEndian: Self.eventMask))
            if value.extendedInquiry || value.inquiryRSSI {
                _ = try await controller.command(opcode: 0x0c45, parameters: Data([value.extendedInquiry ? 2 : 1]))
            }
            if value.secureSimplePairing {
                _ = try await controller.command(opcode: 0x0c56, parameters: Data([1]))
                try await enableSecureConnections(value)
            }
        } catch {
            receiver?.cancel()
            receiver = nil
            throw error
        }
        info = value
        emit(.ready(value))
        return value
    }

    /// Let pairing use the P-256 curve, and links AES-CCM, on controllers that have them.
    private func enableSecureConnections(_ info: ClassicControllerInfo) async throws {
        guard info.extendedFeatures else { return }
        let page = try await controller.command(opcode: 0x1004, parameters: Data([2]))
        guard page.count == 10 else { throw BluetoothHostError.invalidPacket }
        if page[3] & 1 != 0 { _ = try await controller.command(opcode: 0x0c7a, parameters: Data([1])) }
    }

    /// Stop using BR/EDR. The controller belongs to the LE adapter, which closes it.
    public func close() {
        receiver?.cancel()
        receiver = nil
        if info != nil { reset(.disconnected) }
    }

    public func connectedLinks() -> [ClassicLink] { Array(links.values) }

    /// The class of a device, if it told it when it was found or connected.
    public func deviceClass(of address: BluetoothAddress) -> UInt32? {
        links.values.first { $0.address == address }?.deviceClass ?? pageHints[address]?.deviceClass
    }

    // MARK: Visibility

    /// Set the name and class of device that other devices are told.
    public func setIdentity(name: String, deviceClass: UInt32) async throws {
        guard info != nil else { throw BluetoothHostError.unavailable }
        guard deviceClass <= 0xff_ffff else { throw BluetoothHostError.invalidParameter }
        let bytes = Self.prefix(of: name, count: 248)
        _ = try await controller.command(opcode: 0x0c13, parameters: bytes + Data(repeating: 0, count: 248 - bytes.count))
        _ = try await controller.command(opcode: 0x0c24, parameters: Data([UInt8(deviceClass & 0xff), UInt8(deviceClass >> 8 & 0xff), UInt8(deviceClass >> 16)]))
        if info?.extendedInquiry == true {
            // The name, shortened if it is long, without error correction.
            let short = Self.prefix(of: name, count: 238)
            let element = try AdvertisementElement(type: short.count == bytes.count ? 0x09 : 0x08, value: short).data
            _ = try await controller.command(opcode: 0x0c52, parameters: Data([0]) + element + Data(repeating: 0, count: 240 - element.count))
        }
        (self.name, self.deviceClass) = (name, deviceClass)
    }

    /// Whether inquiries find the controller, and whether other devices can connect to it.
    public func setVisibility(discoverable: Bool, connectable: Bool) async throws {
        guard info != nil else { throw BluetoothHostError.unavailable }
        if !suspended { try await writeScan(discoverable: discoverable, connectable: connectable) }
        (self.discoverable, self.connectable) = (discoverable, connectable)
    }

    private func writeScan(discoverable: Bool, connectable: Bool) async throws {
        _ = try await controller.command(opcode: 0x0c1a, parameters: Data([(discoverable ? 1 : 0) | (connectable ? 2 : 0)]))
    }

    /// The longest beginning of a text that fits, without part of a character.
    private static func prefix(of text: String, count: Int) -> Data {
        var bytes = Data()
        for character in text {
            let next = Data(String(character).utf8)
            guard bytes.count + next.count <= count else { break }
            bytes += next
        }
        return bytes
    }

    /// Stop and restore inquiries and scans. Links stay.
    public func setSuspended(_ value: Bool) async throws {
        guard info != nil, value != suspended else { return }
        if discoverable || connectable { try await writeScan(discoverable: !value && discoverable, connectable: !value && connectable) }
        suspended = value
        if value { await pauseInquiry() } else { try await runInquiry() }
    }

    // MARK: Inquiry

    /// Look for devices, for a time or until stopped.
    public func startInquiry(duration: Duration? = nil) async throws {
        guard info != nil, !suspended else { throw BluetoothHostError.unavailable }
        if let duration { guard duration > .zero else { throw BluetoothHostError.invalidParameter } }
        guard inquiry == nil else { throw BluetoothHostError.busy }
        let id = UUID()
        inquiry = (id, duration.map { .now.advanced(by: $0) })
        do { try await runInquiry() }
        catch {
            if inquiry?.id == id { inquiry = nil }
            throw error
        }
    }

    public func stopInquiry() async {
        inquiry = nil
        await pauseInquiry()
    }

    private func pauseInquiry() async {
        guard inquiryRunning else { return }
        inquiryRunning = false
        // It fails if the inquiry has just ended by itself.
        _ = try? await controller.command(opcode: 0x0402)
    }

    /// Begin the inquiry that is wanted, unless a device is being paged: most controllers can't do both.
    private func runInquiry() async throws {
        guard let inquiry, !inquiryRunning, page == nil, !suspended else { return }
        var length = Self.longestInquiry
        if let deadline = inquiry.deadline {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { finishInquiry(nil); return }
            length = min(length, max(1, Int((left / .milliseconds(1280)).rounded(.up))))
        }
        inquiryRunning = true
        do {
            // The general inquiry access code, and as many answers as there are.
            _ = try await controller.command(opcode: 0x0401, parameters: Data([0x33, 0x8b, 0x9e, UInt8(length), 0]))
        } catch BluetoothHostError.controllerStatus(0x0c) {
            // Command disallowed: the previous one hasn't quite ended, and will tell.
        } catch {
            inquiryRunning = false
            throw error
        }
    }

    private func finishInquiry(_ error: (any Error)?) {
        guard inquiry != nil else { return }
        inquiry = nil
        emit(.inquiryFinished(error))
    }

    private func continueInquiry() async {
        do { try await runInquiry() } catch { finishInquiry(error) }
    }

    // MARK: Paging

    /// Connect to a device, or get the connection there is.
    public func connect(_ address: BluetoothAddress, timeout: Duration = .seconds(30)) async throws -> ClassicLink {
        if let link = links.values.first(where: { $0.address == address }) { return link }
        guard case .link(let link) = try await beginPage(.connection, address, timeout: timeout) else { throw BluetoothHostError.invalidPacket }
        return link
    }

    /// Ask a device for its name. It needn't be connected.
    public func remoteName(_ address: BluetoothAddress, timeout: Duration = .seconds(30)) async throws -> String {
        guard case .name(let name) = try await beginPage(.name, address, timeout: timeout) else { throw BluetoothHostError.invalidPacket }
        return name
    }

    private func beginPage(_ kind: PageKind, _ address: BluetoothAddress, timeout: Duration) async throws -> PageResult {
        guard info != nil, !suspended else { throw BluetoothHostError.unavailable }
        guard timeout > .zero else { throw BluetoothHostError.invalidParameter }
        guard page == nil else { throw BluetoothHostError.busy }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                let timer = Task { [weak self] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    await self?.cancelPage(id, error: BluetoothHostError.timedOut)
                }
                page = Page(id: id, kind: kind, address: address, continuation: continuation, timer: timer)
                Task { [weak self] in await self?.sendPage(id) }
            }
        } onCancel: {
            Task { await self.cancelPage(id, error: CancellationError()) }
        }
    }

    private func sendPage(_ id: UUID) async {
        await pauseInquiry()
        guard let page, page.id == id else { return }
        let hint = pageHints[page.address]
        // R2 is the slowest repetition, which reaches a device that nothing is known of. Bit 15 tells that the offset is valid.
        let paging = Data([hint?.mode ?? 2, 0]) + Data(littleEndian: hint.map { $0.clock | 0x8000 } ?? 0)
        let address = Data(page.address.littleEndian)
        do {
            switch page.kind {
            // Every packet type: a basic rate one is allowed by its bit, and an enhanced one unless its bit is set. The devices may change roles.
            case .connection: _ = try await controller.command(opcode: 0x0405, parameters: address + Data(littleEndian: UInt16(0xcc18)) + paging + Data([1]))
            case .name: _ = try await controller.command(opcode: 0x0419, parameters: address + paging)
            }
        } catch { finishPage(id, .failure(error)) }
    }

    private func finishPage(_ id: UUID, _ result: Result<PageResult, any Error>) {
        guard let page, page.id == id else { return }
        self.page = nil
        page.timer.cancel()
        page.continuation.resume(with: result)
        if info != nil { Task { await self.continueInquiry() } }
    }

    private func cancelPage(_ id: UUID, error: any Error) async {
        guard let page, page.id == id else { return }
        // The end of the request may have raced this.
        _ = try? await controller.command(opcode: page.kind == .connection ? 0x0408 : 0x041a, parameters: Data(page.address.littleEndian))
        finishPage(id, .failure(error))
    }

    // MARK: Links

    public func disconnect(_ link: ClassicLink) async throws {
        guard links[link.handle]?.identifier == link.identifier else { throw BluetoothHostError.disconnected }
        try await disconnect(handle: link.handle)
    }
    private func disconnect(handle: UInt16) async throws {
        _ = try await controller.command(opcode: 0x0406, parameters: Data(littleEndian: handle) + Data([0x13]))
    }

    public func send(_ link: ClassicLink, channel: UInt16, payload: Data) async throws {
        guard links[link.handle]?.identifier == link.identifier else { throw BluetoothHostError.disconnected }
        try await controller.sendL2CAP(handle: link.handle, channel: channel, payload: payload)
    }

    // MARK: Events

    private func receive(_ event: HCIControllerEvent) async {
        switch event {
        case .reset(let error): reset(error)
        case .acl(let fragment):
            guard let link = links[fragment.handle] else { return }
            do {
                if let packet = try reassembler.receive(fragment) { emit(.l2cap(packet)) }
            } catch { try? await disconnect(link) }
        case .event(let event): await receive(event)
        }
    }

    private func receive(_ event: HCIEvent) async {
        let data = event.parameters
        switch event.code {
        case 0x01:
            guard data.count == 1, inquiryRunning else { return }
            inquiryRunning = false
            if data[0] == 0 { await continueInquiry() } else { finishInquiry(BluetoothHostError.controllerStatus(data[0])) }
        case 0x02, 0x22, 0x2f:
            for result in ClassicInquiryResult.decode(event) {
                if pageHints.count >= 256 { pageHints.removeAll() }
                pageHints[result.address] = (min(result.pageScanRepetitionMode, 2), result.clockOffset, result.deviceClass)
                if inquiry != nil { emit(.found(result)) }
            }
        case 0x03: await connectionComplete(data)
        case 0x04: await connectionRequested(data)
        case 0x05:
            guard data.count == 4, data[0] == 0 else { return }
            let handle = data.uint16(at: 1) & 0x0fff
            guard let link = links.removeValue(forKey: handle) else { return }
            reassembler.disconnect(handle)
            await controller.disconnected(handle: handle)
            emit(.disconnected(link, reason: data[3]))
        case 0x07:
            guard data.count == 255, let address = BluetoothAddress(data: Data(data[1..<7]))?.littleEndian,
                  let page, page.kind == .name, page.address == address else { return }
            if data[0] == 0 { finishPage(page.id, .success(.name(String(decoding: data.dropFirst(7).prefix { $0 != 0 }, as: UTF8.self)))) }
            else { finishPage(page.id, .failure(BluetoothHostError.controllerStatus(data[0]))) }
        case 0x3e: break
        default:
            // An event of a link begins with a status and its handle.
            if event.code == 0x06 || event.code == 0x08, data.count >= 3, links[data.uint16(at: 1) & 0x0fff] == nil { return }
            emit(.hci(event))
        }
    }

    private func connectionRequested(_ data: Data) async {
        guard data.count == 10, let address = BluetoothAddress(data: Data(data[0..<6]))?.littleEndian else { return }
        // Audio links aren't supported, and a device may connect only while that is allowed.
        guard data[9] == 1, connectable, !suspended else {
            // An extended audio link is refused with a command of its own.
            _ = try? await controller.command(opcode: data[9] == 2 ? 0x042a : 0x040a,
                                              parameters: Data(address.littleEndian) + Data([data[9] == 1 ? 0x0f : 0x0d]))
            return
        }
        accepting[address] = data.uint24(at: 6)
        do { _ = try await controller.command(opcode: 0x0409, parameters: Data(address.littleEndian) + Data([1])) }
        catch { accepting.removeValue(forKey: address) }
    }

    private func connectionComplete(_ data: Data) async {
        guard data.count == 11, let address = BluetoothAddress(data: Data(data[3..<9]))?.littleEndian, data[9] == 1 || data[0] != 0 else { return }
        let pending = page.flatMap { $0.kind == .connection && $0.address == address ? $0.id : nil }
        let accepted = accepting.removeValue(forKey: address)
        guard data[0] == 0 else {
            if let pending, accepted == nil { finishPage(pending, .failure(BluetoothHostError.controllerStatus(data[0]))) }
            return
        }
        let handle = data.uint16(at: 1) & 0x0fff
        guard pending != nil || accepted != nil else {
            // The request was cancelled too late for the controller.
            try? await disconnect(handle: handle)
            return
        }
        let link = ClassicLink(identifier: UUID(), handle: handle, address: address, incoming: accepted != nil, deviceClass: accepted)
        links[handle] = link
        emit(.connected(link))
        if let pending { finishPage(pending, .success(.link(link))) }
    }

    private func reset(_ error: BluetoothHostError) {
        info = nil
        inquiryRunning = false
        finishInquiry(error)
        pageHints.removeAll()
        accepting.removeAll()
        discoverable = false
        connectable = false
        suspended = false
        reassembler.reset()
        if let page { finishPage(page.id, .failure(error)) }
        for link in links.values { emit(.disconnected(link, reason: 0x16)) }
        links.removeAll()
        emit(.unavailable(error))
    }
}

extension Data {
    fileprivate func uint24(at offset: Int) -> UInt32 { UInt32(uint16(at: offset)) | UInt32(self[startIndex + offset + 2]) << 16 }
}
