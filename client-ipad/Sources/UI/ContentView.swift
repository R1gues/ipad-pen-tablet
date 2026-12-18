import SwiftUI

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var session = TabletSession()
    @State private var showPressureSheet = false
    @State private var showShortcutEditor = false
    @State private var editingSlotIndex = 0
    @State private var pinInput = ""

    var body: some View {
        ZStack {
            PencilCanvasRepresentable(session: session)
                .ignoresSafeArea()

            KeyboardInputProxy(
                isPresented: Binding(
                    get: { session.isKeyboardPresented },
                    set: { session.isKeyboardPresented = $0 }
                ),
                onInsertText: { text in
                    session.sendTypedText(text)
                },
                onDeleteBackward: {
                    session.sendBackspace()
                },
                onSpecialKey: { vkCode in
                    session.sendAction(.keyTap, vkCode: vkCode)
                }
            )
            .frame(width: 1, height: 1)
            .opacity(0.01)
            .allowsHitTesting(false)

            if !session.isConnected {
                connectionOverlay
            }

            HStack(spacing: 8) {
                if session.showSidebar {
                    PinnablePanelContainer(storageKey: "keysSidebar") {
                        ShortcutSidebarView(session: session)
                    }
                }
                if session.showCustomShortcuts {
                    PinnablePanelContainer(storageKey: "customShortcuts") {
                        CustomShortcutsPanelView(session: session) { slotId in
                            editingSlotIndex = slotId
                            showShortcutEditor = true
                        }
                    }
                }
                if session.showTouchPanel {
                    PinnablePanelContainer(storageKey: "touchControls") {
                        TouchControlsPanelView(session: session)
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

                    Button("Toggle Custom Shortcuts", systemImage: "square.grid.2x2") {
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

                    Button(
                        "Toggle Touch & Mouse Panel",
                        systemImage: session.touchGesturesLocked
                            ? "hand.raised.slash.fill"
                            : (session.touchAsMouseEnabled ? "cursorarrow.click.2" : "hand.point.up.left")
                    ) {
                        session.showTouchPanel.toggle()
                    }
                    .buttonStyle(.bordered)
                    .tint(
                        session.touchGesturesLocked
                            ? .orange
                            : (session.touchAsMouseEnabled || session.showTouchPanel ? .accentColor : nil)
                    )
                    .labelStyle(.iconOnly)

                    if session.hasCustomViewport {
                        Button("Reset View", systemImage: "arrow.counterclockwise") {
                            session.resetViewport()
                        }
                        .buttonStyle(.borderedProminent)
                        .labelStyle(.iconOnly)
                    }

                    if session.isKeyboardPresented {
                        Button("Close Keyboard", systemImage: "keyboard.chevron.compact.down") {
                            session.isKeyboardPresented = false
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                    } else {
                        Button("Open Keyboard", systemImage: "keyboard") {
                            session.isKeyboardPresented = true
                        }
                        .buttonStyle(.bordered)
                        .labelStyle(.iconOnly)
                    }

                    if session.showHud {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(session.isConnected ? Color.green : Color.orange)
                                .frame(width: 8, height: 8)
                            Text(hudStatusSummary)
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

                    if session.isConnected && session.connectionMode == .wifi {
                        Button("Disconnect Wi-Fi", systemImage: "wifi.slash") {
                            session.disconnectWiFi()
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                        .labelStyle(.iconOnly)
                    }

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
        .ignoresSafeArea(.keyboard)
        .statusBarHidden(true)
        .sheet(isPresented: $showPressureSheet) {
            PressureCurveSheetView(session: session)
        }
        .sheet(isPresented: $showShortcutEditor) {
            CustomShortcutEditorSheet(session: session, selectedSlotIndex: editingSlotIndex)
        }
        .alert("Enter 6-Digit Pairing PIN", isPresented: $session.showPinPrompt) {
            TextField("6-digit PIN from Windows Host", text: $pinInput)
                .keyboardType(.numberPad)
            Button("Connect") {
                let pin = pinInput
                pinInput = ""
                session.submitWiFiPin(pin)
            }
            Button("Cancel", role: .cancel) {
                pinInput = ""
            }
        } message: {
            Text(
                session.pinPromptError
                    ?? "Enter the 6-digit PIN displayed in the Windows Host app. You only need to do this once."
            )
        }
        .onChange(of: scenePhase) { _, newPhase in
            session.handleScenePhase(
                isBackground: newPhase == .background,
                isActive: newPhase == .active
            )
        }
        .onAppear {
            session.start()
        }
        .onDisappear {
            session.stop()
        }
    }

    private var hudStatusSummary: String {
        guard session.isConnected else {
            return session.connectionMode == .usb ? "USB-C Ready" : "Wi-Fi Ready"
        }
        let mode = session.connectionMode == .usb ? "USB" : "Wi-Fi"
        let zoom = Int((session.zoomScale * 100).rounded())
        let rot = session.rotationDegrees
        if rot != 0 {
            return "\(mode) • \(session.streamWidth)×\(session.streamHeight) • \(zoom)% • \(rot)°"
        }
        return "\(mode) • \(session.streamWidth)×\(session.streamHeight) • \(zoom)%"
    }

    private var connectionOverlay: some View {
        VStack(spacing: 14) {
            Image(systemName: session.connectionMode == .usb ? "cable.connector" : "wifi")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)

            Text("iPad Pen Tablet")
                .font(.title2.bold())

            Picker(
                "Connection Mode",
                selection: Binding(
                    get: { session.connectionMode },
                    set: { session.setConnectionMode($0) }
                )
            ) {
                ForEach(ConnectionMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            Text(session.statusText)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            if session.connectionMode == .usb {
                Text("Plug into Windows via USB-C and click Start USB-C Streaming in the Windows Host app.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            } else {
                wifiDiscoverySection
            }
        }
        .padding(24)
        .frame(maxWidth: 440)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
    }

    private var wifiDiscoverySection: some View {
        VStack(spacing: 12) {
            if session.discoveredHosts.isEmpty {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Looking for Windows Host on local Wi-Fi...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
            } else {
                VStack(spacing: 6) {
                    ForEach(session.discoveredHosts) { host in
                        Button {
                            session.connectWiFi(to: host)
                        } label: {
                            HStack {
                                Image(systemName: "desktopcomputer")
                                Text(host.name)
                                    .font(.subheadline.bold())
                                Spacer()
                                if session.wifiClient.hasSavedToken(for: host.id) {
                                    Image(systemName: "lock.fill")
                                        .font(.caption)
                                        .foregroundStyle(.green)
                                }
                                Text("Connect")
                                    .font(.caption.bold())
                                    .foregroundStyle(Color.accentColor)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(Color.secondary.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Divider()

            HStack(spacing: 8) {
                TextField("Manual PC IP (e.g. 192.168.1.10)", text: $session.manualWiFiIP)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.numbersAndPunctuation)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)

                Button("Connect") {
                    session.connectWiFiManual()
                }
                .buttonStyle(.borderedProminent)
                .disabled(session.manualWiFiIP.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }
}
