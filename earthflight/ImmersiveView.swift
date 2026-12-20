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
            let renderer = await GoogleTileRenderer(renderLocalFromEcef: flightState.renderLocalFromEcef)
            let sky = await SkyDome(ellipsoidHeightMeters: flightState.ellipsoidHeightMeters)
            self.sky = sky
            renderer.earthRoot.addChild(sky.entity)
            content.add(renderer.earthRoot)
            content.add(reveal.entity)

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

            renderer.startTiles()

            sceneUpdateSubscription = content.subscribe(to: SceneEvents.Update.self) { event in
                let deltaTime = event.deltaTime

                let input = jumpTo.isActive ? nil : gamepad.currentInput()
                // Any movement clears the haze, as any button does in `task`.
                if reveal.isActive, let input, input.flight != FlightInput() || input.tilt != 0 {
                    reveal.dismiss()
                }
                viewTilt.advance(stick: input?.tilt ?? 0, deltaTime: deltaTime)
                advanceFlight(input: input?.flight, deltaTime: deltaTime)
                flightState.measureGroundIfDue(deltaTime: deltaTime)
                // A size change already requested continues during Jump To.
                giantMode.advance(deltaTime: deltaTime)

                // Compose in Double before handing the local transform to RealityKit.
                // The tilt turns the world about the craft's right axis.
                let tilt = simd_quatd(angle: viewTilt.radians, axis: [1, 0, 0])
                let worldFromRenderLocal = simd_float4x4(FlightState.worldFromRenderLocal(
                    worldFromCraftAtLaunch: worldFromCraftAtLaunch * simd_double4x4(tilt),
                    renderLocalFromCraft: flightState.renderLocalFromCraft,
                    worldScale: giantMode.worldScale
                ))
                renderer.earthRoot.transform = Transform(matrix: worldFromRenderLocal)
                renderer.renderLocalFromEcef = flightState.renderLocalFromEcef
                sky.update(
                    renderLocalFromEcef: flightState.renderLocalFromEcef,
                    renderLocalPosition: flightState.renderLocalPosition,
                    cartographic: flightState.cartographic,
                    deltaTime: deltaTime
                )

                // Map the tracked head back through the exact transform just drawn.
                // Only tile selection sees head direction.
                let worldFromHead = headTracking.currentWorldFromHead()
                if let worldFromHead {
                    let ecefFromHead = flightState.ecefFromRenderLocal *
                        simd_double4x4(worldFromRenderLocal.inverse * worldFromHead)
                    if let credits = renderer.updateTiles(ecefFromHead: ecefFromHead, deltaTime: deltaTime),
                       credits != attribution {
                        attribution = credits
                    }
                }
                let headPosition = worldFromHead.map { simd_make_float3($0.columns.3) }

                // After the tile update: the reveal reads this frame's load
                // figure, and tiles just published join the fade at once.
                reveal.advance(
                    deltaTime: deltaTime,
                    headPosition: headPosition,
                    terrainLoadPercent: CesiumBridge.terrainLoadPercent,
                    worldScale: Float(giantMode.worldScale)
                )
                jumpTo.updateArrivalCard(isCovered: reveal.isCovered)
                // At giant scale even the ground can be inside the haze sphere.
                // Tiles go on being prepared while the opaque cover is up.
                if renderer.earthRoot.isEnabled == reveal.isCovered {
                    renderer.earthRoot.isEnabled = !reveal.isCovered
                }
                renderer.updateHaze(
                    progress: reveal.fadeProgress,
                    colour: reveal.colour,
                    worldScale: Float(giantMode.worldScale)
                )

                let missing = gamepad.shouldShowWarning(deltaTime: deltaTime)
                if missing != isGamepadMissing { isGamepadMissing = missing }
                // The speed curve's height is the smoothed one, so the marks do
                // not jump in depth each time the ground is measured.
                headUpDisplay.update(
                    viewTiltRadians: viewTilt.radians,
                    groundDistanceHeightMeters: flightState.speedReferenceHeightMeters,
                    altimeterHeightMeters: flightState.heightAboveMeasuredGroundMeters,
                    headWorldPosition: headPosition,
                    worldScale: giantMode.worldScale,
                    isSuppressed: jumpTo.isCardShown || reveal.isActive || isGamepadMissing,
                    deltaTime: deltaTime
                )
                updateRateLimitNotice()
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
                case .toggleOverhead: viewTilt.toggle()
                case .faceNorth: flightState.faceNorth()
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

    /// A jump replaces a frame of flight, and flight is held while one is
    /// under way.
    private func advanceFlight(input: FlightInput?, deltaTime: TimeInterval) {
        if let destination = jumpTo.takePendingDestination() {
            reveal.begin(intro: false)
            flightState.jump(
                longitudeDegrees: destination.longitudeDegrees,
                latitudeDegrees: destination.latitudeDegrees,
                groundEllipsoidHeightMeters: destination.groundEllipsoidHeightMeters,
                heightAboveGroundMeters: EarthflightTuning.jumpHeightAboveGroundMeters
            )
            return
        }
        guard !jumpTo.isActive else { return }
        flightState.advance(input: input, deltaTime: deltaTime)
        flightState.rebaseIfNeeded()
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
            // Below the Jump To card, about 16 degrees under straight ahead,
            // so it covers neither the view ahead nor the card.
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
