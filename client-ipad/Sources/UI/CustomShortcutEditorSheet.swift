import SwiftUI

struct CustomShortcutEditorSheet: View {
    let session: TabletSession
    @State var selectedSlotIndex: Int
    @Environment(\.dismiss) private var dismiss

    @State private var selectedCategory: String = WindowsKeyCatalog.categories[0]

    private var currentSlot: CustomShortcutSlot {
        session.customShortcuts[selectedSlotIndex]
    }

    var body: some View {
        NavigationStack {
            HStack(spacing: 0) {
                slotList
                    .frame(width: 170)

                Divider()

                slotEditor
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .navigationTitle("Custom Shortcut Buttons")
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

    private var slotList: some View {
        List(selection: Binding(
            get: { selectedSlotIndex },
            set: { if let v = $0 { selectedSlotIndex = v } }
        )) {
            ForEach(session.customShortcuts) { slot in
                VStack(alignment: .leading, spacing: 2) {
                    Text("Button \(slot.id + 1)")
                        .font(.subheadline.bold())
                    Text(slot.isBound ? "\(slot.comboDescription) (\(slot.mode.title))" : "Empty")
                        .font(.caption)
                        .foregroundStyle(slot.isBound ? .secondary : .tertiary)
                }
                .tag(slot.id)
            }
        }
        .listStyle(.sidebar)
    }

    private var slotEditor: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text("Button \(selectedSlotIndex + 1)")
                        .font(.title3.bold())
                    Spacer()
                    if currentSlot.isBound {
                        Button("Clear", role: .destructive) {
                            session.updateCustomShortcut(.empty(id: selectedSlotIndex))
                        }
                        .buttonStyle(.bordered)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Button Label (optional)")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                    TextField(
                        "Auto (\(currentSlot.comboDescription))",
                        text: Binding(
                            get: { currentSlot.label },
                            set: { newVal in
                                var copy = currentSlot
                                copy.label = newVal
                                session.updateCustomShortcut(copy)
                            }
                        )
                    )
                    .textFieldStyle(.roundedBorder)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Trigger Mode")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                    Picker(
                        "Mode",
                        selection: Binding(
                            get: { currentSlot.mode },
                            set: { newMode in
                                var copy = currentSlot
                                copy.mode = newMode
                                session.updateCustomShortcut(copy)
                            }
                        )
                    ) {
                        ForEach(ShortcutTriggerMode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Modifiers")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        modifierToggle("Ctrl", isOn: currentSlot.useCtrl) { on in
                            var copy = currentSlot
                            copy.useCtrl = on
                            session.updateCustomShortcut(copy)
                        }
                        modifierToggle("Shift", isOn: currentSlot.useShift) { on in
                            var copy = currentSlot
                            copy.useShift = on
                            session.updateCustomShortcut(copy)
                        }
                        modifierToggle("Alt", isOn: currentSlot.useAlt) { on in
                            var copy = currentSlot
                            copy.useAlt = on
                            session.updateCustomShortcut(copy)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Key")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(WindowsKeyCatalog.keyName(for: currentSlot.vkCode) ?? "None")
                            .font(.caption.monospaced().bold())
                            .foregroundStyle(Color.accentColor)
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(WindowsKeyCatalog.categories, id: \.self) { cat in
                                let active = selectedCategory == cat
                                Button {
                                    selectedCategory = cat
                                } label: {
                                    Text(cat)
                                        .font(.caption.bold())
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .background(active ? Color.accentColor : Color.secondary.opacity(0.18))
                                        .foregroundStyle(active ? .white : .primary)
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    let keys = WindowsKeyCatalog.keys(in: selectedCategory)
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 52), spacing: 8)],
                        spacing: 8
                    ) {
                        ForEach(keys) { key in
                            let isSelected = currentSlot.vkCode == key.vkCode
                            Button {
                                var copy = currentSlot
                                copy.vkCode = isSelected ? 0 : key.vkCode
                                session.updateCustomShortcut(copy)
                            } label: {
                                Text(key.name)
                                    .font(.caption.bold())
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 36)
                                    .background(isSelected ? Color.accentColor : Color.secondary.opacity(0.18))
                                    .foregroundStyle(isSelected ? .white : .primary)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(20)
        }
    }

    private func modifierToggle(
        _ title: String,
        isOn: Bool,
        onToggle: @escaping (Bool) -> Void
    ) -> some View {
        Button {
            onToggle(!isOn)
        } label: {
            Text(title)
                .font(.subheadline.bold())
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .background(isOn ? Color.accentColor : Color.secondary.opacity(0.18))
                .foregroundStyle(isOn ? .white : .primary)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }
}
