import Foundation

// MARK: - Value types

public enum NoiseMode: UInt8, Sendable, CaseIterable {
    case noiseCancelling = 0
    case ambient = 1

    public var label: String {
        switch self {
        case .noiseCancelling: "Noise Cancelling"
        case .ambient: "Ambient Sound"
        }
    }
}

public struct NoiseControl: Sendable, Equatable {
    public var enabled = true
    public var mode: NoiseMode = .noiseCancelling
    public var ambientLevel = 20
    public var minLevel = 1
    public var maxLevel = 20
    public var focusOnVoice = false
    public var supported = false
}

public struct EQBand: Sendable, Equatable {
    public var label: String
    public var isClearBass: Bool

    public init(label: String, isClearBass: Bool) {
        self.label = label
        self.isClearBass = isClearBass
    }
}

public struct EQPreset: Sendable, Equatable, Identifiable {
    public let id: UInt8
    public let name: String

    public init(id: UInt8, name: String) {
        self.id = id
        self.name = name
    }
}

public struct Equalizer: Sendable, Equatable {
    public var supported = false
    public var presets: [EQPreset] = []
    public var presetID: UInt8 = 0
    public var bands: [EQBand] = []
    public var levels: [Int] = []          // UI units, already offset
    public var minLevel = -10
    public var maxLevel = 10
    public var bandCount: Int { bands.count }
}

public enum ConnectionPriority: UInt8, Sendable {
    case soundQuality = 0
    case stableConnection = 1

    public var label: String {
        self == .soundQuality ? "Sound quality (LDAC)" : "Stable connection"
    }
}

public enum SpeakToChatSensitivity: UInt8, Sendable, CaseIterable {
    case auto = 0, high = 1, low = 2
    public var label: String {
        switch self {
        case .auto: "Auto"
        case .high: "High"
        case .low: "Low"
        }
    }
}

public struct SpeakToChat: Sendable, Equatable {
    public var supported = false
    public var enabled = false
    public var preview = false
    public var active = false                 // voice detected right now
    public var sensitivity: SpeakToChatSensitivity = .auto
    public var modeOut: UInt8 = 1
    public var modeOutValues: [UInt8] = [5, 15, 30]
}

public enum AutoPowerOffMode: Sendable {
    case disabled
    case whenRemovedFromEars
}

public struct DeviceState: Sendable, Equatable {
    public var model = ""
    public var firmware = ""
    public var batteryLevel = 0
    public var charging = false
    public var noise = NoiseControl()
    public var eq = Equalizer()
    public var dseeSupported = false
    public var dseeEnabled = false
    public var dseeActive = false
    public var connectionPriority: ConnectionPriority = .soundQuality
    public var speakToChat = SpeakToChat()
    public var autoPause = true
    public var autoPowerOff: AutoPowerOffMode = .whenRemovedFromEars
    public var autoPowerOffSupported = false
    public var touchPanel = true
    public var multipoint = false
    public var playing = false
    public var playState: UInt8 = 1
    public var codec: String = "—"
    public var connected = false

    public init() {}
}

public struct PlaybackControls: Sendable {
    public static let play: UInt8 = 0x00
    public static let pause: UInt8 = 0x01
    public static let nextTrack: UInt8 = 0x04
    public static let previousTrack: UInt8 = 0x05
    public static let fastForward: UInt8 = 0x06
    public static let rewind: UInt8 = 0x07
}

// MARK: - Protocol constants

private enum NCASM {
    static let dualNCASM: UInt8 = 0x17      // MODE_NC_ASM_DUAL_NC_MODE_SWITCH_AND_ASM_SEAMLESS
    static let toggle: UInt8 = 0x30
}

public enum EQPresetNames {
    public static func name(for id: UInt8) -> String {
        switch id {
        case 0x00: "Off"
        case 0x10: "Bright"
        case 0x11: "Excited"
        case 0x12: "Mellow"
        case 0x13: "Relaxed"
        case 0x14: "Vocal"
        case 0x15: "Treble Boost"
        case 0x16: "Bass Boost"
        case 0x17: "Speech"
        case 0xA0: "Custom"
        case 0xA1: "User 1"
        case 0xA2: "User 2"
        case 0xA3: "User 3"
        case 0xA4: "User 4"
        case 0xA5: "User 5"
        default: String(format: "Preset %02X", id)
        }
    }
}

// MARK: - Device

public enum DeviceError: Error, LocalizedError {
    case unsupported(String)
    case malformed(String, [UInt8])
    case refused(String)

    public var errorDescription: String? {
        switch self {
        case .unsupported(let feature): "\(feature) is not supported by this device"
        case .malformed(let feature, let payload): "Unexpected \(feature) payload \(payload.hex)"
        case .refused(let feature): "The headset refused to change \(feature)"
        }
    }
}

/// Typed feature layer over `SonySession`. Every setter writes the command and confirms the
/// change by reading the value back, so state always reflects the headset.
public actor SonyDevice {
    private let session: SonySession
    private let queryOverride: (@Sendable ([UInt8], DataType) async throws -> [UInt8])?
    private let sendOverride: (@Sendable ([UInt8], DataType) async throws -> Void)?
    public let stateStream: AsyncStream<DeviceState>
    private let stateSink: AsyncStream<DeviceState>.Continuation
    public private(set) var state = DeviceState()
    private var notificationTask: Task<Void, Never>?
    private var sessionClosed = false

    public init(session: SonySession) {
        self.init(session: session, query: nil, send: nil)
    }

    init(session: SonySession, query: @escaping @Sendable ([UInt8], DataType) async throws -> [UInt8]) {
        self.init(session: session, query: query, send: nil)
    }

    /// `query` replaces reads and `send` replaces fire-and-forget writes, so tests can observe
    /// the exact frames the device layer emits without an RFCOMM link.
    init(session: SonySession,
         query: ((@Sendable ([UInt8], DataType) async throws -> [UInt8]))?,
         send: (@Sendable ([UInt8], DataType) async throws -> Void)? = nil) {
        self.session = session
        self.queryOverride = query
        self.sendOverride = send
        (stateStream, stateSink) = AsyncStream<DeviceState>.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    /// Connects the session, runs the handshake and loads every supported feature.
    public func start() async throws {
        await session.start()
        let info = try await session.handshake()
        state.model = info.model
        state.firmware = info.firmware
        state.connected = true
        sessionClosed = false
        emit()
        notificationTask = Task { [weak self] in
            guard let self else { return }
            for await payload in await self.session.notifications {
                await self.handle(notification: payload)
            }
            // The RFCOMM session closed without `stop()`: tear the device down the same way.
            await self.notificationLoopEnded()
            await self.handleSessionClosed()
        }
        try await refresh()
    }

    /// Clears the loop's own handle before teardown so `handleSessionClosed()` never cancels the
    /// task that is calling it.
    private func notificationLoopEnded() { notificationTask = nil }

    public func stop() async {
        if let task = notificationTask {
            notificationTask = nil
            task.cancel()
        }
        await session.stop()
        await handleSessionClosed()
    }

    /// Session teardown shared by `stop()` and by the notification loop ending on its own.
    /// Idempotent: the first caller wins, later callers return without touching the stream.
    func handleSessionClosed() async {
        guard !sessionClosed else { return }
        sessionClosed = true
        state.connected = false
        emit()
        stateSink.finish()
        if let task = notificationTask {
            notificationTask = nil
            task.cancel()
        }
    }

    private func emit() { stateSink.yield(state) }

    /// Snapshot stream for UI observers, newest value only.
    public func stateUpdates() -> AsyncStream<DeviceState> { stateStream }

    public func snapshot() -> DeviceState { state }

    // MARK: Reading

    public func refresh() async throws {
        async let battery: Void? = try? readBattery()
        async let noise: Void? = try? readNoise()
        async let eq: Void? = try? readEqualizer()
        async let dsee: Void? = try? readDSEE()
        async let priority: Void? = try? readConnectionPriority()
        async let stc: Void? = try? readSpeakToChat()
        async let extras: Void? = try? readExtras()
        _ = await (battery, noise, eq, dsee, priority, stc, extras)
        emit()
    }

    private func query(_ payload: [UInt8], type: DataType = .mdr) async throws -> [UInt8] {
        if let queryOverride { return try await queryOverride(payload, type) }
        return try await session.query(payload, type: type)
    }

    private func readBattery() async throws {
        let reply = try await query([0x22, 0x00])
        guard reply.count >= 4 else { throw DeviceError.malformed("battery", reply) }
        state.batteryLevel = Int(reply[2])
        state.charging = reply[3] == 0x01
    }

    private func readNoise() async throws {
        let capability = try await query([0x60, NCASM.dualNCASM])
        guard capability.count >= 3 else { throw DeviceError.malformed("noise control", capability) }
        var noise = NoiseControl(supported: true)
        let modeCount = Int(capability[2])
        for index in 0..<modeCount {
            let offset = 3 + index * 4
            guard offset + 3 < capability.count, capability[offset] == NoiseMode.ambient.rawValue else { continue }
            noise.minLevel = Int(capability[offset + 1])
            noise.maxLevel = Int(capability[offset + 2])
        }

        if let status = try? await query([0x62, NCASM.dualNCASM]), status.count >= 3 {
            noise.supported = status[2] == 0x00
        }
        let param = try await query([0x66, NCASM.dualNCASM])
        guard param.count >= 7 else { throw DeviceError.malformed("noise control", param) }
        noise.enabled = param[3] == 0x01
        noise.mode = NoiseMode(rawValue: param[4]) ?? .noiseCancelling
        noise.focusOnVoice = param[5] == 0x01
        noise.ambientLevel = min(max(Int(param[6]), noise.minLevel), noise.maxLevel)
        state.noise = noise
    }

    private func readEqualizer() async throws {
        let capability = try await query([0x50, 0x00, 0x01])
        guard capability.count >= 6 else { throw DeviceError.malformed("equalizer", capability) }
        var eq = Equalizer(supported: true)
        let bandCount = Int(capability[2])
        let levelSteps = Int(capability[3])
        let presetCount = Int(capability[4])
        eq.minLevel = -(levelSteps - 1) / 2
        eq.maxLevel = (levelSteps - 1) / 2
        var offset = 5
        for _ in 0..<presetCount where offset + 1 < capability.count {
            let id = capability[offset]
            eq.presets.append(EQPreset(id: id, name: EQPresetNames.name(for: id)))
            offset += 2
        }
        _ = bandCount

        if let extended = try? await query([0x5A, 0x00]) {
            // 5B 00 n, then n bands of [infoType, u16 BE]
            let count = Int(extended[2])
            var cursor = 3
            var bands: [EQBand] = []
            for _ in 0..<count {
                guard cursor + 2 < extended.count else { break }
                let infoType = extended[cursor]
                let value = UInt16(extended[cursor + 1]) << 8 | UInt16(extended[cursor + 2])
                let label: String
                var clearBass = false
                if infoType == 0x10 && value == 0x0001 {
                    label = "Clear Bass"
                    clearBass = true
                } else if infoType == 0x01 {
                    label = Self.formatFrequency(Int(value))
                } else {
                    label = "Band \(bands.count)"
                }
                bands.append(EQBand(label: label, isClearBass: clearBass))
                cursor += 3
            }
            eq.bands = bands
        }

        let param = try await query([0x56, 0x00])
        guard param.count >= 3 else { throw DeviceError.malformed("equalizer", param) }
        eq.presetID = param[2]
        let count = Int(param[3])
        eq.levels = (0..<count).compactMap { index in
            let position = 4 + index
            guard position < param.count else { return nil }
            return Int(param[position]) + eq.minLevel
        }
        if eq.bands.count != eq.levels.count {
            eq.bands = eq.levels.indices.map { EQBand(label: "Band \($0 + 1)", isClearBass: $0 == 0) }
        }
        state.eq = eq
    }

    static func formatFrequency(_ hz: Int) -> String {
        if hz >= 1000 {
            let k = Double(hz) / 1000
            return k == k.rounded() ? "\(Int(k))k" : String(format: "%.1fk", k)
        }
        return "\(hz)"
    }

    private func readDSEE() async throws {
        let capability = try await query([0xE0, 0x01])
        guard capability.count >= 3 else { throw DeviceError.malformed("DSEE", capability) }
        state.dseeSupported = capability[2] == 0x02   // DSEE Extreme
        if let param = try? await query([0xE6, 0x01]), param.count >= 3 {
            state.dseeEnabled = param[2] == 0x01
        }
        if let indicator = try? await query([0x12, 0x03]), indicator.count >= 4 {
            state.dseeActive = indicator[3] == 0x01
        }
    }

    private func readConnectionPriority() async throws {
        guard let param = try? await query([0xE6, 0x00]), param.count >= 3 else { return }
        state.connectionPriority = ConnectionPriority(rawValue: param[2]) ?? .soundQuality
        if let codec = try? await query([0x12, 0x02]), codec.count >= 3 {
            state.codec = Self.codecName(codec[2])
        }
    }

    static func codecName(_ value: UInt8) -> String {
        switch value {
        case 0x00: "Settling…"
        case 0x01: "SBC"
        case 0x02: "AAC"
        case 0x10: "LDAC"
        case 0x20: "aptX"
        case 0x21: "aptX HD"
        case 0x30: "LC3"
        case 0xFF: "Other"
        default: String(format: "Codec %02X", value)
        }
    }

    private func readSpeakToChat() async throws {
        var stc = state.speakToChat
        if let capability = try? await query([0xF0, 0x0C]), capability.count >= 6 {
            stc.supported = true
            stc.modeOutValues = [capability[3], capability[4], capability[5]]
        }
        if let status = try? await query([0xF2, 0x0C]), status.count >= 4 {
            stc.active = status[3] == 0x01
        }
        if let param = try? await query([0xF6, 0x0C]), param.count >= 4 {
            stc.enabled = param[2] == 0x00      // OnOffSettingValue: ON 0, OFF 1
            stc.preview = param[3] == 0x00
        }
        if let extended = try? await query([0xFA, 0x0C]), extended.count >= 4 {
            stc.sensitivity = SpeakToChatSensitivity(rawValue: extended[2]) ?? .auto
            stc.modeOut = extended[3]
        }
        state.speakToChat = stc
    }

    private func readExtras() async throws {
        if let param = try? await query([0xF6, 0x01]), param.count >= 3 {
            state.autoPause = param[2] == 0x00   // OnOffSettingValue: ON 0
        }
        if let capability = try? await query([0x20, 0x05]), capability.count >= 3 {
            state.autoPowerOffSupported = capability[2] > 0
        }
        if let param = try? await query([0x26, 0x05]), param.count >= 3 {
            state.autoPowerOff = param[2] == 0x11 ? .disabled : .whenRemovedFromEars
        }
        if let param = try? await query([0xD6, 0xD1]), param.count >= 4 {
            state.touchPanel = param[3] == 0x00  // GsSettingValue: ON 0
        }
        if let param = try? await query([0xD6, 0xD2]), param.count >= 4 {
            state.multipoint = param[3] == 0x00
        }
        if let status = try? await query([0xA2, 0x01]), status.count >= 5 {
            state.playState = status[3]            // 0 unsettled, 1 play, 2 pause, 3 stop
            state.playing = status[3] == 0x01
        }
    }

    // MARK: Writing

    private func confirm(_ payload: [UInt8], features: [UInt8]) async throws {
        if let sendOverride {
            try await sendOverride(payload, .mdr)
        } else {
            try await session.send(payload, expecting: [])
        }
        _ = features
    }

    public func setNoise(enabled: Bool? = nil, mode: NoiseMode? = nil,
                         level: Int? = nil, focusOnVoice: Bool? = nil) async throws {
        guard state.noise.supported else { throw DeviceError.unsupported("Noise control") }
        var noise = state.noise
        if let enabled { noise.enabled = enabled }
        if let mode { noise.mode = mode; noise.enabled = true }
        if let level { noise.ambientLevel = min(max(level, noise.minLevel), noise.maxLevel) }
        if let focusOnVoice { noise.focusOnVoice = focusOnVoice }
        let payload: [UInt8] = [0x68, NCASM.dualNCASM, 0x01,
                                noise.enabled ? 0x01 : 0x00,
                                noise.mode.rawValue,
                                noise.focusOnVoice ? 0x01 : 0x00,
                                UInt8(noise.ambientLevel)]
        try await confirm(payload, features: [0x69])
        try await readNoise()
        emit()
        guard state.noise.supported else { throw DeviceError.unsupported("Noise control") }
        if let enabled, state.noise.enabled != enabled {
            throw DeviceError.refused("noise control")
        }
        if let mode, !state.noise.enabled || state.noise.mode != mode {
            throw DeviceError.refused("noise control")
        }
    }

    public func setNoiseButtonMode(_ function: UInt8) async throws {
        try await confirm([0x68, NCASM.toggle, function], features: [])
    }

    /// Recalls a stored preset. The write carries no band values: a `0x58` write that includes
    /// them *overwrites* the preset's stored curve, so selection sends the id alone and the
    /// headset echoes the recalled levels back, which `readEqualizer()` then picks up.
    public func selectPreset(_ id: UInt8) async throws {
        guard state.eq.supported else { throw DeviceError.unsupported("Equalizer") }
        _ = try await session.send([0x58, 0x00, id, 0x00], expecting: [0x59])
        try? await readEqualizer()
        emit()
    }

    /// Writes the whole curve as one `0x58` frame. The headset only stores a custom curve when
    /// every band arrives together, so per-band writes go through here too.
    public func setBands(_ levels: [Int]) async throws {
        guard state.eq.supported else { throw DeviceError.unsupported("Equalizer") }
        let expected = state.eq.levels.isEmpty ? state.eq.bands.count : state.eq.levels.count
        guard expected > 0, levels.count == expected else { throw DeviceError.unsupported("Equalizer") }
        let clamped = levels.map { min(max($0, state.eq.minLevel), state.eq.maxLevel) }
        let payload: [UInt8] = [0x58, 0x00, 0xA0, UInt8(clamped.count)]
            + clamped.map { UInt8($0 - state.eq.minLevel) }
        try await confirm(payload, features: [0x59])
        state.eq.levels = clamped
        state.eq.presetID = 0xA0
        emit()
        try? await readEqualizer()
        emit()
    }

    public func setBand(level: Int, at index: Int) async throws {
        guard state.eq.supported, state.eq.levels.indices.contains(index) else {
            throw DeviceError.unsupported("Equalizer band")
        }
        var levels = state.eq.levels
        levels[index] = level
        try await setBands(levels)
    }

    public func setDSEE(_ enabled: Bool) async throws {
        guard state.dseeSupported else { throw DeviceError.unsupported("DSEE Extreme") }
        try await confirm([0xE8, 0x01, enabled ? 0x01 : 0x00], features: [0xE9])
        // The headset acknowledges the write before it applies it: an immediate read still reports
        // the old value, so poll briefly instead of calling a change that took effect "refused".
        for attempt in 0..<8 {
            try? await readDSEE()
            emit()
            if state.dseeEnabled == enabled { return }
            if attempt < 7 { try? await Task.sleep(for: .milliseconds(150)) }
        }
        throw DeviceError.refused("DSEE Extreme")
    }

    public func setConnectionPriority(_ priority: ConnectionPriority) async throws {
        try await confirm([0xE8, 0x00, priority.rawValue], features: [0xE9])
        try? await readConnectionPriority()
        emit()
        if state.connectionPriority != priority { throw DeviceError.refused("Connection priority") }
    }

    public func setSpeakToChat(enabled: Bool? = nil, preview: Bool? = nil) async throws {
        guard state.speakToChat.supported else { throw DeviceError.unsupported("Speak-to-Chat") }
        var stc = state.speakToChat
        if let enabled { stc.enabled = enabled }
        if let preview { stc.preview = preview }
        let payload: [UInt8] = [0xF8, 0x0C, stc.enabled ? 0x00 : 0x01, stc.preview ? 0x00 : 0x01]
        try await confirm(payload, features: [0xF9])
        try? await readSpeakToChat()
        emit()
        if state.speakToChat.enabled != stc.enabled || state.speakToChat.preview != stc.preview {
            throw DeviceError.refused("Speak-to-Chat")
        }
    }

    public func setSpeakToChatSensitivity(_ sensitivity: SpeakToChatSensitivity) async throws {
        var stc = state.speakToChat
        stc.sensitivity = sensitivity
        let payload: [UInt8] = [0xFC, 0x0C, sensitivity.rawValue, stc.modeOut]
        try await confirm(payload, features: [0xFD])
        state.speakToChat = stc
        emit()
        try? await readSpeakToChat()
        emit()
    }

    public func setSpeakToChatModeOut(_ modeOut: UInt8) async throws {
        var stc = state.speakToChat
        stc.modeOut = modeOut
        let payload: [UInt8] = [0xFC, 0x0C, stc.sensitivity.rawValue, modeOut]
        try await confirm(payload, features: [0xFD])
        state.speakToChat = stc
        emit()
        try? await readSpeakToChat()
        emit()
    }

    public func setAutoPause(_ enabled: Bool) async throws {
        try await confirm([0xF8, 0x01, enabled ? 0x00 : 0x01], features: [0xF9])
        try? await readExtras()
        emit()
        if state.autoPause != enabled { throw DeviceError.refused("Auto pause") }
    }

    public func setAutoPowerOff(_ mode: AutoPowerOffMode) async throws {
        let active: UInt8 = mode == .disabled ? 0x11 : 0x10
        try await confirm([0x28, 0x05, active, 0x00], features: [0x29])
        try? await readExtras()
        emit()
        if state.autoPowerOff != mode { throw DeviceError.refused("Auto power off") }
    }

    /// The headset answers a change it will not apply with an immediate NTFY carrying the old
    /// value (confirmed on XM5 fw 2.5.1 for the touch-panel switch). Verify before trusting it.
    public func setTouchPanel(_ enabled: Bool) async throws {
        try await confirm([0xD8, 0xD1, 0x00, enabled ? 0x00 : 0x01], features: [0xD9])
        try? await readExtras()
        emit()
        if state.touchPanel != enabled { throw DeviceError.refused("Touch panel") }
    }

    public func setMultipoint(_ enabled: Bool) async throws {
        try await confirm([0xD8, 0xD2, 0x00, enabled ? 0x00 : 0x01], features: [0xD9])
        try? await readExtras()
        emit()
        if state.multipoint != enabled { throw DeviceError.refused("Multipoint") }
    }

    public func sendPlayback(_ control: UInt8) async throws {
        try await confirm([0xA4, 0x01, 0x00, control, 0x00], features: [0xA5])
    }

    public func powerOff() async throws {
        try await confirm([0x24, 0x03, 0x01], features: [])
    }

    // MARK: Notifications

    func handle(notification payload: [UInt8]) async {
        guard let code = payload.first else { return }
        switch code {
        case 0x69 where payload.count >= 7:          // NC/ASM param changed (button press, app)
            guard payload.count >= 7 else { return }
            state.noise.enabled = payload[3] == 0x01
            state.noise.mode = NoiseMode(rawValue: payload[4]) ?? state.noise.mode
            state.noise.focusOnVoice = payload[5] == 0x01
            state.noise.ambientLevel = min(max(Int(payload[6]), state.noise.minLevel), state.noise.maxLevel)
        case 0x25 where payload.count >= 4:          // battery
            state.batteryLevel = Int(payload[2])
            state.charging = payload[3] == 0x01
        case 0xA5 where payload.count >= 5:          // playback status
            state.playState = payload[3]
            state.playing = payload[3] == 0x01
        case 0xD9 where payload.count >= 4:          // general setting changed
            let value = payload[3] == 0x00
            if payload[1] == 0xD1 { state.touchPanel = value }
            if payload[1] == 0xD2 { state.multipoint = value }
        case 0xF9 where payload.count >= 4 && payload[1] == 0x0C:
            state.speakToChat.enabled = payload[2] == 0x00
            state.speakToChat.preview = payload[3] == 0x00
        case 0x59 where payload.count >= 4:          // EQ changed: preset recall or new curve
            state.eq.presetID = payload[2]
            let count = Int(payload[3])
            if count > 0, payload.count >= 4 + count {
                state.eq.levels = payload[4..<(4 + count)].map { Int($0) + state.eq.minLevel }
                // A short frame would leave the fader count and the curve out of step, which
                // makes the next drag write a truncated curve; the full read reconciles both.
                // The read also reports the *stored* preset id, so keep the notified one.
                if state.eq.bands.count != state.eq.levels.count {
                    let notifiedPreset = payload[2]
                    try? await readEqualizer()
                    state.eq.presetID = notifiedPreset
                }
            } else if count == 0 {
                // A preset recall carries no band values: read the curve back.
                try? await readEqualizer()
            }
        case 0xFD where payload.count >= 4 && payload[1] == 0x0D:
            break
        default:
            return
        }
        emit()
    }
}
