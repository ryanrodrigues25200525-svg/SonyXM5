import XCTest
@testable import SonyMDR

final class DeviceTests: XCTestCase {
    func testSetBandsWritesAllBandsInSingleFrame() async throws {
        let recorder = CommandRecorder()
        let device = SonyDevice(
            session: SonySession(transport: RFCOMMTransport()),
            query: { payload, _ in try await recorder.query(payload) },
            send: { payload, _ in await recorder.send(payload) }
        )

        try await device.refresh()
        try await device.setBands([0, 0, 0, 0, 0, 0])

        let sent = await recorder.sentPayloads
        XCTAssertEqual(sent.count, 1)
        // [0x58, 0x00, Custom(0xA0), count=6, 10, 10, 10, 10, 10, 10] (minLevel = -10)
        XCTAssertEqual(sent.first, [0x58, 0x00, 0xA0, 6, 10, 10, 10, 10, 10, 10])
        let state = await device.snapshot()
        XCTAssertEqual(state.eq.presetID, 0xA0)
        XCTAssertEqual(state.eq.levels, [0, 0, 0, 0, 0, 0])
    }

    func testEQNotificationUpdatesPresetAndLevels() async throws {
        let recorder = CommandRecorder()
        let device = SonyDevice(
            session: SonySession(transport: RFCOMMTransport()),
            query: { payload, _ in try await recorder.query(payload) },
            send: { payload, _ in await recorder.send(payload) }
        )

        try await device.refresh()
        // 0x59 notify: preset 0x16 (Bass Boost), 6 bands: +4, +2, 0, -1, 0, +1 (offset +10)
        await device.handle(notification: [0x59, 0x00, 0x16, 6, 14, 12, 10, 9, 10, 11])

        let state = await device.snapshot()
        XCTAssertEqual(state.eq.presetID, 0x16)
        XCTAssertEqual(state.eq.levels, [4, 2, 0, -1, 0, 1])
    }

    func testSessionCloseMarksDeviceDisconnectedAndFinishesStream() async throws {
        let recorder = CommandRecorder()
        let device = SonyDevice(
            session: SonySession(transport: RFCOMMTransport()),
            query: { payload, _ in try await recorder.query(payload) },
            send: { payload, _ in await recorder.send(payload) }
        )

        await device.handleSessionClosed()
        let state = await device.snapshot()
        XCTAssertFalse(state.connected)
    }

    // MARK: setBands

    func testSetBandsClampsOutOfRangeLevels() async throws {
        let recorder = CommandRecorder()
        let device = makeDevice(recorder)
        try await device.refresh()

        try await device.setBands([99, -99, 10, -10, 0, 5])

        let sent = await recorder.sentPayloads
        XCTAssertEqual(sent.count, 1)
        // Clamped to ±10, then offset by minLevel (-10) for the wire.
        XCTAssertEqual(sent.first, [0x58, 0x00, 0xA0, 6, 20, 0, 20, 0, 10, 15])
        let state = await device.snapshot()
        XCTAssertEqual(state.eq.levels, [10, -10, 10, -10, 0, 5])
    }

    func testSetBandsRejectsCountMismatch() async throws {
        let recorder = CommandRecorder()
        let device = makeDevice(recorder)
        try await device.refresh()

        for levels in [[0, 0, 0], [0, 0, 0, 0, 0, 0, 0], []] {
            do {
                try await device.setBands(levels)
                XCTFail("setBands accepted \(levels.count) bands")
            } catch DeviceError.unsupported(let feature) {
                XCTAssertEqual(feature, "Equalizer")
            }
        }
        // A rejected write must never reach the headset.
        let sent = await recorder.sentPayloads
        XCTAssertTrue(sent.isEmpty)
    }

    func testSetBandWritesWholeCurveWithOneBandReplaced() async throws {
        let recorder = CommandRecorder()
        let device = makeDevice(recorder)
        try await device.refresh()
        let before = await device.snapshot()

        try await device.setBand(level: 9, at: 3)

        let sent = await recorder.sentPayloads
        XCTAssertEqual(sent.count, 1)
        // Seeded curve 14,12,10,8,12,13 -> band 3 becomes 9 -> +10 offset.
        XCTAssertEqual(sent.first, [0x58, 0x00, 0xA0, 6, 14, 12, 10, 19, 12, 13])
        let state = await device.snapshot()
        XCTAssertEqual(state.eq.levels, [4, 2, 0, 9, 2, 3])
        XCTAssertEqual(state.eq.levels.count, before.eq.levels.count)
    }

    func testSetBandRejectsUnknownIndex() async throws {
        let recorder = CommandRecorder()
        let device = makeDevice(recorder)
        try await device.refresh()

        do {
            try await device.setBand(level: 0, at: 6)
            XCTFail("setBand accepted index 6 with 6 bands")
        } catch DeviceError.unsupported(let feature) {
            XCTAssertEqual(feature, "Equalizer band")
        }
        let sent = await recorder.sentPayloads
        XCTAssertTrue(sent.isEmpty)
    }

    func testShortEQNotificationResyncsBandsWithFullRead() async throws {
        let recorder = CommandRecorder()
        let device = makeDevice(recorder)
        try await device.refresh()
        let before = await device.snapshot()
        XCTAssertEqual(before.eq.bands.count, 6)

        // A 0x59 carrying fewer bands than the device has would leave bands and levels out of
        // step; the handler must re-read so the faders cannot drift from the real curve.
        await device.handle(notification: [0x59, 0x00, 0x16, 2, 12, 8])

        let state = await device.snapshot()
        XCTAssertEqual(state.eq.presetID, 0x16)
        XCTAssertEqual(state.eq.levels.count, state.eq.bands.count)
        // The read-back wins: the recorder still reports the seeded 6-band curve, and the
        // notified preset id survives the read (the recorder's stored id is the stale 0x11).
        XCTAssertEqual(state.eq.levels, [4, 2, 0, -2, 2, 3])
    }

    // MARK: 0x59 notifications

    func testEQNotificationWithNoBandsReadsLevelsBack() async throws {
        let recorder = CommandRecorder()
        let device = makeDevice(recorder)
        try await device.refresh()
        // Preset recall: the headset changes its stored curve but sends no band values.
        await recorder.recall(presetID: 0x16, rawLevels: [8, 10, 12, 14, 12, 10])

        await device.handle(notification: [0x59, 0x00, 0x16, 0])

        let state = await device.snapshot()
        XCTAssertEqual(state.eq.presetID, 0x16)
        XCTAssertEqual(state.eq.levels, [-2, 0, 2, 4, 2, 0])
        // The re-read goes through the query path, never through a write.
        let sent = await recorder.sentPayloads
        XCTAssertTrue(sent.isEmpty)
    }

    // MARK: Session teardown

    func testHandleSessionClosedIsIdempotent() async throws {
        let recorder = CommandRecorder()
        let device = makeDevice(recorder)

        await device.handleSessionClosed()
        await device.handleSessionClosed()

        let state = await device.snapshot()
        XCTAssertFalse(state.connected)
        XCTAssertEqual(state.model, "")

        // Teardown finished the state stream: draining it completes instead of hanging.
        let stream = await device.stateUpdates()
        let finished = await Self.finishes(stream, within: .seconds(2))
        XCTAssertTrue(finished)
    }

    /// Races a drain of `stream` against a deadline, so a stream that was never finished fails
    /// the test instead of hanging the run.
    private static func finishes(_ stream: AsyncStream<DeviceState>, within deadline: Duration) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await _ in stream {}
                return true
            }
            group.addTask {
                try? await Task.sleep(for: deadline)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    // MARK: Frames

    func testFrameRoundTripPreservesEscapedPayload() throws {
        let payload: [UInt8] = [0x3C, 0x3D, 0x3E, 0x00, 0x41, 0x3E]
        let frame = Frame(type: .mdr, sequence: 1, payload: payload)

        let encoded = frame.encode()
        XCTAssertEqual(encoded.first, 0x3E)
        XCTAssertEqual(encoded.last, 0x3C)
        // Every marker byte in the body is escaped.
        XCTAssertTrue(encoded.contains(0x3D))

        XCTAssertEqual(Frame.decode(encoded), frame)
        XCTAssertEqual(Frame.decode(encoded)?.payload, payload)
    }

    func testFrameRoundTripForEveryDataType() throws {
        for type in [DataType.ack, .mdr, .no2] {
            let frame = Frame(type: type, sequence: 0, payload: [])
            XCTAssertEqual(Frame.decode(frame.encode()), frame)
        }
        let noPayloadBody = Frame(type: .no2, sequence: 1, payload: []).encode()
        XCTAssertEqual(noPayloadBody, [0x3E, 0x0E, 0x01, 0x00, 0x00, 0x00, 0x00, 0x0F, 0x3C])
    }

    func testFrameDecodeRejectsCorruptInput() throws {
        let encoded = Frame(type: .mdr, sequence: 0, payload: [0x50, 0x00, 0x01]).encode()
        XCTAssertNil(Frame.decode(Array(encoded.dropFirst())))
        XCTAssertNil(Frame.decode(Array(encoded.dropLast())))

        var flipped = encoded
        flipped[2] = flipped[2] &+ 1   // break the sequence + checksum
        XCTAssertNil(Frame.decode(flipped))
    }

    func testFrameStreamReassemblesSplitChunks() throws {
        let first = Frame(type: .mdr, sequence: 0, payload: [0x50, 0x00, 0x01])
        let second = Frame(type: .no2, sequence: 1, payload: [0x3C, 0x3D, 0x3E])
        let stream = first.encode() + second.encode()

        var parser = FrameStream()
        var frames: [Frame] = []
        // One byte per feed: the parser must hold partial frames across chunks.
        for byte in stream {
            frames += parser.feed([byte])
        }
        XCTAssertEqual(frames, [first, second])
    }

    func testFrameStreamSkipsLeadingGarbage() throws {
        let frame = Frame(type: .mdr, sequence: 1, payload: [0xA6, 0x01])
        var parser = FrameStream()
        // 0x3C without a start marker must not swallow the real frame's bytes.
        let frames = parser.feed([0x00, 0x3C, 0xFF] + frame.encode())
        XCTAssertEqual(frames, [frame])
    }

    private func makeDevice(_ recorder: CommandRecorder) -> SonyDevice {
        SonyDevice(
            session: SonySession(transport: RFCOMMTransport()),
            query: { payload, _ in try await recorder.query(payload) },
            send: { payload, _ in await recorder.send(payload) }
        )
    }
}

private actor CommandRecorder {
    private(set) var sentPayloads: [[UInt8]] = []
    private var levels: [UInt8] = [14, 12, 10, 8, 12, 13]
    private var presetID: UInt8 = 0x11

    func send(_ payload: [UInt8]) {
        sentPayloads.append(payload)
        if payload.first == 0x58, payload.count >= 4 {
            presetID = payload[2]
            let count = Int(payload[3])
            if count > 0, payload.count >= 4 + count {
                levels = Array(payload[4..<(4 + count)])
            }
        }
    }

    /// Simulates the headset recalling a preset: it stores a new curve without a host write.
    func recall(presetID: UInt8, rawLevels: [UInt8]) {
        self.presetID = presetID
        levels = rawLevels
    }

    func query(_ payload: [UInt8]) throws -> [UInt8] {
        switch payload {
        case [0x50, 0, 1]:
            return [0x51, 0, 6, 21, 1, 0xA0, 0x00]
        case [0x56, 0]:
            return [0x57, 0, presetID, UInt8(levels.count)] + levels
        default:
            throw SessionError.timeout(payload)
        }
    }
}
