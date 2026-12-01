import AppKit
import SonyMDR
import SwiftUI

struct ContentView: View {
    let store: HeadphoneStore
    /// The menu-bar popover sizes itself; the standalone window is user-resizable.
    var resizable = false
    var initialTab: ConsoleTab = .listen

    var body: some View {
        Group {
            switch store.status {
            case .idle, .connecting, .poweredOff:
                ConnectionPane(store: store)
            case .failed(let message):
                ConnectionPane(store: store, failure: message)
            case .ready:
                ControlsPanel(store: store, initialTab: initialTab)
            }
        }
        .frame(
            minWidth: Studio.panelWidth,
            idealWidth: Studio.panelWidth,
            maxWidth: resizable ? .infinity : Studio.panelWidth,
            minHeight: resizable ? 520 : Studio.panelHeight,
            idealHeight: Studio.panelHeight,
            maxHeight: resizable ? .infinity : Studio.panelHeight
        )
        .background(Studio.faceplate)
    }
}

// MARK: - Connection states

private struct ConnectionPane: View {
    let store: HeadphoneStore
    var failure: String?

    private var isConnecting: Bool { store.status == .connecting }
    private var isPoweredOff: Bool { store.status == .poweredOff }
    private var model: String {
        store.state.model.isEmpty ? "WH-1000XM5" : store.state.model
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer()

            VStack(spacing: 12) {
                if isConnecting {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: isPoweredOff ? "power" : "headphones")
                        .font(.system(size: 22, weight: .light))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }

                VStack(spacing: 4) {
                    Text(model)
                        .font(.consoleTitle)
                    Text(statusText)
                        .font(.consoleCaption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !isConnecting {
                    VStack(spacing: 8) {
                        Button(failure == nil ? "Connect" : "Try Again") {
                            Task { await store.connect() }
                        }
                        .buttonStyle(ConsolePrimaryButtonStyle())
                        .keyboardShortcut(.defaultAction)

                        Button("Bluetooth Settings") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .buttonStyle(.plain)
                        .font(.consoleCaption)
                        .foregroundStyle(.secondary)
                    }
                    .padding(.top, 4)
                }
            }
            .frame(maxWidth: 260)
            .padding(.horizontal, 24)

            Spacer()

            HStack {
                Spacer()
                ConsoleFooterAction(title: "Quit", help: "Quit Sony XM5 (⌘Q)") {
                    NSApp.terminate(nil)
                }
                .keyboardShortcut("q")
            }
            .padding(.horizontal, Studio.padding)
            .frame(height: 44)
            .overlay(alignment: .top) {
                ConsoleDivider(inset: 0)
            }
        }
        .task {
            if store.status == .idle { await store.connect() }
        }
    }

    private var statusText: String {
        if isConnecting { return "Connecting…" }
        if isPoweredOff { return "Turned off. Press the power button on the headphones, then connect." }
        if let failure { return failure }
        return "Not connected"
    }
}

// MARK: - Panel

private struct ControlsPanel: View {
    let store: HeadphoneStore
    @State private var tab: ConsoleTab

    init(store: HeadphoneStore, initialTab: ConsoleTab = .listen) {
        self.store = store
        _tab = State(initialValue: initialTab)
    }

    private var state: DeviceState { store.state }

    var body: some View {
        VStack(spacing: 0) {
            DeviceHeader(state: state, tab: $tab)
            ConsoleDivider(inset: 0)

            if let notice = store.notice {
                NoticeBar(text: notice) {
                    store.dismissNotice()
                }
                .padding(.horizontal, Studio.padding)
                .padding(.top, 10)
                .transition(.opacity)
            }

            ZStack {
                switch tab {
                case .listen:
                    listenTab.transition(.opacity)
                case .headset:
                    headsetTab.transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .animation(.easeOut(duration: 0.14), value: tab)

            TransportBar(store: store)
        }
        .animation(.easeOut(duration: 0.14), value: store.notice != nil)
    }

    private var listenTab: some View {
        ScrollView {
            VStack(spacing: 0) {
                ListenNoiseModule(store: store)
                ConsoleDivider()
                EqualizerModule(store: store)
                ConsoleDivider()
                VirtualSpeakersModule(store: store)
                ConsoleDivider()
                SoundModule(store: store)
            }
            .padding(.bottom, 8)
        }
        .scrollIndicators(.never)
        .scrollBounceBehavior(.basedOnSize)
    }

    private var headsetTab: some View {
        ScrollView {
            VStack(spacing: 0) {
                ControlsModule(store: store)
                ConsoleDivider()
                DeviceInfoRow(state: state)
            }
            .padding(.top, 6)
            .padding(.bottom, 8)
        }
        .scrollIndicators(.never)
        .scrollBounceBehavior(.basedOnSize)
    }
}

// MARK: - Header

private struct DeviceHeader: View {
    let state: DeviceState
    @Binding var tab: ConsoleTab

    private var clampedBattery: Int { min(max(state.batteryLevel, 0), 100) }
    private var isLowBattery: Bool { clampedBattery > 0 && clampedBattery < 20 }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(state.model.isEmpty ? "WH-1000XM5" : state.model)
                    .font(.consoleTitle)
                    .lineLimit(1)

                HStack(spacing: 5) {
                    if state.charging {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(Studio.success)
                    }
                    Text("\(clampedBattery)%")
                        .foregroundStyle(isLowBattery ? Studio.danger : .secondary)

                    if !state.codec.isEmpty, state.codec != "—" {
                        Text("·")
                            .foregroundStyle(.tertiary)
                        Text(state.codec)
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.consoleValue)
            }

            Spacer(minLength: 8)

            ConsoleTabBar(selection: $tab)
                .frame(width: 124)
        }
        .padding(.horizontal, Studio.padding)
        .padding(.vertical, 13)
    }
}

// MARK: - Listen tab

private struct SoundModule: View {
    let store: HeadphoneStore

    private var state: DeviceState { store.state }
    private var isLDAC: Bool { state.codec.uppercased().contains("LDAC") }

    var body: some View {
        VStack(spacing: 0) {
            ConsoleToggleRow(
                title: "DSEE Extreme",
                detail: isLDAC ? "Unavailable with LDAC" : nil,
                isOn: Binding(
                    get: { state.dseeEnabled },
                    set: { on in store.run { device in try await device.setDSEE(on) } }
                ),
                enabled: state.dseeSupported && !isLDAC
            )
            ConsoleRow(title: "Connection Priority") {
                ConsoleSelectMenu(
                    items: [ConnectionPriority.soundQuality, .stableConnection],
                    title: { $0.label },
                    selection: state.connectionPriority
                ) { priority in
                    store.run { device in try await device.setConnectionPriority(priority) }
                }
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Headset tab

private struct ControlsModule: View {
    let store: HeadphoneStore

    private var state: DeviceState { store.state }

    var body: some View {
        VStack(spacing: 0) {
            ConsoleToggleRow(
                title: "Speak-to-Chat",
                isOn: Binding(
                    get: { state.speakToChat.enabled },
                    set: { on in store.run { device in try await device.setSpeakToChat(enabled: on) } }
                ),
                enabled: state.speakToChat.supported
            )

            if state.speakToChat.enabled {
                ConsoleRow(title: "Voice Detection", indented: true) {
                    ConsoleSelectMenu(
                        items: SpeakToChatSensitivity.allCases,
                        title: { $0.label },
                        selection: state.speakToChat.sensitivity
                    ) { value in
                        store.run { device in try await device.setSpeakToChatSensitivity(value) }
                    }
                }
                .disabled(!state.speakToChat.supported)

                ConsoleRow(title: "Resume After", indented: true) {
                    ConsoleSelectMenu(
                        items: Array(0..<state.speakToChat.modeOutValues.count).map(UInt8.init),
                        title: { index in
                            Int(index) < state.speakToChat.modeOutValues.count
                                ? "\(state.speakToChat.modeOutValues[Int(index)]) s"
                                : "—"
                        },
                        selection: state.speakToChat.modeOut
                    ) { index in
                        store.run { device in try await device.setSpeakToChatModeOut(index) }
                    }
                }
                .disabled(!state.speakToChat.supported)
            }

            ConsoleDivider()

            ConsoleToggleRow(
                title: "Pause When Removed",
                isOn: Binding(
                    get: { state.autoPause },
                    set: { on in store.run { device in try await device.setAutoPause(on) } }
                )
            )

            ConsoleRow(
                title: "Auto Power Off",
                enabled: state.autoPowerOffSupported
            ) {
                ConsoleSelectMenu(
                    items: [AutoPowerOffMode.whenRemovedFromEars, .disabled],
                    title: { $0 == .disabled ? "Never" : "When Removed" },
                    selection: state.autoPowerOff
                ) { mode in
                    store.run { device in try await device.setAutoPowerOff(mode) }
                }
            }

            ConsoleDivider()

            ConsoleToggleRow(
                title: "Touch Panel",
                isOn: Binding(
                    get: { state.touchPanel },
                    set: { on in store.run { device in try await device.setTouchPanel(on) } }
                )
            )

            ConsoleToggleRow(
                title: "Connect to 2 Devices",
                isOn: Binding(
                    get: { state.multipoint },
                    set: { on in store.run { device in try await device.setMultipoint(on) } }
                )
            )
        }
        .padding(.bottom, 4)
        .animation(.easeOut(duration: 0.14), value: state.speakToChat.enabled)
    }
}

private struct DeviceInfoRow: View {
    let state: DeviceState

    var body: some View {
        ConsoleRow(title: "Firmware") {
            Text(state.firmware.isEmpty ? "—" : state.firmware)
                .font(.consoleValue)
                .foregroundStyle(.secondary)
        }
        .padding(.top, 4)
    }
}

// MARK: - Footer

private struct TransportBar: View {
    let store: HeadphoneStore

    var body: some View {
        HStack(spacing: 8) {
            ConsoleFooterAction(title: "Power Off", help: "Turn the headphones off") {
                store.powerOff()
            }

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                ConsoleIconButton(symbol: "backward.fill", help: "Previous Track") {
                    store.run { device in try await device.sendPlayback(PlaybackControls.previousTrack) }
                }

                ConsoleIconButton(
                    symbol: store.state.playing ? "pause.fill" : "play.fill",
                    help: store.state.playing ? "Pause" : "Play",
                    size: 28,
                    prominent: true
                ) {
                    store.run { device in
                        try await device.sendPlayback(
                            store.state.playing ? PlaybackControls.pause : PlaybackControls.play)
                    }
                }

                ConsoleIconButton(symbol: "forward.fill", help: "Next Track") {
                    store.run { device in try await device.sendPlayback(PlaybackControls.nextTrack) }
                }
            }

            Spacer(minLength: 0)

            ConsoleFooterAction(title: "Quit", help: "Quit Sony XM5 (⌘Q)") {
                NSApp.terminate(nil)
            }
            .keyboardShortcut("q")
        }
        .padding(.horizontal, Studio.padding)
        .frame(height: 44)
        .overlay(alignment: .top) {
            ConsoleDivider(inset: 0)
        }
    }
}
