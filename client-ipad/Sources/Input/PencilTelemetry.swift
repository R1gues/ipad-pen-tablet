import Foundation
import Observation

@MainActor
@Observable
final class PencilTelemetry {
    var isHovering = false
    var isTouching = false
    var normalizedX: Double = 0
    var normalizedY: Double = 0
    var pressure: Double = 0
    var altitudeDegrees: Double = 90
    var azimuthDegrees: Double = 0
    var rollDegrees: Double = 0
    var lastAction = "None"
}
