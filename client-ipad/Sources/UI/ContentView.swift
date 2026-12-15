import SwiftUI

struct ContentView: View {
    @State private var telemetry = PencilTelemetry()
    @State private var clearTrigger = 0

    var body: some View {
        ZStack(alignment: .topLeading) {
            PencilCanvasRepresentable(telemetry: telemetry, clearTrigger: clearTrigger)
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("iPad Pen Tablet — Phase 0")
                        .font(.headline)
                    Spacer()
                    Button("Clear", systemImage: "trash") {
                        clearTrigger += 1
                    }
                    .buttonStyle(.bordered)
                }

                Text("Draw or hover with Apple Pencil Pro to verify telemetry.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                Divider()

                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                    GridRow {
                        Text("State:")
                            .foregroundStyle(.secondary)
                        Text(telemetry.isTouching ? "Contact" : (telemetry.isHovering ? "Hover" : "Idle"))
                            .monospaced()
                    }
                    GridRow {
                        Text("Position:")
                            .foregroundStyle(.secondary)
                        Text(String(format: "%.3f, %.3f", telemetry.normalizedX, telemetry.normalizedY))
                            .monospaced()
                    }
                    GridRow {
                        Text("Pressure:")
                            .foregroundStyle(.secondary)
                        Text(String(format: "%.3f (%.0f / 1024)", telemetry.pressure, telemetry.pressure * 1024))
                            .monospaced()
                    }
                    GridRow {
                        Text("Tilt / Roll:")
                            .foregroundStyle(.secondary)
                        Text(
                            String(
                                format: "Alt %.1f° | Az %.1f° | Roll %.1f°",
                                telemetry.altitudeDegrees,
                                telemetry.azimuthDegrees,
                                telemetry.rollDegrees
                            )
                        )
                        .monospaced()
                    }
                    GridRow {
                        Text("Last Action:")
                            .foregroundStyle(.secondary)
                        Text(telemetry.lastAction)
                            .monospaced()
                    }
                }
                .font(.caption)
            }
            .padding()
            .frame(maxWidth: 420)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
            .padding()
        }
    }
}
