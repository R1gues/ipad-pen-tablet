import SwiftUI

struct TouchControlsPanelView: View {
    @Bindable var session: TabletSession

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Touch & Mouse")
                .font(.caption.bold())
                .foregroundStyle(.secondary)

            Toggle(isOn: $session.canvasGesturesEnabled) {
                Label("Canvas Gestures", systemImage: "arrow.up.and.down.and.arrow.left.and.right")
                    .font(.caption.weight(.semibold))
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            Toggle(isOn: $session.touchAsMouseEnabled) {
                Label("Touch as Mouse", systemImage: "cursorarrow.click")
                    .font(.caption.weight(.semibold))
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            Toggle(isOn: $session.twoFingerScrollEnabled) {
                Label("2-Finger Scroll", systemImage: "scroll")
                    .font(.caption.weight(.semibold))
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            Toggle(isOn: $session.touchGesturesLocked) {
                Label("Lock All Touch", systemImage: "hand.raised.slash")
                    .font(.caption.weight(.semibold))
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .tint(.orange)

            Divider()

            Button {
                session.resetViewport()
            } label: {
                Label("Reset View", systemImage: "arrow.counterclockwise")
                    .font(.caption.bold())
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!session.hasCustomViewport)
        }
        .frame(width: 175)
        .padding(.horizontal, 4)
    }
}
