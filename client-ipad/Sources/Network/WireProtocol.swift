import Foundation

enum WireConstants {
    static let frameMagic: UInt16 = 0x5054
    static let protocolVersion: UInt8 = 1
    static let headerSize = 8
    static let videoFrameHeaderSize = 16
    static let defaultUSBPort: UInt16 = 27350
}

enum WireMessageType: UInt8, Sendable {
    case hello = 0x01
    case ping = 0x02
    case pong = 0x03
    case streamConfig = 0x10
    case videoFrame = 0x11
    case requestIdr = 0x12
    case penEvent = 0x20
    case actionEvent = 0x21
    case mouseEvent = 0x22
}

struct WireFrameHeader: Sendable {
    let msgType: WireMessageType
    let payloadLen: UInt32

    static func decode(from data: Data) -> WireFrameHeader? {
        guard data.count >= WireConstants.headerSize else { return nil }
        let magic = data.readUInt16LE(at: 0)
        guard magic == WireConstants.frameMagic else { return nil }
        guard data[data.startIndex + 2] == WireConstants.protocolVersion else { return nil }
        guard let msgType = WireMessageType(rawValue: data[data.startIndex + 3]) else { return nil }
        let payloadLen = data.readUInt32LE(at: 4)
        return WireFrameHeader(msgType: msgType, payloadLen: payloadLen)
    }

    func encode() -> Data {
        var data = Data(capacity: WireConstants.headerSize)
        data.appendLE(WireConstants.frameMagic)
        data.append(WireConstants.protocolVersion)
        data.append(msgType.rawValue)
        data.appendLE(payloadLen)
        return data
    }
}

struct StreamConfigMessage: Sendable {
    let width: UInt16
    let height: UInt16
    let fps: UInt16
    let codec: UInt8
    let bitrateKbps: UInt32

    static func decode(from data: Data) -> StreamConfigMessage? {
        guard data.count >= 12 else { return nil }
        return StreamConfigMessage(
            width: data.readUInt16LE(at: 0),
            height: data.readUInt16LE(at: 2),
            fps: data.readUInt16LE(at: 4),
            codec: data[data.startIndex + 6],
            bitrateKbps: data.readUInt32LE(at: 8)
        )
    }
}

struct PenEventPacket: Sendable {
    static let flagInRange: UInt16 = 1 << 0
    static let flagInContact: UInt16 = 1 << 1
    static let flagBarrel: UInt16 = 1 << 2
    static let flagEraser: UInt16 = 1 << 3
    static let flagInverted: UInt16 = 1 << 4

    let seq: UInt32
    let timestampUs: UInt64
    let flags: UInt16
    let xNorm: UInt16
    let yNorm: UInt16
    let pressure: UInt16
    let tiltX: Int8
    let tiltY: Int8
    let twist: UInt16

    func encodeFrame() -> Data {
        var payload = Data(capacity: 24)
        payload.appendLE(seq)
        payload.appendLE(timestampUs)
        payload.appendLE(flags)
        payload.appendLE(xNorm)
        payload.appendLE(yNorm)
        payload.appendLE(pressure)
        payload.append(UInt8(bitPattern: tiltX))
        payload.append(UInt8(bitPattern: tiltY))
        payload.appendLE(twist)

        var frame = WireFrameHeader(msgType: .penEvent, payloadLen: UInt32(payload.count)).encode()
        frame.append(payload)
        return frame
    }
}

enum ActionKind: UInt8, Sendable {
    case squeeze = 1
    case doubleTap = 2
    case keyDown = 3
    case keyUp = 4
    case keyTap = 5
    case rightClick = 6
    case undo = 7
    case redo = 8
    case unicodeChar = 9
}

struct ActionEventPacket: Sendable {
    static let modCtrl: UInt8 = 1 << 0
    static let modShift: UInt8 = 1 << 1
    static let modAlt: UInt8 = 1 << 2

    let kind: ActionKind
    let modifiers: UInt8
    let vkCode: UInt16

    func encodeFrame() -> Data {
        var payload = Data(capacity: 8)
        payload.append(kind.rawValue)
        payload.append(modifiers)
        payload.appendLE(vkCode)
        payload.appendLE(UInt32(0))

        var frame = WireFrameHeader(msgType: .actionEvent, payloadLen: UInt32(payload.count)).encode()
        frame.append(payload)
        return frame
    }
}

enum MouseEventKind: UInt8, Sendable {
    case move = 1
    case leftDown = 2
    case leftUp = 3
    case rightClick = 4
    case wheel = 5
}

struct MouseEventPacket: Sendable {
    let kind: MouseEventKind
    let xNorm: UInt16
    let yNorm: UInt16
    let wheelDelta: Int16

    func encodeFrame() -> Data {
        var payload = Data(capacity: 12)
        payload.append(kind.rawValue)
        payload.append(0)
        payload.appendLE(xNorm)
        payload.appendLE(yNorm)
        payload.appendLE(UInt16(bitPattern: wheelDelta))
        payload.appendLE(UInt32(0))

        var frame = WireFrameHeader(msgType: .mouseEvent, payloadLen: UInt32(payload.count)).encode()
        frame.append(payload)
        return frame
    }
}

enum WirePacketBuilder {
    static func requestIdrFrame() -> Data {
        WireFrameHeader(msgType: .requestIdr, payloadLen: 0).encode()
    }
}

extension Data {
    mutating func appendLE(_ value: UInt16) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: UInt32) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: UInt64) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    func readUInt16LE(at offset: Int) -> UInt16 {
        let idx = startIndex + offset
        return UInt16(self[idx]) | (UInt16(self[idx + 1]) << 8)
    }

    func readUInt32LE(at offset: Int) -> UInt32 {
        let idx = startIndex + offset
        return UInt32(self[idx])
            | (UInt32(self[idx + 1]) << 8)
            | (UInt32(self[idx + 2]) << 16)
            | (UInt32(self[idx + 3]) << 24)
    }
}
