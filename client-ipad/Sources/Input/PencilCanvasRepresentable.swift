import SwiftUI

struct PencilCanvasRepresentable: UIViewRepresentable {
    let telemetry: PencilTelemetry
    let clearTrigger: Int

    func makeUIView(context: Context) -> PencilCanvasUIView {
        PencilCanvasUIView(telemetry: telemetry)
    }

    func updateUIView(_ uiView: PencilCanvasUIView, context: Context) {
        if context.coordinator.lastClearTrigger != clearTrigger {
            context.coordinator.lastClearTrigger = clearTrigger
            uiView.clearTrail()
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(lastClearTrigger: clearTrigger)
    }

    final class Coordinator {
        var lastClearTrigger: Int

        init(lastClearTrigger: Int) {
            self.lastClearTrigger = lastClearTrigger
        }
    }
}
