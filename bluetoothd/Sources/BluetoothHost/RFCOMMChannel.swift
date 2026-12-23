import Foundation
import Bluetooth

/// An open RFCOMM channel, which carries bytes in order. Neither side sends more than the other has room for.
public actor RFCOMMChannel {
    /// The most frames that wait to be received.
    static let window = 16
    /// The credits that a device begins with. The protocol has no room for more.
    static let firstCredits = 7

    public nonisolated let identifier = UUID()
    public nonisolated let link: ClassicLink
    /// The server's channel number, 1 to 30.
    public nonisolated let number: UInt8
    /// Whether the device opened it.
    public nonisolated let incoming: Bool
    /// The most bytes that one frame carries. `send` takes any number.
    public nonisolated let frameSize: Int

    private let transmit: @Sendable (_ payload: Data, _ credits: UInt8) async throws -> Void
    private let disconnect: @Sendable () async -> Void
    /// The frames that may still be sent, and those that the device may.
    private var credits: Int, granted = RFCOMMChannel.firstCredits
    private var frames: [Data] = []
    private var receivers: [(id: UUID, continuation: CheckedContinuation<Data, any Error>)] = []
    private var sender: CheckedContinuation<Void, Never>?
    private var lastSend: Task<Void, any Error>?
    private var closed = false

    init(link: ClassicLink, number: UInt8, incoming: Bool, frameSize: Int, credits: Int,
         transmit: @escaping @Sendable (Data, UInt8) async throws -> Void, disconnect: @escaping @Sendable () async -> Void) {
        (self.link, self.number, self.incoming, self.frameSize, self.credits) = (link, number, incoming, frameSize, credits)
        (self.transmit, self.disconnect) = (transmit, disconnect)
    }

    /// Send bytes after those of earlier calls, waiting as long as the device has no room.
    /// If this is cancelled or fails, a part of them may have been sent.
    public func send(_ data: Data) async throws {
        guard !closed else { throw BluetoothHostError.disconnected }
        let previous = lastSend, data = Data(data)
        let task = Task {
            _ = await previous?.result
            try await self.sendNow(data)
        }
        lastSend = task
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
    private func sendNow(_ data: Data) async throws {
        var rest = data
        while !rest.isEmpty {
            while credits == 0, !closed {
                try Task.checkCancellation()
                await withTaskCancellationHandler {
                    await withCheckedContinuation { if Task.isCancelled { $0.resume() } else { sender = $0 } }
                } onCancel: { Task { await self.wake() } }
            }
            try Task.checkCancellation()
            guard !closed else { throw BluetoothHostError.disconnected }
            credits -= 1
            try await transmit(Data(rest.prefix(frameSize)), 0)
            rest = rest.dropFirst(frameSize)
        }
    }
    private func wake() {
        sender?.resume()
        sender = nil
    }

    /// The next bytes, of which there is at least one. What came before the channel closed can still be received.
    public func receive() async throws -> Data {
        if !frames.isEmpty {
            let frame = frames.removeFirst()
            await grant()
            return frame
        }
        guard !closed else { throw BluetoothHostError.disconnected }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                receivers.append((id, continuation))
            }
        } onCancel: { Task { await self.cancelReceive(id) } }
    }
    private func cancelReceive(_ id: UUID) {
        guard let index = receivers.firstIndex(where: { $0.id == id }) else { return }
        receivers.remove(at: index).continuation.resume(throwing: CancellationError())
    }
    /// Let the device send more once there is room for a good part of the window.
    private func grant() async {
        let room = Self.window - granted - frames.count
        guard !closed, room >= Self.window / 2 else { return }
        granted += room
        // It fails if the link ends, which is told by itself.
        try? await transmit(Data(), UInt8(room))
    }

    public func close() async {
        guard !closed else { return }
        ended()
        await disconnect()
    }

    func deliver(_ payload: Data, credits more: UInt8) async {
        guard !closed else { return }
        credits += Int(more)
        if credits > 0 { wake() }
        // Only bytes need a credit.
        guard !payload.isEmpty else { return }
        guard granted > 0 else { await close(); return }
        granted -= 1
        if receivers.isEmpty { frames.append(payload) } else { receivers.removeFirst().continuation.resume(returning: payload) }
        await grant()
    }
    /// The channel is gone, and there is nobody to tell.
    func ended() {
        closed = true
        wake()
        receivers.forEach { $0.continuation.resume(throwing: BluetoothHostError.disconnected) }
        receivers.removeAll()
    }
}
