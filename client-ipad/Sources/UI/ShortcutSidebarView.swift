import SwiftUI

struct ShortcutSidebarView: View {
    let session: TabletSession

    // Standard Windows Virtual-Key codes for modifier & brush ExpressKeys.
    private static let vkControl: UInt16 = 0x11
    private static let vkShift: UInt16 = 0x10
    private static let vkAlt: UInt16 = 0x12
    private static let vkSpace: UInt16 = 0x20
    private static let vkOem4: UInt16 = 0xDB // '[' Brush smaller
    private static let vkOem6: UInt16 = 0xDD // ']' Brush larger

    var body: some View {
        VStack(spacing: 10) {
            HoldKeyButton(title: "Ctrl", vkCode: Self.vkControl, session: session)
            HoldKeyButton(title: "Shift", vkCode: Self.vkShift, session: session)
            HoldKeyButton(title: "Alt", vkCode: Self.vkAlt, session: session)
            HoldKeyButton(title: "Space", vkCode: Self.vkSpace, session: session)

            Divider()
                .frame(width: 36)

            Button("Undo", systemImage: "arrow.uturn.backward") {
                session.sendAction(.undo)
            }
            .buttonStyle(.bordered)
            .labelStyle(.iconOnly)

            Button("Redo", systemImage: "arrow.uturn.forward") {
                session.sendAction(.redo)
            }
            .buttonStyle(.bordered)
            .labelStyle(.iconOnly)

            Button("Brush Smaller", systemImage: "minus.circle") {
                session.sendAction(.keyTap, vkCode: Self.vkOem4)
            }
            .buttonStyle(.bordered)
            .labelStyle(.iconOnly)

            Button("Brush Larger", systemImage: "plus.circle") {
                session.sendAction(.keyTap, vkCode: Self.vkOem6)
            }
            .buttonStyle(.bordered)
            .labelStyle(.iconOnly)

            Button("Right Click", systemImage: "computermouse") {
                session.sendAction(.rightClick)
            }
            .buttonStyle(.bordered)
            .labelStyle(.iconOnly)

            if session.zoomScale > 1.01 {
                Button("Reset Zoom", systemImage: "arrow.up.left.and.arrow.down.right") {
                    session.resetViewport()
                }
                .buttonStyle(.borderedProminent)
                .labelStyle(.iconOnly)
            }
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .padding(.leading, 12)
    }
}

private struct HoldKeyButton: View {
    let title: String
    let vkCode: UInt16
    let session: TabletSession
    @State private var isPressed = false

    var body: some View {
        Text(title)
            .font(.caption.bold())
            .frame(width: 48, height: 34)
            .background(isPressed ? Color.accentColor : Color.secondary.opacity(0.22))
            .foregroundStyle(isPressed ? .white : .primary)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if !isPressed {
                            isPressed = true
                            session.sendAction(.keyDown, vkCode: vkCode)
                        }
                    }
                    .onEnded { _ in
                        if isPressed {
                            isPressed = false
                            session.sendAction(.keyUp, vkCode: vkCode)
                        }
                    }
            )
    }
}
