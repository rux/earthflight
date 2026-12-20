import Foundation
import simd

/// One frame of controller input, already in flight terms, with dead zones
/// applied.
struct FlightInput: Equatable {
    /// x strafes right; y moves forward.
    var leftStick = SIMD2<Float>.zero
    /// +1 turns right and -1 turns left.
    var yaw: Float = 0
    /// +1 climbs and -1 descends, along local up.
    var vertical: Float = 0
    var isBoosting = false
    var isVerticalBoosting = false
}

/// Both directions of one WGS84 tangent frame: X east, Y geodetic up, Z south,
/// metres from its origin. The floating render frame is one, and needs both.
/// Code that needs only local -> ECEF should call
/// `CesiumBridge.ecefFromLocalHorizontal` and skip the inverse.
struct TangentFrame {
    let ecefFromLocal: simd_double4x4
    let localFromEcef: simd_double4x4

    init(originEcef: SIMD3<Double>) {
        ecefFromLocal = CesiumBridge.ecefFromLocalHorizontal(origin: originEcef)
        localFromEcef = ecefFromLocal.inverse
    }
}

/// One control axis follows the hand, then fades linearly from its last value.
private struct ReleaseDecay {
    let durationSeconds: Float
    private var output: Float = 0
    private var fallRate: Float = 0

    init(durationSeconds: Float) {
        self.durationSeconds = durationSeconds
    }

    mutating func adjusted(_ input: Float, deltaTime: Float) -> Float {
        guard durationSeconds > 0 else { return input }
        let fading = max(0, abs(output) - fallRate * deltaTime)
        if abs(input) >= fading {
            output = input
            fallRate = abs(input) / durationSeconds
        } else {
            // The Switch Pro rebounded to +0.62 after a -1 strafe. Keep the
            // previous sign until the new input is stronger than the fade.
            output = output < 0 ? -fading : fading
        }
        return output
    }

    mutating func reset() {
        output = 0
        fallRate = 0
    }
}

/// The craft: where it is, which way it faces, and the render frame around it.
/// It is always level: it has a heading, and no pitch or roll.
@MainActor
final class FlightState {
    // A horizontal step must stay small as an angle at the Earth's centre, not
    // as a length, so the limit scales with geocentric radius: 10 km at the
    // surface, 1.6 milliradians anywhere. A flat 10 km limit lets the step
    // count grow with altitude while speed grows with altitude too: a boosted
    // frame at the flight ceiling would take about 28,000 steps, against the
    // 450 it takes with this one.
    nonisolated private static let maximumSpatialIntegrationAngleRadians = 10_000.0 / 6_371_000.0

    /// Steps the horizontal integration takes for one frame's movement.
    nonisolated static func integrationStepCount(
        horizontalDistanceMeters: Double,
        geocentricRadiusMeters: Double
    ) -> Int {
        let stepLimit = maximumSpatialIntegrationAngleRadians * geocentricRadiusMeters
        return max(1, Int(ceil(horizontalDistanceMeters / stepLimit)))
    }

    /// The one authoritative position: WGS84 Earth-centred, Earth-fixed metres.
    private(set) var craftEcefPosition: SIMD3<Double> {
        didSet { cartographic = Self.cartographic(of: craftEcefPosition) }
    }

    /// The same position as longitude, latitude and height, always derived
    /// from the ECEF one.
    private(set) var cartographic: CesiumCartographic

    var ellipsoidHeightMeters: Double { cartographic.ellipsoidHeightMeters }

    /// The floating render frame: right-handed, X east, Y geodetic up, Z south,
    /// metres, with its origin wherever launch, a jump or a rebase last put it.
    private var renderFrame: TangentFrame

    var ecefFromRenderLocal: simd_double4x4 { renderFrame.ecefFromLocal }
    var renderLocalFromEcef: simd_double4x4 { renderFrame.localFromEcef }

    /// The latest ground level below the craft: from the tiles under it, from
    /// Jump To's elevation, or at launch a fixed height below it.
    private var measuredGroundEllipsoidHeightMeters: Double
    private var secondsUntilGroundMeasurement = 0.0

    /// Ground level for the speed curve. It follows the measured ground over
    /// `groundReferenceFollowSeconds` rather than stepping to it, so a change
    /// of ground underneath changes speed gradually.
    private var speedReferenceGroundEllipsoidHeightMeters: Double

    // Positive turns left, about local up. Double, because carrying the
    // heading along each move adds changes too small for a Float.
    private var headingRadians = 0.0

    private var strafeRelease = ReleaseDecay(
        durationSeconds: EarthflightTuning.movementReleaseDurationSeconds
    )
    private var forwardRelease = ReleaseDecay(
        durationSeconds: EarthflightTuning.movementReleaseDurationSeconds
    )
    private var verticalRelease = ReleaseDecay(
        durationSeconds: EarthflightTuning.movementReleaseDurationSeconds
    )
    private var yawRelease = ReleaseDecay(
        durationSeconds: EarthflightTuning.steeringReleaseDurationSeconds
    )

    /// The launch pose over London. The render origin starts 1.5 m below the
    /// craft, which puts the craft, the wearer's eye point, at standing head
    /// height above the immersive space's floor origin.
    convenience init(bearingDegrees: Double = 0) {
        self.init(
            longitudeDegrees: EarthflightTuning.launchLongitudeDegrees,
            latitudeDegrees: EarthflightTuning.launchLatitudeDegrees,
            ellipsoidHeightMeters: 121.5,
            renderOriginEllipsoidHeightMeters: 120
        )
        // Positive yaw about local up turns left, opposite a compass bearing.
        headingRadians = Self.wrapped(-bearingDegrees * .pi / 180)
    }

    /// A craft facing north. The render origin is at the craft unless a
    /// separate height is given.
    init(
        longitudeDegrees: Double,
        latitudeDegrees: Double,
        ellipsoidHeightMeters: Double,
        renderOriginEllipsoidHeightMeters: Double? = nil
    ) {
        craftEcefPosition = CesiumBridge.ecefPosition(
            longitudeDegrees: longitudeDegrees,
            latitudeDegrees: latitudeDegrees,
            ellipsoidHeightMeters: ellipsoidHeightMeters
        )
        cartographic = Self.cartographic(of: craftEcefPosition)
        renderFrame = TangentFrame(originEcef: CesiumBridge.ecefPosition(
            longitudeDegrees: longitudeDegrees,
            latitudeDegrees: latitudeDegrees,
            ellipsoidHeightMeters: renderOriginEllipsoidHeightMeters ?? ellipsoidHeightMeters
        ))
        measuredGroundEllipsoidHeightMeters =
            cartographic.ellipsoidHeightMeters - EarthflightTuning.initialSpeedReferenceHeightMeters
        speedReferenceGroundEllipsoidHeightMeters = measuredGroundEllipsoidHeightMeters
    }

    private static func cartographic(of ecefPosition: SIMD3<Double>) -> CesiumCartographic {
        let cartographic = CesiumBridge.cartographic(ecefPosition: ecefPosition)
        precondition(
            cartographic.longitudeDegrees.isFinite &&
                cartographic.latitudeDegrees.isFinite &&
                cartographic.ellipsoidHeightMeters.isFinite,
            "Cesium could not convert craft ECEF to WGS84 cartographic coordinates"
        )
        return cartographic
    }

    // MARK: - Where the craft is

    var speedReferenceHeightMeters: Double {
        max(0, ellipsoidHeightMeters - speedReferenceGroundEllipsoidHeightMeters)
    }

    /// Negative when the craft has sunk below the last ground it measured.
    var heightAboveMeasuredGroundMeters: Double {
        ellipsoidHeightMeters - measuredGroundEllipsoidHeightMeters
    }

    var originDistanceMeters: Double {
        simd_length(craftEcefPosition - simd_make_double3(ecefFromRenderLocal.columns.3))
    }

    var renderLocalPosition: SIMD3<Double> {
        simd_make_double3(renderLocalFromEcef * SIMD4<Double>(craftEcefPosition, 1))
    }

    /// Craft-local -> local-horizontal: the heading about local up, and nothing
    /// else. The craft's right, up and nose are +X, +Y and -Z.
    var orientation: simd_quatd {
        simd_quatd(angle: headingRadians, axis: [0, 1, 0])
    }

    /// Craft-local -> render-local. The heading turns the craft within its own
    /// tangent frame; that frame's pose then applies the Earth's curvature.
    var renderLocalFromCraft: simd_double4x4 {
        renderLocalFromCraftTangent * simd_double4x4(orientation)
    }

    /// Render-local pose of the tangent frame at the craft, with no heading.
    /// The render frame's own axes match geodetic up only where the render
    /// origin was last set; 50 km away they are about 0.45 degrees out, so
    /// level at the craft comes from here.
    var renderLocalFromCraftTangent: simd_double4x4 {
        renderLocalFromEcef * CesiumBridge.ecefFromLocalHorizontal(origin: craftEcefPosition)
    }

    /// Render-local -> immersive world. The craft's fixed launch pose, then the
    /// inverse of where the craft now sits in the render frame. Assigning this to
    /// `earthRoot` moves the Earth under a camera that never moves.
    ///
    /// `worldScale` is giant mode. It belongs between the two terms, where it
    /// acts in the craft's own frame and so scales the world about the craft:
    /// the craft's world position, the head-up display placed on it, and every
    /// direction seen from it stay exactly as they were. See `GiantMode`.
    static func worldFromRenderLocal(
        worldFromCraftAtLaunch: simd_double4x4,
        renderLocalFromCraft: simd_double4x4,
        worldScale: Double = 1
    ) -> simd_double4x4 {
        let scale = simd_double4x4(diagonal: SIMD4<Double>(worldScale, worldScale, worldScale, 1))
        return worldFromCraftAtLaunch * scale * renderLocalFromCraft.inverse
    }

    // MARK: - Moving the craft

    /// A right-stick click: facing north, wherever the craft is.
    func faceNorth() {
        headingRadians = 0
        // A turn still fading out would carry the craft straight back off
        // north. Movement and its fade are left alone.
        yawRelease.reset()
    }

    /// Moves the craft and its render frame to a new place in one step, facing
    /// north.
    func jump(
        longitudeDegrees: Double,
        latitudeDegrees: Double,
        groundEllipsoidHeightMeters: Double,
        heightAboveGroundMeters: Double
    ) {
        craftEcefPosition = CesiumBridge.ecefPosition(
            longitudeDegrees: longitudeDegrees,
            latitudeDegrees: latitudeDegrees,
            ellipsoidHeightMeters: groundEllipsoidHeightMeters + heightAboveGroundMeters
        )
        renderFrame = TangentFrame(originEcef: craftEcefPosition)
        // Both at once: the jump's own elevation is better than anything the
        // speed curve was following at the old place.
        measuredGroundEllipsoidHeightMeters = groundEllipsoidHeightMeters
        speedReferenceGroundEllipsoidHeightMeters = groundEllipsoidHeightMeters
        strafeRelease.reset()
        forwardRelease.reset()
        verticalRelease.reset()
        faceNorth()
    }

    /// Takes one measurement of the ground straight below the craft, unless it
    /// is missing or came from a tile too coarse to trust at this height. Just
    /// after a jump the only tiles under the craft can be continent-sized, and
    /// one of those would undo the jump's own elevation. A rejected measurement
    /// leaves the last one standing.
    func measureGroundIfDue(deltaTime: TimeInterval) {
        secondsUntilGroundMeasurement -= deltaTime
        guard secondsUntilGroundMeasurement <= 0 else { return }
        secondsUntilGroundMeasurement = EarthflightTuning.groundMeasurementIntervalSeconds
        let ground = CesiumBridge.groundBelow(ecefPosition: craftEcefPosition)

        guard ground.ellipsoidHeightMeters.isFinite, ground.geometricErrorMeters.isFinite else {
            return
        }
        // The ray starts at the craft and points down, so the hit is never
        // above it.
        let heightAboveHit = ellipsoidHeightMeters - ground.ellipsoidHeightMeters
        guard ground.geometricErrorMeters <
            EarthflightTuning.maximumGroundTileErrorFractionOfHeight * heightAboveHit else { return }
        measuredGroundEllipsoidHeightMeters = ground.ellipsoidHeightMeters
    }

    /// Moves and turns the craft by one frame of input. `input` is nil when no
    /// controller is connected: one that has gone away can no longer report a
    /// release, so nothing it last reported may keep fading out.
    func advance(input: FlightInput?, deltaTime: TimeInterval) {
        guard let input else {
            strafeRelease.reset()
            forwardRelease.reset()
            verticalRelease.reset()
            yawRelease.reset()
            return
        }
        let dt = Float(min(deltaTime, 0.1))
        let strafe = strafeRelease.adjusted(input.leftStick.x, deltaTime: dt)
        let forward = forwardRelease.adjusted(input.leftStick.y, deltaTime: dt)
        let vertical = verticalRelease.adjusted(input.vertical, deltaTime: dt)
        // What fades is the turn rate, so the craft eases out of a turn.
        let yaw = yawRelease.adjusted(input.yaw, deltaTime: dt)

        headingRadians = Self.wrapped(
            headingRadians - Double(yaw * EarthflightTuning.yawRateRadiansPerSecond * dt)
        )

        // An exponential approach, so the speed curve's ground never overshoots
        // and a new measurement is felt as a gradual change.
        let followSeconds = EarthflightTuning.groundReferenceFollowSeconds
        let followFraction = followSeconds > 0 ? 1 - exp(-Double(dt) / followSeconds) : 1
        speedReferenceGroundEllipsoidHeightMeters += followFraction *
            (measuredGroundEllipsoidHeightMeters - speedReferenceGroundEllipsoidHeightMeters)

        let heightSpeed = EarthflightTuning.heightSpeedFactor * speedReferenceHeightMeters
        let horizontalSpeed = EarthflightTuning.minimumHorizontalSpeedMetersPerSecond + heightSpeed
        let verticalSpeed = EarthflightTuning.minimumVerticalSpeedMetersPerSecond + heightSpeed

        let boost = input.isBoosting ? EarthflightTuning.boostMultiplier : 1
        // The stick moves the craft along its own right and nose, which are
        // level whatever the view is tilted to.
        let stickMovement = orientation.act(SIMD3(Double(strafe), 0, -Double(forward))) *
            (horizontalSpeed * boost) * Double(dt)

        let verticalBoost = input.isBoosting || input.isVerticalBoosting
            ? EarthflightTuning.boostMultiplier
            : 1
        // The vertical buttons move along local up.
        let verticalMovement = SIMD3<Double>(
            0,
            Double(vertical) * verticalSpeed * verticalBoost * Double(dt),
            0
        )

        integrate(localDisplacement: stickMovement + verticalMovement)
    }

    /// Moves the render origin to the craft once it has drifted far enough for
    /// Float precision to matter.
    func rebaseIfNeeded() {
        if originDistanceMeters >= EarthflightTuning.renderOriginRebaseDistanceMeters {
            renderFrame = TangentFrame(originEcef: craftEcefPosition)
        }
    }

    /// Applies one frame's displacement, given in the craft's current tangent
    /// frame, and carries the heading along with it.
    private func integrate(localDisplacement: SIMD3<Double>) {
        // No displacement, no new position, exactly. Without this a hovering
        // craft would round-trip through Cesium's cartographic conversion every
        // frame and creep.
        guard localDisplacement != .zero else { return }

        let horizontalDistance = simd_length(
            SIMD2<Double>(localDisplacement.x, localDisplacement.z)
        )
        let stepCount = Self.integrationStepCount(
            horizontalDistanceMeters: horizontalDistance,
            geocentricRadiusMeters: simd_length(craftEcefPosition)
        )
        let horizontalStepLength = horizontalDistance / Double(stepCount)
        let verticalStep = localDisplacement.y / Double(stepCount)

        // The horizontal step and the craft's level forward direction travel as
        // ECEF vectors, and are laid back onto each new tangent plane after every
        // step. That is parallel transport: held straight, the craft flies a
        // great circle and keeps its heading relative to it. Holding a compass
        // heading instead flies a line of constant bearing, which spirals into a
        // pole, and flying due north bounces back and forth across the pole with
        // the world turning 180 degrees every frame.
        var ecefFromLocal = CesiumBridge.ecefFromLocalHorizontal(origin: craftEcefPosition)
        var horizontalStepEcef = simd_make_double3(
            ecefFromLocal * SIMD4(localDisplacement.x, 0, localDisplacement.z, 0)
        ) / Double(stepCount)
        var forwardEcef = simd_make_double3(
            ecefFromLocal * SIMD4(-sin(headingRadians), 0, -cos(headingRadians), 0)
        )

        for _ in 0..<stepCount {
            // Horizontal motion along the tangent plane picks the next longitude
            // and latitude only. Height is then set explicitly, so stepping along
            // a tangent cannot add altitude. This is the one place flight height
            // is bounded.
            let candidate = Self.cartographic(of: craftEcefPosition + horizontalStepEcef)
            craftEcefPosition = CesiumBridge.ecefPosition(
                longitudeDegrees: candidate.longitudeDegrees,
                latitudeDegrees: candidate.latitudeDegrees,
                ellipsoidHeightMeters: min(
                    ellipsoidHeightMeters + verticalStep,
                    EarthflightTuning.maximumEllipsoidHeightMeters
                )
            )
            ecefFromLocal = CesiumBridge.ecefFromLocalHorizontal(origin: craftEcefPosition)
            let up = simd_make_double3(ecefFromLocal.columns.1)
            horizontalStepEcef = Self.horizontal(horizontalStepEcef, up: up) * horizontalStepLength
            forwardEcef = Self.horizontal(forwardEcef, up: up)
        }

        guard horizontalDistance > 0 else { return }
        // Level forward is (-sin h, 0, -cos h) in the tangent frame, whose X is
        // east and Z south.
        let east = simd_make_double3(ecefFromLocal.columns.0)
        let south = simd_make_double3(ecefFromLocal.columns.2)
        headingRadians = atan2(-simd_dot(forwardEcef, east), -simd_dot(forwardEcef, south))
    }

    /// The unit direction of `vector` once laid flat in the plane normal to `up`.
    /// Zero stays zero.
    private static func horizontal(_ vector: SIMD3<Double>, up: SIMD3<Double>) -> SIMD3<Double> {
        let flat = vector - simd_dot(vector, up) * up
        let length = simd_length(flat)
        return length > 0 ? flat / length : .zero
    }

    private static func wrapped(_ angleRadians: Double) -> Double {
        atan2(sin(angleRadians), cos(angleRadians))
    }
}
