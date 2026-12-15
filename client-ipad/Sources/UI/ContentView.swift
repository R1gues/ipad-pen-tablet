import SwiftUI

struct ContentView: View {
    @State private var session = TabletSession()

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

            HStack {
                if session.showSidebar {
                    ShortcutSidebarView(session: session)
                }
                Spacer()
            }

            VStack {
                HStack(spacing: 10) {
                    Button("Toggle Sidebar", systemImage: "sidebar.left") {
                        session.showSidebar.toggle()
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
        .onAppear {
            session.start()
        }
        .onDisappear {
            session.stop()
        }
    }
}
