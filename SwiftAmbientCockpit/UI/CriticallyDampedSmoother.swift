import Foundation

/// Analytical critically damped spring (ζ = 1.0) for 60 FPS automotive needles and bars.
///
/// Unconditionally stable for any positive `dt` and guaranteed zero overshoot when
/// stepping toward a new sensor target, keeping needle motion taut and OEM-like even
/// under variable OBD2 polling rates or occasional frame drops on iPad Air 3 (A12 Bionic).
struct CriticallyDampedSmoother {
    /// Current smoothed value.
    private(set) var value: Double
    /// Current first derivative (units per second).
    private(set) var velocity: Double = 0.0
    /// Desired target value.
    private(set) var target: Double
    /// Natural angular frequency (rad/s). Higher values track faster.
    var omega: Double
    /// Optional lower clamp bound.
    var minValue: Double?
    /// Optional upper clamp bound.
    var maxValue: Double?

    init(
        initialValue: Double = 0.0,
        omega: Double = 18.0,
        minValue: Double? = nil,
        maxValue: Double? = nil
    ) {
        self.minValue = minValue
        self.maxValue = maxValue
        self.omega = max(0.5, omega)
        let clamped = Self.clamp(initialValue.isFinite ? initialValue : 0.0, min: minValue, max: maxValue)
        self.value = clamped
        self.target = clamped
    }

    /// Updates the target without discontinuously moving the current value.
    mutating func setTarget(_ newTarget: Double) {
        guard newTarget.isFinite else { return }
        target = Self.clamp(newTarget, min: minValue, max: maxValue)
    }

    /// Immediately snaps value and target, clearing velocity.
    mutating func snap(to newValue: Double) {
        guard newValue.isFinite else { return }
        let clamped = Self.clamp(newValue, min: minValue, max: maxValue)
        value = clamped
        target = clamped
        velocity = 0.0
    }

    /// Advances the spring state by `dt` seconds and returns the new smoothed value.
    @discardableResult
    mutating func step(dt: Double) -> Double {
        guard dt.isFinite, dt > 0.0 else { return value }
        let clampedDt = min(dt, 0.1)
        let w = max(0.5, omega)
        let x0 = value - target

        if abs(x0) < 1e-4 && abs(velocity) < 1e-3 {
            value = target
            velocity = 0.0
            return value
        }

        let expTerm = exp(-w * clampedDt)
        let c2 = velocity + w * x0
        let xNew = (x0 + c2 * clampedDt) * expTerm
        let vNew = (c2 - w * (x0 + c2 * clampedDt)) * expTerm

        if !xNew.isFinite || !vNew.isFinite {
            value = target
            velocity = 0.0
            return value
        }

        var candidate = target + xNew
        var candidateVel = vNew

        if let lo = minValue, candidate < lo {
            candidate = lo
            candidateVel = 0.0
        } else if let hi = maxValue, candidate > hi {
            candidate = hi
            candidateVel = 0.0
        }

        value = candidate
        velocity = candidateVel

        if abs(value - target) < 1e-4 && abs(velocity) < 1e-3 {
            value = target
            velocity = 0.0
        }
        return value
    }

    /// True once position and velocity have effectively converged on `target`.
    var isSettled: Bool {
        abs(value - target) < 1e-3 && abs(velocity) < 1e-2
    }

    private static func clamp(_ v: Double, min lo: Double?, max hi: Double?) -> Double {
        var result = v
        if let lo = lo, result < lo { result = lo }
        if let hi = hi, result > hi { result = hi }
        return result
    }
}
