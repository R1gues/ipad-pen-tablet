import SwiftUI
import UIKit

struct PressureCurveSheetView: View {
    let session: TabletSession
    @Environment(\.dismiss) private var dismiss

    @State private var liveRawPressure: Double = 0.0
    @State private var isCalibrating = false
    @State private var calibrationPeak: Double = 0.0

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                presetBar

                curveGraph
                    .frame(height: 240)
                    .padding(.horizontal, 4)

                HStack {
                    Label(
                        "Raw: \(Int((liveRawPressure * 1024).rounded())) / 1024",
                        systemImage: "pencil.tip"
                    )
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)

                    Spacer()

                    let mapped = session.pressureCurve.evaluate(liveRawPressure)
                    Label(
                        "Output: \(Int((mapped * 1024).rounded())) / 1024",
                        systemImage: "dial.high"
                    )
                    .font(.caption.monospaced().bold())
                    .foregroundStyle(.primary)
                }

                testPadSection
            }
            .padding(20)
            .navigationTitle("Apple Pencil Pressure Curve")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }

    private var presetBar: some View {
        HStack(spacing: 10) {
            Button("Soft") {
                session.updatePressureCurve(.soft)
            }
            .buttonStyle(.bordered)

            Button("Linear") {
                session.updatePressureCurve(.linear)
            }
            .buttonStyle(.bordered)

            Button("Firm") {
                session.updatePressureCurve(.firm)
            }
            .buttonStyle(.bordered)

            Spacer()

            Text("Max Ceiling: \(Int((session.pressureCurve.endX * 100).rounded()))%")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
        }
    }

    private var curveGraph: some View {
        GeometryReader { geo in
            let size = geo.size
            let curve = session.pressureCurve

            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.secondary.opacity(0.1))

                Canvas { context, canvasSize in
                    // 4x4 grid lines
                    for step in 1..<4 {
                        let frac = CGFloat(step) / 4.0
                        var vLine = Path()
                        vLine.move(to: CGPoint(x: canvasSize.width * frac, y: 0))
                        vLine.addLine(to: CGPoint(x: canvasSize.width * frac, y: canvasSize.height))
                        context.stroke(vLine, with: .color(.secondary.opacity(0.2)), lineWidth: 1)

                        var hLine = Path()
                        hLine.move(to: CGPoint(x: 0, y: canvasSize.height * frac))
                        hLine.addLine(to: CGPoint(x: canvasSize.width, y: canvasSize.height * frac))
                        context.stroke(hLine, with: .color(.secondary.opacity(0.2)), lineWidth: 1)
                    }

                    // Linear reference diagonal
                    var diag = Path()
                    diag.move(to: CGPoint(x: 0, y: canvasSize.height))
                    diag.addLine(to: CGPoint(x: canvasSize.width, y: 0))
                    context.stroke(
                        diag,
                        with: .color(.secondary.opacity(0.35)),
                        style: StrokeStyle(lineWidth: 1, dash: [5, 5])
                    )

                    // Helper tangent lines from endpoints to interior handles
                    var tangents = Path()
                    tangents.move(to: point(curve.startX, 0.0, in: canvasSize))
                    tangents.addLine(to: point(curve.c1X, curve.c1Y, in: canvasSize))
                    tangents.move(to: point(curve.endX, 1.0, in: canvasSize))
                    tangents.addLine(to: point(curve.c2X, curve.c2Y, in: canvasSize))
                    context.stroke(tangents, with: .color(.accentColor.opacity(0.35)), lineWidth: 1.5)

                    // Evaluated curve
                    let samples = curve.samplePoints(steps: 64)
                    var curvePath = Path()
                    for (idx, s) in samples.enumerated() {
                        let p = point(s.x, s.y, in: canvasSize)
                        if idx == 0 {
                            curvePath.move(to: p)
                        } else {
                            curvePath.addLine(to: p)
                        }
                    }
                    context.stroke(curvePath, with: .color(.accentColor), lineWidth: 3)

                    // Live pressure indicator dot
                    if liveRawPressure > 0.001 {
                        let outY = curve.evaluate(liveRawPressure)
                        let livePt = point(liveRawPressure, outY, in: canvasSize)
                        let dotRect = CGRect(x: livePt.x - 7, y: livePt.y - 7, width: 14, height: 14)
                        context.fill(Path(ellipseIn: dotRect), with: .color(.green))
                        context.stroke(Path(ellipseIn: dotRect), with: .color(.white), lineWidth: 2)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))

                // Draggable handle: Start (Deadzone)
                handleDot(color: .orange, position: point(curve.startX, 0.0, in: size)) { loc in
                    var updated = session.pressureCurve
                    updated.startX = min(max(Double(loc.x / max(size.width, 1)), 0.0), updated.endX - 0.15)
                    updated.c1X = max(updated.c1X, updated.startX)
                    updated.c2X = max(updated.c2X, updated.c1X)
                    session.updatePressureCurve(updated)
                }

                // Draggable handle: Control Point 1
                handleDot(color: .accentColor, position: point(curve.c1X, curve.c1Y, in: size)) { loc in
                    var updated = session.pressureCurve
                    let nx = Double(loc.x / max(size.width, 1))
                    let ny = 1.0 - Double(loc.y / max(size.height, 1))
                    updated.c1X = min(max(nx, updated.startX), updated.c2X)
                    updated.c1Y = min(max(ny, 0.0), 1.0)
                    session.updatePressureCurve(updated)
                }

                // Draggable handle: Control Point 2
                handleDot(color: .accentColor, position: point(curve.c2X, curve.c2Y, in: size)) { loc in
                    var updated = session.pressureCurve
                    let nx = Double(loc.x / max(size.width, 1))
                    let ny = 1.0 - Double(loc.y / max(size.height, 1))
                    updated.c2X = min(max(nx, updated.c1X), updated.endX)
                    updated.c2Y = min(max(ny, 0.0), 1.0)
                    session.updatePressureCurve(updated)
                }

                // Draggable handle: End (Max Ceiling)
                handleDot(color: .red, position: point(curve.endX, 1.0, in: size)) { loc in
                    var updated = session.pressureCurve
                    updated.endX = min(max(Double(loc.x / max(size.width, 1)), max(updated.startX + 0.15, 0.25)), 1.0)
                    updated.c2X = min(updated.c2X, updated.endX)
                    updated.c1X = min(updated.c1X, updated.c2X)
                    session.updatePressureCurve(updated)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.secondary.opacity(0.35), lineWidth: 1)
            )
        }
    }

    private var testPadSection: some View {
        VStack(spacing: 10) {
            HStack {
                Text(
                    isCalibrating
                        ? "Press comfortably at your max drawing force on the pad below..."
                        : "Test Pad — press with Apple Pencil Pro to preview output"
                )
                .font(.caption)
                .foregroundStyle(isCalibrating ? Color.orange : .secondary)

                Spacer()

                if isCalibrating {
                    Button("Apply (\(Int((calibrationPeak * 100).rounded()))%)") {
                        if calibrationPeak >= 0.2 {
                            var updated = session.pressureCurve
                            updated.calibrateMaxForce(calibrationPeak)
                            session.updatePressureCurve(updated)
                        }
                        isCalibrating = false
                        calibrationPeak = 0.0
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(calibrationPeak < 0.2)

                    Button("Cancel") {
                        isCalibrating = false
                        calibrationPeak = 0.0
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button("Calibrate Max Force") {
                        calibrationPeak = 0.0
                        isCalibrating = true
                    }
                    .buttonStyle(.bordered)
                }
            }

            let mapped = session.pressureCurve.evaluate(liveRawPressure)
            ZStack {
                PencilPressureTestPad { raw in
                    liveRawPressure = raw
                    if isCalibrating && raw > calibrationPeak {
                        calibrationPeak = raw
                    }
                }
                .frame(height: 96)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(isCalibrating ? Color.orange.opacity(0.12) : Color.secondary.opacity(0.12))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(
                            isCalibrating ? Color.orange : Color.secondary.opacity(0.3),
                            lineWidth: isCalibrating ? 2 : 1
                        )
                )

                VStack(spacing: 6) {
                    Circle()
                        .fill(Color.accentColor.opacity(0.85))
                        .frame(width: max(6, mapped * 48), height: max(6, mapped * 48))
                    Text(liveRawPressure > 0.001 ? "\(Int((mapped * 100).rounded()))%" : "Press here with Apple Pencil")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                .allowsHitTesting(false)
            }
        }
    }

    private func point(_ nx: Double, _ ny: Double, in size: CGSize) -> CGPoint {
        CGPoint(
            x: CGFloat(nx) * size.width,
            y: (1.0 - CGFloat(ny)) * size.height
        )
    }

    private func handleDot(
        color: Color,
        position: CGPoint,
        onDrag: @escaping (CGPoint) -> Void
    ) -> some View {
        Circle()
            .fill(color)
            .frame(width: 18, height: 18)
            .overlay(Circle().stroke(Color.white, lineWidth: 2))
            .shadow(radius: 2)
            .frame(width: 38, height: 38)
            .contentShape(Circle())
            .position(position)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        onDrag(value.location)
                    }
            )
    }
}

private struct PencilPressureTestPad: UIViewRepresentable {
    let onPressureChanged: (Double) -> Void

    func makeUIView(context: Context) -> PressureTestUIView {
        let view = PressureTestUIView()
        view.onPressureChanged = onPressureChanged
        return view
    }

    func updateUIView(_ uiView: PressureTestUIView, context: Context) {
        uiView.onPressureChanged = onPressureChanged
    }
}

private final class PressureTestUIView: UIView {
    var onPressureChanged: ((Double) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        handle(touches)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        handle(touches)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if touches.contains(where: { $0.type == .pencil }) {
            onPressureChanged?(0.0)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if touches.contains(where: { $0.type == .pencil }) {
            onPressureChanged?(0.0)
        }
    }

    private func handle(_ touches: Set<UITouch>) {
        guard let touch = touches.first(where: { $0.type == .pencil }) else { return }
        let maxForce = touch.maximumPossibleForce
        let raw = maxForce > 0 ? Double(min(max(touch.force / maxForce, 0), 1)) : 0.0
        onPressureChanged?(raw)
    }
}
