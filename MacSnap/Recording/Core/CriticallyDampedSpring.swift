import Foundation

/// Exact analytical 1D critically damped harmonic spring ($\zeta = 1$).
///
/// Using the closed-form solution instead of Euler stepping guarantees unconditional stability at
/// any time step and strictly zero overshoot when settling from rest toward a stationary target.
nonisolated struct CriticallyDampedSpring: Equatable, Sendable {
    var value: Double
    var velocity: Double

    init(value: Double, velocity: Double = 0.0) {
        self.value = value
        self.velocity = velocity
    }

    /// Advances the spring by `dt` seconds toward `target` with angular frequency `omega` (rad/s).
    mutating func step(toward target: Double, dt: Double, omega: Double) {
        guard dt > 0, omega > 0 else { return }
        let displacement = value - target
        let decay = exp(-omega * dt)
        let c1 = displacement
        let c2 = velocity + omega * displacement
        value = target + (c1 + c2 * dt) * decay
        velocity = (velocity - c2 * omega * dt) * decay
    }
}
