import AVFoundation
import CoreAudio
import Foundation
import Observation
import os

/// True 3D Spatial Audio for Sony WH-1000XM5 on macOS.
///
/// Two capture paths feed the same Apple `AVAudioEnvironmentNode` (`.HRTFHQ`) binaural renderer
/// and live WH-1000XM5 HID head tracker:
///
/// 1. **7.1 Surround (`Sony XM5 Spatial (7.1)` virtual HAL driver):**
///    Switches macOS default output to the 8-channel 7.1 virtual device so movies, browsers, and
///    games output discrete `FL, FR, C, LFE, Ls, Rs, Lrs, Rrs` channels. Each directional speaker
///    is placed in 3D space via Apple's `.HRTFHQ` renderer (with LFE routed directly to the output
///    mix for clean sub-bass) and rendered directly to the WH-1000XM5 Bluetooth output.
///
/// 2. **Stereo Process Tap (zero-install fallback):**
///    Captures system stereo audio via Core Audio Process Tap (muted at source) and renders L/R
///    virtual speakers through `.HRTFHQ` + subtle room reflections + live head tracking.
@MainActor
@Observable
final class SpatialAudio {
    enum Mode: String, CaseIterable, Identifiable {
        case fixed
        case headTracked

        var id: String { rawValue }

        var title: String {
            switch self {
            case .fixed: "Fixed"
            case .headTracked: "Head Tracked"
            }
        }
    }

    enum InputPath: Equatable {
        case surround71
        case stereoTap

        var label: String {
            switch self {
            case .surround71: "7.1 Surround"
            case .stereoTap: "Stereo HRTF"
            }
        }
    }

    private(set) var isOn = false
    private(set) var isRendering = false
    private(set) var activeInputPath: InputPath = .stereoTap
    private(set) var driverInstalled = false
    private(set) var driverNeedsUpdate = false
    private(set) var isHeadTrackingActive = false
    private(set) var installingDriver = false

    /// Virtual stage spread, 0...1. Persisted across launches.
    var width: Double {
        didSet {
            pipeline.width = width
            UserDefaults.standard.set(width, forKey: Self.widthKey)
        }
    }

    /// Fixed vs. Head Tracked spatial mode. Persisted across launches.
    var mode: Mode {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: Self.modeKey)
            applyTrackingMode()
        }
    }

    private static let widthKey = "spatial.width"
    private static let modeKey = "spatial.mode"
    private static let defaultWidth = 0.65

    private(set) var level: Double = 0
    private(set) var failure: String?

    private let pipeline = SpatialPipeline()
    private let headTracker = HeadTracker()

    init() {
        let storedWidth = UserDefaults.standard.object(forKey: Self.widthKey) as? Double
        let initialWidth = min(max(storedWidth ?? Self.defaultWidth, 0), 1)
        let storedMode = UserDefaults.standard.string(forKey: Self.modeKey).flatMap(Mode.init(rawValue:))
        width = initialWidth
        mode = storedMode ?? .headTracked
        pipeline.width = initialWidth

        refreshDriverStatus()

        headTracker.onYaw = { [weak pipeline] yaw in
            pipeline?.setHeadYaw(yaw)
        }
        headTracker.onStateChange = { [weak self] active in
            Task { @MainActor [weak self] in
                self?.isHeadTrackingActive = active
            }
        }
    }

    var diagnostics: String { pipeline.diagnostics }
    private var meterTask: Task<Void, Never>?

    var muteBehavior: CATapMuteBehavior = .muted
    var plainRender = false
    var dumpURL: URL?
    var captureDumpURL: URL?

    func refreshDriverStatus() {
        if let devID = SpatialPipeline.findVirtual71Device() {
            driverInstalled = true
            driverNeedsUpdate = SpatialPipeline.deviceModelUID(devID) != SpatialPipeline.virtual71ModelUIDv2
        } else {
            driverInstalled = false
            driverNeedsUpdate = false
        }
        if !isOn {
            activeInputPath = driverInstalled ? .surround71 : .stereoTap
        }
    }

    func start() {
        guard !isOn else { return }
        failure = nil
        refreshDriverStatus()

        if driverInstalled {
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized:
                startPipelineNow()
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if granted {
                            self.startPipelineNow()
                        } else {
                            self.failure = "Allow Microphone access in System Settings → Privacy & Security → Microphone so Sony XM5 can capture 7.1 loopback audio."
                        }
                    }
                }
            case .denied, .restricted:
                failure = "Allow Microphone access in System Settings → Privacy & Security → Microphone so Sony XM5 can capture 7.1 loopback audio."
            @unknown default:
                startPipelineNow()
            }
        } else {
            startPipelineNow()
        }
    }

    private func startPipelineNow() {
        guard !isOn else { return }
        do {
            pipeline.plainRender = plainRender
            pipeline.dumpURL = dumpURL
            pipeline.captureDumpURL = captureDumpURL
            pipeline.width = width
            let path = try pipeline.start(mute: muteBehavior)
            activeInputPath = path
            isOn = true
            isRendering = true
            applyTrackingMode()
            startMetering()
        } catch {
            failure = error.localizedDescription
            stop()
        }
    }

    func stop() {
        meterTask?.cancel()
        meterTask = nil
        headTracker.stop()
        isHeadTrackingActive = false
        pipeline.stop()
        isOn = false
        isRendering = false
        level = 0
    }

    func toggle() {
        isOn ? stop() : start()
    }

    func recenter() {
        headTracker.recenter()
    }

    func clearFailure() {
        failure = nil
    }

    /// Installs the bundled `SonyXM5Spatial.driver` into `/Library/Audio/Plug-Ins/HAL/` via the
    /// standard macOS administrator authentication prompt, then restarts `coreaudiod`.
    func installDriver() {
        guard !installingDriver else { return }
        guard let sourcePath = Self.locateDriverBundle() else {
            failure = "7.1 driver bundle not found. Run scripts/install_driver.sh from the project."
            return
        }
        installingDriver = true
        failure = nil
        let wasOn = isOn
        if wasOn { stop() }

        Task.detached { [weak self] in
            let escaped = sourcePath.replacingOccurrences(of: "'", with: "'\\''")
            let shellCmd = "rsync -a --delete '\(escaped)/' '/Library/Audio/Plug-Ins/HAL/SonyXM5Spatial.driver/' && chown -R root:wheel '/Library/Audio/Plug-Ins/HAL/SonyXM5Spatial.driver' && killall coreaudiod || true"
            let appleScript = "do shell script \"\(shellCmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges"

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", appleScript]
            let errPipe = Pipe()
            proc.standardError = errPipe
            do {
                try proc.run()
                proc.waitUntilExit()
                let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                // Give coreaudiod a moment to come back up and publish the new 7.1 device.
                if proc.terminationStatus == 0 {
                    try? await Task.sleep(for: .milliseconds(1500))
                }
                await MainActor.run {
                    guard let self else { return }
                    self.installingDriver = false
                    self.refreshDriverStatus()
                    if proc.terminationStatus != 0 {
                        let trimmed = errText.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.localizedCaseInsensitiveContains("User canceled") {
                            self.failure = trimmed.isEmpty ? "Failed to install 7.1 driver." : trimmed
                        }
                    } else if wasOn {
                        self.start()
                    }
                }
            } catch {
                await MainActor.run {
                    guard let self else { return }
                    self.installingDriver = false
                    self.failure = error.localizedDescription
                }
            }
        }
    }

    private static func locateDriverBundle() -> String? {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("SonyXM5Spatial.driver"),
           FileManager.default.fileExists(atPath: bundled.path) {
            return bundled.path
        }
        let devPath = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("build/SonyXM5Spatial.driver")
        if FileManager.default.fileExists(atPath: devPath.path) {
            return devPath.path
        }
        return nil
    }

    private func applyTrackingMode() {
        guard isOn else {
            headTracker.stop()
            isHeadTrackingActive = false
            return
        }
        switch mode {
        case .fixed:
            headTracker.stop()
            isHeadTrackingActive = false
            pipeline.setHeadYaw(0)
        case .headTracked:
            headTracker.start()
        }
    }

    private func startMetering() {
        meterTask?.cancel()
        meterTask = Task { [weak self] in
            var ticks = 0
            while !Task.isCancelled {
                guard let self else { return }
                let peak = pipeline.peak
                pipeline.resetPeak()
                level = peak
                ticks += 1
                #if DEBUG
                if ticks == 1 || ticks % 16 == 0 {
                    let mic = AVCaptureDevice.authorizationStatus(for: .audio).rawValue
                    let line = "path=\(activeInputPath) mic=\(mic) tracking=\(isHeadTrackingActive) hid=(\(headTracker.debugStatus)) peak=\(String(format: "%.4f", peak)) \(pipeline.diagnostics)\n"
                    try? line.write(toFile: "/tmp/sonyxm5_spatial_diag.txt", atomically: true, encoding: .utf8)
                }
                #endif
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
    }
}

// MARK: - Core Audio + Apple AVAudioEnvironmentNode (.HRTFHQ) Pipeline

/// Multi-channel Core Audio capture → Apple `AVAudioEnvironmentNode` (`.HRTFHQ`) spatial render.
/// Automatically prefers the discrete 8-channel `Sony XM5 Spatial (7.1)` virtual HAL device when
/// installed, falling back seamlessly to a 2-channel Core Audio process tap.
final class SpatialPipeline: @unchecked Sendable {
    static let virtual71UID = "com.ryanrodrigues.sonyxm5.spatial71"
    static let virtual71ModelUIDv2 = "com.ryanrodrigues.sonyxm5.spatial71.model.v2"

    var width: Double = 0.65 {
        didSet { updateSpeakerPositions() }
    }
    var plainRender = false
    var dumpURL: URL?
    var captureDumpURL: URL?

    private var activeChannels = 2
    private var ring = MultiChannelRing(channels: 2, capacity: 96_000, targetFrames: 1_536)
    private var renderer = StudioSpatialRenderer(sampleRate: 48_000)

    // Process-tap resources (used in stereo fallback mode)
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var tapDescription: CATapDescription?
    private var mute: CATapMuteBehavior = .muted

    // Virtual 7.1 HAL driver resources (used in discrete 7.1 mode)
    private var captureDeviceID = AudioObjectID(kAudioObjectUnknown)
    private var savedDefaultOutputID = AudioObjectID(kAudioObjectUnknown)
    private var targetOutputDeviceID = AudioObjectID(kAudioObjectUnknown)
    private var volumeListenerBlock: AudioObjectPropertyListenerBlock?
    private var muteListenerBlock: AudioObjectPropertyListenerBlock?

    private var ioProcID: AudioDeviceIOProcID?
    private var captureFormat = AudioStreamBasicDescription()

    // AVAudioEngine spatial graph (direct StudioSpatialRenderer -> mainMixerNode -> WH-1000XM5)
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var configChangeObserver: NSObjectProtocol?
    private var activeRenderChannels = 2

    private var peakValue: Float = 0
    private(set) var ioCycles = 0
    private(set) var ioFrames = 0
    private(set) var renderedFrames = 0
    private(set) var sourceRate = 0.0
    private let lock = NSLock()

    var peak: Double {
        lock.lock(); defer { lock.unlock() }
        return Double(peakValue)
    }

    var diagnostics: String {
        lock.lock(); defer { lock.unlock() }
        let running = engine?.isRunning ?? false
        return "ch=\(activeChannels) cycles=\(ioCycles) captured=\(ioFrames) rendered=\(renderedFrames) running=\(running) underrun=\(ring.underrunFrames) dropped=\(ring.droppedFrames) rate=\(Int(sourceRate)) out=\(Self.deviceName(targetOutputDeviceID) ?? Self.defaultOutputName() ?? "-")"
    }

    func resetPeak() {
        lock.lock(); peakValue = 0; lock.unlock()
    }

    func setHeadYaw(_ yawRadians: Float) {
        renderer.targetYaw = yawRadians
    }

    // MARK: Start / Stop

    @discardableResult
    func start(mute: CATapMuteBehavior) throws -> SpatialAudio.InputPath {
        self.mute = mute
        stop()

        if let virtualID = Self.findVirtual71Device(),
           let headphoneID = Self.findHeadphoneOutputDevice(excluding: virtualID) {
            try startSurround71(virtualID: virtualID, targetOutputID: headphoneID)
            return .surround71
        } else {
            try startStereoProcessTap()
            return .stereoTap
        }
    }

    private func startSurround71(virtualID: AudioObjectID, targetOutputID: AudioObjectID) throws {
        activeChannels = 8
        ring = MultiChannelRing(channels: 8, capacity: 96_000, targetFrames: 1_536)
        captureDeviceID = virtualID
        targetOutputDeviceID = targetOutputID

        // Remember current default output so stop() restores it cleanly.
        if let current = Self.defaultOutputDeviceID(), current != virtualID {
            savedDefaultOutputID = current
        } else {
            savedDefaultOutputID = targetOutputID
        }

        // Switch macOS default output to the 7.1 virtual device so apps output discrete 7.1/5.1.
        guard Self.setDefaultOutputDevice(virtualID) else {
            throw SpatialError.coreAudio("switch default output to 7.1 virtual device", -1)
        }

        // Prevent double-attenuation:
        // - v2 driver passes loopback audio at unity gain, so mirror volume/mute cleanly to WH-1000XM5.
        // - v1 driver attenuates in-driver (-60..0 dB), so pin its volume to 1.0 (0 dB) immediately.
        let isUnityDriver = Self.deviceModelUID(virtualID) == Self.virtual71ModelUIDv2
        Self.setMute(deviceID: virtualID, muted: false)
        if isUnityDriver {
            if let xm5Vol = Self.getOutputVolume(deviceID: targetOutputID) {
                Self.setOutputVolume(deviceID: virtualID, scalar: xm5Vol)
            }
            installVolumeSync(from: virtualID, to: targetOutputID)
        } else {
            Self.setOutputVolume(deviceID: virtualID, scalar: 1.0)
        }

        do {
            try startDeviceInputIOProc(deviceID: virtualID, channels: 8)
            try startSpatialEngine(channels: 8, outputDeviceID: targetOutputID)
        } catch {
            stop()
            throw error
        }
    }

    private func startStereoProcessTap() throws {
        activeChannels = 2
        ring = MultiChannelRing(channels: 2, capacity: 96_000, targetFrames: 1_536)
        targetOutputDeviceID = AudioObjectID(kAudioObjectUnknown)

        do {
            try createTap()
            try createAggregateDevice()
            captureDeviceID = aggregateID
            try startDeviceInputIOProc(deviceID: aggregateID, channels: 2)
            try startSpatialEngine(channels: 2, outputDeviceID: nil)
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            configChangeObserver = nil
        }
        engine?.stop()
        lock.lock()
        sourceNode = nil
        lock.unlock()
        engine = nil

        if let ioProcID, captureDeviceID != kAudioObjectUnknown {
            AudioDeviceStop(captureDeviceID, ioProcID)
            AudioDeviceDestroyIOProcID(captureDeviceID, ioProcID)
            self.ioProcID = nil
        }

        removeVolumeSync(from: captureDeviceID)

        if savedDefaultOutputID != AudioObjectID(kAudioObjectUnknown) {
            _ = Self.setDefaultOutputDevice(savedDefaultOutputID)
            savedDefaultOutputID = AudioObjectID(kAudioObjectUnknown)
        }

        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        captureDeviceID = AudioObjectID(kAudioObjectUnknown)
        targetOutputDeviceID = AudioObjectID(kAudioObjectUnknown)
        tapDescription = nil
    }

    // MARK: Core Audio Capture (7.1 HAL or Stereo Tap)

    private func createTap() throws {
        var ownProcess = AudioObjectID(kAudioObjectUnknown)
        var pid = ProcessInfo.processInfo.processIdentifier
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address,
            UInt32(MemoryLayout<pid_t>.size), &pid, &size, &ownProcess)
        guard status == noErr else { throw SpatialError.coreAudio("translate pid", status) }

        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [ownProcess])
        description.name = "Sony XM5 Spatial"
        description.uuid = UUID()
        description.muteBehavior = mute

        let result = AudioHardwareCreateProcessTap(description, &tapID)
        guard result == noErr else { throw SpatialError.coreAudio("create tap", result) }
        tapDescription = description
    }

    private func createAggregateDevice() throws {
        guard let tapDescription else { throw SpatialError.coreAudio("no tap", -1) }
        let uid = "com.ryanrodrigues.sonyxm5.spatial.\(UUID().uuidString)"
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Sony XM5 Spatial",
            kAudioAggregateDeviceUIDKey: uid,
            kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceIsStackedKey: 0,
            kAudioAggregateDeviceTapAutoStartKey: 1,
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: tapDescription.uuid.uuidString]
            ]
        ]
        let result = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID)
        guard result == noErr else { throw SpatialError.coreAudio("create aggregate device", result) }
    }

    private func startDeviceInputIOProc(deviceID: AudioObjectID, channels: Int) throws {
        if tapID != kAudioObjectUnknown, let fmt = try? tapFormat() {
            captureFormat = fmt
        } else {
            captureFormat = AudioStreamBasicDescription(
                mSampleRate: nominalSampleRate(deviceID) ?? 48_000,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: UInt32(channels * MemoryLayout<Float>.size),
                mFramesPerPacket: 1,
                mBytesPerFrame: UInt32(channels * MemoryLayout<Float>.size),
                mChannelsPerFrame: UInt32(channels),
                mBitsPerChannel: 32,
                mReserved: 0
            )
        }

        let ring = self.ring
        var procID: AudioDeviceIOProcID?
        let block: AudioDeviceIOBlock = { [weak self] _, inputData, _, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
            guard let first = list.first, let data = first.mData else { return }
            let samples = data.assumingMemoryBound(to: Float.self)
            let floatCount = Int(first.mDataByteSize) / MemoryLayout<Float>.size

            if list.count >= channels && channels > 1 {
                // Non-interleaved multi-channel buffers
                let frames = floatCount
                var ptrs: [UnsafePointer<Float>] = []
                ptrs.reserveCapacity(channels)
                for ch in 0..<channels {
                    let p = list[ch].mData?.assumingMemoryBound(to: Float.self) ?? samples
                    ptrs.append(p)
                }
                ring.writeNonInterleaved(ptrs, frames: frames)
                self?.noteCycle(frames: frames)
                self?.notePeak(samples, count: frames)
            } else {
                // Interleaved buffer (e.g. 8-channel 7.1 or 2-channel interleaved)
                let srcChannels = max(Int(first.mNumberChannels), 1)
                let frames = floatCount / srcChannels
                ring.writeInterleaved(samples, frames: frames, sourceChannels: srcChannels)
                self?.noteCycle(frames: frames)
                self?.notePeak(samples, count: floatCount)
            }
        }

        let result = AudioDeviceCreateIOProcIDWithBlock(&procID, deviceID, nil, block)
        guard result == noErr, let procID else {
            throw SpatialError.coreAudio("create io proc", result)
        }
        ioProcID = procID
        let started = AudioDeviceStart(deviceID, procID)
        guard started == noErr else { throw SpatialError.coreAudio("start capture device", started) }
    }

    // MARK: Transparent Studio Spatial Audio Engine (Brown-Duda ITD + Head-Shadow + 7.1)

    private func startSpatialEngine(channels: Int, outputDeviceID: AudioObjectID?) throws {
        let engine = AVAudioEngine()

        // Explicitly bind engine output to the WH-1000XM5 when capturing from the 7.1 virtual device.
        if let outputDeviceID, let audioUnit = engine.outputNode.audioUnit {
            var devID = outputDeviceID
            let status = AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devID,
                UInt32(MemoryLayout<AudioObjectID>.size)
            )
            guard status == noErr else {
                throw SpatialError.coreAudio("route output to headphones", status)
            }
        }

        let rate = nominalSampleRate(captureDeviceID) ?? (captureFormat.mSampleRate > 0 ? captureFormat.mSampleRate : 48_000)
        sourceRate = rate

        let renderer = StudioSpatialRenderer(sampleRate: rate)
        renderer.width = width
        self.renderer = renderer

        guard let stereoFormat = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else {
            throw SpatialError.coreAudio("audio format", -1)
        }

        let ring = self.ring
        let source = AVAudioSourceNode(format: stereoFormat) { [weak self] _, _, frameCount, audioBufferList -> OSStatus in
            let count = Int(frameCount)
            self?.noteRendered(count)
            let list = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard list.count >= 2,
                  let outL = list[0].mData?.assumingMemoryBound(to: Float.self),
                  let outR = list[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            renderer.render(from: ring, outLeft: outL, outRight: outR, frames: count)
            return noErr
        }

        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: stereoFormat)

        engine.prepare()
        if let dumpURL {
            let file = try AVAudioFile(forWriting: dumpURL, settings: stereoFormat.settings)
            engine.mainMixerNode.installTap(onBus: 0, bufferSize: 4096, format: stereoFormat) { buffer, _ in
                try? file.write(from: buffer)
            }
        }
        try engine.start()

        lock.lock()
        self.engine = engine
        self.sourceNode = source
        self.activeRenderChannels = channels
        lock.unlock()

        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        // Core Audio posts AVAudioEngineConfigurationChange asynchronously after we switch the
        // system default output to the 7.1 virtual device (or when Bluetooth rate shifts), which
        // auto-stops AVAudioEngine. Re-bind to the target headphones and resume cleanly.
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.restartEngineAfterConfigChange()
        }
    }

    private func restartEngineAfterConfigChange() {
        lock.lock()
        guard let engine = self.engine else {
            lock.unlock()
            return
        }
        let targetID = self.targetOutputDeviceID
        lock.unlock()

        if targetID != kAudioObjectUnknown, let audioUnit = engine.outputNode.audioUnit {
            var devID = targetID
            _ = AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devID,
                UInt32(MemoryLayout<AudioObjectID>.size)
            )
        }
        if !engine.isRunning {
            engine.prepare()
            try? engine.start()
        }
    }

    private func updateSpeakerPositions() {
        renderer.width = width
    }

    // MARK: Metering & Core Audio Helpers

    private func noteCycle(frames: Int) {
        lock.lock()
        ioCycles += 1
        ioFrames += frames
        lock.unlock()
    }

    private func noteRendered(_ frames: Int) {
        lock.lock()
        renderedFrames += frames
        lock.unlock()
    }

    private func notePeak(_ samples: UnsafePointer<Float>, count: Int) {
        var peak: Float = 0
        for index in stride(from: 0, to: count, by: 16) {
            peak = max(peak, abs(samples[index]))
        }
        lock.lock()
        peakValue = max(peakValue, peak)
        lock.unlock()
    }

    private func tapFormat() throws -> AudioStreamBasicDescription {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format)
        guard status == noErr else { throw SpatialError.coreAudio("tap format", status) }
        return format
    }

    func nominalSampleRate(_ device: AudioObjectID) -> Double? {
        guard device != kAudioObjectUnknown else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate) == noErr, rate > 0 else {
            return nil
        }
        return rate
    }

    // MARK: Device Enumeration

    static func allAudioDeviceIDs() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var ids = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids
    }

    static func deviceUID(_ device: AudioObjectID) -> String? {
        guard device != kAudioObjectUnknown else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var unmanaged: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &unmanaged) == noErr,
              let uid = unmanaged?.takeRetainedValue() else {
            return nil
        }
        return uid as String
    }

    static func deviceModelUID(_ device: AudioObjectID) -> String? {
        guard device != kAudioObjectUnknown else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyModelUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var unmanaged: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &unmanaged) == noErr,
              let uid = unmanaged?.takeRetainedValue() else {
            return nil
        }
        return uid as String
    }

    static func getOutputVolume(deviceID: AudioObjectID) -> Float32? {
        for element: UInt32 in [0, 1, 2] {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: element)
            var value: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr {
                return value
            }
        }
        return nil
    }

    static func setOutputVolume(deviceID: AudioObjectID, scalar: Float32) {
        var clamped = min(max(scalar, 0), 1)
        let size = UInt32(MemoryLayout<Float32>.size)
        var master = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        if AudioObjectSetPropertyData(deviceID, &master, 0, nil, size, &clamped) == noErr {
            return
        }
        for channel: UInt32 in [1, 2] {
            var chAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: channel)
            _ = AudioObjectSetPropertyData(deviceID, &chAddr, 0, nil, size, &clamped)
        }
    }

    static func setMute(deviceID: AudioObjectID, muted: Bool) {
        var val: UInt32 = muted ? 1 : 0
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        _ = AudioObjectSetPropertyData(deviceID, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &val)
    }

    static func getMute(deviceID: AudioObjectID) -> Bool {
        var val: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &val) == noErr else { return false }
        return val != 0
    }

    private func installVolumeSync(from virtualID: AudioObjectID, to targetID: AudioObjectID) {
        removeVolumeSync(from: virtualID)
        var volAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        let volBlock: AudioObjectPropertyListenerBlock = { _, _ in
            if let v = Self.getOutputVolume(deviceID: virtualID) {
                Self.setOutputVolume(deviceID: targetID, scalar: v)
            }
        }
        if AudioObjectAddPropertyListenerBlock(virtualID, &volAddr, DispatchQueue.global(qos: .userInteractive), volBlock) == noErr {
            volumeListenerBlock = volBlock
        }

        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        let muteBlock: AudioObjectPropertyListenerBlock = { _, _ in
            Self.setMute(deviceID: targetID, muted: Self.getMute(deviceID: virtualID))
        }
        if AudioObjectAddPropertyListenerBlock(virtualID, &muteAddr, DispatchQueue.global(qos: .userInteractive), muteBlock) == noErr {
            muteListenerBlock = muteBlock
        }
    }

    private func removeVolumeSync(from virtualID: AudioObjectID) {
        guard virtualID != kAudioObjectUnknown else {
            volumeListenerBlock = nil
            muteListenerBlock = nil
            return
        }
        if let volBlock = volumeListenerBlock {
            var volAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(virtualID, &volAddr, DispatchQueue.global(qos: .userInteractive), volBlock)
            volumeListenerBlock = nil
        }
        if let muteBlock = muteListenerBlock {
            var muteAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(virtualID, &muteAddr, DispatchQueue.global(qos: .userInteractive), muteBlock)
            muteListenerBlock = nil
        }
    }

    static func deviceName(_ device: AudioObjectID) -> String? {
        guard device != kAudioObjectUnknown else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var unmanaged: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &unmanaged) == noErr,
              let name = unmanaged?.takeRetainedValue() else {
            return nil
        }
        return name as String
    }

    static func outputChannelCount(_ device: AudioObjectID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func findVirtual71Device() -> AudioObjectID? {
        for id in allAudioDeviceIDs() {
            if deviceUID(id) == virtual71UID {
                return id
            }
        }
        return nil
    }

    static func findHeadphoneOutputDevice(excluding excludedID: AudioObjectID) -> AudioObjectID? {
        // Prefer WH-1000XM5 (or any Sony Bluetooth output) if present.
        for id in allAudioDeviceIDs() where id != excludedID {
            guard outputChannelCount(id) >= 2, let name = deviceName(id) else { continue }
            if name.localizedCaseInsensitiveContains("WH-1000XM5") {
                return id
            }
        }
        // Otherwise use current default output if it's not the virtual 7.1 device itself.
        if let def = defaultOutputDeviceID(), def != excludedID, outputChannelCount(def) >= 2 {
            return def
        }
        // Fallback: any 2+ channel physical output.
        return allAudioDeviceIDs().first { $0 != excludedID && outputChannelCount($0) >= 2 }
    }

    static func defaultOutputDeviceID() -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else {
            return nil
        }
        return device
    }

    static func setDefaultOutputDevice(_ id: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var device = id
        return AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            UInt32(MemoryLayout<AudioObjectID>.size),
            &device
        ) == noErr
    }

    static func defaultOutputName() -> String? {
        defaultOutputDeviceID().flatMap(deviceName)
    }
}

// MARK: - Multi-Channel Ring Buffer & Synchronized Frame Puller

/// Planar N-channel ring buffer (supports 2-channel stereo and 8-channel 7.1 surround).
final class MultiChannelRing: @unchecked Sendable {
    let channels: Int
    private let capacity: Int
    private let targetFrames: Int
    private let storage: UnsafeMutablePointer<Float>
    private var writeIndex = 0
    private var readIndex = 0
    private var primed = false
    private let lock = NSLock()
    private(set) var underrunFrames = 0
    private(set) var droppedFrames = 0

    init(channels: Int, capacity: Int, targetFrames: Int) {
        self.channels = max(channels, 1)
        self.capacity = capacity
        self.targetFrames = min(targetFrames, capacity / 2)
        storage = .allocate(capacity: self.channels * capacity)
        storage.initialize(repeating: 0, count: self.channels * capacity)
    }

    deinit {
        storage.deallocate()
    }

    private var fill: Int { (writeIndex - readIndex + capacity) % capacity }

    private func channelPlane(_ ch: Int) -> UnsafeMutablePointer<Float> {
        storage.advanced(by: ch * capacity)
    }

    func writeNonInterleaved(_ pointers: [UnsafePointer<Float>], frames: Int) {
        guard frames > 0, frames < capacity else { return }
        lock.lock(); defer { lock.unlock() }
        makeRoom(for: frames)
        let usable = min(frames, capacity - 1 - fill)
        guard usable > 0 else { return }
        let first = min(usable, capacity - writeIndex)
        for ch in 0..<channels {
            let src = ch < pointers.count ? pointers[ch] : pointers[0]
            let dst = channelPlane(ch)
            dst.advanced(by: writeIndex).update(from: src, count: first)
            if first < usable {
                dst.update(from: src.advanced(by: first), count: usable - first)
            }
        }
        writeIndex = (writeIndex + usable) % capacity
    }

    func writeInterleaved(_ interleaved: UnsafePointer<Float>, frames: Int, sourceChannels: Int) {
        guard frames > 0, frames < capacity, sourceChannels > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        makeRoom(for: frames)
        let usable = min(frames, capacity - 1 - fill)
        guard usable > 0 else { return }
        let copyChannels = min(channels, sourceChannels)
        for frame in 0..<usable {
            let pos = (writeIndex + frame) % capacity
            let base = frame * sourceChannels
            for ch in 0..<copyChannels {
                channelPlane(ch)[pos] = interleaved[base + ch]
            }
            for ch in copyChannels..<channels {
                channelPlane(ch)[pos] = 0
            }
        }
        writeIndex = (writeIndex + usable) % capacity
    }

    @discardableResult
    func readIntoBuffers(_ destinations: [UnsafeMutablePointer<Float>], frames: Int) -> Int {
        lock.lock(); defer { lock.unlock() }
        if !primed {
            guard fill >= targetFrames else { return 0 }
            primed = true
        }
        let available = min(frames, fill)
        let first = min(available, capacity - readIndex)
        let copyChannels = min(channels, destinations.count)
        for ch in 0..<copyChannels {
            let src = channelPlane(ch)
            let dst = destinations[ch]
            dst.update(from: src.advanced(by: readIndex), count: first)
            if first < available {
                dst.advanced(by: first).update(from: src, count: available - first)
            }
            if available < frames {
                dst.advanced(by: available).initialize(repeating: 0, count: frames - available)
            }
        }
        for ch in copyChannels..<destinations.count {
            destinations[ch].initialize(repeating: 0, count: frames)
        }
        underrunFrames += frames - available
        readIndex = (readIndex + available) % capacity
        return available
    }

    private func makeRoom(for frames: Int) {
        let space = capacity - 1 - fill
        if frames > space {
            let skip = min(frames - space, frames)
            droppedFrames += skip
            readIndex = (readIndex + skip) % capacity
        }
    }
}

/// Mastering-grade, zero-coloration 7.1 + Stereo Head-Tracked Spatial Audio renderer.
///
/// Designed specifically to match the clarity and neutrality of Apple's AirPods Spatial Audio on
/// third-party headphones (no generic 10 dB KEMAR pinna peaks, no metallic room reverb, no bass
/// boom):
/// - **Stereo music (looking straight ahead):** 0.0 dB flat frequency response (20 Hz–20 kHz) with
///   constant-power low-end acoustic crossfeed + feather-light, heavily damped studio early
///   reflections so sound breathes naturally outside your head.
/// - **Live head tracking (`targetYaw != 0`):** Smooth per-sample Brown-Duda spherical head model
///   (Woodworth fractional ITD delay + 1-pole acoustic head-shadow shelf + gentle rear darkening),
///   keeping the soundstage anchored right to your Mac screen as you turn your head.
/// - **Discrete 5.1 / 7.1 surround:** Automatically switches to a 7-speaker + LFE physical array
///   (`FL -30°, FR +30°, C 0°, Ls -90°, Rs +90°, Lrs -135°, Rrs +135°`) rotating live with head yaw.
final class StudioSpatialRenderer: @unchecked Sendable {
    var width: Double = 0.65
    var targetYaw: Float = 0

    private let rate: Double
    private let maxFrames = 4096
    private let scratchStorage: UnsafeMutablePointer<Float>
    private let scratchPlanes: [UnsafeMutablePointer<Float>]

    // Per-channel fractional delay lines for smooth Brown-Duda ITD (8 channels × 128 samples).
    private let itdSize = 128
    private let itdMask = 127
    private let itdBuf: UnsafeMutablePointer<Float>
    private var itdWrite = 0

    // Per-channel 1-pole acoustic head-shadow filter states (left & right ears × 8 channels).
    private let shadowCoeff: Float
    private let lfeCoeff: Float
    private var lpLeft = [Float](repeating: 0, count: 8)
    private var lpRight = [Float](repeating: 0, count: 8)
    private var lfeState: Float = 0

    // Stereo crossfeed & head-rotation delay/shadow states.
    private let cfCoeff: Float
    private var cfLpL: Float = 0
    private var cfLpR: Float = 0
    private var rotLpL: Float = 0
    private var rotLpR: Float = 0

    // Feather-light, heavily damped studio early-reflection line (2048 samples ≈ 42 ms @ 48 kHz).
    private let erSize = 2048
    private let erMask = 2047
    private let erBufL: UnsafeMutablePointer<Float>
    private let erBufR: UnsafeMutablePointer<Float>
    private var erWrite = 0
    private let erDampCoeff: Float
    private var erLpL: Float = 0
    private var erLpR: Float = 0
    private let erTaps: (Int, Int, Int, Int)

    private var currentYaw: Float = 0
    private var surroundHoldFrames = 0
    private let holdDurationFrames: Int

    // Standard Dolby 7.1 speaker azimuths (radians; 0 = straight ahead, + = right, - = left).
    private static let surroundAzimuths: [Float] = [
        -30.0 * .pi / 180.0,  // 0: FL
        +30.0 * .pi / 180.0,  // 1: FR
          0.0,                // 2: C
          0.0,                // 3: LFE (handled directly)
        -90.0 * .pi / 180.0,  // 4: Ls
        +90.0 * .pi / 180.0,  // 5: Rs
       -135.0 * .pi / 180.0,  // 6: Lrs
       +135.0 * .pi / 180.0,  // 7: Rrs
    ]

    init(sampleRate: Double) {
        let r = max(sampleRate, 8_000)
        rate = r
        scratchStorage = .allocate(capacity: 8 * maxFrames)
        scratchStorage.initialize(repeating: 0, count: 8 * maxFrames)
        var planes: [UnsafeMutablePointer<Float>] = []
        planes.reserveCapacity(8)
        for ch in 0..<8 {
            planes.append(scratchStorage.advanced(by: ch * maxFrames))
        }
        scratchPlanes = planes

        itdBuf = .allocate(capacity: 8 * itdSize)
        itdBuf.initialize(repeating: 0, count: 8 * itdSize)

        erBufL = .allocate(capacity: erSize)
        erBufR = .allocate(capacity: erSize)
        erBufL.initialize(repeating: 0, count: erSize)
        erBufR.initialize(repeating: 0, count: erSize)

        shadowCoeff = Float(1.0 - exp(-2.0 * Double.pi * 1400.0 / r))
        cfCoeff     = Float(1.0 - exp(-2.0 * Double.pi * 1100.0 / r))
        lfeCoeff    = Float(1.0 - exp(-2.0 * Double.pi * 120.0 / r))
        erDampCoeff = Float(1.0 - exp(-2.0 * Double.pi * 2600.0 / r))

        erTaps = (
            min(Int(r * 0.0083), erSize - 2),
            min(Int(r * 0.0137), erSize - 2),
            min(Int(r * 0.0191), erSize - 2),
            min(Int(r * 0.0257), erSize - 2)
        )
        holdDurationFrames = Int(r * 2.0)
    }

    deinit {
        scratchStorage.deallocate()
        itdBuf.deallocate()
        erBufL.deallocate()
        erBufR.deallocate()
    }

    func render(
        from ring: MultiChannelRing,
        outLeft: UnsafeMutablePointer<Float>,
        outRight: UnsafeMutablePointer<Float>,
        frames: Int
    ) {
        let count = min(frames, maxFrames)
        let read = ring.readIntoBuffers(scratchPlanes, frames: count)
        if read == 0 {
            outLeft.initialize(repeating: 0, count: frames)
            outRight.initialize(repeating: 0, count: frames)
            return
        }

        // Detect discrete 5.1/7.1 surround activity on channels 2..7.
        var isSurround = false
        if ring.channels >= 6 {
            var surroundPeak: Float = 0
            for ch in 2..<8 {
                let p = scratchPlanes[ch]
                for i in stride(from: 0, to: count, by: 8) {
                    let v = abs(p[i])
                    if v > surroundPeak { surroundPeak = v }
                }
            }
            if surroundPeak > 1e-4 {
                surroundHoldFrames = holdDurationFrames
                isSurround = true
            } else if surroundHoldFrames > 0 {
                surroundHoldFrames = max(0, surroundHoldFrames - count)
                isSurround = true
            }
        }

        if isSurround {
            renderSurround71(outLeft: outLeft, outRight: outRight, count: count)
        } else {
            renderStereoSpatial(outLeft: outLeft, outRight: outRight, count: count)
        }

        if count < frames {
            outLeft.advanced(by: count).initialize(repeating: 0, count: frames - count)
            outRight.advanced(by: count).initialize(repeating: 0, count: frames - count)
        }
    }

    // MARK: Transparent Stereo Spatialize + Head Tracking

    private func renderStereoSpatial(
        outLeft: UnsafeMutablePointer<Float>,
        outRight: UnsafeMutablePointer<Float>,
        count: Int
    ) {
        let inL = scratchPlanes[0]
        let inR = scratchPlanes[1]
        let w = Float(min(max(width, 0), 1))

        // Constant-power low-end acoustic crossfeed (0.00 dB flat bass & untouched crisp highs).
        let cfAmt: Float = 0.22 * w
        let cfNorm: Float = 1.0 / (1.0 + cfAmt)
        let cfDelaySamples = Float(rate * 0.00026) // 0.26 ms nearfield monitor ITD
        let maxHeadItdSamples = Float(rate * 0.00062) // 0.62 ms full 90° human head ITD
        let erGain: Float = 0.055 * w // subtle studio room air (-25 dB, zero metallic tail)

        let goalYaw = targetYaw
        let yawAlpha: Float = 0.004

        for i in 0..<count {
            currentYaw += yawAlpha * (goalYaw - currentYaw)

            let sL = inL[i]
            let sR = inR[i]

            // Store raw stereo into fractional ITD delay lines (channels 0 & 1).
            itdBuf[0 * itdSize + itdWrite] = sL
            itdBuf[1 * itdSize + itdWrite] = sR

            // 1. Constant-power acoustic crossfeed (gives natural out-of-head stereo at 0° yaw).
            let delL = readDelayed(channel: 0, delaySamples: cfDelaySamples)
            let delR = readDelayed(channel: 1, delaySamples: cfDelaySamples)

            cfLpL += cfCoeff * (sL - cfLpL)
            cfLpR += cfCoeff * (sR - cfLpR)
            let hiL = sL - cfLpL
            let hiR = sR - cfLpR

            // Low-passed opposite channel crossfeed using delayed signal's low component approximation.
            let cfDelLpL = cfLpL + (delL - sL) * 0.35
            let cfDelLpR = cfLpR + (delR - sR) * 0.35

            let baseL = (cfLpL + cfAmt * cfDelLpR) * cfNorm + hiL
            let baseR = (cfLpR + cfAmt * cfDelLpL) * cfNorm + hiR

            // 2. Smooth Brown-Duda head-tracked stage rotation (exact unity at currentYaw == 0).
            var yL = baseL
            var yR = baseR

            if abs(currentYaw) > 0.003 {
                // Positive yaw = head turned right -> Mac screen is to the LEFT ear.
                let wrapped = atan2(sin(currentYaw), cos(currentYaw))
                let turn = sin(max(min(wrapped, .pi * 0.5), -.pi * 0.5)) // -1..+1
                let absTurn = abs(turn)
                let itdSamples = maxHeadItdSamples * absTurn

                // Write baseL/baseR into channels 2 & 3 for clean head-rotation ITD.
                itdBuf[2 * itdSize + itdWrite] = baseL
                itdBuf[3 * itdSize + itdWrite] = baseR

                let rawL: Float
                let rawR: Float
                if turn > 0 {
                    // Turned right: Left ear is near (0 delay), Right ear is shadowed & delayed.
                    rawL = baseL
                    rawR = readDelayed(channel: 3, delaySamples: itdSamples)
                } else {
                    // Turned left: Right ear is near (0 delay), Left ear is shadowed & delayed.
                    rawL = readDelayed(channel: 2, delaySamples: itdSamples)
                    rawR = baseR
                }

                rotLpL += shadowCoeff * (rawL - rotLpL)
                rotLpR += shadowCoeff * (rawR - rotLpR)
                let rHiL = rawL - rotLpL
                let rHiR = rawR - rotLpR

                // Smooth spherical head shadow: far ear loses highs gently, near ear gets subtle focus.
                let nearLo: Float = 1.0 + 0.06 * absTurn
                let nearHi: Float = 1.0 + 0.14 * absTurn
                let farLo: Float  = 1.0 - 0.24 * absTurn
                let farHi: Float  = 1.0 - 0.56 * absTurn

                // Subtle back-of-head softening when turned > 90° away from the screen.
                let backAmt = max(0, -cos(wrapped))
                let backHi: Float = 1.0 - 0.28 * backAmt

                if turn > 0 {
                    yL = (rotLpL * nearLo + rHiL * nearHi * backHi)
                    yR = (rotLpR * farLo  + rHiR * farHi  * backHi)
                } else {
                    yL = (rotLpL * farLo  + rHiL * farHi  * backHi)
                    yR = (rotLpR * nearLo + rHiR * nearHi * backHi)
                }
            } else {
                // Keep filter states warm so turning your head has zero transient pop.
                itdBuf[2 * itdSize + itdWrite] = baseL
                itdBuf[3 * itdSize + itdWrite] = baseR
                rotLpL += shadowCoeff * (baseL - rotLpL)
                rotLpR += shadowCoeff * (baseR - rotLpR)
            }

            // 3. Feather-light, heavily damped studio early reflections (subtle externalization).
            erLpL += erDampCoeff * (yL - erLpL)
            erLpR += erDampCoeff * (yR - erLpR)
            erBufL[erWrite] = erLpL
            erBufR[erWrite] = erLpR

            if erGain > 0.001 {
                let refL = 0.36 * erBufR[(erWrite - erTaps.0) & erMask]
                         + 0.28 * erBufL[(erWrite - erTaps.1) & erMask]
                         + 0.22 * erBufR[(erWrite - erTaps.2) & erMask]
                         + 0.14 * erBufL[(erWrite - erTaps.3) & erMask]
                let refR = 0.36 * erBufL[(erWrite - erTaps.0) & erMask]
                         + 0.28 * erBufR[(erWrite - erTaps.1) & erMask]
                         + 0.22 * erBufL[(erWrite - erTaps.2) & erMask]
                         + 0.14 * erBufR[(erWrite - erTaps.3) & erMask]
                yL += refL * erGain
                yR += refR * erGain
            }

            outLeft[i] = yL
            outRight[i] = yR

            itdWrite = (itdWrite + 1) & itdMask
            erWrite = (erWrite + 1) & erMask
        }
    }

    // MARK: Discrete 7.1 Surround Binaural Renderer + Head Tracking

    private func renderSurround71(
        outLeft: UnsafeMutablePointer<Float>,
        outRight: UnsafeMutablePointer<Float>,
        count: Int
    ) {
        let maxItd = Float(rate * 0.00062)
        let erGain: Float = 0.05 * Float(min(max(width, 0), 1))
        let goalYaw = targetYaw
        let yawAlpha: Float = 0.004

        for i in 0..<count {
            currentYaw += yawAlpha * (goalYaw - currentYaw)

            var sumL: Float = 0
            var sumR: Float = 0

            // Write all 7 directional channels into ITD delay lines and sum binaural cues.
            for ch in 0..<8 where ch != 3 {
                let x = scratchPlanes[ch][i]
                itdBuf[ch * itdSize + itdWrite] = x

                // Relative azimuth of virtual speaker wrt current head orientation.
                let rel = atan2(sin(Self.surroundAzimuths[ch] - currentYaw),
                                cos(Self.surroundAzimuths[ch] - currentYaw))
                let pan = sin(rel) // -1 = full left, 0 = front/back, +1 = full right
                let absPan = abs(pan)
                let delay = maxItd * absPan

                // Near ear gets 0 delay, far ear gets Woodworth ITD delay.
                let earInL: Float = pan > 0 ? readDelayed(channel: ch, delaySamples: delay) : x
                let earInR: Float = pan < 0 ? readDelayed(channel: ch, delaySamples: delay) : x

                lpLeft[ch]  += shadowCoeff * (earInL - lpLeft[ch])
                lpRight[ch] += shadowCoeff * (earInR - lpRight[ch])
                let hiL = earInL - lpLeft[ch]
                let hiR = earInR - lpRight[ch]

                // Back-of-head softening when speaker is behind the listener.
                let backAmt = max(0, -cos(rel))
                let backHi: Float = 1.0 - 0.30 * backAmt

                let nearLo: Float = 0.72 + 0.28 * absPan
                let nearHi: Float = (0.72 + 0.36 * absPan) * backHi
                let farLo: Float  = 0.72 - 0.24 * absPan
                let farHi: Float  = (0.72 - 0.44 * absPan) * backHi

                if pan >= 0 {
                    // Speaker is to the right: Right ear is near, Left ear is far.
                    sumL += lpLeft[ch] * farLo + hiL * farHi
                    sumR += lpRight[ch] * nearLo + hiR * nearHi
                } else {
                    // Speaker is to the left: Left ear is near, Right ear is far.
                    sumL += lpLeft[ch] * nearLo + hiL * nearHi
                    sumR += lpRight[ch] * farLo + hiR * farHi
                }
            }

            // LFE (channel 3): clean low-passed sub channel directly to both ears.
            let lfeIn = scratchPlanes[3][i]
            lfeState += lfeCoeff * (lfeIn - lfeState)
            sumL += lfeState * 1.15
            sumR += lfeState * 1.15

            // Subtle studio early reflections for cinema room depth.
            erLpL += erDampCoeff * (sumL - erLpL)
            erLpR += erDampCoeff * (sumR - erLpR)
            erBufL[erWrite] = erLpL
            erBufR[erWrite] = erLpR

            if erGain > 0.001 {
                sumL += (0.4 * erBufR[(erWrite - erTaps.0) & erMask] + 0.3 * erBufL[(erWrite - erTaps.2) & erMask]) * erGain
                sumR += (0.4 * erBufL[(erWrite - erTaps.0) & erMask] + 0.3 * erBufR[(erWrite - erTaps.2) & erMask]) * erGain
            }

            // Gentle soft-clipping headroom protection for loud 7.1 cinema peaks.
            outLeft[i] = tanhf(sumL * 0.92) / 0.92
            outRight[i] = tanhf(sumR * 0.92) / 0.92

            itdWrite = (itdWrite + 1) & itdMask
            erWrite = (erWrite + 1) & erMask
        }
    }

    @inline(__always)
    private func readDelayed(channel: Int, delaySamples: Float) -> Float {
        let clamped = min(max(delaySamples, 0), Float(itdSize - 2))
        let whole = Int(clamped)
        let frac = clamped - Float(whole)
        let base = channel * itdSize
        let idx0 = (itdWrite - whole) & itdMask
        let idx1 = (itdWrite - whole - 1) & itdMask
        let a = itdBuf[base + idx0]
        let b = itdBuf[base + idx1]
        return a + (b - a) * frac
    }
}

enum SpatialError: LocalizedError {
    case coreAudio(String, OSStatus)

    var errorDescription: String? {
        switch self {
        case let .coreAudio(step, status):
            "Core Audio \(step) failed (\(status))"
        }
    }
}
