import CoreVideo
import QuartzCore
import UIKit

@MainActor
final class PencilCanvasUIView: UIView, UIPencilInteractionDelegate, UIGestureRecognizerDelegate {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    private static let palmRejectionCooldown: CFTimeInterval = 0.35
    private static let maxFingerTouchRadius: CGFloat = 30.0
    private static let rotationSnapThresholdRadians: CGFloat = 4.0 * .pi / 180.0

    private let session: TabletSession
    private var renderer: MetalVideoRenderer?
    private var lastPixelBuffer: CVPixelBuffer?

    private var isPencilInContact = false
    private var isPencilHovering = false
    private var lastPencilActivityTime: CFTimeInterval = 0

    private var lastPinchScale: CGFloat = 1.0
    private var rawRotationRadians: CGFloat = 0.0
    private var fingerGestures: [UIGestureRecognizer] = []

    init(session: TabletSession) {
        self.session = session
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        backgroundColor = .black

        if let metalLayer = layer as? CAMetalLayer {
            metalLayer.contentsScale = UIScreen.main.scale
            renderer = MetalVideoRenderer(layer: metalLayer)
        }

        let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
        hover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        addGestureRecognizer(hover)

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        pinch.delegate = self
        addGestureRecognizer(pinch)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleTwoFingerPan(_:)))
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        pan.delegate = self
        addGestureRecognizer(pan)

        let rotation = UIRotationGestureRecognizer(target: self, action: #selector(handleRotation(_:)))
        rotation.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        rotation.delegate = self
        addGestureRecognizer(rotation)

        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleUndoTap))
        twoFingerTap.numberOfTouchesRequired = 2
        twoFingerTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        twoFingerTap.delegate = self
        addGestureRecognizer(twoFingerTap)

        let threeFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleRedoTap))
        threeFingerTap.numberOfTouchesRequired = 3
        threeFingerTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        threeFingerTap.delegate = self
        addGestureRecognizer(threeFingerTap)

        fingerGestures = [pinch, pan, rotation, twoFingerTap, threeFingerTap]

        let pencilInteraction = UIPencilInteraction()
        pencilInteraction.delegate = self
        addInteraction(pencilInteraction)

        session.onPixelBuffer = { [weak self] pixelBuffer in
            self?.lastPixelBuffer = pixelBuffer
            self?.renderFrame(pixelBuffer)
        }
        session.onViewportChanged = { [weak self] in
            self?.rawRotationRadians = self?.session.rotationRadians ?? 0.0
            self?.rerenderLastFrame()
        }
        session.onFlushRenderer = { [weak self] in
            self?.renderer?.flushTextureCache()
            self?.rerenderLastFrame()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let metalLayer = layer as? CAMetalLayer {
            let scale = window?.screen.scale ?? UIScreen.main.scale
            metalLayer.contentsScale = scale
            metalLayer.drawableSize = CGSize(
                width: bounds.width * scale,
                height: bounds.height * scale
            )
        }
        rerenderLastFrame()
    }

    private var isPalmRejectionActive: Bool {
        if session.touchGesturesLocked || isPencilInContact || isPencilHovering {
            return true
        }
        return (CACurrentMediaTime() - lastPencilActivityTime) < Self.palmRejectionCooldown
    }

    private func cancelActiveFingerGestures() {
        for gesture in fingerGestures {
            if gesture.state == .began || gesture.state == .changed {
                gesture.isEnabled = false
                gesture.isEnabled = true
            }
        }
    }

    private func rerenderLastFrame() {
        if let buffer = lastPixelBuffer {
            renderFrame(buffer)
        }
    }

    private func renderFrame(_ pixelBuffer: CVPixelBuffer) {
        renderer?.render(
            pixelBuffer: pixelBuffer,
            viewSize: bounds.size,
            zoomScale: session.zoomScale,
            panOffset: session.panOffset,
            rotationRadians: session.rotationRadians
        )
    }

    private func normalizedVideoPoint(for viewPoint: CGPoint) -> (Double, Double) {
        let videoSize = CGSize(width: session.streamWidth, height: session.streamHeight)
        let baseSize = MetalVideoRenderer.computeBaseVideoSize(videoSize: videoSize, in: bounds.size)
        let zoomedW = max(baseSize.width * session.zoomScale, 1.0)
        let zoomedH = max(baseSize.height * session.zoomScale, 1.0)

        let centerX = bounds.width * 0.5 + session.panOffset.x
        let centerY = bounds.height * 0.5 + session.panOffset.y
        let dx = viewPoint.x - centerX
        let dy = viewPoint.y - centerY

        // Inverse rotation by -rotationRadians to map rotated iPad view back into Windows monitor space.
        let cosA = cos(session.rotationRadians)
        let sinA = sin(session.rotationRadians)
        let localX = dx * cosA + dy * sinA
        let localY = -dx * sinA + dy * cosA

        let nx = min(max(localX / zoomedW + 0.5, 0.0), 1.0)
        let ny = min(max(localY / zoomedH + 0.5, 0.0), 1.0)
        return (Double(nx), Double(ny))
    }

    private func computeTiltXY(altitude: CGFloat, azimuth: CGFloat) -> (Double, Double) {
        // Rotate azimuth by -rotationRadians so brush tilt stays aligned with the rotated canvas.
        let adjustedAzimuth = azimuth - session.rotationRadians
        let tiltFromVertical = (CGFloat.pi / 2.0) - altitude
        let tiltDeg = Double(tiltFromVertical * 180.0 / .pi)
        let tiltX = tiltDeg * cos(Double(adjustedAzimuth))
        let tiltY = tiltDeg * sin(Double(adjustedAzimuth))
        return (tiltX, tiltY)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        processPencilTouches(touches, event: event, inContact: true)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        processPencilTouches(touches, event: event, inContact: true)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        processPencilTouches(touches, event: event, inContact: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        processPencilTouches(touches, event: event, inContact: false)
    }

    private func processPencilTouches(_ touches: Set<UITouch>, event: UIEvent?, inContact: Bool) {
        // Strict palm rejection: ignore all non-pencil touches for drawing.
        for touch in touches where touch.type == .pencil {
            isPencilInContact = inContact
            lastPencilActivityTime = CACurrentMediaTime()
            if inContact {
                cancelActiveFingerGestures()
            }

            let coalesced = event?.coalescedTouches(for: touch) ?? [touch]
            for sample in coalesced {
                let loc = sample.preciseLocation(in: self)
                let (nx, ny) = normalizedVideoPoint(for: loc)
                let maxForce = sample.maximumPossibleForce
                let rawPressure = maxForce > 0 ? Double(min(max(sample.force / maxForce, 0), 1)) : 0.0
                let pressure = inContact ? session.pressureCurve.evaluate(rawPressure) : 0.0
                let azimuth = sample.azimuthAngle(in: self)
                let (tiltX, tiltY) = computeTiltXY(altitude: sample.altitudeAngle, azimuth: azimuth)
                let rollDeg = Double(sample.rollAngle * 180.0 / .pi)

                session.telemetry.isTouching = inContact
                session.telemetry.isHovering = true
                session.telemetry.normalizedX = nx
                session.telemetry.normalizedY = ny
                session.telemetry.pressure = pressure
                session.telemetry.altitudeDegrees = Double(sample.altitudeAngle * 180.0 / .pi)
                session.telemetry.azimuthDegrees = Double(azimuth * 180.0 / .pi)
                session.telemetry.rollDegrees = rollDeg

                session.sendPenEvent(
                    inRange: true,
                    inContact: inContact,
                    xNorm: nx,
                    yNorm: ny,
                    pressure: pressure,
                    tiltXDeg: tiltX,
                    tiltYDeg: tiltY,
                    twistDeg: rollDeg
                )
            }
        }
    }

    @objc private func handleHover(_ gesture: UIHoverGestureRecognizer) {
        let loc = gesture.location(in: self)
        let (nx, ny) = normalizedVideoPoint(for: loc)
        let azimuth = gesture.azimuthAngle(in: self)
        let (tiltX, tiltY) = computeTiltXY(altitude: gesture.altitudeAngle, azimuth: azimuth)
        let rollDeg = Double(gesture.rollAngle * 180.0 / .pi)

        switch gesture.state {
        case .began, .changed:
            isPencilHovering = true
            lastPencilActivityTime = CACurrentMediaTime()
            session.telemetry.isHovering = true
            session.telemetry.normalizedX = nx
            session.telemetry.normalizedY = ny
            session.telemetry.altitudeDegrees = Double(gesture.altitudeAngle * 180.0 / .pi)
            session.telemetry.azimuthDegrees = Double(azimuth * 180.0 / .pi)
            session.telemetry.rollDegrees = rollDeg

            if !isPencilInContact {
                session.sendPenEvent(
                    inRange: true,
                    inContact: false,
                    xNorm: nx,
                    yNorm: ny,
                    pressure: 0,
                    tiltXDeg: tiltX,
                    tiltYDeg: tiltY,
                    twistDeg: rollDeg
                )
            }
        case .ended, .cancelled:
            isPencilHovering = false
            lastPencilActivityTime = CACurrentMediaTime()
            session.telemetry.isHovering = false
            if !isPencilInContact {
                session.sendPenEvent(
                    inRange: false,
                    inContact: false,
                    xNorm: nx,
                    yNorm: ny,
                    pressure: 0,
                    tiltXDeg: 0,
                    tiltYDeg: 0,
                    twistDeg: 0
                )
            }
        default:
            break
        }
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        guard !isPalmRejectionActive else { return }
        if gesture.state == .began {
            lastPinchScale = session.zoomScale
        } else if gesture.state == .changed {
            let next = min(max(lastPinchScale * gesture.scale, 0.5), 5.0)
            session.zoomScale = next
            rerenderLastFrame()
        }
    }

    @objc private func handleTwoFingerPan(_ gesture: UIPanGestureRecognizer) {
        guard !isPalmRejectionActive else { return }
        let delta = gesture.translation(in: self)
        gesture.setTranslation(.zero, in: self)
        let maxPanX = max(bounds.width * max(session.zoomScale, 1.0) * 0.75, 200)
        let maxPanY = max(bounds.height * max(session.zoomScale, 1.0) * 0.75, 200)
        session.panOffset = CGPoint(
            x: min(max(session.panOffset.x + delta.x, -maxPanX), maxPanX),
            y: min(max(session.panOffset.y + delta.y, -maxPanY), maxPanY)
        )
        rerenderLastFrame()
    }

    @objc private func handleRotation(_ gesture: UIRotationGestureRecognizer) {
        guard !isPalmRejectionActive else { return }
        if gesture.state == .began {
            rawRotationRadians = session.rotationRadians
        } else if gesture.state == .changed {
            rawRotationRadians += gesture.rotation
            gesture.rotation = 0

            // Normalize to [-pi, pi] and apply gentle magnetic snap near 0°.
            var normalized = rawRotationRadians.truncatingRemainder(dividingBy: 2.0 * .pi)
            if normalized > .pi { normalized -= 2.0 * .pi }
            if normalized < -.pi { normalized += 2.0 * .pi }

            if abs(normalized) < Self.rotationSnapThresholdRadians {
                session.rotationRadians = 0.0
            } else {
                session.rotationRadians = normalized
            }
            rerenderLastFrame()
        }
    }

    @objc private func handleUndoTap() {
        guard !isPalmRejectionActive else { return }
        session.telemetry.lastAction = "2-Finger Undo"
        session.sendAction(.undo)
    }

    @objc private func handleRedoTap() {
        guard !isPalmRejectionActive else { return }
        session.telemetry.lastAction = "3-Finger Redo"
        session.sendAction(.redo)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer is UIHoverGestureRecognizer {
            return true
        }
        if isPalmRejectionActive {
            return false
        }
        if touch.type != .direct {
            return false
        }
        // Reject large palm-sized contact areas.
        if touch.majorRadius > Self.maxFingerTouchRadius {
            return false
        }
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer is UIHoverGestureRecognizer {
            return true
        }
        return !isPalmRejectionActive
    }

    func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        session.telemetry.lastAction = "Double-Tap"
        session.sendAction(.doubleTap)
    }

    func pencilInteraction(
        _ interaction: UIPencilInteraction,
        didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze
    ) {
        if squeeze.phase == .ended {
            session.telemetry.lastAction = "Squeeze"
            session.sendAction(.squeeze)
        }
    }
}
