import SwiftUI

struct PinnablePanelContainer<Content: View>: View {
    let storageKey: String
    @ViewBuilder let content: () -> Content

    @State private var isPinned: Bool
    @State private var savedOffset: CGSize
    @State private var dragDelta: CGSize = .zero

    init(storageKey: String, @ViewBuilder content: @escaping () -> Content) {
        self.storageKey = storageKey
        self.content = content

        let defaults = UserDefaults.standard
        let pinnedKey = "com.local.ipadpentablet.panel.\(storageKey).pinned"
        let xKey = "com.local.ipadpentablet.panel.\(storageKey).offsetX"
        let yKey = "com.local.ipadpentablet.panel.\(storageKey).offsetY"

        let initialPinned = defaults.object(forKey: pinnedKey) == nil ? true : defaults.bool(forKey: pinnedKey)
        let initialOffset = CGSize(
            width: defaults.double(forKey: xKey),
            height: defaults.double(forKey: yKey)
        )
        _isPinned = State(initialValue: initialPinned)
        _savedOffset = State(initialValue: initialOffset)
    }

    private var currentOffset: CGSize {
        CGSize(
            width: savedOffset.width + dragDelta.width,
            height: savedOffset.height + dragDelta.height
        )
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Button {
                    isPinned.toggle()
                    persistState()
                } label: {
                    Image(systemName: isPinned ? "pin.fill" : "pin.slash")
                        .font(.caption.bold())
                        .foregroundStyle(isPinned ? .secondary : Color.orange)
                        .frame(width: 24, height: 22)
                }
                .buttonStyle(.plain)

                if !isPinned && (savedOffset.width != 0 || savedOffset.height != 0) {
                    Button {
                        savedOffset = .zero
                        dragDelta = .zero
                        persistState()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.caption2.bold())
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 22)
                    }
                    .buttonStyle(.plain)
                }
            }

            if !isPinned {
                Capsule()
                    .fill(Color.orange.opacity(0.6))
                    .frame(width: 28, height: 4)
            }

            content()
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(isPinned ? Color.clear : Color.orange.opacity(0.7), lineWidth: 1.5)
        )
        .offset(currentOffset)
        .simultaneousGesture(
            DragGesture(minimumDistance: 4)
                .onChanged { value in
                    guard !isPinned else { return }
                    dragDelta = value.translation
                }
                .onEnded { value in
                    guard !isPinned else { return }
                    savedOffset = CGSize(
                        width: savedOffset.width + value.translation.width,
                        height: savedOffset.height + value.translation.height
                    )
                    dragDelta = .zero
                    persistState()
                }
        )
    }

    private func persistState() {
        let defaults = UserDefaults.standard
        defaults.set(isPinned, forKey: "com.local.ipadpentablet.panel.\(storageKey).pinned")
        defaults.set(Double(savedOffset.width), forKey: "com.local.ipadpentablet.panel.\(storageKey).offsetX")
        defaults.set(Double(savedOffset.height), forKey: "com.local.ipadpentablet.panel.\(storageKey).offsetY")
    }
}
