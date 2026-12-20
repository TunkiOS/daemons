import Foundation
import XPC

/// Native XPC envelopes carry a binary property-list payload, allowing
/// Swift and C clients to exchange the same typed dictionaries and binary data. The legacy commands use their original
/// line/done dictionary protocol on the same Mach service.
public enum BluetoothXPC {
    public static func request(_ request: IPCRequest, id: UInt64) throws -> xpc_object_t {
        let message = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_uint64(message, "version", BluetoothService.version)
        xpc_dictionary_set_uint64(message, "request", id)
        try setPayload(request, on: message)
        return message
    }

    public static func setPayload<T: Encodable>(_ value: T, on message: xpc_object_t) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(value)
        guard data.count <= BluetoothService.maximumPayload else { throw IPCError(domain: "ipc", code: 1, message: "Payload too large") }
        data.withUnsafeBytes { bytes in xpc_dictionary_set_data(message, "payload", bytes.baseAddress, bytes.count) }
    }

    public static func payload<T: Decodable>(_ type: T.Type, from message: xpc_object_t) throws -> T {
        var length = 0
        guard let bytes = xpc_dictionary_get_data(message, "payload", &length), length > 0, length <= BluetoothService.maximumPayload else {
            throw IPCError(domain: "ipc", code: 2, message: "Invalid payload")
        }
        return try PropertyListDecoder().decode(type, from: Data(bytes: bytes, count: length))
    }
}

private final class ConnectionBox: @unchecked Sendable {
    let connection: xpc_connection_t
    init() { connection = xpc_connection_create_mach_service(BluetoothService.machService, nil, 0) }
}

/// A versioned native IPC client. One instance represents one daemon session.
public actor BluetoothClient {
    private enum Incoming: Sendable {
        case response(UInt64, Result<IPCResponse, IPCError>)
        case event(IPCEvent)
        case disconnected
    }
    private let box = ConnectionBox()
    private var started = false
    private var nextID: UInt64 = 0
    private var pending: [UInt64: CheckedContinuation<IPCResponse, any Error>] = [:]
    private var timeouts: [UInt64: Task<Void, Never>] = [:]
    private var continuation: AsyncStream<IPCEvent>.Continuation?
    private var closed = false
    private var receiver: Task<Void, Never>?

    public init() {}

    private func start() {
        guard !started else { return }
        started = true
        let (stream, queue) = AsyncStream.makeStream(of: Incoming.self, bufferingPolicy: .bufferingOldest(256))
        receiver = Task { [weak self] in
            for await incoming in stream { await self?.receive(incoming) }
            await self?.close()
        }
        xpc_connection_set_event_handler(box.connection) { message in
            let incoming: Incoming
            if xpc_get_type(message) == XPC_TYPE_ERROR { incoming = .disconnected }
            else if xpc_get_type(message) == XPC_TYPE_DICTIONARY {
                do {
                    if xpc_dictionary_get_bool(message, "event") { incoming = .event(try BluetoothXPC.payload(IPCEvent.self, from: message)) }
                    else {
                        let id = xpc_dictionary_get_uint64(message, "request")
                        if xpc_dictionary_get_bool(message, "failed") { incoming = .response(id, .failure(try BluetoothXPC.payload(IPCError.self, from: message))) }
                        else { incoming = .response(id, .success(try BluetoothXPC.payload(IPCResponse.self, from: message))) }
                    }
                } catch { incoming = .disconnected }
            } else { return }
            if case .dropped = queue.yield(incoming) { queue.finish() }
            if case .disconnected = incoming { queue.finish() }
        }
        xpc_connection_resume(box.connection)
    }

    public func events() -> AsyncStream<IPCEvent> {
        continuation?.finish()
        let (stream, continuation) = AsyncStream.makeStream(of: IPCEvent.self, bufferingPolicy: .bufferingOldest(256))
        self.continuation = continuation
        start()
        return stream
    }

    public func request(_ request: IPCRequest, timeout: Duration = .seconds(45)) async throws -> IPCResponse {
        guard !closed else { throw IPCError(domain: "ipc", code: 3, message: "Disconnected") }
        start()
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
                xpc_connection_send_message(box.connection, message)
            }
        } onCancel: { Task { await self.cancel(id, error: CancellationError()) } }
    }

    private func cancel(_ id: UInt64, error: any Error) {
        pending.removeValue(forKey: id)?.resume(throwing: error)
        timeouts.removeValue(forKey: id)?.cancel()
        let message = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_uint64(message, "version", BluetoothService.version)
        xpc_dictionary_set_uint64(message, "cancel", id)
        xpc_connection_send_message(box.connection, message)
    }

    private func receive(_ incoming: Incoming) {
        switch incoming {
        case .response(let id, let result):
            timeouts.removeValue(forKey: id)?.cancel()
            if let continuation = pending.removeValue(forKey: id) { continuation.resume(with: result.mapError { $0 as any Error }) }
        case .event(let event):
            if let continuation, case .dropped = continuation.yield(event) { close() }
        case .disconnected: close()
        }
    }

    public func close() {
        guard !closed else { return }
        closed = true
        receiver?.cancel()
        receiver = nil
        if started { xpc_connection_cancel(box.connection) }
        let error = IPCError(domain: "ipc", code: 3, message: "Disconnected")
        pending.values.forEach { $0.resume(throwing: error) }
        pending.removeAll()
        timeouts.values.forEach { $0.cancel() }
        timeouts.removeAll()
        continuation?.finish()
        continuation = nil
    }
}
