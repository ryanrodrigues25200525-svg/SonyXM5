import Foundation
import IOBluetooth

public struct PairedDevice: Sendable, Identifiable {
    public let name: String
    public let address: String
    public let isConnected: Bool
    public var id: String { address }
}

public enum TransportError: Error, LocalizedError {
    case bluetoothOff
    case deviceNotFound
    case noSonyService
    case openFailed(IOReturn)
    case openTimeout
    case closed

    public var errorDescription: String? {
        switch self {
        case .bluetoothOff: "Bluetooth is off"
        case .deviceNotFound: "No paired headphones found"
        case .noSonyService: "Device does not expose the Sony control service"
        case .openFailed(let code): "RFCOMM open failed (\(code))"
        case .openTimeout: "Timed out opening the control channel"
        case .closed: "Control channel closed"
        }
    }
}

/// Sony control service UUIDs, newest first. 956C7B26… = "v2" (XM5 and newer),
/// 96CC203E… = "v1" (XM3/XM4 era).
public enum SonyService {
    public static let v2: [UInt8] = [0x95, 0x6C, 0x7B, 0x26, 0xD4, 0x9A, 0x4B, 0xA8,
                                     0xB0, 0x3F, 0xB1, 0x7D, 0x39, 0x3C, 0xB6, 0xE2]
    public static let v1: [UInt8] = [0x96, 0xCC, 0x20, 0x3E, 0x50, 0x68, 0x46, 0xAD,
                                     0xB3, 0x2D, 0xE3, 0x16, 0xF5, 0xE0, 0x69, 0xBA]
    static var all: [[UInt8]] { [v2, v1] }
}

/// Classic Bluetooth RFCOMM link to the headphones.
///
/// IOBluetooth delivers its callbacks on the run loop of the thread that opened the channel,
/// so the channel lives on a dedicated worker thread that pumps its own run loop. Writes are
/// scheduled onto that run loop and block the caller until they are done.
public final class RFCOMMTransport: NSObject, @unchecked Sendable {
    public let frames: AsyncStream<[UInt8]>
    private let frameContinuation: AsyncStream<[UInt8]>.Continuation

    private let debugLogging = ProcessInfo.processInfo.environment["SONY_DEBUG"] != nil

    private var channel: IOBluetoothRFCOMMChannel?
    private var workerRunLoop: RunLoop?
    private var openError: Error?
    private var closeHandler: (() -> Void)?

    public override init() {
        (frames, frameContinuation) = AsyncStream<[UInt8]>.makeStream(bufferingPolicy: .unbounded)
    }

    public func onClose(_ handler: @escaping () -> Void) {
        closeHandler = handler
    }

    // MARK: Device discovery

    public static func pairedDevices() -> [PairedDevice] {
        let devices = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        return devices.compactMap { device in
            guard let name = device.name, let address = device.addressString else { return nil }
            return PairedDevice(name: name, address: address, isConnected: device.isConnected())
        }
    }

    /// Picks the first paired device that exposes a Sony control service, preferring connected
    /// ones and preferring `address` when given.
    public static func findSonyDevice(address: String? = nil) -> (IOBluetoothDevice, BluetoothRFCOMMChannelID)? {
        let devices = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        let ordered = devices.sorted { lhs, rhs in
            if let address {
                let l = lhs.addressString == address
                let r = rhs.addressString == address
                if l != r { return l }
            }
            return lhs.isConnected() && !rhs.isConnected()
        }
        for device in ordered {
            if let id = channelID(for: device) { return (device, id) }
        }
        return nil
    }

    static func channelID(for device: IOBluetoothDevice) -> BluetoothRFCOMMChannelID? {
        for bytes in SonyService.all {
            let uuid = bytes.withUnsafeBufferPointer {
                IOBluetoothSDPUUID(bytes: $0.baseAddress!, length: 16)
            }
            var id: BluetoothRFCOMMChannelID = 0
            if let record = device.getServiceRecord(for: uuid),
               record.getRFCOMMChannelID(&id) == kIOReturnSuccess {
                return id
            }
        }
        return nil
    }

    // MARK: Lifecycle

    /// Opens the control channel. Returns the device that was opened.
    @discardableResult
    public func connect(address: String? = nil) async throws -> PairedDevice {
        guard IOBluetoothHostController.default()?.powerState == kBluetoothHCIPowerStateON else {
            throw TransportError.bluetoothOff
        }
        guard let (device, channelID) = Self.findSonyDevice(address: address) else {
            let paired = Self.pairedDevices()
            throw paired.isEmpty ? TransportError.deviceNotFound : TransportError.noSonyService
        }

        let semaphore = DispatchSemaphore(value: 0)
        openError = nil

        let thread = Thread { [weak self] in
            guard let self else { return }
            self.workerRunLoop = RunLoop.current
            // IOBluetooth delivers callbacks through this run loop, and a run loop with no
            // attached source never blocks: run(mode:before:) returns immediately and the pump
            // below becomes a busy loop that pegs a core for the life of the connection.
            RunLoop.current.add(NSMachPort(), forMode: .default)
            var channel: IOBluetoothRFCOMMChannel?
            let result = device.openRFCOMMChannelAsync(&channel, withChannelID: channelID, delegate: self)
            if result != kIOReturnSuccess {
                self.openError = TransportError.openFailed(result)
                semaphore.signal()
                return
            }
            self.channel = channel
            let deadline = Date().addingTimeInterval(10)
            // Pump until the delegate reports the channel open (or the deadline passes).
            while self.openError == nil, Date() < deadline, !(self.channelOpen) {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
            }
            semaphore.signal()
            if self.channelOpen {
                while !self.shouldStop {
                    RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.5))
                }
            }
        }
        thread.name = "sony.rfcomm"
        thread.stackSize = 512 * 1024
        thread.start()

        // The caller waits off the worker thread.
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                semaphore.wait()
                continuation.resume()
            }
        }
        if let openError { throw openError }
        guard channelOpen else { throw TransportError.openTimeout }

        let info = PairedDevice(name: device.name ?? "Sony",
                                address: device.addressString ?? "",
                                isConnected: device.isConnected())
        return info
    }

    private var channelOpen = false
    private var shouldStop = false

    public func close() {
        shouldStop = true
        workerRunLoop?.perform { }   // wake the pump instead of waiting out its tick
        if let channel { channel.close() }
        channel = nil
        frameContinuation.finish()
    }

    // MARK: I/O

    public func write(_ bytes: [UInt8]) throws {
        guard let channel, let runLoop = workerRunLoop else { throw TransportError.closed }
        let done = DispatchSemaphore(value: 0)
        var status: IOReturn = kIOReturnSuccess
        runLoop.perform(inModes: [.default]) {
            var buffer = bytes
            status = channel.writeSync(&buffer, length: UInt16(buffer.count))
            done.signal()
        }
        done.wait()
        if debugLogging {
            FileHandle.standardError.write("TX \(bytes.hex) -> \(status)\n".data(using: .utf8)!)
        }
        if status != kIOReturnSuccess { throw TransportError.openFailed(status) }
    }
}

extension RFCOMMTransport: IOBluetoothRFCOMMChannelDelegate {
    public func rfcommChannelOpenComplete(_ rfcommChannel: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        if error == kIOReturnSuccess {
            channelOpen = true
        } else {
            openError = TransportError.openFailed(error)
        }
    }

    public func rfcommChannelData(_ rfcommChannel: IOBluetoothRFCOMMChannel!,
                                  data dataPointer: UnsafeMutableRawPointer!,
                                  length dataLength: Int) {
        guard let dataPointer, dataLength > 0 else { return }
        let bytes = [UInt8](UnsafeRawBufferPointer(start: dataPointer, count: dataLength))
        if debugLogging {
            FileHandle.standardError.write("RX \(bytes.hex)\n".data(using: .utf8)!)
        }
        frameContinuation.yield(bytes)
    }

    public func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel!) {
        channelOpen = false
        // Without this the worker thread's pump loop never exits after an unexpected drop.
        shouldStop = true
        workerRunLoop?.perform { }   // wake the pump instead of waiting out its tick
        frameContinuation.finish()
        closeHandler?()
    }
}
