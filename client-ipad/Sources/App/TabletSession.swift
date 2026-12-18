import CoreVideo
import Foundation
import Observation
import UIKit

enum ConnectionMode: String, CaseIterable, Sendable {
    case usb
    case wifi

    var title: String {
        switch self {
        case .usb: "USB-C Cable"
        case .wifi: "Wireless (Wi-Fi)"
        }
    }
}

private struct SendablePixelBuffer: @unchecked Sendable {
    // VideoToolbox hands over an immutable CVPixelBuffer retained by CoreVideo.
    let buffer: CVPixelBuffer
}

@MainActor
@Observable
final class TabletSession {
    var connectionMode: ConnectionMode = .usb
    var isConnected = false {
        didSet {
            UIApplication.shared.isIdleTimerDisabled = isConnected
        }
    }
    var statusText = "Starting USB-C listener..."
    var streamWidth: Int = 1920
    var streamHeight: Int = 1080
    var streamFps: Int = 60
    var zoomScale: CGFloat = 1.0
    var panOffset: CGPoint = .zero
    var rotationRadians: CGFloat = 0.0
    var touchGesturesLocked = false
    var canvasGesturesEnabled = true
    var touchAsMouseEnabled = false
    var twoFingerScrollEnabled = false
    var showTouchPanel = false
    var isKeyboardPresented = false
    var showSidebar = true
    var showCustomShortcuts = false
    var showHud = true
    var pressureCurve: PressureCurve = PressureCurve.load()
    var customShortcuts: [CustomShortcutSlot] = CustomShortcutStore.load()

    var discoveredHosts: [DiscoveredWiFiHost] = []
    var manualWiFiIP: String = UserDefaults.standard.string(forKey: "com.local.ipadpentablet.lastWiFiIP") ?? ""
    var showPinPrompt = false
    var pinPromptError: String?
    private var pendingWiFiHost: DiscoveredWiFiHost?
    private var pendingManualConnect = false
    private var wasInBackground = false

    let telemetry = PencilTelemetry()
    let usbServer = USBServer()
    let wifiClient = WiFiClient()
    private var decoder: H264Decoder?
    private var penSeq: UInt32 = 0
    private let startTime = DispatchTime.now()

    var onPixelBuffer: ((CVPixelBuffer) -> Void)?
    var onViewportChanged: (() -> Void)?
    var onFlushRenderer: (() -> Void)?

    var hasCustomViewport: Bool {
        abs(zoomScale - 1.0) > 0.01
            || abs(panOffset.x) > 1.0
            || abs(panOffset.y) > 1.0
            || abs(rotationRadians) > 0.005
    }

    var rotationDegrees: Int {
        let deg = Int((rotationRadians * 180.0 / .pi).rounded())
        let norm = ((deg % 360) + 360) % 360
        return norm > 180 ? norm - 360 : norm
    }

    func start() {
        let newDecoder = H264Decoder { [weak self] pixelBuffer in
            let box = SendablePixelBuffer(buffer: pixelBuffer)
            Task { @MainActor [weak self] in
                self?.onPixelBuffer?(box.buffer)
            }
        }
        newDecoder.onNeedsKeyframe = { [weak self] in
            Task { @MainActor [weak self] in
                self?.requestKeyframe()
            }
        }
        decoder = newDecoder

        usbServer.onConnectionStateChanged = { [weak self] connected, text in
            Task { @MainActor [weak self] in
                guard let self, self.connectionMode == .usb else { return }
                if connected {
                    self.decoder?.reset()
                    self.onFlushRenderer?()
                }
                self.isConnected = connected
                self.statusText = text
            }
        }
        usbServer.onStreamConfig = { [weak self] config in
            Task { @MainActor [weak self] in
                self?.decoder?.reset()
                self?.streamWidth = Int(config.width)
                self?.streamHeight = Int(config.height)
                self?.streamFps = Int(config.fps)
            }
        }
        usbServer.onVideoFrame = { annexB, _ in
            newDecoder.decodeAnnexB(annexB)
        }

        wifiClient.onDiscoveredHostsChanged = { [weak self] hosts in
            Task { @MainActor [weak self] in
                self?.discoveredHosts = hosts
            }
        }
        wifiClient.onConnectionStateChanged = { [weak self] connected, text in
            Task { @MainActor [weak self] in
                guard let self, self.connectionMode == .wifi else { return }
                if connected {
                    self.decoder?.reset()
                    self.onFlushRenderer?()
                }
                self.isConnected = connected
                self.statusText = text
            }
        }
        wifiClient.onPinRequired = { [weak self] _, errorMsg in
            Task { @MainActor [weak self] in
                guard let self, self.connectionMode == .wifi else { return }
                self.pinPromptError = errorMsg
                self.showPinPrompt = true
            }
        }
        wifiClient.onStreamConfig = { [weak self] config in
            Task { @MainActor [weak self] in
                self?.decoder?.reset()
                self?.streamWidth = Int(config.width)
                self?.streamHeight = Int(config.height)
                self?.streamFps = Int(config.fps)
            }
        }
        wifiClient.onVideoFrame = { annexB, _ in
            newDecoder.decodeAnnexB(annexB)
        }

        applyConnectionMode(connectionMode)
    }

    func stop() {
        UIApplication.shared.isIdleTimerDisabled = false
        usbServer.stop()
        wifiClient.disconnect()
        wifiClient.stopBrowsing()
        decoder?.reset()
        decoder = nil
    }

    /// Handles iPadOS app background / lock-screen / foreground resume transitions.
    func handleScenePhase(isBackground: Bool, isActive: Bool) {
        if isBackground {
            wasInBackground = true
            isKeyboardPresented = false
            decoder?.reset()
            return
        }

        if isActive && wasInBackground {
            wasInBackground = false
            decoder?.reset()
            onFlushRenderer?()

            switch connectionMode {
            case .usb:
                if isConnected {
                    requestKeyframe()
                } else {
                    usbServer.restart()
                }
            case .wifi:
                wifiClient.stopBrowsing()
                wifiClient.startBrowsing()
                if isConnected {
                    requestKeyframe()
                } else if let host = pendingWiFiHost, wifiClient.hasSavedToken(for: host.id) {
                    wifiClient.connect(to: host, pin: nil)
                } else if pendingManualConnect {
                    let trimmed = manualWiFiIP.trimmingCharacters(in: .whitespacesAndNewlines)
                    let hostKey = "manual:\(trimmed):\(WiFiClient.defaultPort)"
                    if !trimmed.isEmpty, wifiClient.hasSavedToken(for: hostKey) {
                        wifiClient.connectManual(ipAddress: trimmed, pin: nil)
                    }
                }
            }
        }
    }

    func requestKeyframe() {
        sendFrame(WirePacketBuilder.requestIdrFrame())
    }

    func setConnectionMode(_ mode: ConnectionMode) {
        guard mode != connectionMode else { return }
        connectionMode = mode
        isConnected = false
        decoder?.reset()
        applyConnectionMode(mode)
    }

    private func applyConnectionMode(_ mode: ConnectionMode) {
        switch mode {
        case .usb:
            wifiClient.disconnect()
            wifiClient.stopBrowsing()
            statusText = "Listening on USB-C port \(WireConstants.defaultUSBPort)..."
            usbServer.start()
        case .wifi:
            usbServer.stop()
            statusText = "Searching for Windows Host on local Wi-Fi..."
            wifiClient.startBrowsing()
        }
    }

    func connectWiFi(to host: DiscoveredWiFiHost, pin: String? = nil) {
        pendingWiFiHost = host
        pendingManualConnect = false
        pinPromptError = nil
        decoder?.reset()
        wifiClient.connect(to: host, pin: pin)
    }

    func connectWiFiManual(pin: String? = nil) {
        let trimmed = manualWiFiIP.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        UserDefaults.standard.set(trimmed, forKey: "com.local.ipadpentablet.lastWiFiIP")
        pendingWiFiHost = nil
        pendingManualConnect = true
        pinPromptError = nil
        decoder?.reset()
        wifiClient.connectManual(ipAddress: trimmed, pin: pin)
    }

    func submitWiFiPin(_ pin: String) {
        showPinPrompt = false
        if let host = pendingWiFiHost {
            wifiClient.connect(to: host, pin: pin)
        } else if pendingManualConnect {
            wifiClient.connectManual(ipAddress: manualWiFiIP, pin: pin)
        }
    }

    func disconnectWiFi() {
        pendingWiFiHost = nil
        pendingManualConnect = false
        wifiClient.disconnect()
        isConnected = false
        statusText = "Disconnected — select a Windows Host on Wi-Fi"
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
        sendFrame(packet.encodeFrame())
    }

    func sendAction(_ kind: ActionKind, modifiers: UInt8 = 0, vkCode: UInt16 = 0) {
        let packet = ActionEventPacket(kind: kind, modifiers: modifiers, vkCode: vkCode)
        sendFrame(packet.encodeFrame())
    }

    func sendMouseEvent(kind: MouseEventKind, xNorm: Double, yNorm: Double, wheelDelta: Int16 = 0) {
        let clampedX = UInt16(min(max(xNorm, 0.0), 1.0) * 65535.0)
        let clampedY = UInt16(min(max(yNorm, 0.0), 1.0) * 65535.0)
        let packet = MouseEventPacket(
            kind: kind,
            xNorm: clampedX,
            yNorm: clampedY,
            wheelDelta: wheelDelta
        )
        sendFrame(packet.encodeFrame())
    }

    func sendTypedText(_ text: String) {
        for scalar in text.unicodeScalars {
            if scalar == "\n" || scalar == "\r" {
                sendAction(.keyTap, vkCode: 0x0D) // VK_RETURN
            } else if scalar == "\t" {
                sendAction(.keyTap, vkCode: 0x09) // VK_TAB
            } else {
                for unit in String(scalar).utf16 {
                    sendAction(.unicodeChar, vkCode: unit)
                }
            }
        }
    }

    func sendBackspace() {
        sendAction(.keyTap, vkCode: 0x08) // VK_BACK
    }

    private func sendFrame(_ data: Data) {
        switch connectionMode {
        case .usb:
            usbServer.send(data)
        case .wifi:
            wifiClient.send(data)
        }
    }

    func resetViewport() {
        zoomScale = 1.0
        panOffset = .zero
        rotationRadians = 0.0
        onViewportChanged?()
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
