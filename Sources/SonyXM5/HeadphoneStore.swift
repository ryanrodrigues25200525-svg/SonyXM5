import AppKit
import Foundation
import Observation
import SonyMDR

@MainActor
@Observable
final class HeadphoneStore {
    enum Status: Equatable {
        case idle
        case connecting
        case ready
        case failed(String)
        case poweredOff
    }

    var status: Status = .idle
    var state = DeviceState()
    var notice: String?

    /// The binaural renderer lives for the whole session: it is independent of the headset's own
    /// settings and survives a reconnect.
    let spatial = SpatialAudio()

    private var device: SonyDevice?
    private var transport: RFCOMMTransport?
    private var stateTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    /// Bumped on every `connect()`. `onClose` callbacks are delivered from the transport's own
    /// worker thread and can land after a *new* connection is already live, so each callback is
    /// tagged with the connection it belongs to and dropped if that connection is stale.
    private var generation: UInt64 = 0

    var canInteract: Bool { status == .ready }

    // MARK: Lifecycle

    func connect() async {
        guard status != .connecting, status != .ready else { return }
        generation &+= 1
        let generation = self.generation
        status = .connecting
        notice = nil
        do {
            let transport = RFCOMMTransport()
            let link = try await transport.connect()
            transport.onClose { [weak self] in
                Task { @MainActor in
                    guard let self, self.generation == generation else { return }
                    self.handleUnexpectedDisconnect()
                }
            }
            let device = SonyDevice(session: SonySession(transport: transport))
            try await device.start()
            self.transport = transport
            self.device = device
            state = await device.snapshot()
            guard state.model.isEmpty == false else { throw SessionError.closed }
            _ = link
            status = .ready
            observe(device, generation: generation)
            startPolling(device, generation: generation)
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    func disconnect(showingPowerOff: Bool = false) {
        if showingPowerOff && spatial.isOn && spatial.activeInputPath == .surround71 {
            spatial.stop()
        }
        stateTask?.cancel()
        pollTask?.cancel()
        stateTask = nil
        pollTask = nil
        let device = self.device
        self.device = nil
        self.transport = nil
        status = showingPowerOff ? .poweredOff : .idle
        Task { await device?.stop() }
    }

    /// The link died without the user asking for it: the headset went out of range or was turned
    /// off by its own button. The guard keeps an explicit `disconnect`/`powerOff` from being
    /// relabelled — both set `status` before stopping the device, so they are already not `.ready`.
    /// `.failed` rather than `.idle`, because `.idle` re-runs the auto-connect in ContentView and
    /// that would hang for ~10 s before admitting the headset is gone; `.failed` renders Try Again.
    private func handleUnexpectedDisconnect() {
        guard status == .ready else { return }
        if spatial.isOn && spatial.activeInputPath == .surround71 {
            spatial.stop()
        }
        stateTask?.cancel()
        pollTask?.cancel()
        stateTask = nil
        pollTask = nil
        // Tear the protocol layer down too: dropping the references alone would leave the
        // session's pump task and frame stream alive for a device nobody is watching.
        if let device {
            Task { await device.stop() }
        }
        device = nil
        transport = nil
        status = .failed("Headphones disconnected")
    }

    /// Disconnect only when the failing connection is still the live one.
    private func disconnectIfCurrent(_ generation: UInt64) {
        guard self.generation == generation else { return }
        handleUnexpectedDisconnect()
    }

    private func observe(_ device: SonyDevice, generation: UInt64) {
        stateTask?.cancel()
        stateTask = Task { [weak self] in
            let stream = await device.stateUpdates()
            for await next in stream {
                guard let self, self.generation == generation else { return }
                if !next.connected {
                    self.handleUnexpectedDisconnect()
                    return
                }
                self.state = next
            }
            guard let self, self.generation == generation else { return }
            self.handleUnexpectedDisconnect()
        }
    }

    private func startPolling(_ device: SonyDevice, generation: UInt64) {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                guard !Task.isCancelled else { return }
                do {
                    try await device.refresh()
                } catch SessionError.closed {
                    self?.disconnectIfCurrent(generation)
                    return
                } catch TransportError.closed {
                    self?.disconnectIfCurrent(generation)
                    return
                } catch {
                    // A single timed-out query is routine on a busy Bluetooth link.
                }
                guard let self else { return }
                self.state = await device.snapshot()
            }
        }
    }

    // MARK: Actions

    /// The noise control's action, kept out of the view so it can be driven headlessly.
    /// `nil` means noise control off.
    func setNoise(_ mode: NoiseMode?) {
        let currentMode: NoiseMode? = state.noise.enabled ? state.noise.mode : nil
        guard currentMode != mode, let device else { return }
        Task {
            do {
                switch mode {
                case .noiseCancelling: try await device.setNoise(mode: .noiseCancelling)
                case .ambient: try await device.setNoise(mode: .ambient)
                case nil: try await device.setNoise(enabled: false)
                }
                state = await device.snapshot()
                NSSound.beep()
            } catch {
                notice = error.localizedDescription
                state = await device.snapshot()
            }
        }
    }

    func run(_ action: @escaping @Sendable (SonyDevice) async throws -> Void) {
        guard let device else { return }
        Task {
            do {
                try await action(device)
                state = await device.snapshot()
            } catch {
                notice = error.localizedDescription
                state = await device.snapshot()
            }
        }
    }

    func dismissNotice() {
        notice = nil
    }

    func refresh() {
        guard let device else { return }
        Task {
            try? await device.refresh()
            state = await device.snapshot()
        }
    }

    func powerOff() {
        guard let device else { return }
        Task {
            try? await device.powerOff()
            disconnect(showingPowerOff: true)
        }
    }
}
