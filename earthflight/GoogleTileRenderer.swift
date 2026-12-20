import RealityKit
import UIKit
import Metal
import simd

/// Cesium's tiles as RealityKit entities. A tile is built while Cesium waits,
/// then kept hidden until Cesium selects it. Each published set replaces the
/// previous one in a single step, including during recovery from a stalled load.
@MainActor
final class GoogleTileRenderer {
    let earthRoot = Entity()

    private struct Primitive {
        let entity: ModelEntity
        let material: UnlitMaterial
        let ecefFromLocal: simd_double4x4
    }

    private struct Tile {
        /// A child of `earthRoot`, enabled exactly while the tile is shown.
        let container: Entity
        let primitives: [Primitive]
    }

    private var tiles: [UInt64: Tile] = [:]
    #if DEBUG
    private var waitingForHead = true
    private var loggedFirstPreparation = false
    private var waitingForTerrain = true
    #endif
    private var shownTiles: Set<UInt64> = []

    /// The floating render frame every tile is placed in. Assign it every
    /// frame: tiles move only when it has changed, after a rebase or a jump.
    var renderLocalFromEcef: simd_double4x4 {
        didSet {
            guard renderLocalFromEcef != oldValue else { return }
            for tile in tiles.values {
                tile.primitives.forEach(place)
            }
        }
    }

    private var hazeMaterial: ShaderGraphMaterial
    private var hazyTiles: Set<UInt64> = []

    init(renderLocalFromEcef: simd_double4x4) async {
        self.renderLocalFromEcef = renderLocalFromEcef
        let color = EarthflightTuning.hazeColor
        do {
            hazeMaterial = try await ShaderGraphMaterial(named: "/Root/Haze", from: "TerrainHaze.usda")
            try hazeMaterial.setParameter(name: "tint", value: .color(UIColor(
                red: color.x, green: color.y, blue: color.z, alpha: 1
            )))
        } catch {
            fatalError("Cannot load TerrainHaze.usda: \(error)")
        }
    }

    /// Run after publication so new tiles join the current fade on their first frame.
    func updateHaze(progress: Float?, worldScale: Float) {
        guard progress != nil || !hazyTiles.isEmpty else { return }
        let active = progress == nil ? Set<UInt64>() : shownTiles
        for id in hazyTiles.subtracting(active) {
            guard let tile = tiles[id] else { continue }
            for primitive in tile.primitives {
                primitive.entity.model?.materials = [primitive.material]
            }
        }
        hazyTiles = active
        guard let progress else { return }

        // The shader computes d / (d + range) at each fragment in world metres.
        // Slide smoothstep's edges past that delay, from the eye to infinity.
        let duration = EarthflightTuning.hazePointFadeFraction
        let spread = 1 - duration
        do {
            try hazeMaterial.setParameter(name: "range", value: .float(
                EarthflightTuning.hazeHalfDelayMeters * worldScale
            ))
            try hazeMaterial.setParameter(name: "low", value: .float((progress - duration) / spread))
            try hazeMaterial.setParameter(name: "high", value: .float(progress / spread))
            for id in active {
                guard let tile = tiles[id] else { continue }
                for primitive in tile.primitives {
                    guard let texture = primitive.material.color.texture else { continue }
                    var material = hazeMaterial
                    material.faceCulling = primitive.material.faceCulling
                    try material.setParameter(name: "tile", value: .textureResource(texture.resource))
                    primitive.entity.model?.materials = [material]
                }
            }
        } catch {
            fatalError("Cannot set terrain haze: \(error)")
        }
    }

    func startTiles() {
        let settings = CesiumTileSelectionSettings(
            maximumScreenSpaceErrorHeadsetPixels: EarthflightTuning.maximumScreenSpaceErrorHeadsetPixels,
            headsetPixelsPerDegree: EarthflightTuning.headsetPixelsPerDegree,
            horizontalFieldOfViewDegrees: EarthflightTuning.tileSelectionHorizontalFieldOfViewDegrees,
            verticalFieldOfViewDegrees: EarthflightTuning.tileSelectionVerticalFieldOfViewDegrees,
            forbidHoles: EarthflightTuning.forbidTileHoles,
            loadingDescendantLimit: EarthflightTuning.loadingDescendantLimit,
            maximumSimultaneousTileLoads: EarthflightTuning.maximumSimultaneousTileLoads,
            maximumCachedBytes: EarthflightTuning.maximumCachedBytes,
            loadPriorityDistanceWeight: EarthflightTuning.tileLoadPriorityDistanceWeight,
            maximumHoldSeconds: EarthflightTuning.maximumTileSelectionHoldSeconds
        )
        CesiumBridge.startTiles(
            apiKey: Bundle.main.googleMapsAPIKey,
            settings: settings,
            onPrepareTile: prepare(tileIdentifier:payloads:),
            onTileFreed: remove(tileIdentifier:)
        )
    }

    /// Publish tiles and their credits together. A nil selection keeps both unchanged.
    func updateTiles(
        ecefFromHead: simd_double4x4,
        lookAhead: SIMD3<Double>,
        deltaTime: TimeInterval
    ) -> String? {
        #if DEBUG
        if waitingForHead {
            waitingForHead = false
            NSLog("Startup: first tracked frame")
        }
        #endif
        // The head looks down -Z with +Y up. Normalising in the bridge also
        // removes giant mode's scale from both directions.
        guard let selection = CesiumBridge.updateTiles(
            cameraPosition: simd_make_double3(ecefFromHead.columns.3),
            direction: -simd_make_double3(ecefFromHead.columns.2),
            up: simd_make_double3(ecefFromHead.columns.1),
            lookAhead: lookAhead,
            deltaTime: deltaTime
        ) else { return nil }
        show(Set(selection.lazy.map(\.uint64Value)))
        #if DEBUG
        if waitingForTerrain && !selection.isEmpty {
            waitingForTerrain = false
            NSLog("Startup: first terrain selection shown")
        }
        #endif
        return CesiumBridge.attribution
    }

    /// Shows exactly the selected tiles, as one main-actor change with nothing
    /// in between.
    private func show(_ selection: Set<UInt64>) {
        assert(selection.allSatisfy { tiles[$0] != nil }, "Cesium selected a tile RealityKit has not built")
        guard selection != shownTiles else { return }
        for tileIdentifier in shownTiles where !selection.contains(tileIdentifier) {
            tiles[tileIdentifier]?.container.isEnabled = false
        }
        for tileIdentifier in selection where !shownTiles.contains(tileIdentifier) {
            tiles[tileIdentifier]?.container.isEnabled = true
        }
        shownTiles = selection
    }

    /// Builds a tile's entities for Cesium, which waits on
    /// `CesiumBridge.finishPreparingTile` before it may select the tile.
    private func prepare(tileIdentifier: UInt64, payloads: [CesiumPrimitivePayload]) {
        #if DEBUG
        if !loggedFirstPreparation {
            loggedFirstPreparation = true
            NSLog("Startup: preparing first terrain tile")
        }
        #endif
        // Cesium only receives the ID on success. Until then only session
        // shutdown can abandon this work, and the bridge settles it there.
        Task { [weak self] in
            var primitives: [Primitive] = []
            do {
                for payload in payloads {
                    guard self != nil else { return }
                    primitives.append(try await Self.makePrimitive(from: payload))
                }
            } catch {
                print("Google tile \(tileIdentifier) skipped: \(error)")
                CesiumBridge.finishPreparingTile(tileIdentifier, succeeded: false)
                return
            }
            guard let self else { return }
            let container = Entity()
            container.isEnabled = false
            for primitive in primitives {
                // Placed with the render frame current now, not when building
                // started: a rebase or a Jump To may have happened since.
                place(primitive)
                container.addChild(primitive.entity)
            }
            earthRoot.addChild(container)
            tiles[tileIdentifier] = Tile(container: container, primitives: primitives)
            CesiumBridge.finishPreparingTile(tileIdentifier, succeeded: true)
        }
    }

    private func remove(tileIdentifier: UInt64) {
        shownTiles.remove(tileIdentifier)
        tiles.removeValue(forKey: tileIdentifier)?.container.removeFromParent()
    }

    private func place(_ primitive: Primitive) {
        // primitive-local -> ECEF -> current render-local, in Double metres,
        // cast to Float only once composed.
        primitive.entity.transform = Transform(
            matrix: simd_float4x4(renderLocalFromEcef * primitive.ecefFromLocal)
        )
    }

    private static func makePrimitive(from payload: CesiumPrimitivePayload) async throws -> Primitive {
        // The bridge has already checked the shapes and that every index is in
        // range, and laid the buffers out as the arrays RealityKit takes.
        var descriptor = MeshDescriptor(name: "Google Photorealistic Tile")
        descriptor.positions = MeshBuffers.Positions(payload.positions.array())
        descriptor.textureCoordinates = MeshBuffers.TextureCoordinates(payload.textureCoordinates.array())
        descriptor.primitives = .triangles(payload.indices.array())

        // The async initialiser, because it does some of the work off the main
        // thread: about a fifth, measured on the headset. RealityKit sends the
        // rest back to the main queue itself. `MeshResource.generate(from:)`
        // does all of it there.
        let mesh = try await MeshResource(from: [descriptor])
        let texture = try await makeTexture(
            rgba8: payload.rgbaImage,
            width: payload.imageWidth,
            height: payload.imageHeight
        )
        var material = UnlitMaterial()
        material.color = .init(tint: .white, texture: .init(texture, sampler: sampler(for: payload)))
        material.faceCulling = payload.doubleSided ? .none : .back
        return Primitive(
            entity: ModelEntity(mesh: mesh, materials: [material]),
            material: material,
            ecefFromLocal: payload.ecefFromPrimitiveLocal
        )
    }

    /// Cesium's decoded RGBA8 texels, top row first, as a RealityKit texture.
    /// Internal so the regression test exercises the same upload as streaming.
    static func makeTexture(rgba8: Data, width: Int, height: Int) async throws -> TextureResource {
        try await TextureResource(
            image: .rgba8(rgba8, width: width, height: height, alpha: .last),
            options: TextureResource.CreateOptions(semantic: .color)
        )
    }

    /// The glTF sampler, set explicitly rather than trusting RealityKit's
    /// defaults. The numbers are glTF's, which are OpenGL's.
    private static func sampler(
        for payload: CesiumPrimitivePayload
    ) -> MaterialParameters.Texture.Sampler {
        var sampler = MaterialParameters.Texture.Sampler()
        sampler.modify { descriptor in
            descriptor.sAddressMode = addressMode(payload.samplerWrapS)
            descriptor.tAddressMode = addressMode(payload.samplerWrapT)
            (descriptor.minFilter, descriptor.mipFilter) = switch payload.samplerMinFilter {
            case 9728: (.nearest, .notMipmapped) // NEAREST
            case 9729: (.linear, .notMipmapped)  // LINEAR
            case 9984: (.nearest, .nearest)      // NEAREST_MIPMAP_NEAREST
            case 9985: (.linear, .nearest)       // LINEAR_MIPMAP_NEAREST
            case 9986: (.nearest, .linear)       // NEAREST_MIPMAP_LINEAR
            default: (.linear, .linear)          // LINEAR_MIPMAP_LINEAR, glTF's default
            }
            descriptor.magFilter = payload.samplerMagFilter == 9728 ? .nearest : .linear
        }
        return sampler
    }

    private static func addressMode(_ gltfWrapMode: Int) -> MTLSamplerAddressMode {
        switch gltfWrapMode {
        case 33071: .clampToEdge  // CLAMP_TO_EDGE
        case 33648: .mirrorRepeat // MIRRORED_REPEAT
        default: .repeat          // REPEAT
        }
    }
}

private extension Data {
    /// The bytes copied out as an array of whatever the bridge wrote them as.
    func array<Element>() -> [Element] {
        withUnsafeBytes { Array($0.bindMemory(to: Element.self)) }
    }
}
