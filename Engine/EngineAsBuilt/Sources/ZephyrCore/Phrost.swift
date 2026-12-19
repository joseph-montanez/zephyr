import Foundation
import SwiftSDL
import SwiftSDL_ttf

// =========================================================================
// MARK: - Sprite System
// =========================================================================

/// A hashable ID for sprites to use as a dictionary key
public struct SpriteID: Hashable, Sendable {
    public let id1: Int64
    public let id2: Int64
}

/// Represents a sprite's renderable state
public final class Sprite: @unchecked Sendable {
    public var id: SpriteID
    public var position: (Double, Double, Double)
    public var size: (Double, Double)
    public var color: (UInt8, UInt8, UInt8, UInt8) {
        didSet {
            let rgba = ColorRGBA(r: color.0, g: color.1, b: color.2, a: color.3)
            let light = rgba.displayAdjusted(forLightBackground: true)
            let dark = rgba.displayAdjusted(forLightBackground: false)
            self.adjustedColorLight = (light.r, light.g, light.b, light.a)
            self.adjustedColorDark = (dark.r, dark.g, dark.b, dark.a)
        }
    }
    public var adjustedColorLight: (UInt8, UInt8, UInt8, UInt8)
    public var adjustedColorDark: (UInt8, UInt8, UInt8, UInt8)
    public var texture: OpaquePointer? = nil
    public var ownsTexture: Bool = false
    /// True when `textureReleaser` drops one reference of a refcounted
    /// texture (GPUTextureRefCounter) instead of freeing it outright.
    /// Each refcounted owner must call the releaser on removal even
    /// when other sprites share the texture; unregistered textures use
    /// the single-owner transfer in `releaseOwnedTexture` instead.
    public var textureIsRefCounted: Bool = false
    public var rotate: (Double, Double, Double)
    public var shearX: Double
    public var speed: (Double, Double)
    public var scale: (Double, Double, Double)
    public var text: String?
    public var font: OpaquePointer?
    public var sourceRect: SDL_FRect? = nil
    public var clipPolygon: [Vector3]? = nil
    public var clipInverted: Bool = false
    public var clipBasePosition: (Double, Double)? = nil
    public var worldQuad: [Vector3]? = nil
    public var worldQuadBasePosition: (Double, Double)? = nil
    init(
        id: SpriteID,
        position: (Double, Double, Double),
        scale: (Double, Double, Double),
        size: (Double, Double),
        rotate: (Double, Double, Double),
        shearX: Double = 0,
        color: (UInt8, UInt8, UInt8, UInt8),
        speed: (Double, Double),
        texture: OpaquePointer? = nil,
        ownsTexture: Bool = false,
        text: String? = nil,
        font: OpaquePointer? = nil,
        sourceRect: SDL_FRect? = nil
    ) {
        self.id = id
        self.position = position
        self.color = color
        let rgba = ColorRGBA(r: color.0, g: color.1, b: color.2, a: color.3)
        let light = rgba.displayAdjusted(forLightBackground: true)
        let dark = rgba.displayAdjusted(forLightBackground: false)
        self.adjustedColorLight = (light.r, light.g, light.b, light.a)
        self.adjustedColorDark = (dark.r, dark.g, dark.b, dark.a)
        self.size = size
        self.texture = texture
        self.ownsTexture = ownsTexture
        self.rotate = rotate
        self.shearX = shearX
        self.speed = speed
        self.scale = scale
        self.text = text
        self.font = font
        self.sourceRect = sourceRect
    }
}

/// Manages all sprites for rendering
public final class SpriteManager: @unchecked Sendable {
    private var sprites: [SpriteID: Sprite] = [:]
    private var isSortNeeded = false
    private var renderList: [Sprite] = []
    public var textureReleaser: ((OpaquePointer) -> Void)?

    public init() {}

    private func releaseOwnedTexture(of sprite: Sprite) {
        guard sprite.ownsTexture, let tex = sprite.texture else { return }
        sprite.texture = nil
        sprite.ownsTexture = false
        if sprite.textureIsRefCounted {
            // Each refcounted owner holds its own reference; always
            // drop it, even when other sprites share the texture.
            sprite.textureIsRefCounted = false
            textureReleaser?(tex)
            return
        }
        let shared = sprites.values.contains { $0.id != sprite.id && $0.texture == tex }
        if shared {
            if let other = sprites.values.first(where: { $0.id != sprite.id && $0.texture == tex }) {
                other.ownsTexture = true
            }
            return
        }
        textureReleaser?(tex)
    }
    public func removeAllSprites() {
        var seen = Set<OpaquePointer>()
        for sprite in sprites.values where sprite.ownsTexture {
            if let tex = sprite.texture {
                // Refcounted textures drop one reference per owner;
                // unregistered textures are released once per pointer.
                if sprite.textureIsRefCounted || seen.insert(tex).inserted {
                    textureReleaser?(tex)
                }
            }
            sprite.texture = nil
            sprite.ownsTexture = false
            sprite.textureIsRefCounted = false
        }
        sprites.removeAll()
        renderList.removeAll()
        isSortNeeded = false
    }
    public func addSprite(
        id1: Int64, id2: Int64,
        position: (Double, Double, Double),
        scale: (Double, Double, Double) = (1, 1, 1),
        size: (Double, Double),
        rotation: (Double, Double, Double) = (0, 0, 0),
        color: (UInt8, UInt8, UInt8, UInt8) = (255, 255, 255, 255),
        speed: (Double, Double) = (0, 0),
        texture: OpaquePointer? = nil
    ) {
        let spriteID = SpriteID(id1: id1, id2: id2)
        if sprites[spriteID] != nil {
            // Sprite already exists; update it instead
            updateSprite(
                id: spriteID, position: position, scale: scale, size: size,
                rotation: rotation, color: color, speed: speed, texture: texture)
            return
        }
        let newSprite = Sprite(
            id: spriteID,
            position: position,
            scale: scale,
            size: size,
            rotate: rotation,
            color: color,
            speed: speed,
            texture: texture
        )
        sprites[spriteID] = newSprite
        renderList.append(newSprite)
        isSortNeeded = true
    }

    public func addRawSprite(_ sprite: Sprite) {
        if let old = sprites[sprite.id], old !== sprite {
            releaseOwnedTexture(of: old)
            renderList.removeAll(where: { $0.id == sprite.id })
        }
        sprites[sprite.id] = sprite
        renderList.append(sprite)
        isSortNeeded = true
    }

    public func removeSprite(id: SpriteID) {
        if let removed = sprites.removeValue(forKey: id) {
            releaseOwnedTexture(of: removed)
            renderList.removeAll(where: { $0.id == id })
            isSortNeeded = true
        }
    }

    public func removeSprite(_ id1: Int64, _ id2: Int64) {
        removeSprite(id: SpriteID(id1: id1, id2: id2))
    }

    public func getSprite(for id: SpriteID) -> Sprite? {
        return sprites[id]
    }

    public func getSprite(_ id1: Int64, _ id2: Int64) -> Sprite? {
        return sprites[SpriteID(id1: id1, id2: id2)]
    }

    public func updateSprite(
        id: SpriteID,
        position: (Double, Double, Double)? = nil,
        scale: (Double, Double, Double)? = nil,
        size: (Double, Double)? = nil,
        rotation: (Double, Double, Double)? = nil,
        color: (UInt8, UInt8, UInt8, UInt8)? = nil,
        speed: (Double, Double)? = nil,
        texture: OpaquePointer? = nil
    ) {
        guard let sprite = sprites[id] else { return }
        if let pos = position {
            if sprite.position.2 != pos.2 { isSortNeeded = true }
            sprite.position = pos
        }
        if let s = scale { sprite.scale = s }
        if let s = size { sprite.size = s }
        if let r = rotation { sprite.rotate = r }
        if let c = color { sprite.color = c }
        if let s = speed { sprite.speed = s }
        if let t = texture, t != sprite.texture {
            if sprite.ownsTexture { releaseOwnedTexture(of: sprite) }
            sprite.texture = t
            sprite.ownsTexture = false
        }
    }

    public func setTexture(for id: SpriteID, texture: OpaquePointer?) {
        guard let sprite = sprites[id] else { return }
        if sprite.texture == texture { return }
        if sprite.ownsTexture { releaseOwnedTexture(of: sprite) }
        sprite.texture = texture
        sprite.ownsTexture = false
    }

    public func setSourceRect(_ id: SpriteID, _ rect: (Float, Float, Float, Float)) {
        guard let sprite = sprites[id] else { return }
        if rect.2 <= 0 || rect.3 <= 0 {
            sprite.sourceRect = nil
        } else {
            sprite.sourceRect = SDL_FRect(x: rect.0, y: rect.1, w: rect.2, h: rect.3)
        }
    }

    /// Returns a sorted snapshot of sprites for rendering (z-order).
    public func getSpritesForRendering() -> [Sprite] {
        if isSortNeeded {
            renderList.sort(by: { $0.position.2 < $1.position.2 })
            isSortNeeded = false
        }
        return renderList
    }

    public var spriteCount: Int { sprites.count }
}

// =========================================================================
// MARK: - SDL C-Struct Sendable Conformances
// =========================================================================
// SDL_FPoint and SDL_FRect are imported C structs. Swift 6 does not
// implicitly mark them Sendable, so we provide retroactive conformances.
extension SDL_FPoint: @retroactive @unchecked Sendable {}
extension SDL_FRect: @retroactive @unchecked Sendable {}

// =========================================================================
// MARK: - Geometry System
// =========================================================================

public enum PrimitiveType: UInt32, Sendable {
    case point = 0
    case line = 1
    case rect = 2
    case fillRect = 3
    case points = 4
    case lines = 5
    case rects = 6
    case fillRects = 7
}

/// Represents a renderable primitive object
public final class RenderPrimitive: @unchecked Sendable {
    public struct GradientData: Sendable {
        public let color1: (UInt8, UInt8, UInt8, UInt8)
        public let color2: (UInt8, UInt8, UInt8, UInt8)
        public let angleCos: Double
        public let angleSin: Double
        public let minX: Double
        public let minY: Double
        public let diag: Double
        public init(color1: (UInt8, UInt8, UInt8, UInt8), color2: (UInt8, UInt8, UInt8, UInt8), angleCos: Double, angleSin: Double, minX: Double, minY: Double, diag: Double) {
            self.color1 = color1
            self.color2 = color2
            self.angleCos = angleCos
            self.angleSin = angleSin
            self.minX = minX
            self.minY = minY
            self.diag = diag
        }
    }

    public var id: SpriteID
    public var type: PrimitiveType
    public var z: Double
    public var color: (UInt8, UInt8, UInt8, UInt8) {
        didSet {
            self.sdlColor = SDL_FColor(
                r: Float(color.0) / 255.0,
                g: Float(color.1) / 255.0,
                b: Float(color.2) / 255.0,
                a: Float(color.3) / 255.0
            )
            let rgba = ColorRGBA(r: color.0, g: color.1, b: color.2, a: color.3)
            let light = rgba.displayAdjusted(forLightBackground: true)
            let dark = rgba.displayAdjusted(forLightBackground: false)
            self.adjustedColorLight = (light.r, light.g, light.b, light.a)
            self.adjustedColorDark = (dark.r, dark.g, dark.b, dark.a)
        }
    }
    /// Precomputed float color for SDL_Vertex / SDL_SetRenderDrawColor (avoids per-frame conversion).
    public var sdlColor: SDL_FColor
    public var adjustedColorLight: (UInt8, UInt8, UInt8, UInt8)
    public var adjustedColorDark: (UInt8, UInt8, UInt8, UInt8)
    public var isTrueColor: Bool = false {
        didSet {
            // Post-init source flag (PrimitiveSpec.addTo sets this after the
            // GeometryManager builders construct with the default): recompute
            // the light palette so known TrueColor white renders raw instead
            // of inverting. Gradients resolve separately; leave them alone.
            guard isTrueColor, gradientData == nil else { return }
            guard color.0 > 245 && color.1 > 245 && color.2 > 245 else { return }
            let rgba = ColorRGBA(r: color.0, g: color.1, b: color.2, a: color.3)
            let light = rgba.displayAdjusted(forLightBackground: true, isTrueColor: true)
            self.adjustedColorLight = (light.r, light.g, light.b, light.a)
        }
    }
    public var isScreenSpace: Bool
    public var lineWeight: Double = 0.0
    public var geomWidth: Double = 0.0
    public var segmentLineWeights: [Double] = []
    public var isHatchLine: Bool = false
    public var hatchSpacing: Double = 0.0
    public var isDimensionDefpoint: Bool = false
    public var gradientData: GradientData?
    /// Uses the live CAD viewport clear color verbatim. Background masks must
    /// bypass display-palette contrast adjustment or they become visible.
    public var usesViewportBackgroundColor: Bool = false
    /// Entity index (0-based, dense). 0 = no entity (default). Set during applySpecs
    /// so the vertex buffer builder can propagate it to each CADVertex.
    public var entityIndex: UInt32 = 0
    /// Explicit CAD draw order (from `DRAWORDER`). Used by batch coalescing
    /// as a barrier key so Front/Back tiers are never reordered across passes.
    public var drawOrder: Int = 0
    public var points: [SDL_FPoint] = []
    public var rects: [SDL_FRect] = []
    /// Rotated corners stored when a rect is converted to polygon after rotation.
    /// Used for bounding-box computation, hit-testing, and filled-polygon rendering.
    public var corners: [SDL_FPoint] = []
    /// Cached screen-space points (valid when cameraGenerationPoints == engine's _renderGeneration).
    public var cachedScreenPoints: [SDL_FPoint] = []
    /// Cached screen-space rects (valid when cameraGenerationRects == engine's _renderGeneration).
    public var cachedScreenRects: [SDL_FRect] = []
    /// Cached screen-space rotated corners (valid when cameraGenerationCorners == engine's _renderGeneration).
    public var cachedScreenCorners: [SDL_FPoint] = []
    /// Camera generation that produced each cache. Split per-cache so transforming
    /// one (e.g. points) never marks the others (rects/corners) as up to date.
    public var cameraGenerationPoints: Int = -1
    public var cameraGenerationRects: Int = -1
    public var cameraGenerationCorners: Int = -1
    /// World-space bounding box (nil until computed, nil for screen-space primitives).
    public var worldMinX: Double?
    public var worldMinY: Double?
    public var worldMaxX: Double?
    public var worldMaxY: Double?

    /// Compute world-space AABB from render-local points/rects/corners.
    func computeWorldBounds(renderOrigin: CADRenderOrigin = .zero) {
        guard !isScreenSpace else { return }
        var minX = Double.infinity
        var minY = Double.infinity
        var maxX = -Double.infinity
        var maxY = -Double.infinity
        var hasData = false

        for p in points {
            minX = Swift.min(minX, renderOrigin.worldX(p.x))
            maxX = Swift.max(maxX, renderOrigin.worldX(p.x))
            minY = Swift.min(minY, renderOrigin.worldY(p.y))
            maxY = Swift.max(maxY, renderOrigin.worldY(p.y))
            hasData = true
        }
        for r in rects {
            minX = Swift.min(minX, renderOrigin.worldX(r.x))
            maxX = Swift.max(maxX, renderOrigin.worldX(r.x + r.w))
            minY = Swift.min(minY, renderOrigin.worldY(r.y))
            maxY = Swift.max(maxY, renderOrigin.worldY(r.y + r.h))
            hasData = true
        }
        for c in corners {
            minX = Swift.min(minX, renderOrigin.worldX(c.x))
            maxX = Swift.max(maxX, renderOrigin.worldX(c.x))
            minY = Swift.min(minY, renderOrigin.worldY(c.y))
            maxY = Swift.max(maxY, renderOrigin.worldY(c.y))
            hasData = true
        }

        if hasData {
            worldMinX = minX
            worldMinY = minY
            worldMaxX = maxX
            worldMaxY = maxY
        }
    }

    init(
        id: SpriteID, type: PrimitiveType, z: Double,
        color: (r: UInt8, g: UInt8, b: UInt8, a: UInt8),
        isScreenSpace: Bool,
        gradientData: GradientData? = nil,
        isTrueColor: Bool = false
    ) {
        self.id = id
        self.type = type
        self.z = z
        self.color = color
        self.sdlColor = SDL_FColor(
            r: Float(color.r) / 255.0,
            g: Float(color.g) / 255.0,
            b: Float(color.b) / 255.0,
            a: Float(color.a) / 255.0
        )
        let rgba = ColorRGBA(r: color.r, g: color.g, b: color.b, a: color.a)
        let light = rgba.displayAdjusted(forLightBackground: true, isTrueColor: isTrueColor)
        let dark = rgba.displayAdjusted(forLightBackground: false, isTrueColor: isTrueColor)
        self.adjustedColorLight = (light.r, light.g, light.b, light.a)
        self.adjustedColorDark = (dark.r, dark.g, dark.b, dark.a)
        self.isScreenSpace = isScreenSpace
        self.gradientData = gradientData
        self.isTrueColor = isTrueColor || gradientData != nil
    }

    /// Single-snapshot constructor for the tessellation gather.
    ///
    /// Reads every tessellation-relevant field in one straight-line call so
    /// the gather loop pays one call-site per primitive instead of ~14
    /// cross-object property accesses plus two capturing closures.
    /// Color/gradient resolution inputs come precomputed from manager state
    /// hoisted out of the loop by the caller.
    @inline(__always)
    public func makeTessInput(
        displayColor: (UInt8, UInt8, UInt8, UInt8),
        gradientData: GradientData?,
        pointStyle: Int,
        pointSize: Double
    ) -> TessInput {
        TessInput(
            type: type,
            points: points,
            rects: rects,
            corners: corners,
            color: displayColor,
            lineWeight: lineWeight,
            geomWidth: geomWidth,
            segmentLineWeights: segmentLineWeights,
            entityIndex: entityIndex,
            isHatchLine: isHatchLine,
            hatchSpacing: hatchSpacing,
            gradientData: gradientData,
            pointStyle: pointStyle,
            pointSize: pointSize,
            isDimensionDefpoint: isDimensionDefpoint,
            sortZ: z,
            isBackgroundMask: usesViewportBackgroundColor,
            drawOrder: drawOrder
        )
    }

    /// Gradient adjustment shared by the gather. Pure function of hoisted
    /// manager state: nil stays nil, and with auto-contrast off the gradient
    /// passes through untouched (no per-primitive `ColorRGBA` work).
    @inline(__always)
    public static func adjustedGradient(
        _ gradient: GradientData?,
        autoContrastTrueColor: Bool,
        useLightDisplayPalette: Bool
    ) -> GradientData? {
        guard let gradient else { return nil }
        if !autoContrastTrueColor {
            return gradient
        }
        let color1 = ColorRGBA(
            r: gradient.color1.0, g: gradient.color1.1,
            b: gradient.color1.2, a: gradient.color1.3
        ).displayAdjusted(forLightBackground: useLightDisplayPalette)
        let color2 = ColorRGBA(
            r: gradient.color2.0, g: gradient.color2.1,
            b: gradient.color2.2, a: gradient.color2.3
        ).displayAdjusted(forLightBackground: useLightDisplayPalette)
        return GradientData(
            color1: (color1.r, color1.g, color1.b, color1.a),
            color2: (color2.r, color2.g, color2.b, color2.a),
            angleCos: gradient.angleCos,
            angleSin: gradient.angleSin,
            minX: gradient.minX,
            minY: gradient.minY,
            diag: gradient.diag)
    }
}

/// Manages all non-sprite renderable geometry
public final class GeometryManager: @unchecked Sendable {
    private var primitives: [SpriteID: RenderPrimitive] = [:]
    private var isSortNeeded = false
    private var renderList: [RenderPrimitive] = []
    private var nextGeomID1: Int64 = 1
    /// Incremented on any mutation (add/remove/clear). Used for render cache invalidation.
    public internal(set) var mutationGeneration: Int = 0
    /// Maps entity index (UInt32) → entity handle (UUID). Built during applySpecs.
    /// entityIndex 0 = background/no-entity. Valid indices are >= 1.
    public var entityIndexToHandle: [UInt32: UUID] = [:]
    /// Maps entity handle (UUID) → entity index (UInt32).
    public var handleToEntityIndex: [UUID: UInt32] = [:]
    public var renderOrigin: CADRenderOrigin = .zero
    public var autoContrastTrueColor: Bool = true
    /// Point glyph style/size (PDMODE/PDSIZE), synced from the snapshot on
    /// every apply. Read by the tessellation gather for `.point` inputs.
    public var pointDisplayMode: Int = 0
    public var pointDisplaySize: Double = 0

    // MARK: Spatial Grid (lazy-built when primitive count exceeds threshold)
    private static let spatialGridThreshold: Int = 4_000
    /// Flattened grid: cellIndex = cy * gridCols + cx → list of indices into renderList
    private var spatialGrid: [[Int]] = []
    private var gridCols: Int = 0
    private var gridRows: Int = 0
    private var gridOriginX: Double = 0
    private var gridOriginY: Double = 0
    private var gridCellSize: Double = 1000.0
    private var gridBuilt: Bool = false
    /// Reusable boolean array for dedup in visiblePrimitiveIndices. Allocated once,
    /// resized when renderList grows. Reset after each query via the result list.
    private var gridSeen: [Bool] = []
    /// Reusable integer array for epoch-based dedup in visiblePrimitiveIndices.
    private var gridSeenEpochs: [Int] = []
    private var currentQueryEpoch: Int = 0
    private var cachedElemEstimate: (mutationGen: Int, usingAA: Bool, gpuStrokes: Bool, pointStyle: Int, count: Int)? = nil

    /// Build spatial grid for fast viewport culling. O(n) — call after regeneration.
    /// Only built when primitiveCount >= threshold.
    /// Must be called after renderList is sorted (call getPrimitivesForRendering first).
    public func buildSpatialGridIfNeeded() {
        let perfStart = DispatchTime.now().uptimeNanoseconds
        guard primitives.count >= Self.spatialGridThreshold else {
            gridBuilt = false
            return
        }

        // Rebuild renderList from dictionary if dirty (sync with getPrimitivesForRendering)
        if isSortNeeded {
            renderList = Array(primitives.values)
            renderList.sort(by: { $0.z < $1.z })
            isSortNeeded = false
        }

        // Find world bounds
        var minX = Double.infinity
        var maxX = -Double.infinity
        var minY = Double.infinity
        var maxY = -Double.infinity
        var hasBounds = false
        for p in renderList {
            guard let mx = p.worldMinX, let my = p.worldMinY,
                let Mx = p.worldMaxX, let My = p.worldMaxY
            else { continue }
            minX = Swift.min(minX, mx)
            maxX = Swift.max(maxX, Mx)
            minY = Swift.min(minY, my)
            maxY = Swift.max(maxY, My)
            hasBounds = true
        }
        guard hasBounds else {
            gridBuilt = false
            return
        }

        // Auto-size grid: aim for ~500 primitives per cell.
        // Floor the cell size relative to the drawing extent so cells never get
        // pathologically small at large world coordinates (where Float vertex
        // quantization could otherwise rival a single cell and mis-file geometry).
        let area = (maxX - minX) * (maxY - minY)
        let cellsTarget = Double(primitives.count) / 500.0
        let span = Swift.max(maxX - minX, maxY - minY)
        let minCell = Swift.max(1.0, span * 1e-5)
        if area > 0 && cellsTarget > 1 {
            gridCellSize = Swift.max(minCell, sqrt(area / cellsTarget))
        } else {
            gridCellSize = Swift.max(minCell, 1000.0)
        }

        // Cap grid resolution to prevent memory explosion if primitives have a huge/pathological coordinate span.
        let maxGridSize = 2048
        let spanX = maxX - minX
        let spanY = maxY - minY
        if spanX / gridCellSize > Double(maxGridSize) {
            gridCellSize = spanX / Double(maxGridSize)
        }
        if spanY / gridCellSize > Double(maxGridSize) {
            gridCellSize = spanY / Double(maxGridSize)
        }

        gridCols = max(1, Int(spanX / gridCellSize) + 1)
        gridRows = max(1, Int(spanY / gridCellSize) + 1)
        gridOriginX = minX
        gridOriginY = minY

        let cellCount = gridCols * gridRows
        spatialGrid = Array(repeating: [], count: cellCount)

        // Pad each primitive's AABB by one cell so a vertex sitting exactly on a
        // cell boundary is filed in both neighbouring cells. Combined with Double
        // bounds, this makes boundary rounding irrelevant at any coordinate scale.
        for (i, p) in renderList.enumerated() {
            guard let mx = p.worldMinX, let my = p.worldMinY,
                let Mx = p.worldMaxX, let My = p.worldMaxY
            else { continue }
            // No padding! Just the exact cells it touches.
            let cx1 = max(0, Int((mx - gridOriginX) / gridCellSize))
            let cy1 = max(0, Int((my - gridOriginY) / gridCellSize))
            let cx2 = min(gridCols - 1, Int((Mx - gridOriginX) / gridCellSize))
            let cy2 = min(gridRows - 1, Int((My - gridOriginY) / gridCellSize))
            for cy in cy1...cy2 {
                for cx in cx1...cx2 {
                    spatialGrid[cy * gridCols + cx].append(i)
                }
            }
        }
        gridBuilt = true
        let gridMs = Double(DispatchTime.now().uptimeNanoseconds &- perfStart) / 1_000_000.0
        print("[ZoomPerf] grid buildMs=\(String(format: "%.2f", gridMs)) primitives=\(primitives.count) cells=\(gridCols)x\(gridRows) gridUsed=1")
    }

    /// Invalidate spatial grid. Call after direct primitive moves.
    /// The next viewport query rebuilds it lazily (one O(n) build) instead
    /// of falling back to full scans until the next regeneration.
    public func invalidateGrid() {
        gridBuilt = false
        gridSeen.removeAll()
    }

    /// Outcome of an in-place payload swap (`replacePayloadInPlace`).
    public enum PayloadSwapResult: Sendable, Equatable {
        /// Swapped; the new bounds still touch only cells the primitive was
        /// already filed in (or no grid is built), so the grid stays valid.
        case swapped
        /// Swapped, but the new bounds reach cells the primitive was not
        /// filed in. The caller must invalidate the grid.
        case swappedBeyondFiledCells
        /// No primitive with that ID exists.
        case missing
    }

    private static func samePoints(_ a: [SDL_FPoint], _ b: [SDL_FPoint]) -> Bool {
        guard a.count == b.count else { return false }
        for i in 0..<a.count {
            if a[i].x.bitPattern != b[i].x.bitPattern || a[i].y.bitPattern != b[i].y.bitPattern {
                return false
            }
        }
        return true
    }

    private static func sameRects(_ a: [SDL_FRect], _ b: [SDL_FRect]) -> Bool {
        guard a.count == b.count else { return false }
        for i in 0..<a.count {
            if a[i].x.bitPattern != b[i].x.bitPattern
                || a[i].y.bitPattern != b[i].y.bitPattern
                || a[i].w.bitPattern != b[i].w.bitPattern
                || a[i].h.bitPattern != b[i].h.bitPattern
            {
                return false
            }
        }
        return true
    }

    /// Grid cell range an AABB is filed under, mirroring the filing math in
    /// `buildSpatialGridIfNeeded`. Nil when no grid is built.
    private func gridCellRange(
        minX: Double, minY: Double, maxX: Double, maxY: Double
    ) -> (cx1: Int, cy1: Int, cx2: Int, cy2: Int)? {
        guard gridBuilt, gridCellSize > 0 else { return nil }
        return (
            cx1: max(0, Int((minX - gridOriginX) / gridCellSize)),
            cy1: max(0, Int((minY - gridOriginY) / gridCellSize)),
            cx2: min(gridCols - 1, Int((maxX - gridOriginX) / gridCellSize)),
            cy2: min(gridRows - 1, Int((maxY - gridOriginY) / gridCellSize)))
    }

    /// Replace a primitive's geometry payload in place, preserving its ID,
    /// z, style, and render-list position. The caller guarantees the new
    /// payload matches the existing primitive's type and style; only the
    /// point/rect/corner arrays change. Refinement pushes chords toward
    /// the true curve, so bounds can grow: when growth reaches grid cells
    /// the primitive was not filed in, the result says so and the caller
    /// invalidates the grid rather than risk viewport-edge clipping.
    @discardableResult
    public func replacePayloadInPlace(
        id: SpriteID,
        points: [SDL_FPoint],
        rects: [SDL_FRect],
        corners: [SDL_FPoint]
    ) -> PayloadSwapResult {
        guard let prim = primitives[id] else { return .missing }
        if Self.samePoints(prim.points, points),
           Self.sameRects(prim.rects, rects),
           Self.samePoints(prim.corners, corners)
        {
            return .swapped
        }
        let oldRange: (cx1: Int, cy1: Int, cx2: Int, cy2: Int)?
        if let minX = prim.worldMinX, let minY = prim.worldMinY,
           let maxX = prim.worldMaxX, let maxY = prim.worldMaxY {
            oldRange = gridCellRange(minX: minX, minY: minY, maxX: maxX, maxY: maxY)
        } else {
            oldRange = nil
        }
        prim.points = points
        prim.rects = rects
        prim.corners = corners
        prim.cameraGenerationPoints = -1
        prim.cameraGenerationRects = -1
        prim.cameraGenerationCorners = -1
        prim.worldMinX = nil
        prim.worldMinY = nil
        prim.worldMaxX = nil
        prim.worldMaxY = nil
        prim.computeWorldBounds(renderOrigin: renderOrigin)
        mutationGeneration += 1

        guard gridBuilt else { return .swapped }
        // Unfiled before (no bounds) but bounded now: grid queries would
        // miss it entirely, so force a rebuild. Bounded before and after:
        // valid only while the new range stays inside the filed range.
        guard let old = oldRange else {
            return prim.worldMinX == nil ? .swapped : .swappedBeyondFiledCells
        }
        guard let minX = prim.worldMinX, let minY = prim.worldMinY,
              let maxX = prim.worldMaxX, let maxY = prim.worldMaxY,
              let new = gridCellRange(minX: minX, minY: minY, maxX: maxX, maxY: maxY)
        else { return .swapped }
        let contained = new.cx1 >= old.cx1 && new.cy1 >= old.cy1
            && new.cx2 <= old.cx2 && new.cy2 <= old.cy2
        return contained ? .swapped : .swappedBeyondFiledCells
    }

    /// Returns indices into renderList for primitives potentially visible in the given world-space AABB.
    /// Uses spatial grid if built, rebuilding it lazily when invalidated;
    /// returns nil only when no grid applies (below threshold or no bounds),
    /// in which case the caller falls back to full iteration.
    /// Includes a 1-cell safety margin (sufficient since grid building no longer over-pads).
    public func visiblePrimitiveIndices(
        inWorldRect minX: Double, minY: Double,
        maxX: Double, maxY: Double
    ) -> [Int]? {
        if !gridBuilt {
            buildSpatialGridIfNeeded()
        }
        guard gridBuilt else { return nil }
        
        // 1 cell margin is sufficient since primitives are filed exactly into the cells they touch.
        let cx1 = max(0, Int((minX - gridOriginX) / gridCellSize) - 1)
        let cy1 = max(0, Int((minY - gridOriginY) / gridCellSize) - 1)
        let cx2 = min(gridCols - 1, Int((maxX - gridOriginX) / gridCellSize) + 1)
        let cy2 = min(gridRows - 1, Int((maxY - gridOriginY) / gridCellSize) + 1)
        
        guard cx1 <= cx2, cy1 <= cy2 else { return [] }

        // Epoch-based deduplication: O(1) clear.
        currentQueryEpoch &+= 1
        if currentQueryEpoch == Int.max {
            // Extremely rare wrap-around: reset the array
            gridSeenEpochs = [Int](repeating: 0, count: renderList.count)
            currentQueryEpoch = 1
        } else if gridSeenEpochs.count < renderList.count {
            // Resize if renderList grew (pad with 0s)
            let diff = renderList.count - gridSeenEpochs.count
            for _ in 0..<diff {
                gridSeenEpochs.append(0)
            }
        }

        var result: [Int] = []
        // Pre-allocate a reasonable capacity to avoid geometric resizing in the tight loop.
        // Estimate based on the area being queried vs total area.
        result.reserveCapacity(Swift.min(renderList.count, 4000))
        
        // Hoist the epoch variable for faster local register access
        let epoch = currentQueryEpoch
        
        // Unsafe pointers for absolute maximum speed in the innermost loop
        gridSeenEpochs.withUnsafeMutableBufferPointer { seenPtr in
            for cy in cy1...cy2 {
                let rowOffset = cy * gridCols
                for cx in cx1...cx2 {
                    let cellList = spatialGrid[rowOffset + cx]
                    cellList.withUnsafeBufferPointer { cellPtr in
                        for idx in cellPtr {
                            // If the primitive hasn't been seen in THIS query epoch...
                            if seenPtr[idx] != epoch {
                                seenPtr[idx] = epoch // Mark as seen
                                result.append(idx)
                            }
                        }
                    }
                }
            }
        }
        
        if result.count > 1 {
            result.sort()
        }

        // No cleanup loop needed! The epoch counter handles it.
        return result
    }

    public init() {}

    private func nextID() -> SpriteID {
        let id = SpriteID(id1: nextGeomID1, id2: 0)
        nextGeomID1 &+= 1
        return id
    }

    private func addPrimitive(_ primitive: RenderPrimitive) {
        primitive.computeWorldBounds(renderOrigin: renderOrigin)
        primitives[primitive.id] = primitive
        isSortNeeded = true
        mutationGeneration &+= 1
    }

    public func removePrimitive(id: SpriteID) {
        primitives.removeValue(forKey: id)
        isSortNeeded = true
        mutationGeneration &+= 1
    }

    /// Clear all primitives atomically. O(1). Use instead of individual removePrimitive calls.
    public func clearAll() {
        primitives.removeAll()
        renderList.removeAll()
        isSortNeeded = false
        gridBuilt = false
        gridSeen.removeAll()
        entityIndexToHandle.removeAll()
        handleToEntityIndex.removeAll()
        mutationGeneration &+= 1
    }

    public func setPrimitiveColor(id: SpriteID, color: (UInt8, UInt8, UInt8, UInt8)) {
        primitives[id]?.color = color
        // Recoloring changes gather output (display color), so it must
        // invalidate the render caches like every other mutation. Every other
        // writer bumps; this one previously did not.
        mutationGeneration &+= 1
    }

    // --- Convenience methods for direct Swift API ---

    @discardableResult
    public func addPoint(
        x: Float, y: Float, z: Double = 0,
        color: (UInt8, UInt8, UInt8, UInt8) = (255, 255, 255, 255),
        isScreenSpace: Bool = false
    ) -> SpriteID {
        let id = nextID()
        let primitive = RenderPrimitive(
            id: id, type: .point, z: z, color: color, isScreenSpace: isScreenSpace)
        primitive.points = [SDL_FPoint(x: x, y: y)]
        addPrimitive(primitive)
        return id
    }

    @discardableResult
    public func addLine(
        x1: Float, y1: Float, x2: Float, y2: Float, z: Double = 0,
        color: (UInt8, UInt8, UInt8, UInt8) = (255, 255, 255, 255),
        isScreenSpace: Bool = false
    ) -> SpriteID {
        let id = nextID()
        let primitive = RenderPrimitive(
            id: id, type: .line, z: z, color: color, isScreenSpace: isScreenSpace)
        primitive.points = [
            SDL_FPoint(x: x1, y: y1),
            SDL_FPoint(x: x2, y: y2),
        ]
        addPrimitive(primitive)
        return id
    }

    @discardableResult
    public func addRect(
        x: Float, y: Float, w: Float, h: Float, z: Double = 0,
        color: (UInt8, UInt8, UInt8, UInt8) = (255, 255, 255, 255),
        isScreenSpace: Bool = false
    ) -> SpriteID {
        let id = nextID()
        let primitive = RenderPrimitive(
            id: id, type: .rect, z: z, color: color, isScreenSpace: isScreenSpace)
        primitive.rects = [SDL_FRect(x: x, y: y, w: w, h: h)]
        addPrimitive(primitive)
        return id
    }

    @discardableResult
    public func addFillRect(
        x: Float, y: Float, w: Float, h: Float, z: Double = 0,
        color: (UInt8, UInt8, UInt8, UInt8) = (255, 255, 255, 255),
        isScreenSpace: Bool = false
    ) -> SpriteID {
        let id = nextID()
        let primitive = RenderPrimitive(
            id: id, type: .fillRect, z: z, color: color, isScreenSpace: isScreenSpace)
        primitive.rects = [SDL_FRect(x: x, y: y, w: w, h: h)]
        addPrimitive(primitive)
        return id
    }

    /// Create a filled polygon from 4 world-space corners (for rotated rects).
    @discardableResult
    public func addFillCorners(
        _ corners: [SDL_FPoint], z: Double = 0,
        color: (UInt8, UInt8, UInt8, UInt8) = (255, 255, 255, 255),
        isScreenSpace: Bool = false,
        gradientData: RenderPrimitive.GradientData? = nil
    ) -> SpriteID {
        let id = nextID()
        let primitive = RenderPrimitive(
            id: id, type: .fillRect, z: z, color: color, isScreenSpace: isScreenSpace, gradientData: gradientData)
        primitive.corners = corners
        // Also set points so the renderer can pick up the polygon
        addPrimitive(primitive)
        return id
    }

    @discardableResult
    public func addPoints(
        _ pts: [SDL_FPoint], z: Double = 0,
        color: (UInt8, UInt8, UInt8, UInt8) = (255, 255, 255, 255),
        isScreenSpace: Bool = false
    ) -> SpriteID {
        let id = nextID()
        let primitive = RenderPrimitive(
            id: id, type: .points, z: z, color: color, isScreenSpace: isScreenSpace)
        primitive.points = pts
        addPrimitive(primitive)
        return id
    }

    @discardableResult
    public func addLines(
        _ pts: [SDL_FPoint], z: Double = 0,
        color: (UInt8, UInt8, UInt8, UInt8) = (255, 255, 255, 255),
        isScreenSpace: Bool = false
    ) -> SpriteID {
        let id = nextID()
        let primitive = RenderPrimitive(
            id: id, type: .lines, z: z, color: color, isScreenSpace: isScreenSpace)
        primitive.points = pts
        addPrimitive(primitive)
        return id
    }

    public func getPrimitivesForRendering() -> [RenderPrimitive] {
        if isSortNeeded {
            renderList = Array(primitives.values)
            renderList.sort(by: { $0.z < $1.z })
            isSortNeeded = false
        }
        return renderList
    }

    /// Lookup a primitive by its renderList index (returned by visiblePrimitiveIndices).
    public func getPrimitive(at index: Int) -> RenderPrimitive? {
        guard index >= 0 && index < renderList.count else { return nil }
        return renderList[index]
    }

    /// Accurate full-drawing GPU element count (vertices + stroke instances),
    /// cached per (mutationGeneration, usingAA, gpuStrokes, pointDisplayMode).
    public func estimatedGPUElemCount(usingAA antiAlias: Bool, gpuStrokes: Bool) -> Int {
        let mutGen = mutationGeneration
        let ptMode = pointDisplayMode
        if let cached = cachedElemEstimate,
           cached.mutationGen == mutGen,
           cached.usingAA == antiAlias,
           cached.gpuStrokes == gpuStrokes,
           cached.pointStyle == ptMode
        {
            return cached.count
        }
        let list = getPrimitivesForRendering()
        let base = ptMode % 32
        let extra = ptMode - base
        let pointSegs: Int = {
            if ptMode == 1 { return 0 }
            if base == 0 { return 1 }
            var segs = 0
            switch base {
            case 2, 3: segs += 2
            case 4: segs += 1
            default: break
            }
            if extra == 32 || extra == 96 { segs += 24 }
            if extra == 64 || extra == 96 { segs += 4 }
            return segs
        }()

        var count = 0
        for p in list {
            let ptCount = p.points.count
            switch p.type {
            case .point, .points:
                if ptMode == 1 { continue }
                if base == 0 {
                    count += gpuStrokes ? ptCount : ptCount * 6
                } else {
                    count += gpuStrokes ? ptCount * pointSegs : ptCount * pointSegs * 6
                }
            case .line, .lines:
                let segs = max(0, ptCount - 1)
                if gpuStrokes && p.segmentLineWeights.isEmpty && p.geomWidth <= 0.0 {
                    count += segs
                } else if !p.segmentLineWeights.isEmpty || p.lineWeight > 0.25 || p.geomWidth > 0.0 || antiAlias {
                    count += segs * 6
                } else {
                    count += segs * 2
                }
            case .rect, .rects:
                if gpuStrokes {
                    count += max(p.rects.count * 4, p.corners.count >= 4 ? 4 : 0)
                } else {
                    count += max(p.corners.count, p.rects.count * 8)
                }
            case .fillRect, .fillRects:
                count += max(p.corners.count, p.rects.count * 6)
            }
        }
        cachedElemEstimate = (mutGen, antiAlias, gpuStrokes, ptMode, count)
        return count
    }

    /// Estimate the total vertex count across renderList for capacity pre-allocation.
    /// Rough heuristic: ~6 vertices per point for thick/AA lines, 2 for thin lines.
    public func estimatedVertexCount(usingAA antiAlias: Bool) -> Int {
        var count = 0
        for p in renderList {
            let ptCount = p.points.count
            switch p.type {
            case .point, .points:
                count += ptCount * 6
            case .line, .lines:
                if p.lineWeight > 0.25 || p.geomWidth > 0.0 || antiAlias {
                    count += max(0, ptCount - 1) * 6
                } else {
                    count += max(0, ptCount - 1) * 2
                }
            case .rect, .rects, .fillRect, .fillRects:
                count += max(p.corners.count, p.rects.count * 6)
            }
        }
        return count
    }

    /// Lookup a primitive by its ID (for direct manipulation during drag).
    public func getPrimitive(id: SpriteID) -> RenderPrimitive? {
        return primitives[id]
    }

    public var primitiveCount: Int { primitives.count }

    // MARK: - Tessellation gather (engine-free core)

    /// Copies the grid-query result into value-type `TessInput` structs so the
    /// tessellator can run off the main actor without touching live primitives.
    ///
    /// Engine-free core of `EngineRenderer.gatherTessInputs`: the renderer
    /// wrapper only adds the per-context memo (`TessGatherCache`). Living here
    /// keeps the hot loop testable and benchable without an engine or GPU.
    ///
    /// Manager-level inputs (`autoContrastTrueColor`, `pointDisplayMode`,
    /// `pointDisplaySize`) are hoisted into locals once — the previous shape
    /// re-read them per primitive through capturing closures. The grid path
    /// iterates `renderList` through a single retained buffer instead of one
    /// bounds-checked subscript plus optional unwrap per index.
    public func gatherTessInputs(
        region: (minX: Double, minY: Double, maxX: Double, maxY: Double)?,
        useLightDisplayPalette: Bool,
        viewportBackground: (UInt8, UInt8, UInt8, UInt8)
    ) -> (inputs: [TessInput], usedGrid: Bool) {
        let autoContrast = autoContrastTrueColor
        let pointStyle = pointDisplayMode
        let pointSize = pointDisplaySize
        let light = useLightDisplayPalette
        let background = viewportBackground

        @inline(__always)
        func snapshot(_ p: RenderPrimitive) -> TessInput {
            let color: (UInt8, UInt8, UInt8, UInt8)
            if p.usesViewportBackgroundColor {
                color = background
            } else if !autoContrast && p.isTrueColor {
                color = p.color
            } else {
                color = light ? p.adjustedColorLight : p.adjustedColorDark
            }
            return p.makeTessInput(
                displayColor: color,
                gradientData: RenderPrimitive.adjustedGradient(
                    p.gradientData,
                    autoContrastTrueColor: autoContrast,
                    useLightDisplayPalette: light),
                pointStyle: pointStyle,
                pointSize: pointSize)
        }

        if let region,
           let indices = visiblePrimitiveIndices(
            inWorldRect: region.minX, minY: region.minY,
            maxX: region.maxX, maxY: region.maxY)
        {
            var inputs: [TessInput] = []
            inputs.reserveCapacity(indices.count)
            renderList.withUnsafeBufferPointer { buffer in
                for idx in indices {
                    guard idx >= 0 && idx < buffer.count,
                          let base = buffer.baseAddress
                    else { continue }
                    inputs.append(snapshot((base + idx).pointee))
                }
            }
            return (inputs, true)
        } else {
            let primitives = getPrimitivesForRendering()
            var inputs: [TessInput] = []
            inputs.reserveCapacity(primitives.count)
            for p in primitives {
                inputs.append(snapshot(p))
            }
            return (inputs, false)
        }
    }
}

/// Main-thread memo for the tessellation gather.
///
/// Pan/zoom relaunches vertex builds against new regions while the document
/// is unchanged; inputs are zoom-independent, so a gather whose region covers
/// the requested one can be reused verbatim. The key covers everything the
/// gather consumes: mutation generation and primitive count (any geometry
/// mutation must bump `mutationGeneration` — the established render-cache
/// contract), the display scalars, and the covering region. `TessInput`
/// arrays are copy-on-write and only read downstream, so sharing the cached
/// buffer with an in-flight detached build is sound.
public struct TessGatherCache: Sendable {
    private var inputs: [TessInput] = []
    private var hasEntry = false
    private var coversAll = false
    private var regionMinX: Double = 0
    private var regionMinY: Double = 0
    private var regionMaxX: Double = 0
    private var regionMaxY: Double = 0
    private var mutationGen: Int = -1
    private var primitiveCount: Int = -1
    private var useLight: Bool = false
    private var autoContrast: Bool = true
    private var pointStyle: Int = 0
    private var pointSize: Double = 0
    private var background: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 255)
    private var usedGrid: Bool = false

    public init() {}

    public func lookup(
        region: (minX: Double, minY: Double, maxX: Double, maxY: Double)?,
        mutationGen: Int,
        primitiveCount: Int,
        useLightDisplayPalette: Bool,
        autoContrastTrueColor: Bool,
        pointStyle: Int,
        pointSize: Double,
        viewportBackground: (UInt8, UInt8, UInt8, UInt8)
    ) -> (inputs: [TessInput], usedGrid: Bool)? {
        guard hasEntry,
              mutationGen == self.mutationGen,
              primitiveCount == self.primitiveCount,
              useLightDisplayPalette == self.useLight,
              autoContrastTrueColor == self.autoContrast,
              pointStyle == self.pointStyle,
              pointSize == self.pointSize,
              viewportBackground == self.background
        else { return nil }
        if coversAll {
            return (inputs, usedGrid)
        }
        guard let region,
              region.minX >= regionMinX, region.minY >= regionMinY,
              region.maxX <= regionMaxX, region.maxY <= regionMaxY
        else { return nil }
        return (inputs, usedGrid)
    }

    public mutating func store(
        inputs: [TessInput],
        region: (minX: Double, minY: Double, maxX: Double, maxY: Double)?,
        mutationGen: Int,
        primitiveCount: Int,
        useLightDisplayPalette: Bool,
        autoContrastTrueColor: Bool,
        pointStyle: Int,
        pointSize: Double,
        viewportBackground: (UInt8, UInt8, UInt8, UInt8),
        usedGrid: Bool
    ) {
        self.inputs = inputs
        self.hasEntry = true
        if let region {
            self.coversAll = false
            self.regionMinX = region.minX
            self.regionMinY = region.minY
            self.regionMaxX = region.maxX
            self.regionMaxY = region.maxY
        } else {
            self.coversAll = true
            self.regionMinX = 0
            self.regionMinY = 0
            self.regionMaxX = 0
            self.regionMaxY = 0
        }
        self.mutationGen = mutationGen
        self.primitiveCount = primitiveCount
        self.useLight = useLightDisplayPalette
        self.autoContrast = autoContrastTrueColor
        self.pointStyle = pointStyle
        self.pointSize = pointSize
        self.background = viewportBackground
        self.usedGrid = usedGrid
    }

    public mutating func invalidate() {
        hasEntry = false
        coversAll = false
        inputs = []
    }
}
