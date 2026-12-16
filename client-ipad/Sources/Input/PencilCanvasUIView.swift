import CoreVideo
import QuartzCore
import UIKit

@MainActor
final class PencilCanvasUIView: UIView, UIPencilInteractionDelegate, UIGestureRecognizerDelegate {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    private let session: TabletSession
    private var renderer: MetalVideoRenderer?
    private var isPencilInContact = false
    private var lastPinchScale: CGFloat = 1.0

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

        let pencilInteraction = UIPencilInteraction()
        pencilInteraction.delegate = self
        addInteraction(pencilInteraction)

        session.onPixelBuffer = { [weak self] pixelBuffer in
            self?.renderFrame(pixelBuffer)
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
    }

    private func renderFrame(_ pixelBuffer: CVPixelBuffer) {
        renderer?.render(
            pixelBuffer: pixelBuffer,
            viewSize: bounds.size,
            zoomScale: session.zoomScale,
            panOffset: session.panOffset
        )
    }

    private func normalizedVideoPoint(for viewPoint: CGPoint) -> (Double, Double) {
        let videoSize = CGSize(width: session.streamWidth, height: session.streamHeight)
        let rect = MetalVideoRenderer.computeVideoRect(
            videoSize: videoSize,
            in: bounds,
            zoomScale: session.zoomScale,
            panOffset: session.panOffset
        )
        let nx = min(max((viewPoint.x - rect.minX) / max(rect.width, 1), 0), 1)
        let ny = min(max((viewPoint.y - rect.minY) / max(rect.height, 1), 0), 1)
        return (Double(nx), Double(ny))
    }

    private func computeTiltXY(altitude: CGFloat, azimuth: CGFloat) -> (Double, Double) {
        // Convert spherical (altitude, azimuth) into Windows Ink tiltX / tiltY degrees (-90..90).
        let tiltFromVertical = (CGFloat.pi / 2.0) - altitude
        let tiltDeg = Double(tiltFromVertical * 180.0 / .pi)
        let tiltX = tiltDeg * cos(Double(azimuth))
        let tiltY = tiltDeg * sin(Double(azimuth))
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
        guard !isPencilInContact else { return }
        if gesture.state == .began {
            lastPinchScale = session.zoomScale
        } else if gesture.state == .changed {
            let next = min(max(lastPinchScale * gesture.scale, 1.0), 4.0)
            session.zoomScale = next
            if next <= 1.01 {
                session.panOffset = .zero
            }
        }
    }

    @objc private func handleTwoFingerPan(_ gesture: UIPanGestureRecognizer) {
        guard !isPencilInContact, session.zoomScale > 1.01 else { return }
        let delta = gesture.translation(in: self)
        gesture.setTranslation(.zero, in: self)
        session.panOffset = CGPoint(
            x: session.panOffset.x + delta.x,
            y: session.panOffset.y + delta.y
        )
    }

    @objc private func handleUndoTap() {
        guard !isPencilInContact else { return }
        session.telemetry.lastAction = "2-Finger Undo"
        session.sendAction(.undo)
    }

    @objc private func handleRedoTap() {
        guard !isPencilInContact else { return }
        session.telemetry.lastAction = "3-Finger Redo"
        session.sendAction(.redo)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        !isPencilInContact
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
