import SwiftUI

struct CustomShortcutsPanelView: View {
    let session: TabletSession
    let onOpenEditor: (Int) -> Void

    var body: some View {
        VStack(spacing: 8) {
            ForEach(session.customShortcuts) { slot in
                CustomShortcutButton(
                    slot: slot,
                    session: session,
                    onTapUnbound: { onOpenEditor(slot.id) }
                )
            }

            Divider()
                .frame(width: 36)

            Button("Edit Shortcuts", systemImage: "slider.horizontal.3") {
                onOpenEditor(0)
            }
            .buttonStyle(.bordered)
            .labelStyle(.iconOnly)
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }
}

private struct CustomShortcutButton: View {
    let slot: CustomShortcutSlot
    let session: TabletSession
    let onTapUnbound: () -> Void

    @State private var isPressed = false

    var body: some View {
        if !slot.isBound {
            Button(action: onTapUnbound) {
                Text(slot.displayTitle)
                    .font(.caption.monospaced())
                    .frame(width: 52, height: 34)
                    .foregroundStyle(.secondary)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(
                                Color.secondary.opacity(0.45),
                                style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                            )
                    )
            }
            .buttonStyle(.plain)
        } else if slot.mode == .hold {
            Text(slot.displayTitle)
                .font(.caption2.bold())
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(width: 52, height: 34)
                .background(isPressed ? Color.accentColor : Color.secondary.opacity(0.24))
                .foregroundStyle(isPressed ? .white : .primary)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(alignment: .topTrailing) {
                    Circle()
                        .fill(isPressed ? Color.white : Color.accentColor)
                        .frame(width: 5, height: 5)
                        .padding(3)
                }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in
                            if !isPressed {
                                isPressed = true
                                session.sendAction(
                                    .keyDown,
                                    modifiers: slot.modifiersMask,
                                    vkCode: slot.vkCode
                                )
                            }
                        }
                        .onEnded { _ in
                            if isPressed {
                                isPressed = false
                                session.sendAction(
                                    .keyUp,
                                    modifiers: slot.modifiersMask,
                                    vkCode: slot.vkCode
                                )
                            }
                        }
                )
        } else {
            Button {
                session.sendAction(
                    .keyTap,
                    modifiers: slot.modifiersMask,
                    vkCode: slot.vkCode
                )
            } label: {
                Text(slot.displayTitle)
                    .font(.caption2.bold())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(width: 52, height: 34)
                    .background(Color.secondary.opacity(0.24))
                    .foregroundStyle(.primary)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
        }
    }
}
