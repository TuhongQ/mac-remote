import CoreGraphics
import Foundation
import simd

struct AirPointer {
    private var previousTime: TimeInterval?
    private var filtered = SIMD2<Double>.zero

    mutating func movement(rotation: SIMD3<Double>, gravity: SIMD3<Double>, time: TimeInterval,
                           sensitivity: Double) -> CGPoint {
        defer { previousTime = time }
        guard let previousTime, time > previousTime, time - previousTime < 0.1, simd_length(gravity) > 0.2 else {
            filtered = .zero
            return .zero
        }

        let up = -simd_normalize(gravity)
        let pointing = SIMD3<Double>(0, 0, -1)
        let pitchAxis = simd_cross(pointing, up)
        // When the phone is resting flat, its pointing direction is too close to vertical.
        guard simd_length(pitchAxis) > 0.3 else {
            filtered = .zero
            return .zero
        }

        let angularSpeed = SIMD2(-simd_dot(rotation, up), -simd_dot(rotation, simd_normalize(pitchAxis)))
        func deadZone(_ value: Double) -> Double {
            max(abs(value) - 0.03, 0) * (value < 0 ? -1 : 1)
        }
        let corrected = SIMD2(deadZone(angularSpeed.x), deadZone(angularSpeed.y))
        filtered = corrected * 0.65 + filtered * 0.35
        if simd_length(filtered) < 0.006 {
            filtered = .zero
            return .zero
        }
        let acceleration = min(0.75 + simd_length(filtered) * 0.55, 2.25)
        let delta = filtered * ((time - previousTime) * 980 * acceleration * sensitivity)
        return CGPoint(x: delta.x, y: delta.y)
    }
}
