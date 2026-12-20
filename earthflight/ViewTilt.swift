import Foundation

/// How far the view is tipped down from level, towards looking straight down.
/// The right stick's y moves it by hand, and a button glides it to whichever
/// end it was not last at or sent to.
///
/// It is presentation only. The scene turns the whole world about the craft's
/// right axis by this angle, so the ground comes up in front of the wearer
/// like a map on a wall. The craft stays level and the left stick moves it
/// over the ground exactly as it does in the level view, which puts forward at
/// the top of the map.
@MainActor
final class ViewTilt {
    /// Looking straight down.
    nonisolated static let overheadRadians = Double.pi / 2

    /// Zero is level.
    private(set) var radians = 0.0

    /// The end the view was last at or sent to. A press goes to the other.
    private var targetIsOverhead = false
    /// The button's glide in progress: where it started, and how long ago.
    private var glide: (start: Double, elapsed: TimeInterval)?

    /// The button. Pressed again mid-glide, it turns the glide round from
    /// wherever it has reached.
    func toggle() {
        targetIsOverhead.toggle()
        glide = (radians, 0)
    }

    func advance(stick: Float, deltaTime: TimeInterval) {
        guard let glide else {
            // Pushing the stick forward tips the view down.
            let step = Double(stick * EarthflightTuning.viewTiltRateRadiansPerSecond) * deltaTime
            radians = min(Self.overheadRadians, max(0, radians + step))
            if radians == 0 || radians == Self.overheadRadians {
                targetIsOverhead = radians == Self.overheadRadians
            }
            return
        }

        // The button owns the tilt until it arrives.
        let target = targetIsOverhead ? Self.overheadRadians : 0
        let elapsed = glide.elapsed + deltaTime
        let duration = EarthflightTuning.viewTiltTransitionSeconds
        guard elapsed < duration else {
            radians = target
            self.glide = nil
            return
        }
        // Quintic smootherstep: no velocity or acceleration at either end.
        let t = elapsed / duration
        let progress = t * t * t * (10 + t * (6 * t - 15))
        radians = glide.start + (target - glide.start) * progress
        self.glide = (glide.start, elapsed)
    }
}
