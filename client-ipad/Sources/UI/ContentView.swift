import SwiftUI

struct ContentView: View {
    @State private var session = TabletSession()
    @State private var showPressureSheet = false
    @State private var showShortcutEditor = false
    @State private var editingSlotIndex = 0

    var body: some View {
        ZStack {
            PencilCanvasRepresentable(session: session)
                .ignoresSafeArea()

            if !session.isConnected {
                VStack(spacing: 10) {
                    Image(systemName: "cable.connector")
                        .font(.system(size: 40))
                        .foregroundStyle(.secondary)
                    Text("iPad Pen Tablet")
                        .font(.title2.bold())
                    Text(session.statusText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Text("Plug into Windows via USB-C and click Start USB-C Streaming in the Windows Host app.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: 420)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
            }

            HStack(spacing: 8) {
                if session.showSidebar {
                    ShortcutSidebarView(session: session)
                }
                if session.showCustomShortcuts {
                    CustomShortcutsPanelView(session: session) { slotId in
                        editingSlotIndex = slotId
                        showShortcutEditor = true
                    }
                }
                Spacer()
            }
            .padding(.leading, 12)

            VStack {
                HStack(spacing: 10) {
                    Button("Toggle Keys Sidebar", systemImage: "sidebar.left") {
                        session.showSidebar.toggle()
                    }
                    .buttonStyle(.bordered)
                    .labelStyle(.iconOnly)

                    Button("Toggle Custom Shortcuts", systemImage: "keyboard") {
                        session.showCustomShortcuts.toggle()
                    }
                    .buttonStyle(.bordered)
                    .tint(session.showCustomShortcuts ? .accentColor : nil)
                    .labelStyle(.iconOnly)

                    Button("Pressure Curve", systemImage: "point.topleft.down.curvedto.point.bottomright.up") {
                        showPressureSheet = true
                    }
                    .buttonStyle(.bordered)
                    .labelStyle(.iconOnly)

                    if session.showHud {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(session.isConnected ? Color.green : Color.orange)
                                .frame(width: 8, height: 8)
                            Text(
                                session.isConnected
                                    ? "\(session.streamWidth)×\(session.streamHeight) • \(Int(session.zoomScale * 100))%"
                                    : "USB-C Ready"
                            )
                            .font(.caption.monospaced())
                            Text(String(format: "P:%.0f", session.telemetry.pressure * 1024))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                    }

                    Spacer()

                    Button("Toggle HUD", systemImage: session.showHud ? "eye.slash" : "eye") {
                        session.showHud.toggle()
                    }
                    .buttonStyle(.bordered)
                    .labelStyle(.iconOnly)
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)

                Spacer()
            }
        }
        .statusBarHidden(true)
        .sheet(isPresented: $showPressureSheet) {
            PressureCurveSheetView(session: session)
        }
        .sheet(isPresented: $showShortcutEditor) {
            CustomShortcutEditorSheet(session: session, selectedSlotIndex: editingSlotIndex)
        }
        .onAppear {
            session.start()
        }
        .onDisappear {
            session.stop()
        }
    }
}
