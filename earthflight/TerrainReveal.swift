import Foundation
import RealityKit
import UIKit

/// The haze that hides a place until there is terrain to show, and the fade
/// that clears it: once at launch, behind the title card, and after every jump.
///
/// A reveal begins black, and the haze's colour rises steadily from there to
/// its pale blue, so that a wait is seen to be going somewhere. The colour
/// keeps its own time: terrain that is ready early starts to clear while the
/// haze is still rising, with no step in colour.
///
/// While the haze holds, an opaque sphere sits around the wearer's head, beyond
/// the panels, and the scene keeps the Earth hidden behind it. The fade then
/// clears the terrain nearest first, which `GoogleTileRenderer.updateHaze`
/// draws, and the sky last: the sphere moves out behind the landscape and
/// fades over the final part. Any input ends it at once.
@MainActor
final class TerrainReveal {
    private enum Phase {
        case clear
        /// Opaque. `ready` is how long the terrain has been loaded enough to
        /// show without a break.
        case holding(ready: TimeInterval)
        /// Clearing. `began` is when the fade started, in seconds since the
        /// reveal began.
        case fading(began: TimeInterval)
    }

    /// The haze sphere. Add it to the scene once; it follows the head.
    let entity: ModelEntity
    /// The launch title card, which is up only while the launch haze holds.
    weak var introPanel: Entity?

    private var phase = Phase.clear
    /// Seconds since the reveal began. Both phases and the colour run on it.
    private var elapsed: TimeInterval = 0
    /// The launch haze holds for a fixed time; a jump's waits for terrain.
    private var isLaunch = false
    /// The sphere's material: opaque while the haze holds, transparent as it
    /// clears, and tinted with the haze's colour every frame.
    private var material = TerrainReveal.opaqueMaterial()

    init() {
        entity = ModelEntity(
            mesh: .generateSphere(radius: EarthflightTuning.hazeRadiusMeters),
            materials: [material]
        )
        entity.isEnabled = false
    }

    /// The haze is up, holding or fading.
    var isActive: Bool {
        if case .clear = phase { false } else { true }
    }

    /// The haze is opaque, so nothing behind it should be drawn.
    var isCovered: Bool {
        if case .holding = phase { true } else { false }
    }

    /// How far through the fade, from zero to one, or nil outside it.
    var fadeProgress: Float? {
        guard case .fading(let began) = phase else { return nil }
        return Float((elapsed - began) / EarthflightTuning.hazeFadeSeconds)
    }

    /// The haze's colour now, for the sphere and for the terrain's shader.
    var colour: UIColor {
        let colour = Self.colour(secondsSinceBegan: elapsed)
        return UIColor(red: colour.x, green: colour.y, blue: colour.z, alpha: 1)
    }

    /// The haze's colour that long after a reveal began: black at first, rising
    /// evenly to the tuned colour. The channels are sRGB, whose encoding is
    /// roughly even to the eye, so the brightening looks steady.
    nonisolated static func colour(secondsSinceBegan seconds: TimeInterval) -> SIMD3<Double> {
        let rise = EarthflightTuning.hazeRiseSeconds
        return EarthflightTuning.hazeColour * (rise > 0 ? min(1, seconds / rise) : 1)
    }

    func begin(intro: Bool) {
        isLaunch = intro
        introPanel?.isEnabled = intro
        elapsed = 0
        phase = .holding(ready: 0)
        material = Self.opaqueMaterial()
        showColour()
        entity.components.remove(OpacityComponent.self)
        entity.scale = .one
        entity.isEnabled = true
    }

    func dismiss() {
        introPanel?.isEnabled = false
        entity.isEnabled = false
        phase = .clear
    }

    /// One frame. `headPosition` is in the immersive world, and nil until the
    /// head has been tracked. `terrainLoadPercent` is Cesium's figure for the
    /// view it has just selected, so call this after the frame's tile update:
    /// on the frame of a jump the figure is then already the destination's.
    func advance(
        deltaTime: TimeInterval,
        headPosition: SIMD3<Float>?,
        terrainLoadPercent: Float,
        worldScale: Float
    ) {
        if let headPosition {
            entity.position = headPosition
        }
        guard isActive else { return }
        elapsed += deltaTime

        if case .holding(var ready) = phase {
            // No tiles are selected for a head that has not been tracked, so
            // the figure then describes no view at all.
            let isReady = headPosition != nil &&
                terrainLoadPercent >= EarthflightTuning.revealLoadPercent
            ready = isReady ? ready + deltaTime : 0
            let isOver = isLaunch
                ? elapsed >= EarthflightTuning.introHoldSeconds
                : ready >= EarthflightTuning.terrainSettleSeconds ||
                    elapsed >= EarthflightTuning.hazeMaximumWaitSeconds
            if isOver {
                introPanel?.isEnabled = false
                // From here the terrain's own shader hazes every opaque
                // surface, which leaves the sphere only the sky to cover.
                // Transparent and writing no depth, it moves out behind the
                // landscape below.
                material.blending = .transparent(opacity: .init(scale: 1))
                material.writesDepth = false
                phase = .fading(began: elapsed)
            } else {
                phase = .holding(ready: ready)
            }
        }
        showColour()

        guard let fadeProgress else { return }
        guard fadeProgress < 1 else {
            dismiss()
            return
        }
        // Nine tenths of the sky dome's radius: inside the dome and the stars,
        // and beyond any terrain in sight from the height a reveal starts at.
        let radius = 0.9 * EarthflightTuning.skyDomeRadiusMeters * worldScale
        entity.scale = .init(repeating: radius / EarthflightTuning.hazeRadiusMeters)
        // The sky clears over the last part of the fade, as terrain infinitely
        // far away would.
        let t = min(1, (1 - fadeProgress) / EarthflightTuning.hazePointFadeFraction)
        entity.components.set(OpacityComponent(opacity: t * t * (3 - 2 * t)))
    }

    /// Puts the haze's current colour on the sphere.
    private func showColour() {
        material.color = .init(tint: colour)
        entity.model?.materials = [material]
    }

    /// Opaque, so ordinary depth testing puts the sphere behind the panels. A
    /// depth-ignoring overlay could cover them. Seen from the inside.
    private static func opaqueMaterial() -> UnlitMaterial {
        var material = UnlitMaterial(color: .black)
        material.faceCulling = .front
        return material
    }
}
