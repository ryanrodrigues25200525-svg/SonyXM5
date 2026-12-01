import AVFoundation
import Foundation
import IOKit.hid
import simd

/// Reads live head orientation from a Bluetooth headset implementing the AOSP Android Head Tracker
/// HID protocol (UsagePage 0x20 Sensors / Usage 0xE1 Head Tracker — supported natively by the
/// Sony WH-1000XM5, WF-1000XM5, and newer models).
///
/// Runs its HID callbacks on a dedicated background run-loop thread and pushes smoothed
/// `AVAudio3DVectorOrientation` updates directly to the audio engine.
final class HeadTracker: @unchecked Sendable {
    var onOrientation: ((AVAudio3DVectorOrientation) -> Void)?
    /// Live relative head yaw in radians (positive = turned right, negative = turned left).
    var onYaw: ((Float) -> Void)?
    var onStateChange: ((Bool) -> Void)?

    private let lock = NSLock()
    private var running = false
    private var workerThread: Thread?
    private var workerRunLoop: CFRunLoop?
    private var manager: IOHIDManager?
    private var activeDevice: IOHIDDevice?
    private let inputBufferCapacity = 64
    private let inputBuffer: UnsafeMutablePointer<UInt8>
    private var _debugStatus = "idle"

    var debugStatus: String {
        lock.lock(); defer { lock.unlock() }
        return _debugStatus
    }

    init() {
        inputBuffer = .allocate(capacity: inputBufferCapacity)
        inputBuffer.initialize(repeating: 0, count: inputBufferCapacity)
    }

    deinit {
        stop()
        inputBuffer.deallocate()
    }

    // Orientation tracking state (only accessed on the HID callback thread or under lock)
    private var reference: simd_quatf?
    private var smoothed = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var lastDiscontinuity: UInt8?
    private var lastPacketTime: TimeInterval = 0
    private var recenterRequested = false
    private var trackingActive = false

    func start() {
        lock.lock()
        guard !running else {
            lock.unlock()
            return
        }
        running = true
        reference = nil
        smoothed = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        lastDiscontinuity = nil
        lastPacketTime = 0
        recenterRequested = true
        trackingActive = false
        lock.unlock()

        let thread = Thread { [weak self] in
            self?.runLoopMain()
        }
        thread.name = "sony.headtracker.hid"
        thread.qualityOfService = .userInteractive
        lock.lock()
        workerThread = thread
        lock.unlock()
        thread.start()
    }

    func stop() {
        lock.lock()
        guard running else {
            lock.unlock()
            return
        }
        running = false
        let rl = workerRunLoop
        lock.unlock()

        if let rl {
            CFRunLoopStop(rl)
        }
    }

    func recenter() {
        lock.lock()
        recenterRequested = true
        lock.unlock()
    }

    // MARK: - HID Run Loop

    private func runLoopMain() {
        guard let rl = CFRunLoopGetCurrent() else { return }
        lock.lock()
        workerRunLoop = rl
        lock.unlock()

        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching: [String: Any] = [
            kIOHIDPrimaryUsagePageKey as String: 0x20,
            kIOHIDPrimaryUsageKey as String: 0xE1,
        ]
        IOHIDManagerSetDeviceMatching(mgr, matching as CFDictionary)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        IOHIDManagerRegisterDeviceMatchingCallback(mgr, { ctx, _, _, device in
            guard let ctx else { return }
            let tracker = Unmanaged<HeadTracker>.fromOpaque(ctx).takeUnretainedValue()
            tracker.attach(device: device)
        }, selfPtr)

        IOHIDManagerRegisterDeviceRemovalCallback(mgr, { ctx, _, _, device in
            guard let ctx else { return }
            let tracker = Unmanaged<HeadTracker>.fromOpaque(ctx).takeUnretainedValue()
            tracker.detach(device: device)
        }, selfPtr)

        IOHIDManagerScheduleWithRunLoop(mgr, rl, CFRunLoopMode.defaultMode.rawValue)
        let status = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))

        lock.lock()
        manager = mgr
        _debugStatus = "open=0x\(String(status, radix: 16))"
        lock.unlock()

        if status == kIOReturnSuccess {
            // Attach any already-connected head-tracker device immediately.
            if let devices = IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice>, let first = devices.first {
                attach(device: first)
            } else {
                lock.lock(); _debugStatus = "open=0 no-dev"; lock.unlock()
            }
            while isRunning() {
                CFRunLoopRunInMode(.defaultMode, 0.25, true)
            }
        }

        // Clean shutdown: disable IMU reporting to save headset battery.
        if let dev = activeDevice {
            setReporting(device: dev, enabled: false)
            IOHIDDeviceUnscheduleFromRunLoop(dev, rl, CFRunLoopMode.defaultMode.rawValue)
            activeDevice = nil
        }
        IOHIDManagerUnscheduleFromRunLoop(mgr, rl, CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))

        lock.lock()
        manager = nil
        workerRunLoop = nil
        workerThread = nil
        let wasActive = trackingActive
        trackingActive = false
        lock.unlock()

        if wasActive {
            onStateChange?(false)
        }
    }

    private func isRunning() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    private func attach(device: IOHIDDevice) {
        guard isRunning(), activeDevice == nil else { return }
        activeDevice = device

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(
            device,
            inputBuffer,
            inputBufferCapacity,
            { ctx, result, _, _, reportID, report, length in
                guard result == kIOReturnSuccess, let ctx else { return }
                let tracker = Unmanaged<HeadTracker>.fromOpaque(ctx).takeUnretainedValue()
                tracker.handleReport(reportID: reportID, bytes: report, length: length)
            },
            selfPtr
        )

        if let rl = CFRunLoopGetCurrent() {
            IOHIDDeviceScheduleWithRunLoop(device, rl, CFRunLoopMode.defaultMode.rawValue)
        }
        let openDev = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        let setRes = setReporting(device: device, enabled: true)
        lock.lock()
        _debugStatus = "attached devOpen=0x\(String(openDev, radix: 16)) setRep=0x\(String(setRes, radix: 16))"
        lock.unlock()
    }

    private func detach(device: IOHIDDevice) {
        guard activeDevice === device else { return }
        if let rl = CFRunLoopGetCurrent() {
            IOHIDDeviceUnscheduleFromRunLoop(device, rl, CFRunLoopMode.defaultMode.rawValue)
        }
        activeDevice = nil
        reference = nil
        lastDiscontinuity = nil

        lock.lock()
        let wasActive = trackingActive
        trackingActive = false
        lock.unlock()

        if wasActive {
            onStateChange?(false)
        }
        onOrientation?(Self.neutralOrientation)
        onYaw?(0)
    }

    @discardableResult
    private func setReporting(device: IOHIDDevice, enabled: Bool) -> IOReturn {
        // Feature Report ID 1 (AOSP Head Tracker HID):
        // bit 0 = Reporting State (1 = All Events), bit 1 = Power State (1 = Full Power),
        // bits 2..7 = Report Interval (0 = minimum / fastest).
        var report: [UInt8] = [0x01, enabled ? 0x03 : 0x00]
        return IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, 1, &report, report.count)
    }

    // MARK: - Report Decoding & Coordinate Mapping

    static let neutralOrientation = AVAudio3DVectorOrientation(
        forward: AVAudio3DVector(x: 0, y: 0, z: -1),
        up: AVAudio3DVector(x: 0, y: 1, z: 0)
    )

    private func handleReport(reportID: UInt32, bytes: UnsafeMutablePointer<UInt8>, length: Int) {
        guard reportID == 1, length >= 14 else { return }

        let rx = Int16(bitPattern: UInt16(bytes[1]) | (UInt16(bytes[2]) << 8))
        let ry = Int16(bitPattern: UInt16(bytes[3]) | (UInt16(bytes[4]) << 8))
        let rz = Int16(bitPattern: UInt16(bytes[5]) | (UInt16(bytes[6]) << 8))

        let gx = Int16(bitPattern: UInt16(bytes[7]) | (UInt16(bytes[8]) << 8))
        let gy = Int16(bitPattern: UInt16(bytes[9]) | (UInt16(bytes[10]) << 8))
        let gz = Int16(bitPattern: UInt16(bytes[11]) | (UInt16(bytes[12]) << 8))

        let discontinuity = bytes[13]

        let radScale = Float.pi / 32767.0
        let rotVec = SIMD3<Float>(Float(rx) * radScale, Float(ry) * radScale, Float(rz) * radScale)

        let gyroScale: Float = 32.0 / 32767.0
        let gyroVec = SIMD3<Float>(Float(gx) * gyroScale, Float(gy) * gyroScale, Float(gz) * gyroScale)
        let angularSpeed = simd_length(gyroVec)

        let qHead = Self.quaternionFromRotationVector(rotVec)
        let now = ProcessInfo.processInfo.systemUptime
        let dt = lastPacketTime > 0 ? min(max(Float(now - lastPacketTime), 0.001), 0.2) : 0.04
        lastPacketTime = now

        lock.lock()
        let wantsRecenter = recenterRequested
        recenterRequested = false
        let becameActive = !trackingActive
        trackingActive = true
        lock.unlock()

        if becameActive {
            onStateChange?(true)
        }

        if wantsRecenter || reference == nil || (lastDiscontinuity != nil && lastDiscontinuity != discontinuity) {
            reference = qHead
            smoothed = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        } else if var ref = reference, angularSpeed < 0.35 {
            // Gentle AirPods-style auto-recentering (~15 s time constant) when facing a new direction.
            let alpha = min(dt / 15.0, 0.04)
            ref = simd_slerp(ref, qHead, alpha)
            reference = ref
        }
        lastDiscontinuity = discontinuity

        guard let ref = reference else { return }

        // Relative rotation in AOSP head frame (+X right, +Y forward, +Z up).
        let qRel = simd_normalize(ref.inverse * qHead)

        // Map AOSP basis (+X right, +Y forward, +Z up) -> AVAudioEnvironmentNode (+X right, +Y up, -Z forward).
        let qAV = simd_normalize(simd_quatf(
            ix: qRel.imag.x,
            iy: qRel.imag.z,
            iz: -qRel.imag.y,
            r: qRel.real
        ))

        // Exponential quaternion smoothing to eliminate micro-jitter while keeping turns snappy.
        smoothed = simd_normalize(simd_slerp(smoothed, qAV, 0.38))

        let fwd = smoothed.act(SIMD3<Float>(0, 0, -1))
        let up = smoothed.act(SIMD3<Float>(0, 1, 0))
        // Yaw in radians: positive = head turned right (+X forward component), negative = turned left.
        let yaw = atan2(fwd.x, -fwd.z)
        lock.lock()
        _debugStatus = String(format: "ok yaw=%.1fdeg", yaw * 180.0 / .pi)
        lock.unlock()
        onYaw?(yaw)
        onOrientation?(AVAudio3DVectorOrientation(
            forward: AVAudio3DVector(x: fwd.x, y: fwd.y, z: fwd.z),
            up: AVAudio3DVector(x: up.x, y: up.y, z: up.z)
        ))
    }

    static func quaternionFromRotationVector(_ v: SIMD3<Float>) -> simd_quatf {
        let angle = simd_length(v)
        guard angle > 1e-6 else {
            return simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        }
        return simd_quatf(angle: angle, axis: v / angle)
    }
}
