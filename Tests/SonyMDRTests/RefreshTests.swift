import XCTest
@testable import SonyMDR

final class RefreshTests: XCTestCase {
    func testTransientFailuresPreserveFeatureState() async throws {
        let replies = Replies()
        let device = SonyDevice(session: SonySession(transport: RFCOMMTransport()), query: { payload, _ in
            try await replies.reply(to: payload)
        })
        try await device.refresh()
        let before = await device.snapshot()
        XCTAssertTrue(before.noise.supported)
        XCTAssertTrue(before.eq.supported)
        XCTAssertTrue(before.dseeSupported)
        XCTAssertTrue(before.speakToChat.supported)
        await replies.fail()
        try await device.refresh()
        let after = await device.snapshot()
        XCTAssertEqual(after.noise, before.noise)
        XCTAssertEqual(after.eq, before.eq)
        XCTAssertEqual(after.dseeSupported, before.dseeSupported)
        XCTAssertEqual(after.speakToChat, before.speakToChat)
    }
}

private actor Replies {
    private var failing = false
    func fail() { failing = true }
    func reply(to payload: [UInt8]) throws -> [UInt8] {
        if failing { throw SessionError.timeout(payload) }
        switch payload {
        case [0x60, 0x17]: return [0x61, 0x17, 0]
        case [0x62, 0x17]: return [0x63, 0x17, 0]
        case [0x66, 0x17]: return [0x67, 0x17, 0, 1, 0, 0, 20]
        case [0x50, 0, 1]: return [0x51, 0, 0, 21, 0, 0]
        case [0x56, 0]: return [0x57, 0, 0, 0]
        case [0xE0, 1]: return [0xE1, 1, 2]
        case [0xF0, 0x0C]: return [0xF1, 0x0C, 0, 5, 15, 30]
        default: throw SessionError.timeout(payload)
        }
    }
}
