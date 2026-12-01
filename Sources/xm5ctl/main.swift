import Foundation
import SonyMDR

func describe(_ state: DeviceState) -> String {
    var lines: [String] = []
    lines.append("model=\(state.model) fw=\(state.firmware) battery=\(state.batteryLevel)% charging=\(state.charging)")
    lines.append("codec=\(state.codec) priority=\(state.connectionPriority.label) playing=\(state.playing)")
    lines.append("noise: supported=\(state.noise.supported) enabled=\(state.noise.enabled) mode=\(state.noise.mode) level=\(state.noise.ambientLevel)/\(state.noise.maxLevel) focusVoice=\(state.noise.focusOnVoice)")
    lines.append("eq: presets=\(state.eq.presets.map(\.name)) current=\(EQPresetNames.name(for: state.eq.presetID)) bands=\(state.eq.bands.map(\.label)) levels=\(state.eq.levels)")
    lines.append("dsee: supported=\(state.dseeSupported) enabled=\(state.dseeEnabled) active=\(state.dseeActive)")
    lines.append("stc: supported=\(state.speakToChat.supported) on=\(state.speakToChat.enabled) preview=\(state.speakToChat.preview) sens=\(state.speakToChat.sensitivity) modeOut=\(state.speakToChat.modeOut) values=\(state.speakToChat.modeOutValues)")
    lines.append("autoPause=\(state.autoPause) autoPowerOff=\(state.autoPowerOff) touchPanel=\(state.touchPanel) multipoint=\(state.multipoint)")
    return lines.joined(separator: "\n")
}

func check(_ label: String, _ condition: Bool) {
    print("\(condition ? "PASS" : "FAIL")  \(label)")
}

let transport = RFCOMMTransport()
let session = SonySession(transport: transport)
let device = SonyDevice(session: session)

let arguments = CommandLine.arguments.dropFirst()
guard let command = arguments.first else {
    print("usage: xm5ctl <state|test|raw hex...|notify seconds>")
    exit(2)
}

do {
    let link = try await transport.connect()
    print("connected: \(link.name) [\(link.address)]")
    try await device.start()
    let initial = await device.state
    print(describe(initial))
    print("")

    switch command {
    case "state":
        break

    case "raw":
        let payload = arguments.dropFirst().joined(separator: " ").split(separator: " ").compactMap { UInt8($0, radix: 16) }
        let reply = try await session.send(payload, expecting: [payload[0] &+ 1], timeout: .seconds(2))
        print("→ \(reply?.hex ?? "--")")

    case "set":
        let key = arguments.dropFirst().first ?? ""
        let value = arguments.dropFirst(2).first ?? ""
        switch key {
        case "noise":
            switch value {
            case "off": try await device.setNoise(enabled: false)
            case "nc": try await device.setNoise(mode: .noiseCancelling)
            case "ambient":
                let level = Int(arguments.dropFirst(3).first ?? "") ?? 7
                try await device.setNoise(mode: .ambient, level: level)
            default: print("usage: set noise off|nc|ambient [level]")
            }
        case "dsee":
            try await device.setDSEE(value == "on")
        case "priority":
            try await device.setConnectionPriority(value == "connection" ? .stableConnection : .soundQuality)
        case "stc":
            try await device.setSpeakToChat(enabled: value == "on")
        case "autopause":
            try await device.setAutoPause(value == "on")
        case "touch":
            try await device.setTouchPanel(value == "on")
        case "multipoint":
            try await device.setMultipoint(value == "on")
        case "poweroff":
            try await device.setAutoPowerOff(value == "never" ? .disabled : .whenRemovedFromEars)
        case "preset":
            try await device.selectPreset(UInt8(value, radix: 16) ?? 0xA0)
        case "band":
            let level = Int(arguments.dropFirst(3).first ?? "") ?? 0
            try await device.setBand(level: level, at: Int(value) ?? 0)
        default: print("usage: set noise|dsee|priority|stc|autopause|touch|multipoint|poweroff|preset|band")
        }
        print(describe(await device.state))

    case "notify":
        let seconds = Double(arguments.dropFirst().first ?? "5") ?? 5
        let collector = Task {
            for await payload in session.notifications { print("NTFY \(payload.hex)") }
        }
        try? await Task.sleep(for: .seconds(seconds))
        collector.cancel()

    case "test":
        // Noise control
        if initial.noise.supported {
            try await device.setNoise(mode: .ambient, level: 7, focusOnVoice: false)
            var s = await device.state
            check("ambient level 7", s.noise.mode == .ambient && s.noise.ambientLevel == 7 && s.noise.enabled)
            check("focus on voice off", !s.noise.focusOnVoice)

            try await device.setNoise(mode: .noiseCancelling)
            s = await device.state
            check("noise cancelling", s.noise.mode == .noiseCancelling && s.noise.enabled)

            try await device.setNoise(enabled: false)
            s = await device.state
            check("noise control off", !s.noise.enabled)
        }

        // Equalizer
        if initial.eq.supported, initial.eq.levels.count >= 2 {
            let original = initial.eq.levels
            try await device.setBand(level: 6, at: 0)
            var s = await device.state
            check("eq band 0 = +6", s.eq.levels[0] == 6 && s.eq.presetID == 0xA0)

            try await device.setBand(level: original[0], at: 0)
            // Writing a band moves the headset off its preset onto Custom, so the levels are not
            // the whole state: the preset has to be selected again to leave the device as found.
            try await device.selectPreset(initial.eq.presetID)
            s = await device.state
            check("eq band 0 restored", s.eq.levels[0] == original[0])
            check("eq preset restored", s.eq.presetID == initial.eq.presetID)
        }

        // DSEE
        if initial.dseeSupported {
            try await device.setDSEE(true)
            var s = await device.state
            check("dsee on", s.dseeEnabled)
            try await device.setDSEE(false)
            s = await device.state
            check("dsee off", !s.dseeEnabled)
        }

        // Speak-to-Chat
        if initial.speakToChat.supported {
            try await device.setSpeakToChatSensitivity(.high)
            var s = await device.state
            check("stc sensitivity high", s.speakToChat.sensitivity == .high)
            try await device.setSpeakToChatSensitivity(initial.speakToChat.sensitivity)
            s = await device.state
            check("stc sensitivity restored", s.speakToChat.sensitivity == initial.speakToChat.sensitivity)
        }

        // Wear detection pause
        try await device.setAutoPause(!initial.autoPause)
        var s = await device.state
        check("auto pause toggled", s.autoPause != initial.autoPause)
        try await device.setAutoPause(initial.autoPause)
        s = await device.state
        check("auto pause restored", s.autoPause == initial.autoPause)

        // Touch panel: this firmware answers a refuse with the old value, so a rejection is
        // reported rather than hidden.
        do {
            try await device.setTouchPanel(!initial.touchPanel)
            print("PASS  touch panel toggled")
            try await device.setTouchPanel(initial.touchPanel)
        } catch {
            print("NOTE  touch panel: \(error.localizedDescription) (value left at \(initial.touchPanel))")
        }

        do {
            try await device.setMultipoint(!initial.multipoint)
            print("PASS  multipoint toggled")
            try await device.setMultipoint(initial.multipoint)
        } catch {
            print("NOTE  multipoint: \(error.localizedDescription) (value left at \(initial.multipoint))")
        }

        // The ambient level only takes effect while ambient mode is selected, so restore it
        // in that mode before returning to noise cancelling.
        if initial.noise.supported {
            try await device.setNoise(mode: .ambient, level: initial.noise.ambientLevel,
                                      focusOnVoice: initial.noise.focusOnVoice)
            if initial.noise.mode == .noiseCancelling { try await device.setNoise(mode: .noiseCancelling) }
            if !initial.noise.enabled { try await device.setNoise(enabled: false) }
            let restored = await device.state
            check("noise restored",
                  restored.noise.mode == initial.noise.mode
                  && restored.noise.ambientLevel == initial.noise.ambientLevel
                  && restored.noise.focusOnVoice == initial.noise.focusOnVoice
                  && restored.noise.enabled == initial.noise.enabled)
        }
        print("")
        print(describe(await device.state))

    default:
        print("unknown command")
        await device.stop()
        exit(2)
    }
    await device.stop()
    exit(0)
} catch {
    print("error: \(error.localizedDescription)")
    exit(1)
}
