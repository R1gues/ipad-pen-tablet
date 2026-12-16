import CoreVideo
import Foundation
import Observation

private struct SendablePixelBuffer: @unchecked Sendable {
    // VideoToolbox hands over an immutable CVPixelBuffer retained by CoreVideo.
    let buffer: CVPixelBuffer
}

@MainActor
@Observable
final class TabletSession {
    var isConnected = false
    var statusText = "Starting USB-C listener..."
    var streamWidth: Int = 1920
    var streamHeight: Int = 1080
    var streamFps: Int = 60
    var zoomScale: CGFloat = 1.0
    var panOffset: CGPoint = .zero
    var showSidebar = true
    var showCustomShortcuts = false
    var showHud = true
    var pressureCurve: PressureCurve = PressureCurve.load()
    var customShortcuts: [CustomShortcutSlot] = CustomShortcutStore.load()

    let telemetry = PencilTelemetry()
    let usbServer = USBServer()
    private var decoder: H264Decoder?
    private var penSeq: UInt32 = 0
    private let startTime = DispatchTime.now()

    var onPixelBuffer: ((CVPixelBuffer) -> Void)?

    func start() {
        let newDecoder = H264Decoder { [weak self] pixelBuffer in
            let box = SendablePixelBuffer(buffer: pixelBuffer)
            Task { @MainActor [weak self] in
                self?.onPixelBuffer?(box.buffer)
            }
        }
        decoder = newDecoder

        usbServer.onConnectionStateChanged = { [weak self] connected, text in
            Task { @MainActor [weak self] in
                self?.isConnected = connected
                self?.statusText = text
            }
        }

        usbServer.onStreamConfig = { [weak self] config in
            Task { @MainActor [weak self] in
                self?.streamWidth = Int(config.width)
                self?.streamHeight = Int(config.height)
                self?.streamFps = Int(config.fps)
            }
        }

        usbServer.onVideoFrame = { annexB, _ in
            newDecoder.decodeAnnexB(annexB)
        }

        usbServer.start()
    }

    func stop() {
        usbServer.stop()
        decoder = nil
    }

    func sendPenEvent(
        inRange: Bool,
        inContact: Bool,
        xNorm: Double,
        yNorm: Double,
        pressure: Double,
        tiltXDeg: Double,
        tiltYDeg: Double,
        twistDeg: Double
    ) {
        penSeq &+= 1
        let nowNs = DispatchTime.now().uptimeNanoseconds - startTime.uptimeNanoseconds

        var flags: UInt16 = 0
        if inRange { flags |= PenEventPacket.flagInRange }
        if inContact { flags |= PenEventPacket.flagInContact }

        let clampedX = UInt16(min(max(xNorm, 0.0), 1.0) * 65535.0)
        let clampedY = UInt16(min(max(yNorm, 0.0), 1.0) * 65535.0)
        let clampedPressure = UInt16(min(max(pressure, 0.0), 1.0) * 1024.0)
        let clampedTiltX = Int8(min(max(tiltXDeg.rounded(), -90.0), 90.0))
        let clampedTiltY = Int8(min(max(tiltYDeg.rounded(), -90.0), 90.0))
        let normTwist = UInt16(((Int(twistDeg.rounded()) % 360) + 360) % 360)

        let packet = PenEventPacket(
            seq: penSeq,
            timestampUs: nowNs / 1000,
            flags: flags,
            xNorm: clampedX,
            yNorm: clampedY,
            pressure: clampedPressure,
            tiltX: clampedTiltX,
            tiltY: clampedTiltY,
            twist: normTwist
        )
        usbServer.send(packet.encodeFrame())
    }

    func sendAction(_ kind: ActionKind, modifiers: UInt8 = 0, vkCode: UInt16 = 0) {
        let packet = ActionEventPacket(kind: kind, modifiers: modifiers, vkCode: vkCode)
        usbServer.send(packet.encodeFrame())
    }

    func resetViewport() {
        zoomScale = 1.0
        panOffset = .zero
    }

    func updatePressureCurve(_ curve: PressureCurve) {
        let sanitized = curve.sanitized()
        pressureCurve = sanitized
        sanitized.save()
    }

    func updateCustomShortcut(_ slot: CustomShortcutSlot) {
        guard customShortcuts.indices.contains(slot.id) else { return }
        customShortcuts[slot.id] = slot
        CustomShortcutStore.save(customShortcuts)
    }
}
