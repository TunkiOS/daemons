import Foundation
import Socket

/// Native XPC envelopes carry the existing binary property-list payload.
public enum BluetoothXPC {
    public static func request(_ request: IPCRequest, id: UInt64) throws -> XPCMessageDictionary {
        var message: XPCMessageDictionary = ["version": .uint64(BluetoothService.version), "request": .uint64(id)]
        try setPayload(request, on: &message)
        return message
    }

    public static func setPayload<T: Encodable>(_ value: T, on message: inout XPCMessageDictionary) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(value)
        guard data.count <= BluetoothService.maximumPayload else { throw IPCError(domain: "ipc", code: 1, message: "Payload too large") }
        message["payload"] = .data(data)
    }

    public static func payload<T: Decodable>(_ type: T.Type, from message: XPCMessageDictionary) throws -> T {
        guard case .data(let data)? = message["payload"], !data.isEmpty, data.count <= BluetoothService.maximumPayload else {
            throw IPCError(domain: "ipc", code: 2, message: "Invalid payload")
        }
        return try PropertyListDecoder().decode(type, from: data)
    }
}

public extension XPCMessageDictionary {
    func bluetoothString(_ key: String) -> String? {
        guard case .string(let value)? = self[key] else { return nil }
        return value
    }

    func bluetoothInteger(_ key: String) -> Int64? {
        guard case .int64(let value)? = self[key] else { return nil }
        return value
    }

    func bluetoothUnsigned(_ key: String) -> UInt64? {
        guard case .uint64(let value)? = self[key] else { return nil }
        return value
    }

    func bluetoothBoolean(_ key: String) -> Bool {
        self[key] == .bool(true)
    }
}

/// A versioned native IPC client. One instance represents one daemon session.
public actor BluetoothClient {
    private let connection: XPCTransportConnection?
    private var startTask: Task<AsyncStream<XPCTransportEvent>, Never>?
    private var nextID: UInt64 = 0
    private var pending: [UInt64: CheckedContinuation<IPCResponse, any Error>] = [:]
    private var timeouts: [UInt64: Task<Void, Never>] = [:]
    private var continuation: AsyncStream<IPCEvent>.Continuation?
    private var closed = false
    private var receiver: Task<Void, Never>?

    public init() { connection = try? XPCTransportConnection(machService: BluetoothService.machService) }

    init(connection: XPCTransportConnection) { self.connection = connection }

    private func start() async {
        guard !closed, receiver == nil, let connection else { return }
        if startTask == nil { startTask = Task { await connection.events() } }
        guard let startTask else { return }
        let stream = await startTask.value
        guard receiver == nil, !closed else { return }
        receiver = Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                if case .message(let message) = event {
                    await self.receive(message.dictionary)
                } else {
                    await self.close()
                    return
                }
            }
            await self?.close()
        }
    }

    public func events() async -> AsyncStream<IPCEvent> {
        continuation?.finish()
        let (stream, continuation) = AsyncStream.makeStream(of: IPCEvent.self, bufferingPolicy: .bufferingOldest(256))
        if closed { continuation.finish(); return stream }
        self.continuation = continuation
        await start()
        return stream
    }

    public func request(_ request: IPCRequest, timeout: Duration = .seconds(45)) async throws -> IPCResponse {
        guard !closed, connection != nil else { throw IPCError(domain: "ipc", code: 3, message: "Disconnected") }
        await start()
        guard !closed else { throw IPCError(domain: "ipc", code: 3, message: "Disconnected") }
        nextID &+= 1
        let id = nextID
        let message = try BluetoothXPC.request(request, id: id)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                pending[id] = continuation
                timeouts[id] = Task { [weak self] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    await self?.cancel(id, error: IPCError(domain: "ipc", code: 4, message: "Request timed out"))
                }
                Task { [weak self] in await self?.send(message, id: id) }
            }
        } onCancel: { Task { await self.cancel(id, error: CancellationError()) } }
    }

    private func send(_ message: XPCMessageDictionary, id: UInt64) async {
        guard pending[id] != nil, let connection else { return }
        do { try await connection.send(message) }
        catch { await close() }
    }

    private func cancel(_ id: UInt64, error: any Error) async {
        guard let continuation = pending.removeValue(forKey: id) else { return }
        continuation.resume(throwing: error)
        timeouts.removeValue(forKey: id)?.cancel()
        let message: XPCMessageDictionary = ["version": .uint64(BluetoothService.version), "cancel": .uint64(id)]
        do { try await connection?.send(message) } catch { await close() }
    }

    private func receive(_ message: XPCMessageDictionary) async {
        do {
            guard message.bluetoothUnsigned("version") == BluetoothService.version else { throw IPCError(domain: "ipc", code: 2, message: "Invalid protocol version") }
            if message.bluetoothBoolean("event") {
                let event = try BluetoothXPC.payload(IPCEvent.self, from: message)
                if let continuation, case .dropped = continuation.yield(event) { await close() }
            } else {
                guard let id = message.bluetoothUnsigned("request") else { return }
                let result: Result<IPCResponse, IPCError> = message.bluetoothBoolean("failed")
                    ? .failure(try BluetoothXPC.payload(IPCError.self, from: message))
                    : .success(try BluetoothXPC.payload(IPCResponse.self, from: message))
                timeouts.removeValue(forKey: id)?.cancel()
                pending.removeValue(forKey: id)?.resume(with: result.mapError { $0 as any Error })
            }
        } catch { await close() }
    }

    public func close() async {
        guard !closed else { return }
        closed = true
        receiver?.cancel()
        receiver = nil
        startTask?.cancel()
        startTask = nil
        let error = IPCError(domain: "ipc", code: 3, message: "Disconnected")
        pending.values.forEach { $0.resume(throwing: error) }
        pending.removeAll()
        timeouts.values.forEach { $0.cancel() }
        timeouts.removeAll()
        continuation?.finish()
        continuation = nil
        await connection?.close()
    }
}
