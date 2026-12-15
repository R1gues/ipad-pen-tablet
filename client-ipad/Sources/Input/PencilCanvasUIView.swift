import UIKit

@MainActor
final class PencilCanvasUIView: UIView, UIPencilInteractionDelegate {
    private let telemetry: PencilTelemetry
    private var trailPoints: [CGPoint] = []

    init(telemetry: PencilTelemetry) {
        self.telemetry = telemetry
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        backgroundColor = UIColor.systemBackground

        let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
        hover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        addGestureRecognizer(hover)

        let pencilInteraction = UIPencilInteraction()
        pencilInteraction.delegate = self
        addInteraction(pencilInteraction)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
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
        for touch in touches where touch.type == .pencil {
            let coalesced = event?.coalescedTouches(for: touch) ?? [touch]
            for sample in coalesced {
                let loc = sample.preciseLocation(in: self)
                let width = max(bounds.width, 1)
                let height = max(bounds.height, 1)

                telemetry.isTouching = inContact
                telemetry.isHovering = true
                telemetry.normalizedX = min(max(loc.x / width, 0), 1)
                telemetry.normalizedY = min(max(loc.y / height, 0), 1)

                let maxForce = sample.maximumPossibleForce
                telemetry.pressure = maxForce > 0 ? min(max(sample.force / maxForce, 0), 1) : 0
                telemetry.altitudeDegrees = sample.altitudeAngle * 180.0 / .pi
                telemetry.azimuthDegrees = sample.azimuthAngle(in: self) * 180.0 / .pi
                telemetry.rollDegrees = sample.rollAngle * 180.0 / .pi

                if inContact {
                    trailPoints.append(loc)
                    if trailPoints.count > 240 {
                        trailPoints.removeFirst(trailPoints.count - 240)
                    }
                }
            }
        }
        setNeedsDisplay()
    }

    @objc private func handleHover(_ gesture: UIHoverGestureRecognizer) {
        let loc = gesture.location(in: self)
        let width = max(bounds.width, 1)
        let height = max(bounds.height, 1)

        switch gesture.state {
        case .began, .changed:
            telemetry.isHovering = true
            telemetry.normalizedX = min(max(loc.x / width, 0), 1)
            telemetry.normalizedY = min(max(loc.y / height, 0), 1)
            telemetry.altitudeDegrees = gesture.altitudeAngle * 180.0 / .pi
            telemetry.azimuthDegrees = gesture.azimuthAngle(in: self) * 180.0 / .pi
            telemetry.rollDegrees = gesture.rollAngle * 180.0 / .pi
        case .ended, .cancelled:
            telemetry.isHovering = false
        default:
            break
        }
    }

    func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        telemetry.lastAction = "Double-Tap"
    }

    func pencilInteraction(
        _ interaction: UIPencilInteraction,
        didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze
    ) {
        if squeeze.phase == .ended {
            telemetry.lastAction = "Squeeze"
        }
    }

    func clearTrail() {
        trailPoints.removeAll()
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard trailPoints.count > 1, let ctx = UIGraphicsGetCurrentContext() else { return }
        ctx.setStrokeColor(UIColor.systemBlue.cgColor)
        ctx.setLineWidth(3.0)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        ctx.move(to: trailPoints[0])
        for pt in trailPoints.dropFirst() {
            ctx.addLine(to: pt)
        }
        ctx.strokePath()
    }
}
