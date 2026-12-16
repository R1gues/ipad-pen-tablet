import Foundation

struct PressureCurve: Codable, Equatable, Sendable {
    var startX: Double
    var c1X: Double
    var c1Y: Double
    var c2X: Double
    var c2Y: Double
    var endX: Double

    static let soft = PressureCurve(
        startX: 0.0,
        c1X: 0.16,
        c1Y: 0.42,
        c2X: 0.42,
        c2Y: 0.88,
        endX: 0.65
    )

    static let linear = PressureCurve(
        startX: 0.0,
        c1X: 0.33,
        c1Y: 0.33,
        c2X: 0.67,
        c2Y: 0.67,
        endX: 1.0
    )

    static let firm = PressureCurve(
        startX: 0.03,
        c1X: 0.42,
        c1Y: 0.16,
        c2X: 0.78,
        c2Y: 0.55,
        endX: 1.0
    )

    private static let storageKey = "com.local.ipadpentablet.pressureCurve.v1"

    static func load() -> PressureCurve {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(PressureCurve.self, from: data)
        else {
            return .soft
        }
        return decoded.sanitized()
    }

    func save() {
        if let data = try? JSONEncoder().encode(sanitized()) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    func sanitized() -> PressureCurve {
        let clampedStart = min(max(startX, 0.0), 0.45)
        let clampedEnd = min(max(endX, max(clampedStart + 0.15, 0.25)), 1.0)
        let clampedC1X = min(max(c1X, clampedStart), clampedEnd)
        let clampedC2X = min(max(c2X, clampedC1X), clampedEnd)
        return PressureCurve(
            startX: clampedStart,
            c1X: clampedC1X,
            c1Y: min(max(c1Y, 0.0), 1.0),
            c2X: clampedC2X,
            c2Y: min(max(c2Y, 0.0), 1.0),
            endX: clampedEnd
        )
    }

    mutating func calibrateMaxForce(_ measuredMaxRaw: Double) {
        let newEnd = min(max(measuredMaxRaw, 0.25), 1.0)
        let oldSpan = max(endX - startX, 0.05)
        let newStart = min(startX, newEnd - 0.15)
        let newSpan = max(newEnd - newStart, 0.15)
        let r1 = min(max((c1X - startX) / oldSpan, 0.0), 1.0)
        let r2 = min(max((c2X - startX) / oldSpan, r1), 1.0)
        startX = newStart
        endX = newEnd
        c1X = newStart + r1 * newSpan
        c2X = newStart + r2 * newSpan
    }

    func evaluate(_ rawInput: Double) -> Double {
        let x = min(max(rawInput, 0.0), 1.0)
        if x <= startX { return 0.0 }
        if x >= endX { return 1.0 }

        var lo = 0.0
        var hi = 1.0
        for _ in 0..<14 {
            let mid = (lo + hi) * 0.5
            if bezierX(mid) < x {
                lo = mid
            } else {
                hi = mid
            }
        }
        return min(max(bezierY((lo + hi) * 0.5), 0.0), 1.0)
    }

    func samplePoints(steps: Int = 64) -> [(x: Double, y: Double)] {
        var pts: [(x: Double, y: Double)] = []
        pts.reserveCapacity(steps + 3)
        if startX > 0.0 {
            pts.append((0.0, 0.0))
        }
        for i in 0...steps {
            let t = Double(i) / Double(steps)
            pts.append((bezierX(t), bezierY(t)))
        }
        if endX < 1.0 {
            pts.append((1.0, 1.0))
        }
        return pts
    }

    private func bezierX(_ t: Double) -> Double {
        let u = 1.0 - t
        return (u * u * u) * startX
            + 3.0 * (u * u) * t * c1X
            + 3.0 * u * (t * t) * c2X
            + (t * t * t) * endX
    }

    private func bezierY(_ t: Double) -> Double {
        let u = 1.0 - t
        return 3.0 * (u * u) * t * c1Y
            + 3.0 * u * (t * t) * c2Y
            + (t * t * t)
    }
}
