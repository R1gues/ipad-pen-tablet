import SwiftUI

struct PencilCanvasRepresentable: UIViewRepresentable {
    let session: TabletSession

    func makeUIView(context: Context) -> PencilCanvasUIView {
        PencilCanvasUIView(session: session)
    }

    func updateUIView(_ uiView: PencilCanvasUIView, context: Context) {}
}
