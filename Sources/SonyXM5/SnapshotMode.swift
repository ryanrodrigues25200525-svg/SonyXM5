#if DEBUG
    import AppKit
    import SwiftUI
    import SonyMDR

    /// Development-only: renders the panel offscreen with representative headset data so the layout
    /// can be reviewed without the headset on the desk. Invoked with `-snapshot <path>`.
    @MainActor
    enum SnapshotMode {
        static func run(
            path: String,
            size: NSSize,
            appearance: String?,
            tab: ConsoleTab = .listen,
            scenario: String = "ambient"
        ) async {
            if let appearance {
                NSApp.appearance = NSAppearance(named: appearance == "light" ? .aqua : .darkAqua)
            }
            NSApp.setActivationPolicy(.accessory)
            sharedStore.state = state
            switch scenario {
            case "connecting":
                sharedStore.status = .connecting
            case "failed":
                sharedStore.status = .failed(
                    "The headset closed the control channel before it answered.")
            case "poweredOff":
                sharedStore.status = .poweredOff
            case "nc":
                sharedStore.state.noise.mode = .noiseCancelling
                sharedStore.state.noise.focusOnVoice = false
                sharedStore.status = .ready
            case "off":
                sharedStore.state.noise.enabled = false
                sharedStore.state.noise.focusOnVoice = false
                sharedStore.status = .ready
            case "notice":
                sharedStore.notice =
                    "The headset refused to change DSEE Extreme: it kept the previous value after the read-back."
                sharedStore.status = .ready
            case "noeq":
                sharedStore.state.eq.supported = false
                sharedStore.state.eq.bands = []
                sharedStore.state.eq.levels = []
                sharedStore.status = .ready
            default:
                sharedStore.status = .ready
            }

            let host = NSHostingView(
                rootView: ContentView(store: sharedStore, resizable: true, initialTab: tab))
            host.frame = NSRect(origin: .zero, size: size)

            let window = NSWindow(
                contentRect: NSRect(origin: NSPoint(x: -4000, y: -4000), size: size),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            try? await Task.sleep(for: .milliseconds(700))
            host.layoutSubtreeIfNeeded()

            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                fputs("snapshot: no bitmap rep\n", stderr)
                exit(1)
            }
            host.cacheDisplay(in: host.bounds, to: rep)
            guard let data = rep.representation(using: .png, properties: [:]) else {
                fputs("snapshot: no png\n", stderr)
                exit(1)
            }
            do {
                try data.write(to: URL(fileURLWithPath: path))
                print("snapshot: \(path) \(Int(size.width))x\(Int(size.height))")
            } catch {
                fputs("snapshot: \(error)\n", stderr)
                exit(1)
            }
            exit(0)
        }

        static var state: DeviceState {
            var s = DeviceState()
            s.model = "WH-1000XM5"
            s.firmware = "2.5.1"
            s.batteryLevel = 72
            s.codec = "LDAC"
            s.connected = true
            s.playing = true

            s.noise.supported = true
            s.noise.enabled = true
            s.noise.mode = .ambient
            s.noise.ambientLevel = 14
            s.noise.minLevel = 1
            s.noise.maxLevel = 20
            s.noise.focusOnVoice = true

            s.eq.supported = true
            s.eq.presets = [
                .init(id: 0x00, name: "Off"), .init(id: 0x10, name: "Bright"),
                .init(id: 0x11, name: "Excited"), .init(id: 0x12, name: "Mellow"),
                .init(id: 0x13, name: "Relaxed"), .init(id: 0x14, name: "Vocal"),
                .init(id: 0x15, name: "Treble Boost"), .init(id: 0x16, name: "Bass Boost"),
                .init(id: 0x17, name: "Speech"), .init(id: 0xA0, name: "Custom"),
            ]
            s.eq.presetID = 0xA0
            s.eq.bands = [
                .init(label: "400", isClearBass: false), .init(label: "1k", isClearBass: false),
                .init(label: "2.5k", isClearBass: false), .init(label: "6.3k", isClearBass: false),
                .init(label: "16k", isClearBass: false),
                .init(label: "Clear Bass", isClearBass: true),
            ]
            s.eq.levels = [4, 2, 0, -2, -1, 3]
            s.eq.minLevel = -10
            s.eq.maxLevel = 10

            s.dseeSupported = true
            s.dseeEnabled = true
            s.connectionPriority = .soundQuality
            s.speakToChat.supported = true
            s.speakToChat.enabled = true
            s.speakToChat.sensitivity = .auto
            s.speakToChat.modeOut = 1
            s.speakToChat.modeOutValues = [5, 15, 30]
            s.autoPause = true
            s.autoPowerOff = .whenRemovedFromEars
            s.autoPowerOffSupported = true
            s.touchPanel = true
            s.multipoint = false
            return s
        }
    }
#endif
