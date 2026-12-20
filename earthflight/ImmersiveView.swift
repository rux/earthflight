import SwiftUI
import RealityKit
import GameController
import simd

/// The whole app: one immersive scene, built once, then flown one frame at a
/// time. The scene-update closure sets the order of work for each frame.
struct ImmersiveView: View {
    /// The SwiftUI panels that hang in the scene.
    private enum Panel: Hashable {
        case intro
        case jumpTo
        case gamepadWarning
        case rateLimitNotice
        case attribution
    }

    @State private var flightState = FlightState(bearingDegrees: EarthflightTuning.launchBearingDegrees)
    @State private var gamepad = Gamepad()
    @State private var headTracking = HeadTracking()
    @State private var jumpTo = JumpTo()
    @State private var giantMode = GiantMode(doublings: EarthflightTuning.launchGiantDoublings)
    @State private var viewTilt = ViewTilt()
    @State private var headUpDisplay = HeadUpDisplay()
    @State private var reveal = TerrainReveal()
    @State private var sky: SkyDome?
    @State private var attribution = ""
    @State private var isRateLimited = false
    @State private var isGamepadMissing = false
    // Held here rather than by anything the update closure captures, which
    // would make a retain cycle that no session end could break.
    @State private var sceneUpdateSubscription: EventSubscription?

    var body: some View {
        RealityView { content, attachments in
            #if DEBUG
            NSLog("Startup: scene setup begins")
            #endif
            let renderer = await GoogleTileRenderer(renderLocalFromEcef: flightState.renderLocalFromEcef)
            let sky = await SkyDome(ellipsoidHeightMeters: flightState.ellipsoidHeightMeters)
            self.sky = sky
            renderer.earthRoot.addChild(sky.entity)
            content.add(renderer.earthRoot)
            content.add(reveal.haze)

            // Keep the nose along immersive -Z. Including the launch bearing
            // here would cancel it against the inverse craft pose below.
            let worldFromCraftAtLaunch = flightState.renderLocalFromCraftTangent

            // The craft never moves in the world, so the display's frame is
            // placed on it once; the marks inside follow the head. It hangs off
            // `content`, not off `earthRoot`, which moves.
            headUpDisplay.entity.transform = Transform(matrix: simd_float4x4(worldFromCraftAtLaunch))
            content.add(headUpDisplay.entity)
            addPanels(from: attachments, to: &content)
            reveal.begin(intro: true)

            #if DEBUG
            NSLog("Startup: sky and panels ready, starting Cesium")
            #endif
            renderer.startTiles()

            sceneUpdateSubscription = content.subscribe(to: SceneEvents.Update.self) { event in
                let deltaTime = event.deltaTime

                let input = jumpTo.isActive ? nil : gamepad.currentInput()
                if reveal.haze.isEnabled, let input,
                   input.flight.leftStick != .zero || input.flight.rightStick != .zero ||
                   input.tilt != 0 || gamepad.hasHeldInput {
                    reveal.dismiss()
                }
                viewTilt.advance(stick: input?.tilt ?? 0, deltaTime: deltaTime)
                let tileLookAhead = advanceFlight(input: input?.flight, deltaTime: deltaTime)
                flightState.measureGroundIfDue(deltaTime: deltaTime)
                // A size change already requested continues during Jump To.
                giantMode.advance(deltaTime: deltaTime)

                // Compose in Double before handing the local transform to RealityKit.
                let pose = flightState.presentation
                let tilt = simd_quatd(angle: viewTilt.radians, axis: [1, 0, 0])
                let worldFromRenderLocal = simd_float4x4(FlightState.worldFromRenderLocal(
                    worldFromCraftAtLaunch: worldFromCraftAtLaunch * simd_double4x4(tilt),
                    renderLocalFromCraft: pose.craft,
                    worldScale: giantMode.worldScale
                ))
                renderer.earthRoot.transform = Transform(matrix: worldFromRenderLocal)
                renderer.renderLocalFromEcef = flightState.renderLocalFromEcef
                sky.update(
                    renderLocalFromEcef: flightState.renderLocalFromEcef,
                    renderLocalPosition: simd_make_double3(pose.tangent.columns.3),
                    cartographic: flightState.cartographic,
                    deltaTime: deltaTime
                )

                let missing = gamepad.shouldShowWarning(deltaTime: deltaTime)
                if missing != isGamepadMissing { isGamepadMissing = missing }
                let worldFromHead = headTracking.currentWorldFromHead()
                if reveal.haze.isEnabled {
                    if let worldFromHead {
                        reveal.haze.position = simd_make_float3(worldFromHead.columns.3)
                    }
                    reveal.advance(deltaTime: deltaTime, tracking: worldFromHead != nil,
                                   worldScale: Float(giantMode.worldScale))
                }
                jumpTo.updateArrivalCard(isCovered: reveal.isCovered)
                // At giant scale even the ground can be inside the haze sphere.
                // Keep preparing tiles normally while the opaque cover is up.
                if renderer.earthRoot.isEnabled == reveal.isCovered {
                    renderer.earthRoot.isEnabled = !reveal.isCovered
                }
                // The speed curve's height is the smoothed one, so the marks do
                // not jump in depth each time the ground is measured.
                headUpDisplay.update(
                    craftOrientation: pose.attitude,
                    viewTilt: simd_quatf(vector: SIMD4<Float>(tilt.vector)),
                    groundDistanceHeightMeters: flightState.speedReferenceHeightMeters,
                    altimeterHeightMeters: flightState.heightAboveMeasuredGroundMeters,
                    headWorldPosition: worldFromHead.map { simd_make_float3($0.columns.3) },
                    worldScale: giantMode.worldScale,
                    isJumpToCardShown: jumpTo.isCardShown || reveal.haze.isEnabled,
                    isGamepadWarningShown: isGamepadMissing,
                    deltaTime: deltaTime
                )
                updateRateLimitNotice()

                // Map the tracked head back through the exact transform just drawn.
                // Only tile selection sees head direction.
                defer {
                    renderer.updateHaze(progress: reveal.progress, worldScale: Float(giantMode.worldScale))
                }
                guard let worldFromHead else { return }
                let ecefFromHead = flightState.ecefFromRenderLocal *
                    simd_double4x4(worldFromRenderLocal.inverse * worldFromHead)
                if let credits = renderer.updateTiles(
                    ecefFromHead: ecefFromHead,
                    lookAhead: tileLookAhead,
                    deltaTime: deltaTime
                ), credits != attribution {
                    attribution = credits
                }
            }
        } attachments: {
            Attachment(id: Panel.intro) {
                VStack(spacing: 8) {
                    Text("Earthflight")
                        .font(.largeTitle.weight(.semibold))
                    Text("Preparing the world…")
                        .font(.title3)
                }
                .padding(24)
                .background(.black.opacity(0.7), in: .rect(cornerRadius: 16))
                .allowsHitTesting(false)
            }
            Attachment(id: Panel.jumpTo) {
                VStack(spacing: 8) {
                    if let place = jumpTo.arrivedPlace {
                        Text(place.name)
                            .font(.title)
                        if let context = place.context {
                            Text(context)
                        }
                    } else {
                        Text(jumpTo.displayPrompt)
                        if !jumpTo.transcript.isEmpty {
                            Text(jumpTo.transcript)
                        }
                    }
                }
                .font(.title2)
                .padding(24)
                .background(.black.opacity(0.7), in: .rect(cornerRadius: 16))
                .opacity(jumpTo.isCardShown ? 1 : 0)
                .allowsHitTesting(false)
            }
            Attachment(id: Panel.gamepadWarning) {
                VStack(spacing: 8) {
                    Text("This app requires that you have a gamepad in order to move.")
                    Text("Please connect one before continuing.")
                }
                .font(.title2)
                .padding(24)
                .background(.black.opacity(0.7), in: .rect(cornerRadius: 16))
                .opacity(isGamepadMissing ? 1 : 0)
                .allowsHitTesting(false)
            }
            Attachment(id: Panel.rateLimitNotice) {
                Text("Google is limiting tile requests: slow down")
                    .font(.title3)
                    .padding(18)
                    .background(.black.opacity(0.7), in: .rect(cornerRadius: 12))
                    .opacity(isRateLimited ? 1 : 0)
                    .allowsHitTesting(false)
            }
            Attachment(id: Panel.attribution) {
                GoogleAttributionView(attribution: attribution)
            }
        }
        .handlesGameControllerEvents(matching: .gamepad)
        .task {
            gamepad.start { button in
                reveal.dismiss()
                switch button {
                case .jumpTo: jumpTo.start()
                case .cycleHeadUpDisplay: headUpDisplay.cycleMode()
                case .toggleOverhead, .toggleOverheadFallback: viewTilt.toggle()
                case .resetView: flightState.resetView()
                case .grow: giantMode.grow()
                case .shrink: giantMode.shrink()
                }
            }
            await headTracking.start()
        }
        .onDisappear {
            endSession()
        }
    }

    /// A jump replaces a frame of flight. Only ordinary movement contributes
    /// to tile prediction, so a teleport cannot produce a planet-sized lead.
    private func advanceFlight(input: FlightInput?, deltaTime: TimeInterval) -> SIMD3<Double> {
        if let destination = jumpTo.takePendingDestination() {
            reveal.begin(intro: false)
            flightState.jump(
                longitudeDegrees: destination.longitudeDegrees,
                latitudeDegrees: destination.latitudeDegrees,
                groundEllipsoidHeightMeters: destination.groundEllipsoidHeightMeters,
                heightAboveGroundMeters: EarthflightTuning.jumpHeightAboveGroundMeters
            )
            return .zero
        }
        guard !jumpTo.isActive else { return .zero }
        let start = flightState.craftEcefPosition
        flightState.advance(input: input, deltaTime: deltaTime)
        flightState.rebaseIfNeeded()
        guard deltaTime > 0 else { return .zero }
        return (flightState.craftEcefPosition - start) *
            (EarthflightTuning.tileLoadLookAheadSeconds / deltaTime)
    }

    private func updateRateLimitNotice() {
        let limited = CesiumBridge.secondsSinceRateLimit < EarthflightTuning.rateLimitNoticeSeconds
        guard limited != isRateLimited else { return }
        isRateLimited = limited
        print(limited
            ? "Google rate limit: HTTP 429, tile requests waiting to retry"
            : "Google rate limit: no 429 for \(EarthflightTuning.rateLimitNoticeSeconds) s")
    }

    /// Places the panels in the immersive world. An attachment is an entity in
    /// the scene; a window overlay does not present over a full immersive
    /// `RealityView` on hardware. Positions are metres from the immersive
    /// space's origin, on the floor beneath the wearer at launch.
    private func addPanels(from attachments: RealityViewAttachments, to content: inout RealityViewContent) {
        for panel in [Panel.intro, .jumpTo] {
            guard let card = attachments.entity(for: panel) else { continue }
            if panel == .intro { reveal.introPanel = card }
            card.position = [0, 1.5, -1.25]
            card.components.set(BillboardComponent())
            content.add(card)
        }
        if let warning = attachments.entity(for: Panel.gamepadWarning) {
            // Midway between the Jump To card and the rate-limit notice, so it
            // covers neither.
            warning.position = [0, 1.3, -1.25]
            warning.components.set(BillboardComponent())
            content.add(warning)
        }
        if let notice = attachments.entity(for: Panel.rateLimitNotice) {
            // Below the Jump To card, about 16 degrees under the nose, so it
            // covers neither the view ahead nor the card.
            notice.position = [0, 1.15, -1.25]
            notice.components.set(BillboardComponent())
            content.add(notice)
        }
        if let credits = attachments.entity(for: Panel.attribution) {
            // An attachment faces +z, towards the wearer. Tipping it +90
            // degrees about x turns its face to -y, so it hangs face down
            // above the wearer with the top of the text pointing back
            // towards them, and reads the right way round when they tip
            // their head back to look up. Overhead because the wearer
            // mostly looks down at the world, and the sky is empty. Not
            // billboarded: it stays put, like a placard on a cockpit roof.
            credits.position = [
                0,
                EarthflightTuning.attributionHeightMeters,
                -EarthflightTuning.attributionForwardMeters
            ]
            credits.orientation = simd_quatf(angle: .pi / 2, axis: [1, 0, 0])
            content.add(credits)
        }
    }

    /// Ends the session explicitly rather than leaving it to whatever order ARC
    /// tears down the scene's entities and closures. visionOS calls this when the
    /// immersive space closes, for example from the Digital Crown, and nothing
    /// may be left that could call into a later session. Every step is safe to
    /// repeat.
    private func endSession() {
        sceneUpdateSubscription = nil
        gamepad.stop()
        headTracking.stop()
        jumpTo.cancel()
        sky?.stop()
        CesiumBridge.stopTiles()
    }
}

/// The scene drives both panel visibility and the fade.
private final class TerrainReveal {
    weak var introPanel: Entity?
    private var isLaunch = false
    private var waited = 0.0
    private var settled = 0.0
    private var fading = 0.0
    var isCovered: Bool { haze.isEnabled && fading == 0 }

    private let backdrop: UnlitMaterial = {
        let color = EarthflightTuning.hazeColor
        var material = UnlitMaterial(color: .init(red: color.x, green: color.y, blue: color.z, alpha: 1))
        material.faceCulling = .front
        return material
    }()

    let haze = Entity()
    private lazy var cover = ModelEntity(mesh: .generateSphere(radius: EarthflightTuning.hazeRadiusMeters),
                                        materials: [backdrop])

    var progress: Float? {
        guard haze.isEnabled, fading > 0 else { return nil }
        return Float(fading / EarthflightTuning.hazeFadeSeconds)
    }

    func begin(intro: Bool) {
        isLaunch = intro
        introPanel?.isEnabled = intro
        waited = 0
        settled = 0
        fading = 0
        // During the hold, ordinary opaque depth testing puts the backdrop
        // behind the attachments. A depth-ignoring overlay can cover them.
        if cover.parent == nil { haze.addChild(cover) }
        cover.scale = .one
        cover.components.remove(OpacityComponent.self)
        cover.model?.materials = [backdrop]
        haze.isEnabled = true
    }

    func dismiss() {
        introPanel?.isEnabled = false
        haze.isEnabled = false
        fading = 0
    }

    func advance(deltaTime: TimeInterval, tracking: Bool, worldScale: Float) {
        if fading == 0 {
            let firstFrame = waited == 0
            waited += deltaTime
            if isLaunch {
                guard waited >= EarthflightTuning.introHoldSeconds else { return }
                introPanel?.isEnabled = false
            } else {
                // The bridge still reports the old location on the jump frame.
                let ready = tracking && !firstFrame &&
                    CesiumBridge.terrainLoadPercent >= EarthflightTuning.revealLoadPercent
                settled = ready ? settled + deltaTime : 0
                guard settled >= EarthflightTuning.terrainSettleSeconds ||
                        waited >= EarthflightTuning.hazeMaximumWaitSeconds else { return }
            }
            // During the reveal the terrain shader handles every opaque surface.
            // Move the cover behind the landscape to fade the sky last.
            var skyCover = backdrop
            skyCover.blending = .transparent(opacity: .init(scale: 1))
            skyCover.writesDepth = false
            cover.model?.materials = [skyCover]
        }
        fading += deltaTime
        guard fading < EarthflightTuning.hazeFadeSeconds else {
            dismiss()
            return
        }
        let radius = EarthflightTuning.skyDomeRadiusMeters * worldScale
        cover.scale = .init(repeating: (radius * 0.9) / EarthflightTuning.hazeRadiusMeters)
        let duration = EarthflightTuning.hazePointFadeFraction
        let remaining = Float(1 - fading / EarthflightTuning.hazeFadeSeconds)
        let t = min(1, remaining / duration)
        cover.components.set(OpacityComponent(opacity: t * t * (3 - 2 * t)))
    }
}

/// Presentation only. The button alternates destinations, even mid-transition.
private final class ViewTilt {
    private(set) var radians = 0.0
    private var overhead = false
    private var startAngle = 0.0
    private var elapsed: TimeInterval?

    func toggle() {
        overhead.toggle()
        startAngle = radians
        elapsed = 0
    }

    func advance(stick: Float, deltaTime: TimeInterval) {
        let limit = Double.pi / 2
        if let elapsed {
            // The button owns the tilt until arrival.
            let duration = EarthflightTuning.viewTiltTransitionSeconds
            let time = elapsed + deltaTime
            let target = overhead ? limit : 0
            guard time < duration else {
                radians = target
                self.elapsed = nil
                return
            }
            let t = time / duration
            // Quintic smootherstep gives zero velocity and acceleration at both ends.
            let progress = t * t * t * (10 + t * (6 * t - 15))
            radians = startAngle + (target - startAngle) * progress
            self.elapsed = time
            return
        }

        // Pushing forward tips the view down. Reaching an endpoint manually
        // makes the next press travel to the opposite one.
        let step = Double(stick * EarthflightTuning.pitchRateRadiansPerSecond) * deltaTime
        radians = min(limit, max(0, radians + step))
        if radians == 0 || radians == limit {
            overhead = radians == limit
        }
    }
}
