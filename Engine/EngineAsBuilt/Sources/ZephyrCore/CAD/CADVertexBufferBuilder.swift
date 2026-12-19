import Foundation

// =========================================================================
// MARK: - CADVertexBufferBuilder
//
// Builds GPU vertex and instance-data (UV) buffers from render primitives.
// Operates lock-free: the builder produces VertexBuildResult values that
// are atomically swapped into the EngineRenderer. Supports cancellation
// via a pending-slot pattern so async builds can be safely abandoned.
import SwiftSDL

// =========================================================================
// MARK: - Tessellation Input / Output Types
// =========================================================================

/// One SDF glyph quad in renderOrigin-local coordinates, produced by the
/// Step 3 main-actor pre-pass. Corners are in text-local order: `c0`/`c1`
/// on the cell-bottom edge (larger local Y, rendering at the visual
/// bottom in this Y-down world) and `c2`/`c3` on the cell-top/bearing
/// edge (smaller local Y, rendering at the visual top). `uv` is the
/// normalized atlas cell rect (v grows through cell rows from glyph top).
/// The tessellator emits two triangles per quad with mode=1 and applies the
/// zoom fade to `color` before emission. `color` is the RAW entity color;
/// display adjustment happens at merge time (see `mergeImageInputs`),
/// mirroring the sprite path.
public struct GlyphQuad: Sendable {
    public var corners: [SDL_FPoint]
    public var uv: SDL_FRect
    public var color: (UInt8, UInt8, UInt8, UInt8)
    public var entityIndex: UInt32

    public init(
        corners: [SDL_FPoint],
        uv: SDL_FRect,
        color: (UInt8, UInt8, UInt8, UInt8),
        entityIndex: UInt32
    ) {
        self.corners = corners
        self.uv = uv
        self.color = color
        self.entityIndex = entityIndex
    }
}

/// Value-type snapshot of a RenderPrimitive's tessellation-relevant fields.
/// Safe to pass across actor boundaries — the detached build task never touches
/// the live RenderPrimitive.
public struct TessInput: Sendable {
    public let type: PrimitiveType
    public let points: [SDL_FPoint]
    public let rects: [SDL_FRect]
    public let corners: [SDL_FPoint]
    public let color: (UInt8, UInt8, UInt8, UInt8)
    public let lineWeight: Double
    public let geomWidth: Double
    public let segmentLineWeights: [Double]
    public let entityIndex: UInt32
    public let isHatchLine: Bool
    public let hatchSpacing: Double
    public let gradientData: RenderPrimitive.GradientData?
    /// PDMODE glyph style + raw PDSIZE for `.point` inputs. The size is
    /// resolved to world units in `tessellate` (which knows the region
    /// height): PDSIZE > 0 absolute, == 0 → 5% of region height,
    /// < 0 → -PDSIZE percent of region height.
    public let pointStyle: Int
    public let pointSize: Double
    public let isDimensionDefpoint: Bool
    /// Draw-order sort key (primitive z). The gather emits inputs in render
    /// order, but merged streams (vectors + images) are stably re-sorted by
    /// this key so textured quads interleave with vectors correctly.
    public let sortZ: Double
    /// Image asset name (sha256 hex) for raster-image inputs. When set,
    /// `corners` holds the quad corners (c0..c3, mirroring the sprite
    /// corner→UV mapping) and `tessellate` emits a `.textured` batch instead
    /// of vector geometry. Nil for vectors.
    public let imageName: String?

    /// SDF glyph quads for Step 3 text inputs. When non-empty, `tessellate`
    /// emits one 2-triangle quad per entry with mode=1 instead of vector
    /// geometry (the `type` field is then an unused placeholder).
    public let glyphs: [GlyphQuad]
    /// True for wipeouts / text background masks that must render above strokes
    /// and beneath text glyphs when batch coalescing reorders a draw-order tier.
    public let isBackgroundMask: Bool
    /// Explicit CAD draw-order tier (`DRAWORDER`); batch coalescing never
    /// merges inputs across different `drawOrder` values.
    public let drawOrder: Int

    public init(
        type: PrimitiveType,
        points: [SDL_FPoint],
        rects: [SDL_FRect],
        corners: [SDL_FPoint],
        color: (UInt8, UInt8, UInt8, UInt8),
        lineWeight: Double,
        geomWidth: Double,
        segmentLineWeights: [Double] = [],
        entityIndex: UInt32,
        isHatchLine: Bool = false,
        hatchSpacing: Double = 0.0,
        gradientData: RenderPrimitive.GradientData? = nil,
        pointStyle: Int = 0,
        pointSize: Double = 0,
        isDimensionDefpoint: Bool = false,
        sortZ: Double = 0,
        imageName: String? = nil,
        glyphs: [GlyphQuad] = [],
        isBackgroundMask: Bool = false,
        drawOrder: Int = 0
    ) {
        self.type = type
        self.points = points
        self.rects = rects
        self.corners = corners
        self.color = color
        self.lineWeight = lineWeight
        self.geomWidth = geomWidth
        self.segmentLineWeights = segmentLineWeights
        self.entityIndex = entityIndex
        self.isHatchLine = isHatchLine
        self.hatchSpacing = hatchSpacing
        self.gradientData = gradientData
        self.pointStyle = pointStyle
        self.pointSize = pointSize
        self.isDimensionDefpoint = isDimensionDefpoint
        self.sortZ = sortZ
        self.imageName = imageName
        self.glyphs = glyphs
        self.isBackgroundMask = isBackgroundMask
        self.drawOrder = drawOrder
    }

    /// Resolve a raw PDSIZE to world units against the region height.
    public static func resolvePointSize(_ pdsize: Double, regionHeight: Double) -> Double {
        let h = regionHeight.isFinite && regionHeight > 0 ? regionHeight : 1.0
        if pdsize > 0 { return pdsize }
        if pdsize < 0 { return -pdsize / 100.0 * h }
        return 0.05 * h
    }
}

/// One input's worth of converted vertices: a contiguous run of the output
/// array sharing a single uber-shader mode. Batches merge across modes
/// (triangle fills, AA lines, SDF glyphs all draw through the same
/// pipeline), so the converter tags modes from these runs, not from
/// batches. Every non-empty tessellated input contributes exactly one run;
/// runs tile `[0, vertexCount)` in input order.
public struct ModeRun: Sendable {
    public var firstVertex: UInt32
    public var vertexCount: UInt32
    public var mode: UnifiedBatchMode

    public init(firstVertex: UInt32, vertexCount: UInt32, mode: UnifiedBatchMode) {
        self.firstVertex = firstVertex
        self.vertexCount = vertexCount
        self.mode = mode
    }
}

/// Sendable output of the tessellation pass. Carries both the vertex data and
/// the region+zoom metadata so `applyVertexBuild` can write cache fields
/// atomically at swap time.
public struct VertexBuildResult: Sendable {
    public let vertices: [CADVertex]
    public let batches: [CADDrawBatch]
    public let modeRuns: [ModeRun]
    public let vertexCount: Int
    public let unifiedVertices: [UnifiedCADVertex]?
    public let strokes: [CADStrokeInstance]
    public let strokeCount: Int
    public let hasZoomDependentGeometry: Bool
    public let coversEntireDrawing: Bool

    /// The buffered region this build is valid for.
    public let regionMinX: Double
    public let regionMinY: Double
    public let regionMaxX: Double
    public let regionMaxY: Double

    /// Camera zoom at which this build was computed.
    public let builtZoom: Double

    /// Mutation generation the build targeted.
    public let mutationGen: Int

    /// Vertices emitted for hatch-pattern lines (diagnostic: zoomed-out
    /// hatch density dominates the vertex budget in hatched drawings).
    public let hatchVerts: Int

    /// True when the hard total-vertex guard dropped trailing inputs.
    /// Displayed in PerfStats; zoom in to recover full detail.
    public let capped: Bool

    /// Atlas generation this build tessellated against. `applyVertexBuild`
    /// discards the result when it no longer matches the live atlas, so a
    /// build that started before an overflow reset can never upload stale
    /// UVs. Step 1 never bumps the generation, so this is always 0 until
    /// Step 3 packs glyphs.
    public let atlasGeneration: Int

    /// Effective display scale (max of pixelScale and OS DPI scale) baked into
    /// lineweight quads for this build.
    public let displayScale: Float

    public init(
        vertices: [CADVertex],
        batches: [CADDrawBatch],
        modeRuns: [ModeRun] = [],
        vertexCount: Int,
        unifiedVertices: [UnifiedCADVertex]? = nil,
        strokes: [CADStrokeInstance] = [],
        strokeCount: Int = 0,
        hasZoomDependentGeometry: Bool = false,
        coversEntireDrawing: Bool = false,
        hatchVerts: Int = 0,
        capped: Bool = false,
        regionMinX: Double,
        regionMinY: Double,
        regionMaxX: Double,
        regionMaxY: Double,
        builtZoom: Double,
        mutationGen: Int,
        atlasGeneration: Int = 0,
        displayScale: Float = 1.0
    ) {
        self.vertices = vertices
        self.batches = batches
        self.modeRuns = modeRuns
        self.vertexCount = vertexCount
        self.unifiedVertices = unifiedVertices
        self.strokes = strokes
        self.strokeCount = strokeCount
        self.hasZoomDependentGeometry = hasZoomDependentGeometry
        self.coversEntireDrawing = coversEntireDrawing
        self.hatchVerts = hatchVerts
        self.capped = capped
        self.regionMinX = regionMinX
        self.regionMinY = regionMinY
        self.regionMaxX = regionMaxX
        self.regionMaxY = regionMaxY
        self.builtZoom = builtZoom
        self.mutationGen = mutationGen
        self.atlasGeneration = atlasGeneration
        self.displayScale = displayScale
    }
}

// =========================================================================
// MARK: - CADVertexBufferBuilder
// =========================================================================

/// Owns the pure tessellator plus a lock-guarded pending slot for async builds.
/// Mirrors the `CADRendererBridge` pattern: tessellate off-actor, stash behind
/// a generation token, apply on the main thread.
///
/// GPU access stays on the engine (in `applyVertexBuild`); this class is
/// strictly CPU tessellation + pending-result plumbing.
@MainActor
public final class CADVertexBufferBuilder {

    /// Pending result from the most-recently-completed async build.
    /// Guarded by `pendingLock`. `nonisolated(unsafe)` + NSLock pattern matches
    /// `CADRendererBridge.pendingResults` (SE-0434 caveat applies).
    private nonisolated(unsafe) var pendingBuild: (token: Int, result: VertexBuildResult)? = nil
    private let pendingLock = NSLock()

    public init() {}

    // MARK: - Pure Tessellation (nonisolated, cancellable)

    /// Run the CAD tessellation loop against value-typed inputs. Pure function —
    /// no access to `self`, `gpuDevice`, or any actor-isolated state.
    ///
    /// Returns `nil` if cancelled mid-loop.
    /// Returns a valid (possibly empty) `VertexBuildResult` otherwise.
    ///
    /// The body is lifted directly from `rebuildCadVertexBuffer()`.
    /// Maximum bytes for one vertex-buffer upload. Drivers reject larger
    /// single allocations (observed as device removal, DXGI 0x887A0006),
    /// so oversized builds are refused with a clear message instead of
    /// killing the GPU device. Chunked upload is the follow-up.
    internal static let maxSingleVertexUploadBytes: UInt64 = 512 * 1024 * 1024

    /// Upload size for a vertex count in the unified 32-byte layout, or
    /// nil when it cannot be created: empty, overflowing a 32-bit GPU
    /// size, or over the single-buffer budget. Callers keep the previous
    /// buffer on nil.
    internal static func vertexUploadByteSize(vertexCount: Int) -> UInt64? {
        guard vertexCount > 0 else { return nil }
        let bytes = UInt64(vertexCount) * UInt64(MemoryLayout<UnifiedCADVertex>.stride)
        guard bytes <= UInt64(UInt32.max), bytes <= maxSingleVertexUploadBytes else { return nil }
        return bytes
    }

    internal static func strokeUploadByteSize(strokeCount: Int) -> UInt64? {
        guard strokeCount > 0 else { return nil }
        let bytes = UInt64(strokeCount) * UInt64(MemoryLayout<CADStrokeInstance>.stride)
        guard bytes <= UInt64(UInt32.max), bytes <= maxSingleVertexUploadBytes else { return nil }
        return bytes
    }

    /// Maximum vertices per uploaded chunk (4M verts = 128 MB at 32 B/vert).
    /// Tessellated output is split into chunk-sized batch groups so no
    /// single GPU allocation can exceed driver limits.
    internal nonisolated static let maxVertsPerChunk = 4_194_304

    /// Maximum stroke instances per uploaded chunk (4M instances = 128 MB at 32 B/instance).
    internal nonisolated static let maxStrokesPerChunk = 4_194_304

    /// Hairline-quad estimate above which plain hairlines fall back to
    /// 1px line pairs (same pixels, ~3x fewer verts). Env override
    /// `ZEPHYR_HAIRLINE_VERT_BUDGET`. The quad upgrade exists to unify
    /// pipelines; past one chunk of hairline verts the memory cost wins.
    internal nonisolated static let defaultHairlineVertBudget = maxVertsPerChunk

    /// Hard total-vertex ceiling per build (last-resort OOM guard).
    /// Env override `ZEPHYR_MAX_TOTAL_VERTS`. Excess inputs are skipped
    /// with a warning and a `capped` flag instead of removing the device.
    internal nonisolated static let defaultMaxTotalVerts = 16_777_216

    internal nonisolated static func hairlineVertBudget() -> Int {
        if let raw = ProcessInfo.processInfo.environment["ZEPHYR_HAIRLINE_VERT_BUDGET"],
           let parsed = Int(raw), parsed > 0 {
            return parsed
        }
        return defaultHairlineVertBudget
    }

    internal nonisolated static func maxTotalVerts() -> Int {
        if let raw = ProcessInfo.processInfo.environment["ZEPHYR_MAX_TOTAL_VERTS"],
           let parsed = Int(raw), parsed > 0 {
            return parsed
        }
        return defaultMaxTotalVerts
    }

    /// Splits a tessellated batch list into chunk-sized groups with
    /// chunk-local first-vertex offsets. All pipelines use LIST topologies,
    /// so cutting a batch mid-run into consecutive same-pipeline draws is
    /// pixel-identical (same state, same order); pipeline boundaries are
    /// never crossed, only subdivided.
    internal static func chunkBatches(
        _ batches: [CADDrawBatch],
        maxVertsPerChunk: Int = maxVertsPerChunk,
        maxStrokesPerChunk: Int = maxStrokesPerChunk
    ) -> [[CADDrawBatch]] {
        guard maxVertsPerChunk > 0, maxVertsPerChunk <= Int(UInt32.max) else {
            return batches.isEmpty ? [] : [batches]
        }
        let cap = UInt32(maxVertsPerChunk)
        let strokeCap = (maxStrokesPerChunk > 0 && maxStrokesPerChunk <= Int(UInt32.max))
            ? UInt32(maxStrokesPerChunk)
            : UInt32.max
        var chunks: [[CADDrawBatch]] = []
        var current: [CADDrawBatch] = []
        var currentVerts: UInt32 = 0
        var currentStrokes: UInt32 = 0
        var base: UInt32 = 0
        var strokeBase: UInt32 = 0
        func closeChunk() {
            base += currentVerts
            strokeBase += currentStrokes
            currentVerts = 0
            currentStrokes = 0
            chunks.append(current)
            current = []
        }
        for batch in batches {
            // Splits must land on primitive boundaries: cutting a triangle
            // batch at a non-multiple of 3 phase-shifts every following
            // triangle in the next chunk (corners from neighboring
            // triangles draw as long streaks across the map).
            let isStroke = batch.pipelineType == .gpuStroke
            let activeCap = isStroke ? strokeCap : cap
            let granularity: UInt32
            switch batch.pipelineType {
            case .triangle, .aaLine, .textured, .glyphs: granularity = 3
            case .line: granularity = 2
            case .point, .gpuStroke: granularity = 1
            }
            var start = batch.firstVertex
            var remaining = batch.vertexCount
            while remaining > 0 {
                let used = isStroke ? currentStrokes : currentVerts
                if used >= activeCap {
                    closeChunk()
                    continue
                }
                var take = min(remaining, activeCap - used)
                if take < remaining {
                    take -= take % granularity
                }
                if take == 0 {
                    if used == 0 {
                        // Cap below one primitive: overshoot by one primitive
                        // rather than spin forever closing empty chunks.
                        take = min(remaining, granularity)
                    } else {
                        closeChunk()
                        continue
                    }
                }
                let activeBase = isStroke ? strokeBase : base
                current.append(CADDrawBatch(
                    pipelineType: batch.pipelineType,
                    firstVertex: start - activeBase,
                    vertexCount: take,
                    lineWeight: batch.lineWeight,
                    imageName: batch.imageName,
                    entityIndex: batch.entityIndex))
                start += take
                remaining -= take
                if isStroke {
                    currentStrokes += take
                } else {
                    currentVerts += take
                }
            }
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    /// Whether an input on `next` can extend a batch on `current` without a
    /// pipeline rebind. Triangle fills, anti-aliased wide lines, and SDF
    /// glyph quads all draw through the same triangle pipeline object (see
    /// `drawCADChunks`), so they merge; the batch keeps the first input's
    /// type and the converter tags modes per `ModeRun`. Every other pair —
    /// line-list vs triangle-list topologies, point lists, and textured
    /// image quads (one texture bind per asset) — must split.
    internal nonisolated static func pipelinesMerge(
        _ current: CADPipelineType, _ next: CADPipelineType
    ) -> Bool {
        if current == next { return true }
        switch (current, next) {
        case (.triangle, .aaLine), (.triangle, .glyphs),
            (.aaLine, .triangle), (.aaLine, .glyphs),
            (.glyphs, .triangle), (.glyphs, .aaLine):
            return true
        default:
            return false
        }
    }

    /// Converts a CAD lineweight (mm) into physical screen pixels for Model
    /// Space display, matching AutoCAD TrueView's Model-Space scale
    /// (<= 0.25 mm stays a 1 px hairline; > 0.25 mm scales at ~150 px/in
    /// multiplied by the display DPI scale).
    public nonisolated static func modelSpaceLineWeightPixels(
        lineWeightMM: Double,
        displayScale: Float = 1.0
    ) -> Float {
        guard lineWeightMM > 0.25 else { return 1.0 }
        let scale = max(displayScale, 1.0)
        let logicalPixels = max(1.5, Float(lineWeightMM) * (150.0 / 25.4))
        return logicalPixels * scale
    }

    private nonisolated static func isGPUStrokeEligible(_ input: TessInput) -> Bool {
        switch input.type {
        case .line, .lines:
            return input.segmentLineWeights.isEmpty && input.geomWidth <= 0.0
        case .rect, .rects, .point, .points:
            return true
        case .fillRect, .fillRects:
            return false
        }
    }

    /// Pass-bucket inputs (splitting only on raster images as hard barriers)
    /// so `.gpuStroke` and `.triangle`/`.glyphs` streams stop alternating
    /// every entity. Note: `drawOrder` is NOT a barrier here because DXF/DWG
    /// imports and the block editor assign unique sequential integers
    /// (0, 1, 2, ..., N) to every entity. Preserves relative `sortZ` order
    /// inside every bucket, keeping background masks above strokes and beneath
    /// SDF text glyphs.
    internal nonisolated static func coalesceInputsForBatching(_ inputs: [TessInput]) -> [TessInput] {
        guard inputs.count > 1 else { return inputs }
        var out: [TessInput] = []
        out.reserveCapacity(inputs.count)
        var bucket0: [TessInput] = [] // fills & world-width/tapered CPU-quad polylines
        var bucket1: [TessInput] = [] // GPU strokes & dots
        var bucket2: [TessInput] = [] // background masks / wipeouts
        var bucket3: [TessInput] = [] // SDF text glyphs

        func flush() {
            if !bucket0.isEmpty { out.append(contentsOf: bucket0); bucket0.removeAll(keepingCapacity: true) }
            if !bucket1.isEmpty { out.append(contentsOf: bucket1); bucket1.removeAll(keepingCapacity: true) }
            if !bucket2.isEmpty { out.append(contentsOf: bucket2); bucket2.removeAll(keepingCapacity: true) }
            if !bucket3.isEmpty { out.append(contentsOf: bucket3); bucket3.removeAll(keepingCapacity: true) }
        }

        for input in inputs {
            if let imageName = input.imageName, !imageName.isEmpty {
                flush()
                out.append(input)
                continue
            }
            if !input.glyphs.isEmpty {
                bucket3.append(input)
            } else if input.isBackgroundMask {
                bucket2.append(input)
            } else if isGPUStrokeEligible(input) {
                bucket1.append(input)
            } else {
                bucket0.append(input)
            }
        }
        flush()
        return out
    }

    public nonisolated static func tessellate(
        _ inputs: [TessInput],
        cameraZoom: Double,
        pixelScale: Float,
        displayScale: Float = 1.0,
        antiAliasLines: Bool,
        hairlineQuads: Bool,
        region: (minX: Double, minY: Double, maxX: Double, maxY: Double),
        mutationGen: Int,
        hairlineBudgetOverride: Int? = nil,
        maxTotalVertsOverride: Int? = nil,
        atlasGeneration: Int = 0,
        gpuStrokes: Bool = false,
        coversEntireDrawing: Bool = false,
        pointReferenceHeight: Double? = nil,
        preconvertUnified: Bool = false,
        coalesceBatches: Bool = false,
        zoomFreeGPU: Bool = false
    ) -> VertexBuildResult? {
        let orderedInputs = (coalesceBatches && gpuStrokes)
            ? Self.coalesceInputsForBatching(inputs)
            : inputs
        // Pre-allocate array capacities.
        var estimatedVertices = 0
        var estimatedStrokes = 0
        var hairlineEstimate = 0
        for input in orderedInputs {
            if gpuStrokes {
                switch input.type {
                case .line, .lines:
                    if input.imageName == nil && input.glyphs.isEmpty
                        && input.segmentLineWeights.isEmpty && input.geomWidth <= 0.0
                    {
                        estimatedStrokes += max(input.points.count, 1)
                    } else {
                        estimatedVertices += input.points.count * 6
                    }
                case .point, .points:
                    if input.imageName == nil && input.glyphs.isEmpty {
                        estimatedStrokes += input.points.count * 32
                    } else {
                        estimatedVertices += input.points.count * 6
                    }
                case .rect, .rects:
                    if input.imageName == nil && input.glyphs.isEmpty {
                        estimatedStrokes += max(input.rects.count * 4, 4)
                    } else {
                        estimatedVertices += input.rects.count * 6
                    }
                default:
                    estimatedVertices += input.points.count * 6
                }
            } else {
                estimatedVertices += input.points.count * 6
            }
            estimatedVertices += input.corners.count
            estimatedVertices += input.rects.count * 6
            estimatedVertices += input.glyphs.count * 6
            // Hairline-eligible inputs mirror the pipeType branch below:
            // plain hairlines that would be upgraded to 1px quads.
            if !gpuStrokes {
                switch input.type {
                case .line, .lines:
                    if input.segmentLineWeights.isEmpty
                        && input.lineWeight <= 0.25
                        && input.geomWidth <= 0.0
                        && !antiAliasLines {
                        hairlineEstimate += input.points.count * 6
                    }
                default:
                    break
                }
            }
        }
        estimatedVertices = max(estimatedVertices, 1024)

        // Budget-gated hairline degrade: the quad upgrade unifies pipelines
        // (fewer draws), but past one chunk of hairline verts the memory
        // cost dominates — fall back to 1px line pairs (same pixels, with
        // sub-pixel segments extended to 1px so they still rasterize).
        // Input-driven, never zoom-driven, so no band flip-flop.
        // Overrides are test seams; production passes nil for env/defaults.
        let hairlineBudget = hairlineBudgetOverride ?? Self.hairlineVertBudget()
        let hardCap = maxTotalVertsOverride ?? Self.maxTotalVerts()
        let allowHairlineQuads = hairlineEstimate <= hairlineBudget
        let degradeDenseHairlineStrokes = !coversEntireDrawing
            && gpuStrokes
            && (estimatedStrokes * 6 > hairlineBudget)
        func shouldDegradeHairlineStroke(_ input: TessInput) -> Bool {
            degradeDenseHairlineStrokes
                && input.imageName == nil
                && input.glyphs.isEmpty
                && input.segmentLineWeights.isEmpty
                && input.lineWeight <= 0.25
                && input.geomWidth <= 0.0
        }
        // Effective flag used by BOTH the batch pipeline key and the
        // emission paths below — they must agree, or quads get drawn
        // as lines (wasted verts) or vice versa.
        let effHairlineQuads = hairlineQuads && allowHairlineQuads
        var cappedInputs = 0

        var vertices: [CADVertex] = []
        if degradeDenseHairlineStrokes {
            vertices.reserveCapacity(min(max(estimatedVertices, estimatedStrokes * 2), hardCap))
        } else {
            vertices.reserveCapacity(estimatedVertices)
        }

        var strokes: [CADStrokeInstance] = []
        if estimatedStrokes > 0 && !degradeDenseHairlineStrokes {
            strokes.reserveCapacity(estimatedStrokes)
        }
        var hasZoomDependentGeometry = false

        var batches: [CADDrawBatch] = []
        // One run per non-empty input, in input order; the converter tags
        // uber-shader modes from these (batches merge across modes).
        var modeRuns: [ModeRun] = []
        modeRuns.reserveCapacity(orderedInputs.count)
        var hatchVerts = 0
        let safeZoom = max(Float(cameraZoom), 0.000001)
        let safePixelScale = max(pixelScale, 0.000001)
        let safeDisplayScale = max(max(safePixelScale, displayScale), 1.0)
        let safePixelZoom = max(safeZoom * safePixelScale, 0.000001)

        struct LineRasterMetrics {
            let worldWidth: Float
            let coreHalfPixels: Float
            let outerHalfPixels: Float
        }

        func lineRasterMetrics(lineWeight: Double, geomWidth: Double = 0.0) -> LineRasterMetrics {
            let corePixels: Float
            if geomWidth > 0.0 {
                corePixels = max(Float(geomWidth) * safePixelZoom, 1.0)
            } else {
                corePixels = Self.modelSpaceLineWeightPixels(
                    lineWeightMM: lineWeight,
                    displayScale: safeDisplayScale)
            }

            let coreHalfPixels = corePixels * 0.5
            let outerHalfPixels = antiAliasLines
                ? coreHalfPixels + 0.5
                : coreHalfPixels

            return LineRasterMetrics(
                worldWidth: (outerHalfPixels * 2.0) / safePixelZoom,
                coreHalfPixels: coreHalfPixels,
                outerHalfPixels: outerHalfPixels)
        }

        func lineRasterMetrics(for input: TessInput) -> LineRasterMetrics {
            lineRasterMetrics(lineWeight: input.lineWeight, geomWidth: input.geomWidth)
        }

        func appendLineVertex(_ p: SDL_FPoint, _ r: Float, _ g: Float, _ b: Float, _ a: Float) {
            vertices.append(CADVertex(x: p.x, y: p.y, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
        }

        func appendStrokeSegment(
            _ p1: SDL_FPoint,
            _ p2: SDL_FPoint,
            widthPx: Float,
            packedColor: UInt32,
            entityIndex: UInt32,
            flags: UInt32
        ) {
            guard p1.x.isFinite, p1.y.isFinite, p2.x.isFinite, p2.y.isFinite else { return }
            strokes.append(CADStrokeInstance(
                ax: p1.x,
                ay: p1.y,
                bx: p2.x,
                by: p2.y,
                packedColor: packedColor,
                widthPx: widthPx,
                entityIndex: entityIndex,
                flags: flags))
        }

        func appendStrokeDot(
            _ p: SDL_FPoint,
            widthPx: Float,
            packedColor: UInt32,
            entityIndex: UInt32
        ) {
            guard p.x.isFinite, p.y.isFinite else { return }
            strokes.append(CADStrokeInstance(
                ax: p.x,
                ay: p.y,
                bx: p.x,
                by: p.y,
                packedColor: packedColor,
                widthPx: widthPx,
                entityIndex: entityIndex,
                flags: CADStrokeInstance.flagDot))
        }

        // Minimum 1px screen length for isolated segments. Sub-pixel lines
        // and thin quads cover a pixel center only by luck, so zoomed-out
        // linework renders as sparse speckle where AutoCAD draws every
        // entity. Extending short segments to 1px along their direction
        // (centered on the midpoint; +x when degenerate) makes each one
        // reliably cover its pixel. Same vert count — positions only.
        func clampSegmentToMinPixels(_ p1: SDL_FPoint, _ p2: SDL_FPoint) -> (SDL_FPoint, SDL_FPoint) {
            let dx = p2.x - p1.x
            let dy = p2.y - p1.y
            let len = sqrt(dx * dx + dy * dy)
            let minWorld = Float(1.0 / Double(safePixelZoom))
            guard len < minWorld else { return (p1, p2) }
            let ux: Float
            let uy: Float
            if len > 1e-9 {
                ux = dx / len
                uy = dy / len
            } else {
                ux = 1
                uy = 0
            }
            let mx = (p1.x + p2.x) * 0.5
            let my = (p1.y + p2.y) * 0.5
            let hx = ux * minWorld * 0.5
            let hy = uy * minWorld * 0.5
            return (SDL_FPoint(x: mx - hx, y: my - hy), SDL_FPoint(x: mx + hx, y: my + hy))
        }

        func appendLineSegment(_ p1: SDL_FPoint, _ p2: SDL_FPoint, _ r: Float, _ g: Float, _ b: Float, _ a: Float) {
            // Non-finite endpoints produce undefined GPU behavior (and have
            // removed devices in the wild): drop the segment. The quad path
            // below already rejects these via its length guard.
            let (q1, q2) = clampSegmentToMinPixels(p1, p2)
            guard q1.x.isFinite, q1.y.isFinite, q2.x.isFinite, q2.y.isFinite else { return }
            appendLineVertex(q1, r, g, b, a)
            appendLineVertex(q2, r, g, b, a)
        }

        func appendQuadSegment(
            _ p1: SDL_FPoint,
            _ p2: SDL_FPoint,
            _ metrics: LineRasterMetrics,
            _ r: Float,
            _ g: Float,
            _ b: Float,
            _ a: Float
        ) {
            let (p1, p2) = clampSegmentToMinPixels(p1, p2)
            let dx = p2.x - p1.x
            let dy = p2.y - p1.y
            let len = sqrt(dx * dx + dy * dy)
            guard len > 1e-5 else { return }

            let halfW = metrics.worldWidth * 0.5
            let nx = -dy / len * halfW
            let ny = dx / len * halfW
            let c1 = SDL_FPoint(x: p1.x + nx, y: p1.y + ny)
            let c2 = SDL_FPoint(x: p1.x - nx, y: p1.y - ny)
            let c3 = SDL_FPoint(x: p2.x - nx, y: p2.y - ny)
            let c4 = SDL_FPoint(x: p2.x + nx, y: p2.y + ny)

            let coreHalf = metrics.coreHalfPixels
            let outerHalf = metrics.outerHalfPixels

            vertices.append(CADVertex(x: c1.x, y: c1.y, r: r, g: g, b: b, a: a, u: coreHalf, v: outerHalf))
            vertices.append(CADVertex(x: c2.x, y: c2.y, r: r, g: g, b: b, a: a, u: coreHalf, v: -outerHalf))
            vertices.append(CADVertex(x: c3.x, y: c3.y, r: r, g: g, b: b, a: a, u: coreHalf, v: -outerHalf))

            vertices.append(CADVertex(x: c1.x, y: c1.y, r: r, g: g, b: b, a: a, u: coreHalf, v: outerHalf))
            vertices.append(CADVertex(x: c3.x, y: c3.y, r: r, g: g, b: b, a: a, u: coreHalf, v: -outerHalf))
            vertices.append(CADVertex(x: c4.x, y: c4.y, r: r, g: g, b: b, a: a, u: coreHalf, v: outerHalf))
        }

        func appendRenderableSegment(_ p1: SDL_FPoint, _ p2: SDL_FPoint, _ input: TessInput, _ r: Float, _ g: Float, _ b: Float, _ a: Float) {
            if input.lineWeight > 0.25 || input.geomWidth > 0.0 || antiAliasLines || effHairlineQuads {
                appendQuadSegment(p1, p2, lineRasterMetrics(for: input), r, g, b, a)
            } else {
                appendLineSegment(p1, p2, r, g, b, a)
            }
        }

        func appendJoinedQuadPath(
            _ sourcePoints: [SDL_FPoint],
            _ metrics: LineRasterMetrics,
            _ r: Float,
            _ g: Float,
            _ b: Float,
            _ a: Float
        ) {
            guard sourcePoints.count >= 2 else { return }

            var points: [SDL_FPoint] = []
            points.reserveCapacity(sourcePoints.count)
            for point in sourcePoints {
                if let last = points.last {
                    let dx = point.x - last.x
                    let dy = point.y - last.y
                    if dx * dx + dy * dy <= 1e-10 { continue }
                }
                points.append(point)
            }
            guard points.count >= 2 else { return }
            if points.count == 2 {
                appendQuadSegment(points[0], points[1], metrics, r, g, b, a)
                return
            }

            let closeDX = points[points.count - 1].x - points[0].x
            let closeDY = points[points.count - 1].y - points[0].y
            let isClosed = points.count >= 3 && closeDX * closeDX + closeDY * closeDY <= 1e-10
            if isClosed {
                points.removeLast()
            }
            guard points.count >= 2 else { return }

            let halfW = metrics.worldWidth * 0.5
            let count = points.count
            let segmentCount = isClosed ? count : count - 1
            var normals = [SDL_FPoint](repeating: SDL_FPoint(x: 0, y: 0), count: segmentCount)

            for i in 0..<segmentCount {
                let next = (i + 1) % count
                let dx = points[next].x - points[i].x
                let dy = points[next].y - points[i].y
                let len = sqrt(dx * dx + dy * dy)
                guard len > 1e-5 else { continue }
                let ux = dx / len
                let uy = dy / len
                normals[i] = SDL_FPoint(x: -uy, y: ux)
            }

            var left = [SDL_FPoint](repeating: SDL_FPoint(x: 0, y: 0), count: count)
            var right = [SDL_FPoint](repeating: SDL_FPoint(x: 0, y: 0), count: count)
            let miterLimit: Float = 10.0

            for i in 0..<count {
                let offsetX: Float
                let offsetY: Float

                if !isClosed && i == 0 {
                    offsetX = normals[0].x * halfW
                    offsetY = normals[0].y * halfW
                } else if !isClosed && i == count - 1 {
                    offsetX = normals[segmentCount - 1].x * halfW
                    offsetY = normals[segmentCount - 1].y * halfW
                } else {
                    let previousSegment = (i - 1 + segmentCount) % segmentCount
                    let nextSegment = i % segmentCount
                    let previousNormal = normals[previousSegment]
                    let nextNormal = normals[nextSegment]
                    let sumX = previousNormal.x + nextNormal.x
                    let sumY = previousNormal.y + nextNormal.y
                    let sumLength = sqrt(sumX * sumX + sumY * sumY)

                    if sumLength <= 1e-5 {
                        offsetX = nextNormal.x * halfW
                        offsetY = nextNormal.y * halfW
                    } else {
                        let miterX = sumX / sumLength
                        let miterY = sumY / sumLength
                        let denominator = miterX * nextNormal.x + miterY * nextNormal.y
                        if abs(denominator) <= 1e-4 {
                            offsetX = nextNormal.x * halfW
                            offsetY = nextNormal.y * halfW
                        } else {
                            let unclampedLength = halfW / denominator
                            let limitedLength = max(-halfW * miterLimit, min(halfW * miterLimit, unclampedLength))
                            offsetX = miterX * limitedLength
                            offsetY = miterY * limitedLength
                        }
                    }
                }

                left[i] = SDL_FPoint(x: points[i].x + offsetX, y: points[i].y + offsetY)
                right[i] = SDL_FPoint(x: points[i].x - offsetX, y: points[i].y - offsetY)
            }

            for i in 0..<segmentCount {
                let next = (i + 1) % count
                let l1 = left[i]
                let r1 = right[i]
                let l2 = left[next]
                let r2 = right[next]

                let coreHalf = metrics.coreHalfPixels
                let outerHalf = metrics.outerHalfPixels

                vertices.append(CADVertex(x: l1.x, y: l1.y, r: r, g: g, b: b, a: a, u: coreHalf, v: outerHalf))
                vertices.append(CADVertex(x: r1.x, y: r1.y, r: r, g: g, b: b, a: a, u: coreHalf, v: -outerHalf))
                vertices.append(CADVertex(x: r2.x, y: r2.y, r: r, g: g, b: b, a: a, u: coreHalf, v: -outerHalf))

                vertices.append(CADVertex(x: l1.x, y: l1.y, r: r, g: g, b: b, a: a, u: coreHalf, v: outerHalf))
                vertices.append(CADVertex(x: r2.x, y: r2.y, r: r, g: g, b: b, a: a, u: coreHalf, v: -outerHalf))
                vertices.append(CADVertex(x: l2.x, y: l2.y, r: r, g: g, b: b, a: a, u: coreHalf, v: outerHalf))
            }
        }

        // Variable-width pen paths use geometric widths in world units. Unlike
        // CAD lineWeight (a plot/screen-space width), these widths must scale with
        // camera zoom so a zoomed-out freehand drawing does not turn into a blob.
        func appendVariableWidthJoinedPath(
            _ sourcePoints: [SDL_FPoint],
            _ sourceSegmentWeights: [Double],
            _ r: Float,
            _ g: Float,
            _ b: Float,
            _ a: Float
        ) {
            guard sourcePoints.count >= 2,
                  sourceSegmentWeights.count == sourcePoints.count - 1 else { return }

            var points: [SDL_FPoint] = [sourcePoints[0]]
            var segmentWeights: [Double] = []
            points.reserveCapacity(sourcePoints.count)
            segmentWeights.reserveCapacity(sourceSegmentWeights.count)

            for i in 0..<sourceSegmentWeights.count {
                let next = sourcePoints[i + 1]
                let last = points[points.count - 1]
                let dx = next.x - last.x
                let dy = next.y - last.y
                if dx * dx + dy * dy <= 1e-10 { continue }
                points.append(next)
                segmentWeights.append(sourceSegmentWeights[i])
            }

            guard points.count >= 2, segmentWeights.count == points.count - 1 else { return }
            if points.count == 2 {
                appendQuadSegment(
                    points[0], points[1],
                    lineRasterMetrics(lineWeight: 0.0, geomWidth: segmentWeights[0]),
                    r, g, b, a)
                return
            }

            let segmentCount = points.count - 1
            let segmentMetrics = segmentWeights.map {
                lineRasterMetrics(lineWeight: 0.0, geomWidth: $0)
            }
            var normals = [SDL_FPoint](
                repeating: SDL_FPoint(x: 0, y: 0),
                count: segmentCount)

            for i in 0..<segmentCount {
                let dx = points[i + 1].x - points[i].x
                let dy = points[i + 1].y - points[i].y
                let len = sqrt(dx * dx + dy * dy)
                guard len > 1e-5 else { continue }
                normals[i] = SDL_FPoint(x: -dy / len, y: dx / len)
            }

            var vertexMetrics: [LineRasterMetrics] = []
            vertexMetrics.reserveCapacity(points.count)
            for i in 0..<points.count {
                if i == 0 {
                    vertexMetrics.append(segmentMetrics[0])
                } else if i == points.count - 1 {
                    vertexMetrics.append(segmentMetrics[segmentCount - 1])
                } else {
                    let previous = segmentMetrics[i - 1]
                    let next = segmentMetrics[i]
                    let coreHalf = (previous.coreHalfPixels + next.coreHalfPixels) * 0.5
                    let outerHalf = (previous.outerHalfPixels + next.outerHalfPixels) * 0.5
                    vertexMetrics.append(LineRasterMetrics(
                        worldWidth: (outerHalf * 2.0) / safePixelZoom,
                        coreHalfPixels: coreHalf,
                        outerHalfPixels: outerHalf))
                }
            }

            var left = [SDL_FPoint](
                repeating: SDL_FPoint(x: 0, y: 0),
                count: points.count)
            var right = left
            let miterLimit: Float = 4.0

            for i in 0..<points.count {
                let halfW = vertexMetrics[i].worldWidth * 0.5
                let offsetX: Float
                let offsetY: Float

                if i == 0 {
                    offsetX = normals[0].x * halfW
                    offsetY = normals[0].y * halfW
                } else if i == points.count - 1 {
                    offsetX = normals[segmentCount - 1].x * halfW
                    offsetY = normals[segmentCount - 1].y * halfW
                } else {
                    let previousNormal = normals[i - 1]
                    let nextNormal = normals[i]
                    let sumX = previousNormal.x + nextNormal.x
                    let sumY = previousNormal.y + nextNormal.y
                    let sumLength = sqrt(sumX * sumX + sumY * sumY)

                    if sumLength <= 1e-5 {
                        offsetX = nextNormal.x * halfW
                        offsetY = nextNormal.y * halfW
                    } else {
                        let miterX = sumX / sumLength
                        let miterY = sumY / sumLength
                        let denominator = miterX * nextNormal.x + miterY * nextNormal.y
                        if abs(denominator) <= 1e-4 {
                            offsetX = nextNormal.x * halfW
                            offsetY = nextNormal.y * halfW
                        } else {
                            let unclampedLength = halfW / denominator
                            let limitedLength = max(
                                -halfW * miterLimit,
                                min(halfW * miterLimit, unclampedLength))
                            offsetX = miterX * limitedLength
                            offsetY = miterY * limitedLength
                        }
                    }
                }

                left[i] = SDL_FPoint(
                    x: points[i].x + offsetX,
                    y: points[i].y + offsetY)
                right[i] = SDL_FPoint(
                    x: points[i].x - offsetX,
                    y: points[i].y - offsetY)
            }

            for i in 0..<segmentCount {
                let next = i + 1
                let startMetrics = vertexMetrics[i]
                let endMetrics = vertexMetrics[next]

                vertices.append(CADVertex(
                    x: left[i].x, y: left[i].y, r: r, g: g, b: b, a: a,
                    u: startMetrics.coreHalfPixels, v: startMetrics.outerHalfPixels))
                vertices.append(CADVertex(
                    x: right[i].x, y: right[i].y, r: r, g: g, b: b, a: a,
                    u: startMetrics.coreHalfPixels, v: -startMetrics.outerHalfPixels))
                vertices.append(CADVertex(
                    x: right[next].x, y: right[next].y, r: r, g: g, b: b, a: a,
                    u: endMetrics.coreHalfPixels, v: -endMetrics.outerHalfPixels))

                vertices.append(CADVertex(
                    x: left[i].x, y: left[i].y, r: r, g: g, b: b, a: a,
                    u: startMetrics.coreHalfPixels, v: startMetrics.outerHalfPixels))
                vertices.append(CADVertex(
                    x: right[next].x, y: right[next].y, r: r, g: g, b: b, a: a,
                    u: endMetrics.coreHalfPixels, v: -endMetrics.outerHalfPixels))
                vertices.append(CADVertex(
                    x: left[next].x, y: left[next].y, r: r, g: g, b: b, a: a,
                    u: endMetrics.coreHalfPixels, v: endMetrics.outerHalfPixels))
            }
        }

        func appendRenderablePath(_ points: [SDL_FPoint], _ input: TessInput, _ r: Float, _ g: Float, _ b: Float, _ a: Float) {
            if input.segmentLineWeights.count == points.count - 1 {
                appendVariableWidthJoinedPath(
                    points, input.segmentLineWeights, r, g, b, a)
            } else if input.lineWeight > 0.25 || input.geomWidth > 0.0 || antiAliasLines || effHairlineQuads {
                appendJoinedQuadPath(points, lineRasterMetrics(for: input), r, g, b, a)
            } else {
                for i in 0..<(points.count - 1) {
                    appendLineSegment(points[i], points[i + 1], r, g, b, a)
                }
            }
        }

        for (i, input) in orderedInputs.enumerated() {
            // Cooperative cancellation: check every 256 primitives.
            if i & 0xFF == 0 && Task.isCancelled {
                return nil
            }

            // Hard total-vertex guard: last-resort OOM protection. Stops
            // tessellating further inputs instead of handing the driver a
            // device-removing upload. Zoom in to recover (the region
            // pre-filter shrinks the input set).
            if vertices.count + strokes.count >= hardCap {
                cappedInputs = orderedInputs.count - i
                break
            }

            // Hatch backstop: pattern lines closer than a pixel merge into a
            // solid mass on screen; skip them instead of tessellating
            // thousands of invisible lines. Runs at tessellate time with
            // live zoom, so no regen invalidation is needed.
            // This is a cross-band stale-buffer backstop only: regen-time
            // `HatchLOD` solidification (cutoff 4 design-px) normally replaces
            // dense patterns with a fill before they reach tessellation, and
            // its in-band invariant keeps live spacing above 1px whenever the
            // pattern path is taken.
            if !(zoomFreeGPU && gpuStrokes),
               input.isHatchLine, input.hatchSpacing > 0,
               input.hatchSpacing * Double(safePixelZoom) < 1.0 {
                hasZoomDependentGeometry = true
                continue
            }

            let color = input.color
            let r = Float(color.0) / 255.0
            let g = Float(color.1) / 255.0
            let b = Float(color.2) / 255.0
            let a = Float(color.3) / 255.0
            let packedColor = UnifiedCADVertex.packColor(r: r, g: g, b: b, a: a)

            let firstVtx = UInt32(vertices.count)
            let firstStroke = UInt32(strokes.count)

            // Raster images ride the vector stream as textured quads so they
            // composite in draw order instead of always covering vectors.
            // corner→UV mapping mirrors the former sprite path exactly:
            // c0→(0,0), c1→(1,0), c2→(1,1), c3→(0,1).
            if let imageName = input.imageName, !imageName.isEmpty {
                if input.corners.count >= 4 {
                    let c = input.corners
                    let qs = [c[0], c[1], c[2], c[0], c[2], c[3]]
                    let uvs: [(Float, Float)] = [(0, 0), (1, 0), (1, 1), (0, 0), (1, 1), (0, 1)]
                    var valid = true
                    for q in qs where !q.x.isFinite || !q.y.isFinite { valid = false }
                    if valid {
                        for (q, uv) in zip(qs, uvs) {
                            vertices.append(CADVertex(
                                x: q.x, y: q.y, r: r, g: g, b: b, a: a,
                                u: uv.0, v: uv.1))
                        }
                    }
                }
            } else if !input.glyphs.isEmpty {
                let gpuFade = zoomFreeGPU && gpuStrokes
                if !gpuFade {
                    hasZoomDependentGeometry = true
                }
                // Step 3: SDF glyph quads share the atlas, so every glyph
                // rides the .glyphs pipeline and consecutive runs merge.
                // uv carries the atlas cell; mode=1 is tagged at sidecar
                // conversion. When `gpuFade` is active, the fragment shader
                // computes the 3-5px fade from `screenPxPerTexel` so text
                // never forces zoom-band vertex rebuilds.
                for quad in input.glyphs where quad.corners.count >= 4 {
                    let c = quad.corners
                    var finite = true
                    for q in c where !q.x.isFinite || !q.y.isFinite { finite = false }
                    guard finite else { continue }
                    var qa = Float(quad.color.3) / 255.0
                    if !gpuFade {
                        let hWorld = hypot(c[0].x - c[3].x, c[0].y - c[3].y)
                        let pxH = Double(hWorld) * Double(safePixelZoom)
                        guard pxH > 3.0 else { continue }
                        if pxH < 5.0 { qa *= Float((pxH - 3.0) / 2.0) }
                    }
                    let qr = Float(quad.color.0) / 255.0
                    let qg = Float(quad.color.1) / 255.0
                    let qb = Float(quad.color.2) / 255.0
                    let u0 = quad.uv.x, v0 = quad.uv.y
                    let u1 = quad.uv.x + quad.uv.w, v1 = quad.uv.y + quad.uv.h
                    // World is Y-down (camera maps +Y down-screen), so the
                    // quad's cell-bottom edge c0/c1 (larger local Y) renders
                    // at the visual bottom while the cell-top/bearing edge
                    // c2/c3 (smaller local Y) renders at the visual top. The
                    // atlas cell's first rows (v0, glyph top) therefore pair
                    // with the min-Y edge c2/c3 — the same min-Y→v0 pairing
                    // the sprite renderer uses — NOT the image index
                    // convention (image c0 is the insertion corner, a
                    // different geometric corner than glyph c0).
                    // c0→(u0,v1), c1→(u1,v1), c2→(u1,v0), c3→(u0,v0).
                    vertices.append(CADVertex(x: c[0].x, y: c[0].y, r: qr, g: qg, b: qb, a: qa, u: u0, v: v1))
                    vertices.append(CADVertex(x: c[1].x, y: c[1].y, r: qr, g: qg, b: qb, a: qa, u: u1, v: v1))
                    vertices.append(CADVertex(x: c[2].x, y: c[2].y, r: qr, g: qg, b: qb, a: qa, u: u1, v: v0))
                    vertices.append(CADVertex(x: c[0].x, y: c[0].y, r: qr, g: qg, b: qb, a: qa, u: u0, v: v1))
                    vertices.append(CADVertex(x: c[2].x, y: c[2].y, r: qr, g: qg, b: qb, a: qa, u: u1, v: v0))
                    vertices.append(CADVertex(x: c[3].x, y: c[3].y, r: qr, g: qg, b: qb, a: qa, u: u0, v: v0))
                }
            } else {
                switch input.type {
                case .point, .points:
                if input.isDimensionDefpoint {
                    // AutoCAD displays dimension Defpoints markers as tiny dots
                    // on screen regardless of PDMODE / PDSIZE (even PDMODE == 1
                    // or PDMODE == 35). Use 1 logical pixel (min 1.5 physical px
                    // so sub-pixel centers never drop out).
                    let dotPixels: Float = max(1.5, safeDisplayScale)
                    if gpuStrokes {
                        for p in input.points {
                            appendStrokeDot(p, widthPx: dotPixels, packedColor: packedColor, entityIndex: input.entityIndex)
                        }
                    } else {
                        let halfW: Float = (dotPixels * 0.5) / safePixelZoom
                        for p in input.points {
                            let x0 = p.x - halfW
                            let x1 = p.x + halfW
                            let y0 = p.y - halfW
                            let y1 = p.y + halfW

                            vertices.append(CADVertex(x: x0, y: y0, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                            vertices.append(CADVertex(x: x1, y: y0, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                            vertices.append(CADVertex(x: x1, y: y1, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))

                            vertices.append(CADVertex(x: x0, y: y0, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                            vertices.append(CADVertex(x: x1, y: y1, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                            vertices.append(CADVertex(x: x0, y: y1, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                        }
                    }
                    break
                }
                let base = input.pointStyle % 32
                if input.pointStyle == 1 {
                    break  // PDMODE 1 = none: emit nothing.
                }
                guard base != 0 else {
                    let pointPixels: Float = input.isHatchLine
                        ? (gpuStrokes
                            ? Self.modelSpaceLineWeightPixels(lineWeightMM: input.lineWeight, displayScale: safeDisplayScale)
                            : lineRasterMetrics(for: input).coreHalfPixels * 2.0)
                        : 4.0
                    if gpuStrokes {
                        for p in input.points {
                            appendStrokeDot(p, widthPx: pointPixels, packedColor: packedColor, entityIndex: input.entityIndex)
                        }
                    } else {
                        let halfW: Float = (pointPixels * 0.5) / safePixelZoom
                        for p in input.points {
                            let x0 = p.x - halfW
                            let x1 = p.x + halfW
                            let y0 = p.y - halfW
                            let y1 = p.y + halfW

                            vertices.append(CADVertex(x: x0, y: y0, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                            vertices.append(CADVertex(x: x1, y: y0, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                            vertices.append(CADVertex(x: x1, y: y1, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))

                            vertices.append(CADVertex(x: x0, y: y0, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                            vertices.append(CADVertex(x: x1, y: y1, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                            vertices.append(CADVertex(x: x0, y: y1, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                        }
                    }
                    break
                }
                // PDMODE 2/3/4 glyphs (+32 circle / +64 square): hairline
                // world-space segments sized by the resolved PDSIZE.
                let refHeight = pointReferenceHeight ?? (region.maxY - region.minY)
                let size = TessInput.resolvePointSize(
                    input.pointSize, regionHeight: refHeight)
                if input.pointSize <= 0, !input.points.isEmpty {
                    hasZoomDependentGeometry = true
                }
                let h = Float(size * 0.5)
                let glyphWidthPx = Self.modelSpaceLineWeightPixels(
                    lineWeightMM: input.lineWeight,
                    displayScale: safeDisplayScale)
                func glyphSeg(_ x0: Float, _ y0: Float, _ x1: Float, _ y1: Float) {
                    if gpuStrokes {
                        appendStrokeSegment(
                            SDL_FPoint(x: x0, y: y0),
                            SDL_FPoint(x: x1, y: y1),
                            widthPx: glyphWidthPx,
                            packedColor: packedColor,
                            entityIndex: input.entityIndex,
                            flags: CADStrokeInstance.flagAntiAlias)
                    } else {
                        appendRenderableSegment(
                            SDL_FPoint(x: x0, y: y0), SDL_FPoint(x: x1, y: y1),
                            input, r, g, b, a)
                    }
                }
                for p in input.points {
                    switch base {
                    case 2:  // plus
                        glyphSeg(p.x - h, p.y, p.x + h, p.y)
                        glyphSeg(p.x, p.y - h, p.x, p.y + h)
                    case 3:  // X
                        glyphSeg(p.x - h, p.y - h, p.x + h, p.y + h)
                        glyphSeg(p.x - h, p.y + h, p.x + h, p.y - h)
                    case 4:  // tick
                        glyphSeg(p.x, p.y - h, p.x, p.y + h)
                    default:
                        break
                    }
                    let extra = input.pointStyle - base
                    if extra == 32 || extra == 96 {
                        // Surrounding circle (24-gon outline, radius h).
                        let n = 24
                        for k in 0..<n {
                            let a0 = Float(k) * 2.0 * .pi / Float(n)
                            let a1 = Float(k + 1) * 2.0 * .pi / Float(n)
                            glyphSeg(p.x + h * cos(a0), p.y + h * sin(a0),
                                     p.x + h * cos(a1), p.y + h * sin(a1))
                        }
                    }
                    if extra == 64 || extra == 96 {
                        // Surrounding square (side 2h).
                        glyphSeg(p.x - h, p.y - h, p.x + h, p.y - h)
                        glyphSeg(p.x + h, p.y - h, p.x + h, p.y + h)
                        glyphSeg(p.x + h, p.y + h, p.x - h, p.y + h)
                        glyphSeg(p.x - h, p.y + h, p.x - h, p.y - h)
                    }
                }

            case .line:
                guard input.points.count >= 2 else { break }
                if shouldDegradeHairlineStroke(input) {
                    hasZoomDependentGeometry = true
                    if input.isHatchLine {
                        var j = 0
                        while j + 1 < input.points.count {
                            appendLineSegment(input.points[j], input.points[j + 1], r, g, b, a)
                            j += 2
                        }
                    } else {
                        appendLineSegment(input.points[0], input.points[1], r, g, b, a)
                    }
                } else if gpuStrokes && input.geomWidth <= 0.0 && input.segmentLineWeights.isEmpty {
                    let widthPx = Self.modelSpaceLineWeightPixels(
                        lineWeightMM: input.lineWeight,
                        displayScale: safeDisplayScale)
                    if input.isHatchLine {
                        var j = 0
                        while j + 1 < input.points.count {
                            appendStrokeSegment(
                                input.points[j], input.points[j + 1],
                                widthPx: widthPx,
                                packedColor: packedColor,
                                entityIndex: input.entityIndex,
                                flags: CADStrokeInstance.flagAntiAlias)
                            j += 2
                        }
                    } else {
                        appendStrokeSegment(
                            input.points[0], input.points[1],
                            widthPx: widthPx,
                            packedColor: packedColor,
                            entityIndex: input.entityIndex,
                            flags: CADStrokeInstance.flagAntiAlias)
                    }
                } else {
                    if input.geomWidth > 0.0 || !input.segmentLineWeights.isEmpty {
                        hasZoomDependentGeometry = true
                    }
                    if input.isHatchLine {
                        var j = 0
                        while j + 1 < input.points.count {
                            appendRenderableSegment(input.points[j], input.points[j + 1], input, r, g, b, a)
                            j += 2
                        }
                    } else {
                        appendRenderableSegment(input.points[0], input.points[1], input, r, g, b, a)
                    }
                }

            case .lines:
                guard input.points.count >= 2 else { break }
                // Screen-space running-anchor decimation. Open inputs
                // always keep their endpoints (sub-pixel dashes still draw
                // their dot, so dashed lines can never vanish); closed
                // sub-pixel loops collapse to a one-segment dot (same
                // dot parity, so isolated loops stay visible).
                // Dash-safe: dash splitting happens upstream at regen,
                // and fragments are open paths that survive here by
                // construction.
                let pathPoints = (zoomFreeGPU && gpuStrokes && input.geomWidth <= 0.0 && input.segmentLineWeights.isEmpty)
                    ? input.points
                    : BlockLOD.decimatedPolyline(
                        input.points, pixelsPerUnit: Double(safePixelZoom))
                guard pathPoints.count >= 2 else { break }
                if shouldDegradeHairlineStroke(input) {
                    hasZoomDependentGeometry = true
                    for k in 0..<(pathPoints.count - 1) {
                        appendLineSegment(pathPoints[k], pathPoints[k + 1], r, g, b, a)
                    }
                } else if gpuStrokes && input.geomWidth <= 0.0 && input.segmentLineWeights.isEmpty {
                    if pathPoints.count < input.points.count {
                        hasZoomDependentGeometry = true
                    }
                    let widthPx = Self.modelSpaceLineWeightPixels(
                        lineWeightMM: input.lineWeight,
                        displayScale: safeDisplayScale)
                    for k in 0..<(pathPoints.count - 1) {
                        appendStrokeSegment(
                            pathPoints[k], pathPoints[k + 1],
                            widthPx: widthPx,
                            packedColor: packedColor,
                            entityIndex: input.entityIndex,
                            flags: CADStrokeInstance.flagAntiAlias)
                    }
                } else {
                    if input.geomWidth > 0.0 || !input.segmentLineWeights.isEmpty || pathPoints.count < input.points.count {
                        hasZoomDependentGeometry = true
                    }
                    appendRenderablePath(pathPoints, input, r, g, b, a)
                }

            case .rect, .rects:
                if gpuStrokes {
                    if input.corners.count == 4 {
                        let c = input.corners
                        appendStrokeSegment(c[0], c[1], widthPx: 1.0, packedColor: packedColor, entityIndex: input.entityIndex, flags: CADStrokeInstance.flagAntiAlias)
                        appendStrokeSegment(c[1], c[2], widthPx: 1.0, packedColor: packedColor, entityIndex: input.entityIndex, flags: CADStrokeInstance.flagAntiAlias)
                        appendStrokeSegment(c[2], c[3], widthPx: 1.0, packedColor: packedColor, entityIndex: input.entityIndex, flags: CADStrokeInstance.flagAntiAlias)
                        appendStrokeSegment(c[3], c[0], widthPx: 1.0, packedColor: packedColor, entityIndex: input.entityIndex, flags: CADStrokeInstance.flagAntiAlias)
                    } else {
                        for rect in input.rects {
                            let p0 = SDL_FPoint(x: rect.x, y: rect.y)
                            let p1 = SDL_FPoint(x: rect.x + rect.w, y: rect.y)
                            let p2 = SDL_FPoint(x: rect.x + rect.w, y: rect.y + rect.h)
                            let p3 = SDL_FPoint(x: rect.x, y: rect.y + rect.h)
                            appendStrokeSegment(p0, p1, widthPx: 1.0, packedColor: packedColor, entityIndex: input.entityIndex, flags: CADStrokeInstance.flagAntiAlias)
                            appendStrokeSegment(p1, p2, widthPx: 1.0, packedColor: packedColor, entityIndex: input.entityIndex, flags: CADStrokeInstance.flagAntiAlias)
                            appendStrokeSegment(p2, p3, widthPx: 1.0, packedColor: packedColor, entityIndex: input.entityIndex, flags: CADStrokeInstance.flagAntiAlias)
                            appendStrokeSegment(p3, p0, widthPx: 1.0, packedColor: packedColor, entityIndex: input.entityIndex, flags: CADStrokeInstance.flagAntiAlias)
                        }
                    }
                } else if input.corners.count == 4 {
                    let c = input.corners
                    vertices.append(CADVertex(x: c[0].x, y: c[0].y, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                    vertices.append(CADVertex(x: c[1].x, y: c[1].y, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))

                    vertices.append(CADVertex(x: c[1].x, y: c[1].y, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                    vertices.append(CADVertex(x: c[2].x, y: c[2].y, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))

                    vertices.append(CADVertex(x: c[2].x, y: c[2].y, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                    vertices.append(CADVertex(x: c[3].x, y: c[3].y, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))

                    vertices.append(CADVertex(x: c[3].x, y: c[3].y, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                    vertices.append(CADVertex(x: c[0].x, y: c[0].y, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                } else {
                    for rect in input.rects {
                        let x1 = rect.x
                        let y1 = rect.y
                        let x2 = rect.x + rect.w
                        let y2 = rect.y + rect.h
                        vertices.append(CADVertex(x: x1, y: y1, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                        vertices.append(CADVertex(x: x2, y: y1, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))

                        vertices.append(CADVertex(x: x2, y: y1, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                        vertices.append(CADVertex(x: x2, y: y2, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))

                        vertices.append(CADVertex(x: x2, y: y2, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                        vertices.append(CADVertex(x: x1, y: y2, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))

                        vertices.append(CADVertex(x: x1, y: y2, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                        vertices.append(CADVertex(x: x1, y: y1, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                    }
                }

            case .fillRect, .fillRects:
                if let g = input.gradientData {
                    func appendGradientVertex(x: Float, y: Float) {
                        let rx = Double(x) - g.minX
                        let ry = Double(y) - g.minY
                        let proj = (rx * g.angleCos + ry * g.angleSin) / g.diag
                        let tc = max(0, min(1, Float(proj)))
                        let gr = Float(g.color1.0) + (Float(g.color2.0) - Float(g.color1.0)) * tc
                        let gg = Float(g.color1.1) + (Float(g.color2.1) - Float(g.color1.1)) * tc
                        let gb = Float(g.color1.2) + (Float(g.color2.2) - Float(g.color1.2)) * tc
                        let ga = Float(g.color1.3) + (Float(g.color2.3) - Float(g.color1.3)) * tc
                        vertices.append(CADVertex(x: x, y: y, r: gr / 255.0, g: gg / 255.0, b: gb / 255.0, a: ga / 255.0, u: 0.0, v: 0.0))
                    }
                    if input.corners.count >= 3 {
                        if input.corners.count % 3 == 0 {
                            for c in input.corners {
                                appendGradientVertex(x: c.x, y: c.y)
                            }
                        } else if input.corners.count == 4 {
                            let c = input.corners
                            appendGradientVertex(x: c[0].x, y: c[0].y)
                            appendGradientVertex(x: c[1].x, y: c[1].y)
                            appendGradientVertex(x: c[2].x, y: c[2].y)

                            appendGradientVertex(x: c[0].x, y: c[0].y)
                            appendGradientVertex(x: c[2].x, y: c[2].y)
                            appendGradientVertex(x: c[3].x, y: c[3].y)
                        } else {
                            let c = input.corners
                            for j in 1..<(c.count - 1) {
                                appendGradientVertex(x: c[0].x, y: c[0].y)
                                appendGradientVertex(x: c[j].x, y: c[j].y)
                                appendGradientVertex(x: c[j+1].x, y: c[j+1].y)
                            }
                        }
                    } else {
                        for rect in input.rects {
                            let x1 = rect.x
                            let y1 = rect.y
                            let x2 = rect.x + rect.w
                            let y2 = rect.y + rect.h
                            appendGradientVertex(x: x1, y: y1)
                            appendGradientVertex(x: x2, y: y1)
                            appendGradientVertex(x: x2, y: y2)

                            appendGradientVertex(x: x1, y: y1)
                            appendGradientVertex(x: x2, y: y2)
                            appendGradientVertex(x: x1, y: y2)
                        }
                    }
                } else {
                    if input.corners.count >= 3 {
                        if input.corners.count % 3 == 0 {
                            for c in input.corners {
                                vertices.append(CADVertex(x: c.x, y: c.y, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                            }
                        } else if input.corners.count == 4 {
                            let c = input.corners
                            vertices.append(CADVertex(x: c[0].x, y: c[0].y, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                            vertices.append(CADVertex(x: c[1].x, y: c[1].y, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                            vertices.append(CADVertex(x: c[2].x, y: c[2].y, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
    
                            vertices.append(CADVertex(x: c[0].x, y: c[0].y, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                            vertices.append(CADVertex(x: c[2].x, y: c[2].y, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                            vertices.append(CADVertex(x: c[3].x, y: c[3].y, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                        } else {
                            let c = input.corners
                            for j in 1..<(c.count - 1) {
                                vertices.append(CADVertex(x: c[0].x, y: c[0].y, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                                vertices.append(CADVertex(x: c[j].x, y: c[j].y, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                                vertices.append(CADVertex(x: c[j+1].x, y: c[j+1].y, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                            }
                        }
                    } else {
                        for rect in input.rects {
                            let x1 = rect.x
                            let y1 = rect.y
                            let x2 = rect.x + rect.w
                            let y2 = rect.y + rect.h
                            vertices.append(CADVertex(x: x1, y: y1, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                            vertices.append(CADVertex(x: x2, y: y1, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                            vertices.append(CADVertex(x: x2, y: y2, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))

                            vertices.append(CADVertex(x: x1, y: y1, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                            vertices.append(CADVertex(x: x2, y: y2, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                            vertices.append(CADVertex(x: x1, y: y2, r: r, g: g, b: b, a: a, u: 0.0, v: 0.0))
                        }
                    }
                }
            }

            }

            // (Removed uvData padding logic as u/v are now embedded in CADVertex)

            let vtxCount = UInt32(vertices.count) - firstVtx
            let strokeCountForInput = UInt32(strokes.count) - firstStroke
            guard vtxCount > 0 || strokeCountForInput > 0 else { continue }

            if strokeCountForInput > 0 {
                if input.isHatchLine { hatchVerts += Int(strokeCountForInput) }
                if !batches.isEmpty && batches.last!.pipelineType == .gpuStroke {
                    batches[batches.count - 1].vertexCount += strokeCountForInput
                } else {
                    batches.append(CADDrawBatch(
                        pipelineType: .gpuStroke,
                        firstVertex: firstStroke,
                        vertexCount: strokeCountForInput,
                        lineWeight: input.lineWeight,
                        imageName: nil,
                        entityIndex: 0))
                }
                continue
            }

            // Phase 2: Set entityIndex on all vertices for this primitive.
            let eIdx = input.entityIndex
            if eIdx != 0 {
                let start = Int(firstVtx)
                let end = vertices.count
                if start < end {
                    // `Array.mutableSpan` is macOS 26+, so this stays on the raw-pointer API. The loop
                    // is a plain exclusive write of one field across a contiguous range.
                    vertices.withUnsafeMutableBufferPointer { buffer in
                        for j in start..<end {
                            buffer[j].entityIndex = eIdx
                        }
                    }
                }
            }

            if input.isHatchLine { hatchVerts += Int(vtxCount) }

            let pipeType: CADPipelineType
            let batchImageName: String?
            if let imageName = input.imageName, !imageName.isEmpty {
                pipeType = .textured
                batchImageName = imageName
            } else if !input.glyphs.isEmpty {
                pipeType = .glyphs
                batchImageName = nil
            } else {
                batchImageName = nil
                switch input.type {
                case .point, .points:
                    pipeType = .triangle
                case .fillRect, .fillRects:
                    pipeType = .triangle
            case .line, .lines:
                // NOTE: .rect/.rects deliberately NOT in this case - their
                // emission appends raw corner vertices as line pairs (never
                // quads), so they belong on the .line pipeline via default:
                if shouldDegradeHairlineStroke(input) {
                    pipeType = .line
                } else if !input.segmentLineWeights.isEmpty || input.lineWeight > 0.25 || input.geomWidth > 0.0 || antiAliasLines {
                    pipeType = antiAliasLines ? .aaLine : .triangle
                } else if effHairlineQuads {
                    pipeType = .triangle
                } else {
                    pipeType = .line
                }
            default:
                pipeType = .line
                }
            }

            // Line weight is baked per-vertex (world width + AA falloff in
            // the vertex UVs) and never read from the batch at draw time, so
            // it must not split batches: runs of the same pipeline merge
            // across weight changes. Triangle fills, AA lines, and SDF glyphs
            // all draw through the same triangle pipeline, so they merge too;
            // per-vertex modes come from `modeRuns`, not the batch. The batch
            // keeps the first input's pipeline; textured image quads (bound
            // per-asset) still split on the image asset.
            let runMode: UnifiedBatchMode
            switch pipeType {
            case .triangle, .line, .point, .textured, .gpuStroke:
                runMode = .solid
            case .aaLine:
                runMode = .aaLine
            case .glyphs:
                runMode = .sdfText
            }
            modeRuns.append(ModeRun(
                firstVertex: firstVtx,
                vertexCount: vtxCount,
                mode: runMode))
            if !batches.isEmpty
                && Self.pipelinesMerge(batches.last!.pipelineType, pipeType)
                && batches.last!.imageName == batchImageName
            {
                batches[batches.count - 1].vertexCount += vtxCount
            } else {
                batches.append(CADDrawBatch(
                    pipelineType: pipeType,
                    firstVertex: firstVtx,
                    vertexCount: vtxCount,
                    lineWeight: input.lineWeight,
                    imageName: batchImageName,
                    entityIndex: batchImageName != nil ? input.entityIndex : 0))
            }
        }

        if cappedInputs > 0 {
            print("[CADVertex] vertex budget exceeded (\(vertices.count) verts, \(strokes.count) strokes) — dropping \(cappedInputs) inputs; zoom in to recover full detail")
        }

        // Mode runs must tile the vertex array exactly: the converter walks
        // runs, not batches, so a gap or overlap would drop or double-tag
        // vertices. Debug-only; release pays nothing.
        assert({
            var cursor: UInt32 = 0
            for run in modeRuns {
                guard run.vertexCount > 0, run.firstVertex == cursor else { return false }
                cursor &+= run.vertexCount
            }
            return cursor == UInt32(vertices.count)
        }(), "mode runs must tile [0, vertexCount) in input order")

        let finalVertexCount = vertices.count
        let outVertices: [CADVertex]
        let outModeRuns: [ModeRun]
        let outUnified: [UnifiedCADVertex]?
        if preconvertUnified {
            outUnified = UnifiedVertexConverter.convert(vertices, modeRuns: modeRuns)
            outVertices = []
            outModeRuns = []
        } else {
            outUnified = nil
            outVertices = vertices
            outModeRuns = modeRuns
        }

        return VertexBuildResult(
            vertices: outVertices,
            batches: batches,
            modeRuns: outModeRuns,
            vertexCount: finalVertexCount,
            unifiedVertices: outUnified,
            strokes: strokes,
            strokeCount: strokes.count,
            hasZoomDependentGeometry: hasZoomDependentGeometry,
            coversEntireDrawing: coversEntireDrawing,
            hatchVerts: hatchVerts,
            capped: cappedInputs > 0,
            regionMinX: region.minX,
            regionMinY: region.minY,
            regionMaxX: region.maxX,
            regionMaxY: region.maxY,
            builtZoom: Double(safePixelZoom),
            mutationGen: mutationGen,
            atlasGeneration: atlasGeneration,
            displayScale: safeDisplayScale
        )
    }

    // MARK: - Async Plumbing (lock-guarded, mirrors CADRendererBridge)

    /// Off-actor entry point. Runs `tessellate`, then stashes the result if
    /// this is still the newest build (token ≥ any already-pending token).
    public nonisolated func build(
        inputs: [TessInput],
        token: Int,
        cameraZoom: Double,
        pixelScale: Float,
        displayScale: Float = 1.0,
        antiAliasLines: Bool,
        hairlineQuads: Bool,
        region: (minX: Double, minY: Double, maxX: Double, maxY: Double),
        mutationGen: Int,
        atlasGeneration: Int = 0,
        gpuStrokes: Bool = false,
        coversEntireDrawing: Bool = false,
        pointReferenceHeight: Double? = nil,
        preconvertUnified: Bool = false,
        coalesceBatches: Bool = false,
        zoomFreeGPU: Bool = false
    ) async {
        let perfStart = DispatchTime.now().uptimeNanoseconds
        guard let result = Self.tessellate(
            inputs, cameraZoom: cameraZoom, pixelScale: pixelScale, displayScale: displayScale,
            antiAliasLines: antiAliasLines, hairlineQuads: hairlineQuads, region: region,
            mutationGen: mutationGen, atlasGeneration: atlasGeneration, gpuStrokes: gpuStrokes,
            coversEntireDrawing: coversEntireDrawing, pointReferenceHeight: pointReferenceHeight,
            preconvertUnified: preconvertUnified, coalesceBatches: coalesceBatches,
            zoomFreeGPU: zoomFreeGPU)
        else {
            // Cancelled mid-loop — don't stash anything.
            return
        }
        let detachedMs = Double(DispatchTime.now().uptimeNanoseconds &- perfStart) / 1_000_000.0
        print("[ZoomPerf] vertex detachedMs=\(String(format: "%.2f", detachedMs)) token=\(token) inputs=\(inputs.count) verts=\(result.vertexCount) strokes=\(result.strokeCount) batches=\(result.batches.count) full=\(coversEntireDrawing ? 1 : 0)")

        pendingLock.withLock {
            // Never let an older build overwrite a newer one that already landed.
            if let existing = pendingBuild, existing.token >= token {
                return
            }
            pendingBuild = (token, result)
        }
    }

    /// Main-thread: returns (and clears) the pending result iff its token
    /// matches `wantToken`. Stale/superseded results are dropped.
    public nonisolated func takePending(forToken wantToken: Int) -> VertexBuildResult? {
        pendingLock.lock()
        guard let p = pendingBuild else {
            pendingLock.unlock()
            return nil
        }
        if p.token != wantToken {
            // Drop older generations; leave newer ones for the frame that catches up.
            if p.token < wantToken { pendingBuild = nil }
            pendingLock.unlock()
            return nil
        }
        pendingBuild = nil
        pendingLock.unlock()
        return p.result
    }

    /// Discards any pending result. Called on tab switch / shutdown.
    public func cancelPending() {
        pendingLock.lock()
        pendingBuild = nil
        pendingLock.unlock()
    }
}
