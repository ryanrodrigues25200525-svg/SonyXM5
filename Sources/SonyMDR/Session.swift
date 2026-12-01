import Foundation

public struct DeviceInfo: Sendable {
    public var model: String = ""
    public var firmware: String = ""
    public var protocolVersion: UInt32 = 0
    public var table1Functions: [UInt8: UInt8] = [:]   // function byte -> priority
    public var table2Functions: [UInt8: UInt8] = [:]

    public func supports(_ function: UInt8) -> Bool { table1Functions[function] != nil }
    public func supports2(_ function: UInt8) -> Bool { table2Functions[function] != nil }
    public var isV2Protocol: Bool { protocolVersion >= 0x02_00_00_00 }
}

public enum SessionError: Error, LocalizedError {
    case notReady
    case timeout([UInt8])
    case badReply([UInt8])
    case closed

    public var errorDescription: String? {
        switch self {
        case .notReady: "Channel not open"
        case .timeout(let request): "No reply to \(request.hex)"
        case .badReply(let payload): "Unexpected reply \(payload.hex)"
        case .closed: "Connection closed"
        }
    }
}

/// One RFCOMM link with Sony's request/ACK flow control.
///
/// Only one command may be in flight. Each frame toggles the sequence bit: the device ACKs a
/// host frame with the opposite sequence, the host ACKs device frames the same way. Device
/// messages that are not the awaited reply are surfaced as notifications.
public actor SonySession {
    private let transport: RFCOMMTransport
    private var parser = FrameStream()
    private var nextSequence: UInt8 = 0
    private var waiter: (id: UInt64, codes: Set<UInt8>, continuation: CheckedContinuation<[UInt8]?, Never>)?
    private var waiterCounter: UInt64 = 0
    private var busy = false
    private var queue: [CheckedContinuation<Void, Never>] = []
    private var closed = false

    private let notificationStream: AsyncStream<[UInt8]>
    private let notificationSink: AsyncStream<[UInt8]>.Continuation
    private var pump: Task<Void, Never>?

    public private(set) var info = DeviceInfo()

    public init(transport: RFCOMMTransport) {
        self.transport = transport
        (notificationStream, notificationSink) = AsyncStream<[UInt8]>.makeStream(bufferingPolicy: .bufferingNewest(128))
    }

    /// Device messages that are not the awaited reply.
    public nonisolated var notifications: AsyncStream<[UInt8]> {
        notificationStream
    }

    /// Starts consuming the byte stream. Call after `transport.connect`.
    public func start() {
        guard pump == nil else { return }
        closed = false
        let stream = transport.frames
        pump = Task.detached { [weak self] in
            for await bytes in stream {
                await self?.ingest(bytes)
            }
            await self?.markClosed()
        }
    }

    public func stop() {
        pump?.cancel()
        pump = nil
        transport.close()
    }

    private func markClosed() {
        guard !closed else { return }   // the pump can end twice (drop, then stop())
        closed = true
        waiter?.continuation.resume(returning: nil)
        waiter = nil
        releaseAll()
        notificationSink.finish()
    }

    // MARK: Frame handling

    private func ingest(_ bytes: [UInt8]) {
        for frame in parser.feed(bytes) {
            switch frame.type {
            case .ack:
                continue // sequence is implicit: every frame toggles it
            case .mdr, .no2:
                acknowledge(frame.sequence)
                if ProcessInfo.processInfo.environment["SONY_DEBUG"] != nil {
                    FileHandle.standardError.write("FRAME \(frame.payload.hex)\n".data(using: .utf8)!)
                }
                guard let code = frame.payload.first else { continue }
                if let pending = waiter, pending.codes.contains(code) {
                    waiter = nil
                    pending.continuation.resume(returning: frame.payload)
                } else {
                    notificationSink.yield(frame.payload)
                }
            }
        }
    }

    private func acknowledge(_ receivedSequence: UInt8) {
        let frame = Frame(type: .ack, sequence: 1 &- receivedSequence, payload: [])
        try? transport.write(frame.encode())
    }

    // MARK: Command queue

    private func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { queue.append($0) }
    }

    private func release() {
        if queue.isEmpty {
            busy = false
        } else {
            queue.removeFirst().resume()
        }
    }

    private func releaseAll() {
        let pending = queue
        queue = []
        busy = false
        pending.forEach { $0.resume() }
    }

    /// Sends a payload and waits for a reply whose first byte is in `expecting`.
    /// Returns `nil` when nothing arrived in time, so callers can treat fire-and-forget SETs
    /// and optional queries the same way.
    @discardableResult
    public func send(_ payload: [UInt8],
                     type: DataType = .mdr,
                     expecting: Set<UInt8> = [],
                     timeout: Duration = .milliseconds(1200)) async throws -> [UInt8]? {
        guard !closed else { throw SessionError.closed }
        await acquire()
        defer { release() }
        guard !closed else { throw SessionError.closed }

        let frame = Frame(type: type, sequence: nextSequence, payload: payload)
        nextSequence ^= 1
        try transport.write(frame.encode())

        guard !expecting.isEmpty else { return nil }

        waiterCounter &+= 1
        let id = waiterCounter
        return await withCheckedContinuation { continuation in
            waiter = (id, expecting, continuation)
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.expire(id: id)
            }
        }
    }

    /// Query helper: sends `payload` and requires the +1 reply code.
    public func query(_ payload: [UInt8], type: DataType = .mdr,
                      timeout: Duration = .milliseconds(1200)) async throws -> [UInt8] {
        guard let reply = try await send(payload, type: type,
                                         expecting: [payload[0] &+ 1], timeout: timeout) else {
            throw SessionError.timeout(payload)
        }
        return reply
    }

    private func expire(id: UInt64) {
        guard let pending = waiter, pending.id == id else { return }
        waiter = nil
        pending.continuation.resume(returning: nil)
    }

    // MARK: Handshake

    /// Full MDR v2 handshake: protocol info, device info and both support-function tables.
    public func handshake() async throws -> DeviceInfo {
        let protocolInfo = try await query([0x00, 0x00])
        guard protocolInfo.count == 8, protocolInfo[0] == 0x01 else { throw SessionError.badReply(protocolInfo) }
        var result = DeviceInfo()
        result.protocolVersion = protocolInfo[2..<6].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let table1Enabled = protocolInfo[6] == 0
        let table2Enabled = protocolInfo[7] == 0

        if let name = try? await query([0x04, 0x01]), name.count >= 3, name[0] == 0x05 {
            result.model = String(decoding: name[3...].prefix(Int(name[2])), as: UTF8.self)
        }
        if let firmware = try? await query([0x04, 0x02]), firmware.count >= 3, firmware[0] == 0x05 {
            result.firmware = String(decoding: firmware[3...].prefix(Int(firmware[2])), as: UTF8.self)
        }
        if table1Enabled, let functions = try? await query([0x06, 0x00]), functions[0] == 0x07 {
            result.table1Functions = Self.decodeSupportFunctions(functions)
        }
        if table2Enabled, let functions = try? await query([0x06, 0x00], type: .no2), functions[0] == 0x07 {
            result.table2Functions = Self.decodeSupportFunctions(functions)
        }
        info = result
        return result
    }

    static func decodeSupportFunctions(_ payload: [UInt8]) -> [UInt8: UInt8] {
        guard payload.count >= 3 else { return [:] }
        let count = Int(payload[2])
        var result: [UInt8: UInt8] = [:]
        for index in 0..<count {
            let offset = 3 + index * 2
            guard offset + 1 < payload.count else { break }
            result[payload[offset]] = payload[offset + 1]
        }
        return result
    }
}
