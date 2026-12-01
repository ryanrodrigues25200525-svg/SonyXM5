import Foundation

/// MDR v2 frame over RFCOMM:
/// `3E | type | seq | len(4, BE) | payload | checksum | 3C`
/// Every byte between the markers is escaped: 0x3C/0x3D/0x3E become 0x3D, byte & 0xEF.
/// The checksum is the low byte of the byte sum of type..payload.
public enum DataType: UInt8, Sendable {
    case ack = 0x01
    case mdr = 0x0C
    case no2 = 0x0E
}

public struct Frame: Equatable, Sendable {
    public let type: DataType
    public let sequence: UInt8
    public let payload: [UInt8]

    public init(type: DataType, sequence: UInt8, payload: [UInt8]) {
        self.type = type
        self.sequence = sequence
        self.payload = payload
    }

    static let start: UInt8 = 0x3E
    static let end: UInt8 = 0x3C
    static let escape: UInt8 = 0x3D

    public func encode() -> [UInt8] {
        var body: [UInt8] = [type.rawValue, sequence]
        let length = UInt32(payload.count)
        body += [UInt8(length >> 24 & 0xFF), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)]
        body += payload
        body.append(body.reduce(0) { $0 &+ $1 })

        var out: [UInt8] = [Self.start]
        out.reserveCapacity(body.count + 2)
        for byte in body {
            if byte == Self.start || byte == Self.end || byte == Self.escape {
                out.append(Self.escape)
                out.append(byte & 0xEF)
            } else {
                out.append(byte)
            }
        }
        out.append(Self.end)
        return out
    }

    /// Decodes a raw frame including the `3E`/`3C` markers.
    public static func decode(_ raw: [UInt8]) -> Frame? {
        guard raw.count >= 9, raw.first == start, raw.last == end else { return nil }
        var body: [UInt8] = []
        body.reserveCapacity(raw.count - 2)
        var index = 1
        while index < raw.count - 1 {
            let byte = raw[index]
            if byte == escape {
                guard index + 1 < raw.count - 1 else { return nil }
                body.append(raw[index + 1] | 0x10)
                index += 2
            } else {
                body.append(byte)
                index += 1
            }
        }
        guard body.count >= 7 else { return nil }
        guard let type = DataType(rawValue: body[0]) else { return nil }
        let length = Int(body[2]) << 24 | Int(body[3]) << 16 | Int(body[4]) << 8 | Int(body[5])
        guard body.count == 6 + length + 1 else { return nil }
        let checksum = body[body.count - 1]
        let computed = body[0..<(body.count - 1)].reduce(0) { $0 &+ $1 }
        guard checksum == computed else { return nil }
        return Frame(type: type, sequence: body[1], payload: Array(body[6..<(6 + length)]))
    }
}

/// Incremental parser for the RFCOMM byte stream.
public struct FrameStream: Sendable {
    private var buffer: [UInt8] = []
    private var inFrame = false
    private var escaped = false

    public init() {}

    public mutating func feed(_ bytes: [UInt8]) -> [Frame] {
        var frames: [Frame] = []
        for byte in bytes {
            if !inFrame {
                if byte == Frame.start {
                    inFrame = true
                    escaped = false
                    buffer = [byte]
                }
                continue
            }
            buffer.append(byte)
            if escaped {
                escaped = false
                continue
            }
            if byte == Frame.escape {
                escaped = true
                continue
            }
            if byte == Frame.end, let frame = Frame.decode(buffer) {
                frames.append(frame)
                inFrame = false
                buffer = []
            }
        }
        if buffer.count > 4096 { inFrame = false; buffer = [] } // resync on garbage
        return frames
    }
}

public func hexString(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
}

extension Array where Element == UInt8 {
    public var hex: String { hexString(self) }
}
