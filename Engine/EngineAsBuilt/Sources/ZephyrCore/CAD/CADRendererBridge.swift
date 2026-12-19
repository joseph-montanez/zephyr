import Foundation
import SwiftSDL

// Large-file design note:
// Keep this type as the regeneration coordinator. Snapshot compilation,
// render-resource application, and direct-edit mutation are separate services
// to extract through composition; do not add class extensions to spread this
// implementation across files. See Documentation/LargeFileRefactoring.md.

// =========================================================================
// MARK: - CADRendererBridge
//
// The bridge between the CAD document model and the GPU rendering pipeline.
// Converts CAD entities into RenderPrimitives, manages async regeneration
// of geometry, and provides vertex-editing hooks for grip-based direct
// manipulation (vertex/midpoint dragging).
//
// Key responsibilities:
//   - Regenerate geometry from document snapshots asynchronously
//   - Apply regeneration results atomically (generation-tagged to avoid races)
//   - Convert entity geometry to vertex buffers via CADVertexBufferBuilder
//   - Provide vertex-editing access for grip-based direct manipulation

// =========================================================================
// MARK: - CADRendererBridge
// =========================================================================

/// Converts CAD entities from the document into `RenderPrimitive` objects
/// that the existing SDL rendering pipeline can draw.
///
/// Usage (in the render loop):
/// ```swift
/// if document.isDirty {
///     bridge.regenerate(from: document, into: engine.geometryManager)
///     document.isDirty = false
/// }
/// ```
@MainActor
public final class CADRendererBridge {
    public lazy var vertexEditor = CADVertexEditor(bridge: self)
    private let directPrimitiveMover = CADDirectPrimitiveMover()

    /// Maps CAD entity handle → the primitive IDs we created, so we can update/remove them.
    internal var entityPrimitiveMap: [UUID: [SpriteID]] = [:]

    /// Maps CAD entity handle → the text sprite IDs we created, so we can clean them up.
    internal var entitySpriteMap: [UUID: [SpriteID]] = [:]

    /// Raster-image tessellation inputs for the CAD GPU pass, sorted by
    /// draw-order key. Unclipped images render as textured quads interleaved
    /// with vector batches (draw order honored); clipped images keep the
    /// legacy sprite path. Rebuilt in `applySpecs`, cleared in `clear()`.
    /// Main-thread only.
    internal var imageTessInputs: [TessInput] = []
    /// Step 3 glyph quads in draw order (stable-sorted by sortZ like
    /// images). Populated by the main-actor pre-pass in `applySpecs`;
    /// merged into the tessellator stream in `mergeImageInputs`.
    internal var glyphTessInputs: [TessInput] = []
    /// Cached total glyph quad count across `glyphTessInputs` (updated in `applySpecs` / `clear`).
    internal var cachedGlyphQuadCount: Int = 0
    /// Image asset snapshot backing `imageTessInputs`, for main-thread GPU
    /// texture resolution at vertex-buffer upload time. Main-thread only.
    internal var imageAssetsForGPU: [String: CADImageAsset] = [:]

    /// The z-order base for CAD primitives. Incremented per entity to ensure
    /// correct draw order (back-to-front).
    private var nextZ: Double = 0
    /// Pending regeneration results, tagged with the generation they were computed for.
    /// Protected by `pendingLock` — written from the background task, read from the render
    /// loop on the main thread. The generation tag lets the render loop discard results from
    /// a superseded tab/edit instead of displaying them.
    private nonisolated(unsafe) var pendingResults: (
        generation: Int,
        revision: UInt64,
        renderOrigin: CADRenderOrigin,
        autoContrastTrueColor: Bool,
        pointDisplayMode: Int,
        pointDisplaySize: Double,
        results: [EntityResult],
        curveLOD: CurveScreenTessellationContext?,
        curvePlans: [CurveLODEntityPlan],
        unsupportedCurveEntities: Int,
        blockLODBand: Int?,
        hatchLODBand: Int?,
        census: BlockLOD.ContentCensus,
        handleDrawOrders: [UUID: Int]
    )? = nil
    private let pendingLock = NSLock()
    /// Block-LOD band applied by the last full regen (nil = unknown).
    /// Main-thread only, like `appliedCurveLOD`.
    var appliedBlockLODBand: Int?
    /// Exact block auto-collapse flip boundary from the last applied regen.
    /// Main-thread only, like `appliedTextFlipBoundary`.
    var appliedBlockFlipBoundary = BlockLOD.FlipBoundary()
    /// Band of the regen currently in flight (optimistic; cleared on apply).
    /// Main-thread only.
    var blockLODBandInFlight: Int?
    /// Content census seen by the last regen. Band-change regens are
    /// skipped while no zoom-dependent content exists. Main-thread only.
    var lastContentCensus = BlockLOD.ContentCensus()

    /// Band applied for text solid decisions by the last full regen, with
    /// the merged SHX (detached) + TTF (apply) flip boundary at that band.
    /// Main-thread only, like `appliedBlockLODBand`.
    var appliedTextBand: Int?
    /// Text band of the regen currently in flight (optimistic; cleared on apply).
    /// Main-thread only.
    var textBandInFlight: Int?
    /// Merged flip boundary from the last applied regen. Written at the end
    /// of `applySpecs` so the TTF pass is included. Main-thread only.
    var appliedTextFlipBoundary = TextLOD.FlipBoundary()

    /// Band key for zoom-gated block collapse, with hysteresis against the
    /// applied or in-flight band. Returns nil when no regen is needed: auto
    /// is off, the drawing has no block inserts, or the band matches. Text
    /// solid flips have their own exact gate (`desiredTextBand`).
    func desiredBlockLODBand(pixelsPerUnit: Double, autoEnabled: Bool) -> Int? {
        guard autoEnabled, lastContentCensus.blockInserts > 0
        else { return nil }
        guard appliedBlockLODBand != nil, pixelsPerUnit.isFinite, pixelsPerUnit > 0
        else { return nil }
        let want = BlockLOD.stickyBand(
            pixelsPerUnit: pixelsPerUnit,
            current: blockLODBandInFlight ?? appliedBlockLODBand)
        if want == appliedBlockLODBand || want == blockLODBandInFlight { return nil }
        let designZoom = CurveScreenTessellation.designZoom(for: want)
        guard appliedBlockFlipBoundary.wouldFlip(atDesignZoom: designZoom)
        else { return nil }
        return want
    }

    /// Band that needs a full regen because some text would flip between
    /// solid and legible at that band's design zoom. Nil while no regen has
    /// applied a boundary, while the wanted band is applied or in flight,
    /// or while no recorded height crosses the 4px threshold there.
    /// Independent of block auto-collapse, like the hatch gate.
    func desiredTextBand(pixelsPerUnit: Double) -> Int? {
        guard appliedTextBand != nil else { return nil }
        guard pixelsPerUnit.isFinite, pixelsPerUnit > 0 else { return nil }
        let want = BlockLOD.stickyBand(
            pixelsPerUnit: pixelsPerUnit,
            current: textBandInFlight ?? appliedTextBand)
        if want == appliedTextBand || want == textBandInFlight { return nil }
        let designZoom = CurveScreenTessellation.designZoom(for: want)
        guard appliedTextFlipBoundary.wouldFlip(atDesignZoom: designZoom)
        else { return nil }
        return want
    }

    /// Hatch solidification band applied by the last full regen (nil = unknown).
    /// Main-thread only, like `appliedBlockLODBand`. Tracked separately from
    /// the curve band: curve-only refreshes advance `appliedCurveLOD` without
    /// touching hatch specs, so hatches need their own full-regen key.
    var appliedHatchBand: Int?
    /// Hatch band of the regen currently in flight (optimistic; cleared on apply).
    /// Main-thread only.
    var hatchBandInFlight: Int?

    /// Band key for zoom-gated dense-hatch solidification, with hysteresis
    /// against the applied or in-flight hatch band. Returns nil when no regen
    /// is needed: the drawing has no hatch entities, the zoom is degenerate,
    /// or the band matches. Deliberately independent of block auto-collapse:
    /// hatches solidify whether or not inserts collapse.
    func desiredHatchBand(pixelsPerUnit: Double) -> Int? {
        guard lastContentCensus.hatchEntities > 0 else { return nil }
        guard pixelsPerUnit.isFinite, pixelsPerUnit > 0 else { return nil }
        let want = BlockLOD.stickyBand(
            pixelsPerUnit: pixelsPerUnit,
            current: hatchBandInFlight ?? appliedHatchBand)
        if want == appliedHatchBand || want == hatchBandInFlight { return nil }
        return want
    }

    struct CurveLODSlot {
        var plan: CurveLODEntityPlan
        var ids: [SpriteID]
        var entityIndex: UInt32
        var drawOrder: Int = 0
    }
    private var curveSlots: [CurveLODSlot] = []
    private var appliedCurveLOD: CurveScreenTessellationContext?
    private var appliedRevision: UInt64?
    private var appliedGeneration: Int?
    /// Entities with curves that curve-only LOD cannot refresh
    /// (text/image/table mixed with curves). They keep last full-regen
    /// tessellation across zoom bands; reported in [PerfStats].
    internal var curveUnsupportedCount = 0
    private var curveInFlight: CurveScreenTessellationContext?
    private var curveTask: Task<Void, Never>?

    /// Shared Bezier-decomposition cache for spline tessellation.
    /// Content-keyed and thread-safe; full regens and curve-only LOD
    /// refreshes on any thread share repeat definitions instead of
    /// re-running knot insertion.
    public let splineDecompositionCache = SplineDecompositionCache()


    public init() {}

    // MARK: - Regenerate


    /// Clear all previously generated primitives and rebuild from the document.
    /// Async: call with `await`. Handles thread-safety internally.
    /// Thread-safe: accepts a value-typed snapshot. Runs off-actor via
    /// `Task.detached` — must be `nonisolated` since the render loop blocks
    /// the main actor and `await` would never resolve.
    public nonisolated func regenerate(
        fromSnapshot snapshot: CADDocumentSnapshot,
        generation: Int,
        revision: UInt64 = 0,
        simplifyComplexBlocks: Bool,
        into geometryManager: GeometryManager,
        renderOrigin: CADRenderOrigin = .zero,
        splineTessellationDivisor: Double = 5000.0,
        curveTessellation: CurveScreenTessellationContext? = nil,
        blockLOD: BlockLODContext? = nil
    ) async {
        let perfStart = DispatchTime.now().uptimeNanoseconds
        let plan = await Self.computeSpecsWithCurvePlan(
            fromSnapshot: snapshot,
            simplifyComplexBlocks: simplifyComplexBlocks,
            renderOrigin: renderOrigin,
            splineTessellationDivisor: splineTessellationDivisor,
            curveTessellation: curveTessellation,
            blockLOD: blockLOD,
            splineDecompositionCache: splineDecompositionCache)
        let detachedMs = Double(DispatchTime.now().uptimeNanoseconds &- perfStart) / 1_000_000.0
        print("[ZoomPerf] regen detachedMs=\(String(format: "%.2f", detachedMs)) gen=\(generation) entities=\(plan.results.count) census:b\(plan.census.blockInserts)t\(plan.census.textEntities)h\(plan.census.hatchEntities)")
        // Best-effort early-out: if a newer tab/edit cancelled this task, don't publish.
        // The generation guards below + in applyPendingIfNeeded are the authoritative checks.
        if Task.isCancelled { return }
        pendingLock.withLock {
            // Never let an older generation overwrite results from a newer one that already
            // landed (tasks can finish out of order; the newest generation always wins).
            if let existing = pendingResults, existing.generation >= generation { return }
            pendingResults = (
                generation, revision, renderOrigin, snapshot.autoContrastTrueColor,
                snapshot.pointDisplayMode, snapshot.pointDisplaySize, plan.results,
                curveTessellation, plan.curvePlans, plan.unsupportedCurveEntities,
                blockLOD?.band, curveTessellation?.band, plan.census, plan.handleDrawOrders)
        }
    }

    /// Called by the render loop (on the main thread) to apply any pending regeneration whose
    /// generation matches `wantGen`. Results from a superseded generation are discarded.
    ///
    /// The sprite manager, image store, and viewport background are explicit so
    /// secondary (unfocused-window) contexts can apply specs without touching
    /// the primary pipeline's stores. Primary callers pass the engine's own.
    public func applyPendingIfNeeded(
        forGeneration wantGen: Int,
        into geometryManager: GeometryManager,
        spriteManager: SpriteManager,
        imageStore: [String: CADImageAsset],
        viewportBackground: (UInt8, UInt8, UInt8, UInt8),
        splineTessellationDivisor: Double = 5000.0,
        engine: PhrostEngine,
        skipSpatialGrid: Bool = false
    ) -> Bool {
        let applied = pendingLock.withLock { () -> (
            CADRenderOrigin, Bool, Int, Double, [EntityResult],
            UInt64, CurveScreenTessellationContext?, [CurveLODEntityPlan], Int,
            Int?, Int?, BlockLOD.ContentCensus, [UUID: Int]
        )? in
            guard let p = pendingResults else { return nil }
            if p.generation != wantGen {
                // Stale: drop older generations so they can't linger and be applied later.
                // (A pending generation newer than wantGen shouldn't happen — wantGen is the
                //  latest — but if it ever did, leave it for the frame that catches up to it.)
                if p.generation < wantGen { pendingResults = nil }
                return nil
            }
            pendingResults = nil
            return (
                p.renderOrigin, p.autoContrastTrueColor, p.pointDisplayMode,
                p.pointDisplaySize, p.results, p.revision, p.curveLOD,
                p.curvePlans, p.unsupportedCurveEntities,
                p.blockLODBand, p.hatchLODBand, p.census, p.handleDrawOrders)
        }
        guard let (
            renderOrigin, autoContrastTrueColor, pointDisplayMode, pointDisplaySize,
            results, revision, curveLOD, curvePlans, unsupportedCurveEntities,
            blockLODBand, hatchLODBand, census, handleDrawOrders
        ) = applied else { return false }
        geometryManager.renderOrigin = renderOrigin
        geometryManager.autoContrastTrueColor = autoContrastTrueColor
        geometryManager.pointDisplayMode = pointDisplayMode
        geometryManager.pointDisplaySize = pointDisplaySize
        cancelCurveTask()
        let applyStart = DispatchTime.now().uptimeNanoseconds
        let handleToEntityIndex = applySpecs(
            results, into: geometryManager, spriteManager: spriteManager,
            imageStore: imageStore, viewportBackground: viewportBackground,
            engine: engine, curveLODContext: curveLOD,
            detachedTextBoundary: census.detachedTextFlipBoundary,
            handleDrawOrders: handleDrawOrders,
            skipSpatialGrid: skipSpatialGrid)
        let applyMs = Double(DispatchTime.now().uptimeNanoseconds &- applyStart) / 1_000_000.0
        print("[ZoomPerf] regen applyMs=\(String(format: "%.2f", applyMs)) gen=\(wantGen) primitives=\(geometryManager.primitiveCount) textBoundary:solid=\(appliedTextFlipBoundary.largestSolidHeight.map { String(format: "%.4f", $0) } ?? "none") legible=\(appliedTextFlipBoundary.smallestLegibleHeight.map { String(format: "%.4f", $0) } ?? "none")")
        curveSlots = curvePlans.compactMap { plan in
            guard let entityIndex = handleToEntityIndex[plan.handle] else { return nil }
            let entityIDs = entityPrimitiveMap[plan.handle] ?? []
            let ids = Self.curveSlotIDs(for: plan, entityIDs: entityIDs)
            guard !ids.isEmpty || plan.clipPolygonWorld != nil else { return nil }
            return CurveLODSlot(
                plan: plan, ids: ids, entityIndex: entityIndex,
                drawOrder: handleDrawOrders[plan.handle] ?? 0)
        }
        appliedCurveLOD = curveLOD
        appliedRevision = revision
        appliedGeneration = wantGen
        curveUnsupportedCount = unsupportedCurveEntities
        curveInFlight = nil
        appliedBlockLODBand = blockLODBand
        appliedBlockFlipBoundary = census.blockFlipBoundary
        blockLODBandInFlight = nil
        appliedHatchBand = hatchLODBand
        hatchBandInFlight = nil
        appliedTextBand = curveLOD?.band
        textBandInFlight = nil
        lastContentCensus = census
        print("[CADBridge] applySpecs (gen \(wantGen)) done, geomMgr has \(geometryManager.primitiveCount) primitives")
        return true
    }

    /// Check-only peek for the lazy loop: true while a regenerated result
    /// is waiting to be applied on a later frame. Never mutates state.
    public func hasPendingResults() -> Bool {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return pendingResults != nil
    }

    /// Check-only peek for the lazy loop: true while a curve-only LOD
    /// refresh is running or awaiting settle. Never mutates state.
    public var hasCurveWorkInFlight: Bool {
        curveTask != nil || curveInFlight != nil
    }

    /// All bridge-side deferred render work, for the loop's wake predicate.
    public var hasPendingWork: Bool {
        hasPendingResults() || hasCurveWorkInFlight
    }

    /// Discards any pending regeneration results. Called on tab switch to prevent
    /// stale results from a previous document being applied to the new active document.
    public func cancelPending() {
        pendingLock.withLock { pendingResults = nil }
        blockLODBandInFlight = nil
        hatchBandInFlight = nil
        textBandInFlight = nil
        cancelCurveTask()
    }

    /// Drop curve-only LOD state after a document swap or teardown. Full
    /// regeneration rebuilds it; until then no incremental refresh may run.
    public func invalidateCurveLOD() {
        cancelCurveTask()
        curveSlots.removeAll()
        appliedCurveLOD = nil
        appliedRevision = nil
        appliedGeneration = nil
        curveUnsupportedCount = 0
        curveInFlight = nil
        appliedBlockLODBand = nil
        appliedBlockFlipBoundary = BlockLOD.FlipBoundary()
        blockLODBandInFlight = nil
        appliedHatchBand = nil
        hatchBandInFlight = nil
        appliedTextBand = nil
        textBandInFlight = nil
        appliedTextFlipBoundary = TextLOD.FlipBoundary()
        lastContentCensus = BlockLOD.ContentCensus()
    }

    private func cancelCurveTask() {
        curveTask?.cancel()
        curveTask = nil
        curveInFlight = nil
    }

    /// Cancel an in-flight curve-only refresh without dropping the applied
    /// full-build state. Full regeneration calls this before replacing every
    /// spec; document swaps use `invalidateCurveLOD` instead.
    func cancelCurveRefresh() {
        cancelCurveTask()
    }

    enum CurveLODRefresh {
        case none
        case launched
        case requiresFullRegen
    }

    /// Build this frame's LOD key, preserving the previously applied or
    /// in-flight band for hysteresis. Viewport padding is supplied by the
    /// caller so small pans stay inside the previously tessellated region.
    func desiredCurveLOD(
        pixelsPerUnit: Double,
        viewport: ScreenTessellationViewport?,
        allowSolidification: Bool = true
    ) -> CurveScreenTessellationContext? {
        CurveScreenTessellationContext.forPixelsPerUnit(
            pixelsPerUnit,
            currentBand: curveInFlight?.band ?? appliedCurveLOD?.band,
            viewport: viewport,
            allowSolidification: allowSolidification)
    }

    /// Decide whether the applied curve tessellation is still valid for a new
    /// LOD key. Full-document work owns revision changes; this path only
    /// refreshes zoom-band and viewport-region staleness for the same revision.
    /// Spec-build task split between geometry and top-level text. Text
    /// entities cost several times a plain geometry entity (font route
    /// resolution plus layout), so count-proportional splitting strands
    /// all text on one core in text-heavy drawings. Weight 4 tracks the
    /// measured per-entity cost ratio on housing-plan regens.
    nonisolated static func specChunkCounts(
        visibleCount: Int, textCount: Int, totalChunks: Int
    ) -> (geometry: Int, text: Int) {
        let total = max(1, totalChunks)
        let weightedText = max(0, textCount) * 4
        let weightedTotal = max(1, max(0, visibleCount) + weightedText)
        let geometry = visibleCount > 0
            ? max(1, total * max(0, visibleCount) / weightedTotal)
            : 0
        let text = textCount > 0
            ? max(1, total * weightedText / weightedTotal)
            : 0
        return (geometry, text)
    }

    static func isCurveLODContainedSatisfied(applied: CurveScreenTessellationContext, desired: CurveScreenTessellationContext) -> Bool {
        guard desired.band == applied.band else { return false }
        if applied.viewport == nil { return true }
        guard let appliedViewport = applied.viewport, let desiredViewport = desired.viewport else { return false }
        return appliedViewport.contains(desiredViewport)
    }
    func refreshCurveLODIfNeeded(
        generation: Int,
        revision: UInt64,
        context desired: CurveScreenTessellationContext?,
        into geometryManager: GeometryManager,
        viewportBackground: (UInt8, UInt8, UInt8, UInt8)
    ) -> CurveLODRefresh {
        guard let desired,
              let appliedRevision,
              let appliedGeneration,
              let applied = appliedCurveLOD,
              appliedRevision == revision,
              appliedGeneration == generation else { return .none }
        if applied == desired { return .none }
        if curveTask != nil { return .launched }
        if Self.isCurveLODContainedSatisfied(applied: applied, desired: desired) { return .none }
        // No `curveUnsupportedCount` gate here: entities whose curve LOD is
        // unsupported (text/image/table mixed with curves) keep their last
        // full-regen tessellation while supported entities refresh in place.
        // Gating the whole document on one mixed entity turned every zoom
        // band crossing into a full regen (spec explosion + font
        // re-resolution per text entity). Mixed entities self-heal on the
        // next full regen; the live count is reported in [PerfStats].
        guard !curveSlots.isEmpty else {
            appliedCurveLOD = desired
            return .none
        }
        curveTask?.cancel()
        curveInFlight = desired
        let plans = curveSlots.map(\.plan)
        curveTask = Task { [weak self] in
            let perfStart = DispatchTime.now().uptimeNanoseconds
            let splineCache = self?.splineDecompositionCache
            let updates = await Self.computeCurveLODUpdates(
                plans: plans, context: desired, cache: splineCache)
            let detachedMs = Double(DispatchTime.now().uptimeNanoseconds &- perfStart) / 1_000_000.0
            print("[ZoomPerf] curve detachedMs=\(String(format: "%.2f", detachedMs)) gen=\(generation) plans=\(plans.count) updates=\(updates.count) band=\(desired.band)")
            guard !Task.isCancelled else { return }
            self?.publishCurveLODUpdates(
                updates,
                generation: generation,
                revision: revision,
                context: desired,
                into: geometryManager,
                viewportBackground: viewportBackground)
        }
        return .launched
    }

    private func publishCurveLODUpdates(
        _ updates: [CurveLODUpdate],
        generation: Int,
        revision: UInt64,
        context: CurveScreenTessellationContext,
        into geometryManager: GeometryManager,
        viewportBackground: (UInt8, UInt8, UInt8, UInt8)
    ) {
        defer {
            if curveInFlight == context { curveInFlight = nil }
            curveTask = nil
        }
        guard appliedRevision == revision, appliedGeneration == generation else { return }
        let applyStart = DispatchTime.now().uptimeNanoseconds
        let outcome = Self.applyCurveLODUpdates(
            updates,
            slots: &curveSlots,
            into: geometryManager,
            entityPrimitiveMap: &entityPrimitiveMap,
            viewportBackground: viewportBackground)
        if outcome.gridNeedsRebuild { geometryManager.invalidateGrid() }
        let applyMs = Double(DispatchTime.now().uptimeNanoseconds &- applyStart) / 1_000_000.0
        print("[ZoomPerf] curve applyMs=\(String(format: "%.2f", applyMs)) gen=\(generation) applied=\(outcome.applied) inPlace=\(outcome.inPlace) gridInvalidated=\(outcome.gridNeedsRebuild ? 1 : 0)")
        appliedCurveLOD = context
    }

    struct CurveLODUpdate: Sendable {
        let handle: UUID
        let orderIndex: Int
        let specs: [PrimitiveSpec]
        let diagnostics: CurveTessellationDiagnostics
    }

    nonisolated static func computeCurveLODUpdates(
        plans: [CurveLODEntityPlan],
        context: CurveScreenTessellationContext,
        cache: SplineDecompositionCache? = nil
    ) async -> [CurveLODUpdate] {
        // Count curve-bearing primitives (not plans) so the shared refresh
        // budget matches the full-regen path, which divides the same total
        // over the drawing's curve-bearing primitive count. Counting plans
        // here would hand each curve a larger cap than full regen at the
        // same band and do strictly more tessellation work than it replaces.
        let curvePrimitiveTotal = plans.reduce(0) { partial, plan in
            partial + plan.primitives.reduce(0) { inner, item in
                inner + (CADPrimitiveGenerator.isCurveBearing(item.primitive) ? 1 : 0)
            }
        }
        let perPrimitive = context.budgetedMaximumSegments(
            curveCount: max(1, curvePrimitiveTotal))
        let planContext = CurveScreenTessellationContext(
            pixelsPerUnit: context.pixelsPerUnit,
            band: context.band,
            designZoom: context.designZoom,
            viewport: context.viewport,
            maximumSegments: perPrimitive,
            maximumDepth: context.maximumDepth,
            totalMaximumSegments: context.totalMaximumSegments,
            allowSolidification: context.allowSolidification)
        let orderedPlans = plans.sorted(by: { $0.orderIndex < $1.orderIndex })
        var updates: [CurveLODUpdate] = []
        updates.reserveCapacity(orderedPlans.count)
        if !orderedPlans.isEmpty {
            // Chunk curve-bearing entities by primitive weight across a task
            // group, mirroring the full-regen path: a serial loop here makes
            // band-crossing settle single-threaded while full regen fans out,
            // so on curve-heavy drawings the "cheap" path costs more.
            let numProcessors = ProcessInfo.processInfo.activeProcessorCount
            let numChunks = max(1, min(orderedPlans.count, numProcessors * 2))
            let totalWeight = orderedPlans.reduce(0) {
                $0 + max(1, $1.primitives.count)
            }
            let targetWeight = max(1, (totalWeight + numChunks - 1) / numChunks)
            var chunkRanges: [Range<Int>] = []
            var rangeStart = 0
            var rangeWeight = 0
            for (i, plan) in orderedPlans.enumerated() {
                rangeWeight += max(1, plan.primitives.count)
                if rangeWeight >= targetWeight, i + 1 < orderedPlans.count,
                   chunkRanges.count + 1 < numChunks {
                    chunkRanges.append(rangeStart..<(i + 1))
                    rangeStart = i + 1
                    rangeWeight = 0
                }
            }
            if rangeStart < orderedPlans.count {
                chunkRanges.append(rangeStart..<orderedPlans.count)
            }
            updates = await withTaskGroup(of: [CurveLODUpdate].self) { group in
                for range in chunkRanges {
                    let chunk = Array(orderedPlans[range])
                    let chunkContext = planContext
                    group.addTask {
                        var chunkUpdates: [CurveLODUpdate] = []
                        chunkUpdates.reserveCapacity(chunk.count)
                        for plan in chunk {
                            if let update = Self.makeCurveLODUpdate(
                                for: plan, context: chunkContext, cache: cache)
                            {
                                chunkUpdates.append(update)
                            }
                        }
                        return chunkUpdates
                    }
                }
                var combined: [CurveLODUpdate] = []
                combined.reserveCapacity(orderedPlans.count)
                for await chunkUpdates in group {
                    combined.append(contentsOf: chunkUpdates)
                }
                // Deterministic order regardless of chunk finish order.
                return combined.sorted(by: { $0.orderIndex < $1.orderIndex })
            }
        }
        let clamped = updates.reduce(0) { $0 + $1.diagnostics.clampedCurves }
        if clamped > 0 {
            print("[CADBridge] curve LOD refresh clamped \(clamped) curves")
        }
        let hatchPatterns = updates.reduce(0) { $0 + $1.diagnostics.hatchPatternBuilds }
        let hatchSolids = updates.reduce(0) { $0 + $1.diagnostics.hatchSolidBuilds }
        if hatchPatterns > 0 || hatchSolids > 0 {
            let patternNs = updates.reduce(UInt64(0)) { $0 &+ $1.diagnostics.hatchPatternCpuNs }
            let solidNs = updates.reduce(UInt64(0)) { $0 &+ $1.diagnostics.hatchSolidCpuNs }
            let hatchLines = updates.reduce(0) { $0 + $1.diagnostics.hatchPatternLines }
            print("[ZoomPerf] curve hatch patternCpuMs=\(String(format: "%.2f", Double(patternNs) / 1_000_000.0)) patterns=\(hatchPatterns) lines=\(hatchLines) solidCpuMs=\(String(format: "%.2f", Double(solidNs) / 1_000_000.0)) solids=\(hatchSolids)")
        }
        return updates
    }

    /// Regenerate one curve-bearing entity's specs at a new LOD context.
    /// Pure compute (no geometry writes), safe to run on a task-group worker.
    private nonisolated static func makeCurveLODUpdate(
        for plan: CurveLODEntityPlan,
        context planContext: CurveScreenTessellationContext,
        cache: SplineDecompositionCache? = nil
    ) -> CurveLODUpdate? {
        var specs: [PrimitiveSpec] = []
        var diagnostics = CurveTessellationDiagnostics()
        for item in plan.primitives {
            let generated = CADPrimitiveGenerator.computePrimitiveSpecs(
                from: item.primitive,
                transform: plan.transform,
                color: item.color,
                z: item.z,
                lineType: item.lineType,
                lineWeight: item.lineWeight,
                lineTypeScale: item.lineTypeScale,
                geomWidth: item.geomWidth,
                textWidthFactor: item.textWidthFactor,
                textObliqueAngle: item.textObliqueAngle,
                textStyleFonts: plan.textStyleFonts,
                linetypePatterns: plan.linetypePatterns,
                opacityMultiplier: item.opacityMultiplier,
                penStrokeBrushSettings: item.brush,
                penStrokeStabilizationSettings: item.stabilization,
                penStrokeUnitScaleFromMM: plan.unitScaleFromMM,
                renderOrigin: plan.renderOrigin,
                splineTessellationDivisor: 5000.0,
                curveTessellation: planContext,
                diagnostics: &diagnostics,
                isTrueColor: item.isTrueColor,
                splineDecompositionCache: cache,
                isDimensionDefpoint: item.isDimensionDefpoint)
            specs.append(contentsOf: generated)
        }
        if let clipWorld = plan.clipPolygonWorld, clipWorld.count >= 3 {
            let renderPolygon = clipWorld.map {
                SDL_FPoint(
                    x: plan.renderOrigin.localX($0.x),
                    y: plan.renderOrigin.localY($0.y))
            }
            specs = CADRenderClipper.clip(
                specs: specs,
                polygon: renderPolygon,
                inverted: plan.clipInverted)
        }
        guard !specs.isEmpty || plan.clipPolygonWorld != nil else { return nil }
        return CurveLODUpdate(
            handle: plan.handle,
            orderIndex: plan.orderIndex,
            specs: specs,
            diagnostics: diagnostics)
    }

    struct CurveApplyOutcome {
        var applied: Int = 0
        /// Updates swapped in place, keeping sprite IDs and grid filing.
        var inPlace: Int = 0
        /// An in-place swap grew past its filed grid cells (or any update
        /// took the remove/add path): the spatial grid needs invalidation.
        var gridNeedsRebuild: Bool = false
    }

    /// Geometry payload `PrimitiveSpec.addTo` would store for this spec,
    /// without the post-creation style fields. Mirrors that switch exactly
    /// so an in-place swap lands byte-identical primitive state.
    static func specPayload(
        for spec: PrimitiveSpec, renderOrigin: CADRenderOrigin
    ) -> (type: PrimitiveType, points: [SDL_FPoint], rects: [SDL_FRect], corners: [SDL_FPoint]) {
        let worldZero = SDL_FPoint(
            x: renderOrigin.localX(0.0), y: renderOrigin.localY(0.0))
        switch spec.type {
        case .point:
            return (.point, [spec.points.first ?? worldZero], [], [])
        case .line:
            if spec.points.count >= 2 {
                return (.line, [spec.points[0], spec.points[1]], [], [])
            }
            return (.point, [worldZero], [], [])
        case .lines:
            return (.lines, spec.points, [], [])
        case .fillRect:
            if !spec.corners.isEmpty {
                return (.fillRect, [], [], spec.corners)
            }
            if let rect = spec.rects.first {
                return (.fillRect, [], [rect], [])
            }
            return (.point, [worldZero], [], [])
        case .fillRects:
            if let rect = spec.rects.first {
                return (.fillRect, [], [rect], [])
            }
            return (.point, [worldZero], [], [])
        case .rect:
            if !spec.corners.isEmpty {
                return (.lines, spec.corners, [], [])
            }
            if let rect = spec.rects.first {
                return (.rect, [], [rect], [])
            }
            return (.point, [worldZero], [], [])
        case .points, .rects:
            return (.point, [worldZero], [], [])
        }
    }

    /// True when an existing primitive already carries everything `addTo`
    /// would set from this spec (type, z, color, and style fields), so only
    /// the geometry payload may change in place.
    static func specMatchesInPlace(
        _ spec: PrimitiveSpec,
        payloadType: PrimitiveType,
        prim: RenderPrimitive,
        viewportBackground: (UInt8, UInt8, UInt8, UInt8)
    ) -> Bool {
        guard !prim.isScreenSpace, prim.type == payloadType, prim.z == spec.z
        else { return false }
        let effectiveColor = spec.usesViewportBackground
            ? viewportBackground
            : spec.color
        guard prim.color == effectiveColor
        else { return false }
        guard prim.lineWeight == spec.lineWeight,
              prim.geomWidth == spec.geomWidth,
              prim.segmentLineWeights == spec.segmentLineWeights,
              prim.isHatchLine == spec.isHatchLine,
              prim.hatchSpacing == spec.hatchSpacing,
              prim.usesViewportBackgroundColor == spec.usesViewportBackground,
              prim.isTrueColor == spec.isTrueColor,
              prim.isDimensionDefpoint == spec.isDimensionDefpoint
        else { return false }
        switch (prim.gradientData, spec.gradientData) {
        case (nil, nil):
            return true
        case let (old?, new?):
            return old.color1 == new.color1 && old.color2 == new.color2
                && old.angleCos == new.angleCos && old.angleSin == new.angleSin
                && old.minX == new.minX && old.minY == new.minY
                && old.diag == new.diag
        default:
            return false
        }
    }

    /// Collect the primitive IDs belonging to a plan's curve-bearing spec ranges.
    static func curveSlotIDs(
        for plan: CurveLODEntityPlan,
        entityIDs: [SpriteID]
    ) -> [SpriteID] {
        var ids: [SpriteID] = []
        let total = plan.primitives.reduce(0) { $0 + $1.specRange.count }
        ids.reserveCapacity(total)
        for prim in plan.primitives {
            guard prim.specRange.lowerBound >= 0,
                  prim.specRange.upperBound <= entityIDs.count else { continue }
            ids.append(contentsOf: entityIDs[prim.specRange])
        }
        return ids
    }

    /// Replace curve-bearing spec slices for curve-bearing entities. When an
    /// update has the same spec count, types, and styles as the stored
    /// primitives, payloads swap in place: sprite IDs, z order, and grid
    /// filing survive. Any mismatch takes the remove/add path, which also
    /// forces a grid rebuild (positions shift after re-sort).
    static func applyCurveLODUpdates(
        _ updates: [CurveLODUpdate],
        slots: inout [CurveLODSlot],
        into geometryManager: GeometryManager,
        entityPrimitiveMap: inout [UUID: [SpriteID]],
        viewportBackground: (UInt8, UInt8, UInt8, UInt8)
    ) -> CurveApplyOutcome {
        var slotIndexesByHandle: [UUID: Int] = [:]
        slotIndexesByHandle.reserveCapacity(slots.count)
        for (index, slot) in slots.enumerated() {
            slotIndexesByHandle[slot.plan.handle] = index
        }
        var outcome = CurveApplyOutcome()
        for update in updates.sorted(by: { $0.orderIndex < $1.orderIndex }) {
            guard let slotIndex = slotIndexesByHandle[update.handle] else { continue }
            let oldIDs = slots[slotIndex].ids

            if oldIDs.isEmpty && update.specs.isEmpty {
                outcome.applied += 1
                continue
            }

            var payloads: [(points: [SDL_FPoint], rects: [SDL_FRect], corners: [SDL_FPoint])]?
            if oldIDs.count == update.specs.count, !oldIDs.isEmpty {
                var candidate: [(points: [SDL_FPoint], rects: [SDL_FRect], corners: [SDL_FPoint])] = []
                candidate.reserveCapacity(oldIDs.count)
                var compatible = true
                for (id, spec) in zip(oldIDs, update.specs) {
                    guard let prim = geometryManager.getPrimitive(id: id) else {
                        compatible = false
                        break
                    }
                    let payload = specPayload(
                        for: spec, renderOrigin: geometryManager.renderOrigin)
                    guard specMatchesInPlace(
                        spec, payloadType: payload.type, prim: prim,
                        viewportBackground: viewportBackground)
                    else {
                        compatible = false
                        break
                    }
                    candidate.append(
                        (payload.points, payload.rects, payload.corners))
                }
                if compatible { payloads = candidate }
            }

            if let payloads {
                for (id, payload) in zip(oldIDs, payloads) {
                    let result = geometryManager.replacePayloadInPlace(
                        id: id, points: payload.points,
                        rects: payload.rects, corners: payload.corners)
                    if result == .swappedBeyondFiledCells {
                        outcome.gridNeedsRebuild = true
                    }
                }
                outcome.inPlace += 1
                outcome.applied += 1
                continue
            }

            for id in oldIDs {
                geometryManager.removePrimitive(id: id)
            }
            var newIDs: [SpriteID] = []
            newIDs.reserveCapacity(update.specs.count)
            for spec in update.specs {
                let id = spec.addTo(
                    geometryManager,
                    viewportBackground: viewportBackground)
                if let prim = geometryManager.getPrimitive(id: id) {
                    prim.entityIndex = slots[slotIndex].entityIndex
                    prim.drawOrder = slots[slotIndex].drawOrder
                }
                newIDs.append(id)
            }
            slots[slotIndex].ids = newIDs
            if var existing = entityPrimitiveMap[update.handle] {
                if !oldIDs.isEmpty {
                    let removed = Set(oldIDs)
                    existing.removeAll { removed.contains($0) }
                }
                existing.append(contentsOf: newIDs)
                entityPrimitiveMap[update.handle] = existing
            } else {
                entityPrimitiveMap[update.handle] = newIDs
            }
            outcome.gridNeedsRebuild = true
            outcome.applied += 1
        }
        return outcome
    }

    private struct ResolvedPrimitiveStyle: Sendable {
        let color: ColorRGBA
        let lineType: String
        let lineWeight: Double
        let lineTypeScale: Double
        let geomWidth: Double
        let opacityMultiplier: Double
        /// False when the primitive's own style layer is hidden.
        let isVisible: Bool
        let isTrueColor: Bool
    }

    /// Everything needed to retessellate one curve-bearing entity without
    /// retaining the document snapshot. Stored geometry stays analytic; only
    /// the generated screen-space specs are replaced on zoom-band changes.
    struct CurveLODPrimitive: Sendable {
        let primitive: CADPrimitive
        let color: (UInt8, UInt8, UInt8, UInt8)
        let lineType: String
        let lineWeight: Double
        let lineTypeScale: Double
        let geomWidth: Double
        let textWidthFactor: Double
        let textObliqueAngle: Double
        let opacityMultiplier: Double
        let isTrueColor: Bool
        let isDimensionDefpoint: Bool
        let brush: PenStrokeBrushSettings?
        let stabilization: PenStrokeStabilizationSettings?
        let z: Double
        let specRange: Range<Int>

        init(
            primitive: CADPrimitive,
            color: (UInt8, UInt8, UInt8, UInt8),
            lineType: String,
            lineWeight: Double,
            lineTypeScale: Double,
            geomWidth: Double,
            textWidthFactor: Double,
            textObliqueAngle: Double,
            opacityMultiplier: Double,
            isTrueColor: Bool,
            isDimensionDefpoint: Bool = false,
            brush: PenStrokeBrushSettings?,
            stabilization: PenStrokeStabilizationSettings?,
            z: Double,
            specRange: Range<Int> = 0..<0
        ) {
            self.primitive = primitive
            self.color = color
            self.lineType = lineType
            self.lineWeight = lineWeight
            self.lineTypeScale = lineTypeScale
            self.geomWidth = geomWidth
            self.textWidthFactor = textWidthFactor
            self.textObliqueAngle = textObliqueAngle
            self.opacityMultiplier = opacityMultiplier
            self.isTrueColor = isTrueColor
            self.isDimensionDefpoint = isDimensionDefpoint
            self.brush = brush
            self.stabilization = stabilization
            self.z = z
            self.specRange = specRange
        }
    }

    struct CurveLODEntityPlan: Sendable {
        let handle: UUID
        let orderIndex: Int
        let transform: Transform3D
        let renderOrigin: CADRenderOrigin
        let textStyleFonts: [String: String]
        let linetypePatterns: [String: [Double]]
        let unitScaleFromMM: Double
        let baseZ: Double
        let color: ColorRGBA
        let clipPolygonWorld: [Vector3]?
        let clipInverted: Bool
        let showClipFrame: Bool
        let primitives: [CurveLODPrimitive]
    }

    private nonisolated static func explicitColor(of primitive: CADPrimitive) -> ColorRGBA? {
        switch primitive {
        case .point(_, let color): return color
        case .line(_, _, let color): return color
        case .rect(_, _, let color): return color
        case .fillRect(_, _, let color): return color
        case .polygon(_, let color): return color
        case .polyline(_, let color): return color
        case .fillPolygon(_, let color): return color
        case .fillComplexPolygon(_, _, let color): return color
        case .gradient: return nil
        case .circle(_, _, let color): return color
        case .arc(_, _, _, _, let color): return color
        case .spline(_, _, _, _, let color): return color
        case .penStroke(_, _, let color): return color
        case .text(_, _, _, _, _, _, _, _, let color): return color
        case .ellipse(_, _, _, let color): return color
        case .hatch(_, _, _, _, let color, _): return color
        case .hatchPath(_, _, _, _, _, let color, _): return color
        case .ray(_, _, let color): return color
        case .xline(_, _, let color): return color
        case .image(_, _, _, _, _, let color): return color
        case .table(_, _, let color): return color
        }
    }

    private nonisolated static func inheritingColor(
        _ inheritedColor: ColorRGBA?,
        into primitive: CADPrimitive
    ) -> CADPrimitive {
        guard let inheritedColor, explicitColor(of: primitive) == nil else {
            return primitive
        }

        switch primitive {
        case .line(let start, let end, _):
            return .line(start: start, end: end, color: inheritedColor)
        case .fillRect(let origin, let size, _):
            return .fillRect(origin: origin, size: size, color: inheritedColor)
        case .text(
            let position, let text, let height, let rotation, let style,
            let alignH, let alignV, let mtextWidth, _
        ):
            return .text(
                position: position,
                text: text,
                height: height,
                rotation: rotation,
                style: style,
                alignH: alignH,
                alignV: alignV,
                mtextWidth: mtextWidth,
                color: inheritedColor)
        default:
            return primitive
        }
    }

    /// Table expansion shared by the render loop: `.table` primitives become
    /// tessellated visuals, and generated cell text carries an explicit-height
    /// marker so the style fixed-height rule treats it like MTEXT nominal
    /// heights instead of clobbering it with the resolved style height.
    nonisolated static func expandedGeometryWithTableTextOverrides(
        geometry: [CADPrimitive],
        primitiveStyles: [Int: CADPrimitiveStyle],
        primitiveXData: [Int: [String: XDataValue]]
    ) -> (
        geometry: [(index: Int, primitive: CADPrimitive)],
        styles: [Int: CADPrimitiveStyle],
        xdata: [Int: [String: XDataValue]]
    ) {
        var styles = primitiveStyles
        var xdata = primitiveXData
        var nextSyntheticIndex = max(
            geometry.count,
            (styles.keys.max() ?? -1) + 1,
            (xdata.keys.max() ?? -1) + 1)
        let expanded: [(index: Int, primitive: CADPrimitive)] =
            geometry.enumerated().flatMap { item -> [(index: Int, primitive: CADPrimitive)] in
                if case .table(let data, let origin, let tableColor) = item.element {
                    var out: [(index: Int, primitive: CADPrimitive)] = []
                    for visual in DataTableTessellator.generateVisualPrimitives(
                        data: data,
                        origin: origin
                    ) {
                        let colored = inheritingColor(tableColor, into: visual)
                        if case .text = colored {
                            let synthetic = nextSyntheticIndex
                            nextSyntheticIndex += 1
                            if let style = primitiveStyles[item.offset] {
                                styles[synthetic] = style
                            }
                            var markers = primitiveXData[item.offset] ?? [:]
                            markers["dxf.textHeightOverride"] = .int(1)
                            markers["dxf.textEntityType"] = .string("MTEXT")
                            xdata[synthetic] = markers
                            out.append((index: synthetic, primitive: colored))
                        } else {
                            out.append((index: item.offset, primitive: colored))
                        }
                    }
                    return out
                }
                return [(index: item.offset, primitive: item.element)]
            }
        return (expanded, styles, xdata)
    }

    /// Placeholder geometry for an xref whose content is not loaded:
    /// a 10×10 frame with diagonals, labelled with the block name.
    /// Also gives hit-testing/grips something bounded to work with.
    public nonisolated static func unresolvedXrefPlaceholder(blockName: String) -> [CADPrimitive] {
        let s = 10.0
        func pt(_ x: Double, _ y: Double) -> Vector3 { Vector3(x: x, y: y, z: 0) }
        return [
            .line(start: pt(0, 0), end: pt(s, 0), color: nil),
            .line(start: pt(s, 0), end: pt(s, s), color: nil),
            .line(start: pt(s, s), end: pt(0, s), color: nil),
            .line(start: pt(0, s), end: pt(0, 0), color: nil),
            .line(start: pt(0, 0), end: pt(s, s), color: nil),
            .line(start: pt(s, 0), end: pt(0, s), color: nil),
            .text(position: pt(0, -1.5), text: blockName, height: 1.8,
                  rotation: 0, style: nil, alignH: 0, alignV: 0,
                  mtextWidth: nil, color: nil),
        ]
    }

    private nonisolated static func isFillPrimitive(_ primitive: CADPrimitive) -> Bool {
        switch primitive {
        case .fillRect, .fillPolygon, .fillComplexPolygon, .gradient, .hatch,
             .hatchPath, .image:
            return true
        default:
            return false
        }
    }

    private nonisolated static func isNonconstantAttributeDefinition(
        _ xdata: [String: XDataValue]
    ) -> Bool {
        guard case .string(let type) = xdata["dxf.attributeType"],
              type.caseInsensitiveCompare("ATTDEF") == .orderedSame else {
            return false
        }
        let flags: Int
        if case .int(let value) = xdata["dxf.attributeFlags"] {
            flags = value
        } else {
            flags = 0
        }
        return (flags & 2) == 0
    }

    private nonisolated static func resolvedPrimitiveStyle(
        primitive: CADPrimitive,
        style: CADPrimitiveStyle?,
        entityColor: ColorRGBA,
        entityLineType: String,
        entityLineWeight: Double,
        entityLineTypeScale: Double,
        entityGeomWidth: Double,
        entityLayerOpacity: Double,
        entityIsTrueColor: Bool = false,
        layersByName: [String: Layer],
        display: LayerDisplayOptions = .default
    ) -> ResolvedPrimitiveStyle {
        let styleLayer: Layer?
        if let name = style?.layerName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty,
           name != "0" {
            styleLayer = layersByName[name.uppercased()]
        } else {
            styleLayer = nil
        }

        let color: ColorRGBA
        if let explicit = Self.explicitColor(of: primitive) ?? style?.color {
            color = explicit
        } else if style?.isColorByBlock == true {
            color = entityColor
        } else if let styleLayer {
            color = styleLayer.color
        } else {
            color = entityColor
        }

        let lineType: String
        if let style {
            let raw = style.lineType?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "BYLAYER"
            switch raw.uppercased() {
            case "", "BYLAYER": lineType = styleLayer?.lineType ?? entityLineType
            case "BYBLOCK": lineType = entityLineType
            default: lineType = raw
            }
        } else {
            lineType = entityLineType
        }

        let lineWeight: Double
        if let style {
            if style.isLineWeightByBlock {
                lineWeight = entityLineWeight
            } else if let explicit = style.lineWeight, explicit >= 0 {
                lineWeight = explicit
            } else {
                lineWeight = styleLayer?.lineWeight ?? entityLineWeight
            }
        } else {
            lineWeight = entityLineWeight
        }

        let rawLayerOpacity = styleLayer?.opacity ?? entityLayerOpacity
        let styleLockFade = LayerAccess.lockedFadeMultiplier(
            layer: styleLayer, fadePercent: display.lockFadePercent)
        let sourceLayerOpacity =
            (display.transparencyShown ? rawLayerOpacity : 1.0) * styleLockFade
        let opacityMultiplier = max(0.0, min(1.0,
            sourceLayerOpacity * (style?.opacity ?? 1.0)))
        let adjustedColor = ColorRGBA(
            r: color.r,
            g: color.g,
            b: color.b,
            a: UInt8(min(255, Double(color.a) * opacityMultiplier)))

        let isTrueColor: Bool = {
            if let expl = Self.explicitColor(of: primitive) {
                // Entity-declared colors keep their xdata source: explicit
                // TrueColor renders raw even when its RGB matches an ACI
                // entry (white == ACI 7). Unknown-source colors still fall
                // through to RGB classification below.
                if expl == entityColor, entityIsTrueColor { return true }
                return !DXFColorTable.isACI(expl)
            }
            if let styleColor = style?.color {
                return !DXFColorTable.isACI(styleColor)
            }
            return entityIsTrueColor
        }()

        return ResolvedPrimitiveStyle(
            color: adjustedColor,
            lineType: lineType,
            lineWeight: display.effectiveLineWeight(lineWeight),
            lineTypeScale: entityLineTypeScale * (style?.lineTypeScale ?? 1.0),
            geomWidth: style?.geomWidth ?? entityGeomWidth,
            opacityMultiplier: opacityMultiplier,
            isVisible: styleLayer.map { LayerAccess.isDrawn($0) } ?? true,
            isTrueColor: isTrueColor)
    }

    private nonisolated static func makeTextBackgroundSpec(
        text: String,
        origin: Vector3,
        height: Double,
        rotation: Double,
        alignH: Int,
        alignV: Int,
        maxWidth: Double?,
        scale: Double,
        color: ColorRGBA?,
        usesViewportColor: Bool,
        z: Double,
        renderOrigin: CADRenderOrigin,
        fontFile: String? = nil,
        widthFactor: Double = 1.0,
        obliqueAngle: Double = 0.0,
        fitWidth: Double? = nil,
        mirrorX: Bool = false,
        mirrorY: Bool = false,
        textVertical: Bool = false,
        lineSpacingFactor: Double = 1.0
    ) -> PrimitiveSpec? {
        guard scale >= 1.0, usesViewportColor || color != nil else { return nil }
        // SHX text measures with the same metrics the vector route renders
        // with so the background matches the ink; anything else keeps the
        // legacy estimate.
        let measured: (minX: Double, maxX: Double, minY: Double, maxY: Double)?
        if let fontFile, !fontFile.isEmpty,
           let font = CADFontManager.getOrLoadSHXFont(
               filename: fontFile, allowFallback: false) {
            measured = CADTextMeasurement.measuredBoundsDirect(
                text: text,
                font: font,
                height: height,
                widthFactor: widthFactor,
                obliqueAngle: obliqueAngle,
                alignH: alignH,
                alignV: alignV,
                maxWidth: maxWidth,
                fitWidth: fitWidth,
                mirrorX: mirrorX, mirrorY: mirrorY,
                vertical: textVertical, lineSpacingFactor: lineSpacingFactor)
        } else {
            measured = nil
        }
        let bounds = measured ?? CADEntity.estimateTextLocalBounds(
            text: text,
            height: height,
            alignH: alignH,
            alignV: alignV,
            mtextWidth: maxWidth)
        let margin = max(0.0, (scale - 1.0) * height * 0.5)
        let localCorners = [
            (bounds.minX - margin, bounds.minY - margin),
            (bounds.maxX + margin, bounds.minY - margin),
            (bounds.maxX + margin, bounds.maxY + margin),
            (bounds.minX - margin, bounds.maxY + margin),
        ]
        let cosR = cos(rotation)
        let sinR = sin(rotation)
        let corners = localCorners.map { local -> SDL_FPoint in
            SDL_FPoint(
                x: renderOrigin.localX(origin.x + local.0 * cosR - local.1 * sinR),
                y: renderOrigin.localY(origin.y + local.0 * sinR + local.1 * cosR))
        }
        let rgba = color.map { ($0.r, $0.g, $0.b, $0.a) } ?? (0, 0, 0, 255)
        return PrimitiveSpec(
            type: .fillRect,
            points: [],
            rects: [],
            corners: corners,
            z: z,
            color: rgba,
            usesViewportBackground: usesViewportColor)
    }

    /// >=1px world floor for far-text solid blocks (mirrors the
    /// collapsed-box clamp). Zero disables the clamp when no live zoom is
    /// available.
    private nonisolated static func textLODMinWorld(
        _ lod: CurveScreenTessellationContext?
    ) -> Double {
        guard let ppu = lod?.pixelsPerUnit, ppu.isFinite, ppu > 0 else { return 0 }
        return BlockLOD.minBoxPixels / ppu
    }

    /// Sprite alpha multiplier for raster/PDF underlays from per-instance
    /// adjust state (IMAGEADJUST fade via `CADImageAdjustMetadata`,
    /// PDFADJUST fade via `CADPdfUnderlayParams`). 1 = opaque.
    nonisolated static func imageFadeMultiplier(for entity: CADEntity) -> Double {
        if let params = CADPdfUnderlayMetadata.value(from: entity) {
            return max(0, min(1, 1 - Double(params.fade) / 100))
        }
        if let adjust = CADImageAdjustMetadata.value(from: entity) {
            return adjust.alphaMultiplier
        }
        return 1
    }

    /// Tint with alpha scaled by a fade multiplier (no-op at 1).
    nonisolated static func fadedTint(
        _ color: ColorRGBA, multiplier: Double
    ) -> ColorRGBA {
        guard multiplier < 1 else { return color }
        var faded = color
        faded.a = UInt8((Double(color.a) * multiplier).rounded())
        return faded
    }

    /// ShowPlotStyles preview gate: when the snapshot's layout shows plot
    /// styles (DXF 70 bit 2) and names a loadable CTB/STB table, map one
    /// resolved object color through it; otherwise return the input
    /// unchanged. Pure computation over value types — safe for any thread.
    nonisolated static func previewPlotStyle(
        entity: CADEntity,
        layer: Layer,
        objectColor: ColorRGBA,
        objectIsTrueColor: Bool,
        snapshot: CADDocumentSnapshot
    ) -> (ColorRGBA, Bool) {
        guard let settings = snapshot.plotSettings,
              settings.plotFlags & 2 != 0,
              !settings.styleSheet.isEmpty,
              let table = PlotPenApplication.PlotStyleTableCache.table(named: settings.styleSheet) else {
            return (objectColor, objectIsTrueColor)
        }
        let aci = Int(DXFColorTable.rgbaToACI(objectColor))
        let entityStyle = LayerAccess.explicitPlotStyleName(of: entity)
        return PlotPenApplication.previewColor(
            objectColor: objectColor, objectIsTrueColor: objectIsTrueColor,
            entityStyleName: entityStyle,
            entityHasExplicitStyle: entityStyle != nil,
            layer: layer, objectACI: aci,
            pstyleMode: snapshot.pstyleMode, table: table)
    }

    /// Pure computation from a value-typed snapshot. Safe for any thread —
    /// the snapshot is an independent copy of all document state.
    nonisolated static func computeSpecs(
        fromSnapshot snapshot: CADDocumentSnapshot,
        simplifyComplexBlocks: Bool,
        renderOrigin: CADRenderOrigin = .zero,
        splineTessellationDivisor: Double = 5000.0,
        curveTessellation: CurveScreenTessellationContext? = nil,
        blockLOD: BlockLODContext? = nil
    ) async -> [EntityResult] {
        let plan = await computeSpecsWithCurvePlan(
            fromSnapshot: snapshot,
            simplifyComplexBlocks: simplifyComplexBlocks,
            renderOrigin: renderOrigin,
            splineTessellationDivisor: splineTessellationDivisor,
            curveTessellation: curveTessellation,
            blockLOD: blockLOD)
        return plan.results
    }

    /// Allocation-free lexicographic comparison matching uppercase `UUID.uuidString` order.
    nonisolated static func uuidLessThan(_ a: UUID, _ b: UUID) -> Bool {
        let ab = a.uuid
        let bb = b.uuid
        let aHi: UInt64 =
            (UInt64(ab.0) << 56) | (UInt64(ab.1) << 48) | (UInt64(ab.2) << 40) | (UInt64(ab.3) << 32) |
            (UInt64(ab.4) << 24) | (UInt64(ab.5) << 16) | (UInt64(ab.6) << 8)  | UInt64(ab.7)
        let bHi: UInt64 =
            (UInt64(bb.0) << 56) | (UInt64(bb.1) << 48) | (UInt64(bb.2) << 40) | (UInt64(bb.3) << 32) |
            (UInt64(bb.4) << 24) | (UInt64(bb.5) << 16) | (UInt64(bb.6) << 8)  | UInt64(bb.7)
        if aHi != bHi { return aHi < bHi }
        let aLo: UInt64 =
            (UInt64(ab.8) << 56) | (UInt64(ab.9) << 48) | (UInt64(ab.10) << 40) | (UInt64(ab.11) << 32) |
            (UInt64(ab.12) << 24) | (UInt64(ab.13) << 16) | (UInt64(ab.14) << 8) | UInt64(ab.15)
        let bLo: UInt64 =
            (UInt64(bb.8) << 56) | (UInt64(bb.9) << 48) | (UInt64(bb.10) << 40) | (UInt64(bb.11) << 32) |
            (UInt64(bb.12) << 24) | (UInt64(bb.13) << 16) | (UInt64(bb.14) << 8) | UInt64(bb.15)
        return aLo < bLo
    }

    nonisolated static func computeSpecsWithCurvePlan(
        fromSnapshot snapshot: CADDocumentSnapshot,
        simplifyComplexBlocks: Bool,
        renderOrigin: CADRenderOrigin = .zero,
        splineTessellationDivisor: Double = 5000.0,
        curveTessellation: CurveScreenTessellationContext? = nil,
        blockLOD: BlockLODContext? = nil,
        splineDecompositionCache: SplineDecompositionCache? = nil
    ) async -> (
        results: [EntityResult],
        curvePlans: [CurveLODEntityPlan],
        unsupportedCurveEntities: Int,
        census: BlockLOD.ContentCensus,
        handleDrawOrders: [UUID: Int]
    ) {
        let perfEntryNs = DispatchTime.now().uptimeNanoseconds
        var visible:
            [(
                index: Int, handle: UUID,
                geometry: [CADPrimitive], primitiveStyles: [Int: CADPrimitiveStyle],
                primitiveXData: [Int: [String: XDataValue]],
                transform: Transform3D, color: ColorRGBA, isTrueColor: Bool,
                lineType: String,
                lineWeight: Double,
                lineTypeScale: Double,
                geomWidth: Double,
                penStrokeBrushSettings: PenStrokeBrushSettings,
                penStrokeStabilizationSettings: PenStrokeStabilizationSettings,
                layerOpacity: Double,
                textBackgroundScale: Double?,
                textBackgroundColor: ColorRGBA?,
                textBackgroundUsesViewportColor: Bool,
                clipData: CADClipData?,
                showClipFrame: Bool,
                imageFade: Double
            )] = []
        var visibleText: [(index: Int, handle: UUID, text: String, height: Double,
                            heightOverride: Bool, textStyle: String?,
                            alignH: Int, alignV: Int, widthFactor: Double,
                            widthFactorOverride: Bool, oblique: Double,
                            obliqueOverride: Bool,
                            mtextWidth: Double?, mtextLineSpacing: Double,
                            mtextLineSpacingStyle: Int, mirrorX: Bool, mirrorY: Bool,
                            textVertical: Bool,
                            transform: Transform3D, color: ColorRGBA,
                            formattedText: FormattedText?, textBackgroundScale: Double?,
                            textBackgroundColor: ColorRGBA?, textBackgroundUsesViewportColor: Bool, fitWidth: Double?)] = []
        var index = 0
        // Content census for this regen. Gates zoom-band regens: when no
        // zoom-dependent content exists, no band change can matter.
        var census = BlockLOD.ContentCensus()
        let layersByName = Dictionary(
            snapshot.layers.values.map { ($0.name.uppercased(), $0) },
            uniquingKeysWith: { first, _ in first })

        let allEntities = Array(snapshot.entities.values)
        var entityOrder: [(drawOrder: Int, handle: UUID, idx: Int)] = []
        entityOrder.reserveCapacity(allEntities.count)
        var blockInsertEntityCount = 0
        for (idx, entity) in allEntities.enumerated() {
            if entity.blockID != nil { blockInsertEntityCount += 1 }
            entityOrder.append((entity.drawOrder, entity.handle, idx))
        }
        let effectiveBlockLOD: BlockLODContext? = (blockLOD != nil
            && BlockLOD.shouldAutoCollapse(
                entityCount: allEntities.count,
                blockInsertCount: blockInsertEntityCount))
            ? blockLOD
            : nil
        if Task.isCancelled {
            return ([], [], 0, BlockLOD.ContentCensus(), [:])
        }
        entityOrder.sort { lhs, rhs in
            if lhs.drawOrder != rhs.drawOrder { return lhs.drawOrder < rhs.drawOrder }
            return Self.uuidLessThan(lhs.handle, rhs.handle)
        }
        if Task.isCancelled {
            return ([], [], 0, BlockLOD.ContentCensus(), [:])
        }

        // Phase 2 split: frozen layers are excluded from regeneration
        // entirely; off layers regenerate (geometry resolves, so unhide is
        // free) but emit no draw output. `display` rides into the chunk
        // tasks for lock fade and transparency/lineweight toggles.
        let display = snapshot.layerDisplay
        let hasHiddenLayers = snapshot.layers.values.contains {
            LayerAccess.isRegenerated($0) && !LayerAccess.isDrawn($0)
        }
        var mutableHiddenHandles: Set<UUID> = []
        var handleDrawOrders: [UUID: Int] = [:]
        handleDrawOrders.reserveCapacity(allEntities.count)
        visible.reserveCapacity(allEntities.count)
        let shouldCountCurves = curveTessellation != nil
        var curvePrimitiveCount = 0
        for (orderIdx, entry) in entityOrder.enumerated() {
            if (orderIdx & 0xFFF) == 0 && Task.isCancelled {
                return ([], [], 0, BlockLOD.ContentCensus(), [:])
            }
            let entity = allEntities[entry.idx]
            if hasHiddenLayers,
               let baseLayer = snapshot.layers[entity.layerID],
               LayerAccess.isRegenerated(baseLayer),
               !LayerAccess.isDrawn(baseLayer) {
                mutableHiddenHandles.insert(entity.handle)
            }
            handleDrawOrders[entity.handle] = entity.drawOrder
            guard let baseLayer = snapshot.layers[entity.layerID], LayerAccess.isRegenerated(baseLayer) else {
                continue
            }
            if LayerAccess.isFrozenInViewport(entity, in: snapshot) { continue }
            let layer = LayerAccess.effectiveLayer(for: entity, in: snapshot) ?? baseLayer
            guard !snapshot.isolatedHiddenHandles.contains(entity.handle) else {
                continue
            }
            
            var entityIsTrueColor: Bool
            var entityColor: ColorRGBA
            if let cv = entity.xdata["dxf.color"], case .string(let hex) = cv, let c = ColorRGBA(hex: hex) {
                entityColor = c
                if entity.xdata["dxf.color24"] != nil || entity.xdata["dxf.isTrueColor"]?.intValue == 1 {
                    entityIsTrueColor = true
                } else if entity.xdata["dxf.colorIndex"] != nil {
                    entityIsTrueColor = false
                } else {
                    entityIsTrueColor = !DXFColorTable.isACI(c)
                }
            } else {
                entityColor = layer.color
                // ByLayer inherits the layer's color source: explicit layer
                // colors (TrueColor/color-book) count as TrueColor so that
                // e.g. explicit white layers render raw on light backgrounds.
                entityIsTrueColor = layer.colorSource.isExplicitRGB
            }
            // ShowPlotStyles preview (DXF 70 bit 2): map the resolved object
            // color through the layout's CTB/STB table like the plotter, so
            // the Page Setup toggle is live on canvas. Applies to top-level
            // content (nested ByLayer content follows via the mapped color);
            // nested explicit colors keep object colors on canvas.
            (entityColor, entityIsTrueColor) = Self.previewPlotStyle(
                entity: entity, layer: layer,
                objectColor: entityColor, objectIsTrueColor: entityIsTrueColor,
                snapshot: snapshot)
            let entityOpacity: Double
            if let value = entity.xdata["dxf.opacity"], case .double(let opacity) = value {
                entityOpacity = max(0.0, min(1.0, opacity))
            } else {
                entityOpacity = 1.0
            }
            // Xref fade (XDWGFADECTL): dim referenced content, display only.
            let xrefFadeMultiplier: Double = {
                guard snapshot.xrefFadePercent > 0,
                      let bid = entity.blockID,
                      snapshot.blocks[bid]?.isXref == true else { return 1.0 }
                return 1.0 - Double(snapshot.xrefFadePercent) / 100.0
            }()
            let combinedLayerOpacity = display.effectiveOpacity(
                layerOpacity: layer.opacity, entityOpacity: entityOpacity)
                * xrefFadeMultiplier
                * LayerAccess.lockedFadeMultiplier(
                    layer: layer, fadePercent: display.lockFadePercent)
            let effectiveColor = ColorRGBA(
                r: entityColor.r,
                g: entityColor.g,
                b: entityColor.b,
                a: UInt8(min(255, Double(entityColor.a) * combinedLayerOpacity)))

            let entityTextBackgroundScale: Double?
            if let value = entity.xdata["dxf.mtextBackgroundScale"],
               case .double(let scale) = value {
                entityTextBackgroundScale = scale
            } else {
                entityTextBackgroundScale = nil
            }
            let entityTextBackgroundUsesViewportColor: Bool
            if let value = entity.xdata["dxf.mtextBackgroundUsesViewportColor"],
               case .int(let flag) = value {
                entityTextBackgroundUsesViewportColor = flag != 0
            } else {
                entityTextBackgroundUsesViewportColor = false
            }
            let entityClipData = CADClipMetadata.value(from: entity)
            let showEntityClipFrame = entityClipData != nil && CADClipFrameSettings.isVisible(for: entity)

            let entityTextBackgroundColor: ColorRGBA?
            if let value = entity.xdata["dxf.mtextBackgroundColor"],
               case .string(let hex) = value,
               var background = ColorRGBA(hex: hex) {
                if let opacityValue = entity.xdata["dxf.mtextBackgroundOpacity"],
                   case .double(let opacity) = opacityValue {
                    background = ColorRGBA(
                        r: background.r,
                        g: background.g,
                        b: background.b,
                        a: UInt8(min(255.0, Double(background.a) * max(0.0, min(1.0, opacity)))))
                }
                entityTextBackgroundColor = background
            } else {
                entityTextBackgroundColor = nil
            }

            // Text entities
            if let tv = entity.xdata["dxf.text"], case .string(let text) = tv, !text.isEmpty {
                let h: Double
                if let th = entity.xdata["dxf.textHeight"], case .double(let v) = th { h = v }
                else { h = 2.5 }

                let heightOverride: Bool
                if let value = entity.xdata["dxf.textHeightOverride"],
                   case .int(let flag) = value {
                    heightOverride = flag != 0
                } else {
                    heightOverride = entity.xdata["dxf.textEntityType"] != nil
                }

                let style: String?
                if let ts = entity.xdata["dxf.textStyle"], case .string(let s) = ts { style = s }
                else { style = nil }

                let alignH: Int
                if let ah = entity.xdata["dxf.alignH"], case .int(let v) = ah { alignH = v }
                else { alignH = 0 }

                let alignV: Int
                if let av = entity.xdata["dxf.alignV"], case .int(let v) = av { alignV = v }
                else { alignV = 0 }

                let isMTextEntity: Bool
                if let entityType = entity.xdata["dxf.textEntityType"],
                   case .string(let value) = entityType {
                    isMTextEntity = value.uppercased() == "MTEXT"
                } else {
                    isMTextEntity = false
                }

                let widthFactor: Double
                if !isMTextEntity,
                   let width = entity.xdata["dxf.textWidthScale"],
                   case .double(let value) = width,
                   value > 0 {
                    widthFactor = value
                } else {
                    widthFactor = 1.0
                }

                let widthFactorOverride: Bool
                if !isMTextEntity,
                   let value = entity.xdata["dxf.textWidthScaleOverride"],
                   case .int(let flag) = value {
                    widthFactorOverride = flag != 0
                } else {
                    widthFactorOverride = !isMTextEntity && abs(widthFactor - 1.0) > 1e-12
                }

                let oblique: Double
                if let value = entity.xdata["dxf.textOblique"], case .double(let angle) = value {
                    oblique = angle
                } else {
                    oblique = 0
                }

                let obliqueOverride: Bool
                if !isMTextEntity,
                   let value = entity.xdata["dxf.textObliqueOverride"],
                   case .int(let flag) = value {
                    obliqueOverride = flag != 0
                } else {
                    obliqueOverride = !isMTextEntity && abs(oblique) > 1e-12
                }

                let mtextWidth: Double?
                if let mw = entity.xdata["dxf.mtextWidth"], case .double(let v) = mw { mtextWidth = v }
                else { mtextWidth = nil }

                let textFitWidth: Double?
                if !isMTextEntity, let fw = entity.xdata["dxf.textFitWidth"], case .double(let v) = fw, v > 0 { textFitWidth = v }
                else { textFitWidth = nil }

                let mtextLineSpacing: Double
                if let spacing = entity.xdata["dxf.mtextLineSpacing"],
                   case .double(let value) = spacing,
                   value > 0 {
                    mtextLineSpacing = value
                } else {
                    mtextLineSpacing = 1.0
                }

                let mtextLineSpacingStyle: Int
                if let style = entity.xdata["dxf.mtextLineSpacingStyle"],
                   case .int(let value) = style,
                   value == 2 {
                    mtextLineSpacingStyle = 2
                } else {
                    mtextLineSpacingStyle = 1
                }

                // Decode formatted text if present
                let ft: FormattedText?
                if let ftJSON = entity.xdata["dxf.formattedText"], case .string(let jsonStr) = ftJSON,
                   let jsonData = jsonStr.data(using: .utf8),
                   let decoded = try? JSONDecoder().decode(FormattedText.self, from: jsonData) {
                    ft = decoded
                } else {
                    ft = nil
                }

                // Use plain text from formatted text if available, otherwise use dxf.text
                let displayText = ft?.toPlainText() ?? text
                let genFlagsTop: Int = { if !isMTextEntity, let g = entity.xdata["dxf.textGenerationFlags"], case .int(let v) = g { return v }; return 0 }()
                let mirrorXTop = !isMTextEntity && (genFlagsTop & 2) != 0
                let mirrorYTop = !isMTextEntity && (genFlagsTop & 4) != 0
                let verticalTop: Bool = { if isMTextEntity, let d = entity.xdata["dxf.mtextDirection"], case .int(let v) = d { return v == 3 }; return false }()

                visibleText.append((
                    index, entity.handle, displayText, h, heightOverride, style,
                    alignH, alignV, widthFactor, widthFactorOverride,
                    oblique, obliqueOverride, mtextWidth, mtextLineSpacing,
                    mtextLineSpacingStyle, mirrorXTop, mirrorYTop,
                    verticalTop, entity.transform, effectiveColor, ft,
                    entityTextBackgroundScale, entityTextBackgroundColor,
                    entityTextBackgroundUsesViewportColor, textFitWidth))
                index += 1
                census.textEntities += 1
                continue
            }

            // Resolve geometry from block or local
            let resolved: [CADPrimitive]?
            var primitiveStyles: [Int: CADPrimitiveStyle]
            var primitiveXData: [Int: [String: XDataValue]]
            if let bid = entity.blockID, let block = snapshot.blocks[bid] {
                // ACAD_TABLE entities are imported as references to their anonymous
                // *T display blocks. Render those references so table cell text and
                // borders survive DXF/EAB/DXF round-trips.
                if !block.isXref { census.blockInserts += 1 }
                resolved = block.geometry
                primitiveStyles = block.primitiveStyles
                primitiveXData = block.primitiveXData
            } else {
                resolved = entity.localGeometry
                primitiveStyles = [:]
                primitiveXData = [:]
            }
            guard var geometry = resolved else { continue }

            // Unresolved xref: framed placeholder so the reference is
            // visible/selectable instead of silently absent. Size is in
            // block-local units (true bounds are unknown until loaded).
            if geometry.isEmpty, let bid = entity.blockID,
               let block = snapshot.blocks[bid], block.xrefDescriptor != nil {
                geometry = Self.unresolvedXrefPlaceholder(blockName: block.name)
                primitiveStyles = [:]
                primitiveXData = [:]
            }

            // Block attributes: value text synthesized from the block's
            // definitions so ATTEDIT/ATTSYNC results display without
            // touching shared definition geometry.
            if let bid = entity.blockID,
               let block = snapshot.blocks[bid],
               !block.attributeDefinitions.isEmpty {
                for item in CADAttributeDisplay.styledPrimitivesWithXData(
                    definitions: block.attributeDefinitions,
                    values: entity.attributeValues) {
                    if let layer = item.layerName, !layer.isEmpty {
                        primitiveStyles[geometry.count] = CADPrimitiveStyle(
                            layerName: layer)
                    }
                    primitiveXData[geometry.count] = item.xdata
                    geometry.append(item.primitive)
                }
            }

            // Content census (pre-collapse geometry): text and hatch drive
            // the zoom-band regen gate alongside block inserts.
            if geometry.contains(where: {
                if case .text = $0 { return true }; return false
            }) {
                census.textEntities += 1
            }
            if geometry.contains(where: {
                switch $0 {
                case .hatch, .hatchPath: return true
                default: return false
                }
            }) {
                census.hatchEntities += 1
            }
            // Xrefs are exempt from collapse: a floorplan must
            // not vanish because furniture blocks are simplified.
            let isXrefEntity = entity.blockID.map {
                snapshot.blocks[$0]?.isXref == true
            } ?? false
            let worldDiag = entity.worldBoundingBox.map { hypot($0.size.x, $0.size.y) }
            let lodKind = BlockLOD.collapseKind(
                worldDiagonal: worldDiag,
                geometryCount: geometry.count,
                isXref: isXrefEntity,
                manualSimplify: simplifyComplexBlocks,
                context: effectiveBlockLOD)
            if effectiveBlockLOD != nil, !isXrefEntity,
               geometry.count > BlockLOD.minCollapsiblePrimitives,
               !simplifyComplexBlocks,
               let diag = worldDiag, diag.isFinite, diag > 0 {
                census.blockFlipBoundary.record(
                    worldDiagonal: diag,
                    collapsed: lodKind == .solidBox)
            }
            if let lodKind
            {
                // Prefer the visible-only box: hidden construction geometry
                // (clearance circles, DEFPOINTS frames) must not inflate the
                // collapsed footprint. Falls back to the legacy full box.
                var localBox: BoundingBox3D?
                if let visibleBox = BlockLOD.visibleBoundingBox(
                    geometry: geometry,
                    styles: primitiveStyles,
                    layersByName: layersByName)
                {
                    localBox = visibleBox
                } else if entity.arrayData != nil, let blockID = entity.blockID {
                    localBox = snapshot.blocks[blockID]?.localBoundingBox
                } else {
                    localBox = entity.localBoundingBox
                }
                if let localBox {
                    // Clamp to >=1px world so sub-pixel triangle boxes cannot
                    // twinkle across pixel centers while panning.
                    let livePPU = curveTessellation?.pixelsPerUnit ?? 0
                    let worldBox = entity.worldBoundingBox
                        ?? BoundingBox3D(transforming: localBox, by: entity.transform)
                    let clamped = BlockLOD.clampedToMinPixels(
                        localBox: localBox,
                        worldBox: worldBox,
                        scale: entity.transform.scale,
                        pixelsPerUnit: livePPU)
                    let boxColor = BlockLOD.representativeColor(
                        geometry: geometry,
                        styles: primitiveStyles,
                        layersByName: layersByName,
                        entityColor: entityColor)
                    let minBorderWorld = livePPU > 0 ? 2.0 / livePPU : 0
                    geometry = BlockLOD.collapsedPrimitives(
                        kind: lodKind,
                        box: clamped,
                        color: boxColor,
                        minBorderWorld: minBorderWorld,
                        scale: entity.transform.scale)
                    primitiveStyles = [:]
                    primitiveXData = [:]
                } else {
                    // Nothing visible: collapse to empty instead of a box.
                    geometry = []
                    primitiveStyles = [:]
                    primitiveXData = [:]
                }
            }
            
            let lineType: String
            if let ltv = entity.xdata["dxf.lineType"], case .string(let s) = ltv, s != "BYLAYER" {
                lineType = s
            } else {
                lineType = layer.lineType
            }
            if lineType.uppercased() != "CONTINUOUS" {
                census.dashedEntities += 1
            }

            let lineWeight: Double
            if let lwv = entity.xdata["dxf.lineWeight"], case .double(let d) = lwv, d >= 0 {
                lineWeight = d
            } else {
                lineWeight = layer.lineWeight
            }

            let lineTypeScale: Double
            if let ltsv = entity.xdata["dxf.lineTypeScale"], case .double(let d) = ltsv {
                lineTypeScale = d * snapshot.globalLineTypeScale
                    * CADDocument.paperLinetypeMultiplier(for: entity, psltscale: snapshot.paperSpaceLinetypeScale)
            } else {
                lineTypeScale = 1.0 * snapshot.globalLineTypeScale
                    * CADDocument.paperLinetypeMultiplier(for: entity, psltscale: snapshot.paperSpaceLinetypeScale)
            }

            let geomWidth: Double
            if let gwv = entity.xdata["dxf.polylineWidth"], case .double(let d) = gwv {
                geomWidth = d
            } else {
                geomWidth = 0.0
            }

            let penStrokeBrushSettings = PenStrokeBrushSettings.from(
                xdata: entity.xdata,
                fallbackBaseLineWeight: lineWeight)
            let penStrokeStabilizationSettings = PenStrokeStabilizationSettings.from(
                xdata: entity.xdata)

            var entityCurves = 0
            if shouldCountCurves {
                for p in geometry where CADPrimitiveGenerator.isCurveBearing(p) {
                    entityCurves += 1
                }
            }
            if let array = entity.arrayData {
                let path = CADArrayPathResolver.points(
                    for: array,
                    containerTransform: entity.transform,
                    snapshot: snapshot)
                for instance in array.evaluatedInstances(pathPoints: path) {
                    curvePrimitiveCount += entityCurves
                    visible.append((index, entity.handle, geometry, primitiveStyles,
                                    primitiveXData, entity.transform.multiplying(by: instance.transform),
                                    entityColor, entityIsTrueColor, lineType, lineWeight, lineTypeScale, geomWidth,
                                    penStrokeBrushSettings, penStrokeStabilizationSettings,
                                    combinedLayerOpacity, entityTextBackgroundScale,
                                    entityTextBackgroundColor, entityTextBackgroundUsesViewportColor,
                                    entityClipData, showEntityClipFrame,
                                    Self.imageFadeMultiplier(for: entity)))
                    index += 1
                }
            } else {
                curvePrimitiveCount += entityCurves
                visible.append((index, entity.handle, geometry, primitiveStyles,
                                primitiveXData, entity.transform, entityColor, entityIsTrueColor, lineType, lineWeight,
                                lineTypeScale, geomWidth, penStrokeBrushSettings,
                                penStrokeStabilizationSettings, combinedLayerOpacity,
                                entityTextBackgroundScale, entityTextBackgroundColor,
                                entityTextBackgroundUsesViewportColor,
                                entityClipData, showEntityClipFrame,
                                Self.imageFadeMultiplier(for: entity)))
                index += 1
            }
        }
        let hiddenHandles = mutableHiddenHandles

        let zBand: Double = 100.0
        let numProcessors = ProcessInfo.processInfo.activeProcessorCount
        let numChunks = max(1, min(visible.count + visibleText.count, numProcessors * 2))
        let chunkSplit = Self.specChunkCounts(
            visibleCount: visible.count, textCount: visibleText.count,
            totalChunks: numChunks)

        var totalSpecs = 0
        var totalSprites = 0
        var maxSpecs = 0
        var maxSpecHandle: UUID? = nil

        let curveBudgetContext: CurveScreenTessellationContext? = {
            guard let lod = curveTessellation else { return nil }
            guard curvePrimitiveCount > 0 else { return lod }
            return CurveScreenTessellationContext(
                pixelsPerUnit: lod.pixelsPerUnit,
                band: lod.band,
                designZoom: lod.designZoom,
                viewport: lod.viewport,
                maximumSegments: lod.budgetedMaximumSegments(curveCount: curvePrimitiveCount),
                maximumDepth: lod.maximumDepth,
                totalMaximumSegments: lod.totalMaximumSegments,
                allowSolidification: lod.allowSolidification)
        }()
        if Task.isCancelled {
            return ([], [], 0, BlockLOD.ContentCensus(), [:])
        }

        return await withTaskGroup(of: (
            results: [EntityResult],
            curvePlans: [CurveLODEntityPlan],
            unsupported: Int,
            diagnostics: CurveTessellationDiagnostics,
            textBoundary: TextLOD.FlipBoundary
        ).self) { group in
            // Chunk visible entities, balanced by primitive count so a
            // single huge block/xref doesn't share its core with a pile
            // of small entities while other cores idle. (One entity is
            // never split: its Z progression is sequential.)
            if !visible.isEmpty {
                let visibleChunks = max(1, chunkSplit.geometry)
                let totalWeight = visible.reduce(0) { $0 + max(1, $1.geometry.count) }
                let targetWeight = max(1, (totalWeight + visibleChunks - 1) / visibleChunks)
                var chunkRanges: [Range<Int>] = []
                var rangeStart = 0
                var rangeWeight = 0
                for (i, v) in visible.enumerated() {
                    rangeWeight += max(1, v.geometry.count)
                    if rangeWeight >= targetWeight, i + 1 < visible.count,
                       chunkRanges.count + 1 < visibleChunks {
                        chunkRanges.append(rangeStart..<(i + 1))
                        rangeStart = i + 1
                        rangeWeight = 0
                    }
                }
                if rangeStart < visible.count {
                    chunkRanges.append(rangeStart..<visible.count)
                }
                for range in chunkRanges {
                    let chunk = Array(visible[range])
                    
                    group.addTask {
                        let chunkStart = DispatchTime.now().uptimeNanoseconds
                        var chunkResults: [EntityResult] = []
                        var chunkCurvePlans: [CurveLODEntityPlan] = []
                        var chunkUnsupportedCurves = 0
                        var chunkDiagnostics = CurveTessellationDiagnostics()
                        var chunkTextBoundary = TextLOD.FlipBoundary()
                        for (chunkIter, v) in chunk.enumerated() {
                            if (chunkIter & 0x3FF) == 0 && Task.isCancelled { break }
                            guard !hiddenHandles.contains(v.handle) else { continue }
                            let baseZ = Double(v.index) * zBand
                            var specs: [PrimitiveSpec] = []
                            var currentZ = baseZ
                            
                            // Expand tables before ordering so their generated text passes through
                            // the same SHX/TTF rendering path as ordinary text primitives.
                            // CADPrimitiveGenerator can only emit geometry specs, so leaving a table
                            // nested there drops TTF-backed cell text. Cell text carries an
                            // explicit-height marker (see the helper) so the style
                            // fixed-height rule treats it like MTEXT nominal heights.
                            let tableExpansion = Self.expandedGeometryWithTableTextOverrides(
                                geometry: v.geometry,
                                primitiveStyles: v.primitiveStyles,
                                primitiveXData: v.primitiveXData)
                            let indexedGeometry = tableExpansion.geometry
                            let expandedPrimitiveStyles = tableExpansion.styles
                            let expandedPrimitiveXData = tableExpansion.xdata

                            let orderedGeometry: [(index: Int, primitive: CADPrimitive)]
                            if indexedGeometry.count <= 1 {
                                orderedGeometry = indexedGeometry
                            } else {
                                let fills = indexedGeometry.filter { Self.isFillPrimitive($0.primitive) }
                                let nonFills = indexedGeometry.filter { !Self.isFillPrimitive($0.primitive) }
                                orderedGeometry = fills + nonFills
                            }

                            var textSprites: [TextSpriteSpec] = []
                            var lodPrimitives: [CurveLODPrimitive] = []
                            var lodHasCurve = false

                            var clipPolygonWorld: [Vector3]? = nil
                            var renderClipPolygon: [SDL_FPoint]? = nil
                            var clipInverted = false
                            if let clip = v.clipData, clip.isEnabled, clip.boundary.count >= 3 {
                                let world = clip.boundary.map(v.transform.transformPoint)
                                renderClipPolygon = world.map {
                                    SDL_FPoint(x: renderOrigin.localX($0.x), y: renderOrigin.localY($0.y))
                                }
                                clipPolygonWorld = world
                                clipInverted = clip.isInverted
                            }

                            for item in orderedGeometry {
                                let primitive = item.primitive
                                let primitiveStyle = expandedPrimitiveStyles[item.index]
                                let primitiveXData = expandedPrimitiveXData[item.index] ?? [:]
                                if Self.isNonconstantAttributeDefinition(primitiveXData) {
                                    continue
                                }
                                let drawStyle = Self.resolvedPrimitiveStyle(
                                    primitive: primitive,
                                    style: primitiveStyle,
                                    entityColor: v.color,
                                    entityLineType: v.lineType,
                                    entityLineWeight: v.lineWeight,
                                    entityLineTypeScale: v.lineTypeScale,
                                    entityGeomWidth: v.geomWidth,
                                    entityLayerOpacity: v.layerOpacity,
                                    entityIsTrueColor: v.isTrueColor,
                                    layersByName: layersByName,
                                        display: display)
                                if !drawStyle.isVisible {
                                    currentZ += 0.01
                                    continue
                                }
                                let primZ = Self.isFillPrimitive(primitive)
                                    ? currentZ
                                    : currentZ + 1000000.0
                                var primitiveForRender = primitive
                                var primitiveTextWidthFactor = 1.0
                                var primitiveTextObliqueAngle = 0.0
                                var primitiveMirrorX = false
                                var primitiveMirrorY = false
                                var primitiveVertical = false
                                var primitiveLineSpacing = 1.0

                                if case .text(let pos, let text, let height, let rotation, let style, let alignH, let alignV, let mtextWidth, _) = primitive {
                                    let textStyle = CADTextStyle.resolve(style, in: snapshot.textStyles)
                                    if CADFontManager.isTextSuppressedByMissingBigFont(
                                        style: style,
                                        textStyles: snapshot.textStyles,
                                        xdata: primitiveXData) {
                                        currentZ += 0.01
                                        continue
                                    }
                                    let fontFile = textStyle.fontFile
                                    let resolvedColor = drawStyle.color
                                    let spriteColor = (resolvedColor.r, resolvedColor.g, resolvedColor.b, resolvedColor.a)

                                    if resolvedColor.a == 0 {
                                        currentZ += 0.01
                                        continue
                                    }

                                    let origin = v.transform.transformPoint(pos)
                                    let localX = Vector3(x: cos(rotation), y: sin(rotation), z: 0)
                                    let localY = Vector3(x: -sin(rotation), y: cos(rotation), z: 0)
                                    let worldX = v.transform.transformPoint(pos + localX) - origin
                                    let worldY = v.transform.transformPoint(pos + localY) - origin
                                    let finalRotation = atan2(worldX.y, worldX.x)
                                    let heightScale = max(worldY.magnitude, 1e-12)
                                    let widthScale = max(worldX.magnitude, 1e-12)
                                    let isMTextPrimitive: Bool
                                    if let entityType = primitiveXData["dxf.textEntityType"],
                                       case .string(let value) = entityType {
                                        isMTextPrimitive = value.uppercased() == "MTEXT"
                                    } else {
                                        isMTextPrimitive = false
                                    }

                                    let heightOverride: Bool
                                    if let value = primitiveXData["dxf.textHeightOverride"],
                                       case .int(let flag) = value {
                                        heightOverride = flag != 0
                                    } else {
                                        heightOverride =
                                            primitiveXData["dxf.textEntityType"] != nil
                                    }

                                    let entityWidthFactor: Double
                                    if !isMTextPrimitive,
                                       let width = primitiveXData["dxf.textWidthScale"],
                                       case .double(let value) = width,
                                       value > 0 {
                                        entityWidthFactor = value
                                    } else {
                                        entityWidthFactor = 1.0
                                    }
                                    let widthFactorOverride: Bool
                                    if !isMTextPrimitive,
                                       let value = primitiveXData["dxf.textWidthScaleOverride"],
                                       case .int(let flag) = value {
                                        widthFactorOverride = flag != 0
                                    } else {
                                        widthFactorOverride =
                                            !isMTextPrimitive
                                            && abs(entityWidthFactor - 1.0) > 1e-12
                                    }
                                    primitiveTextWidthFactor = widthFactorOverride
                                        ? entityWidthFactor
                                        : textStyle.widthFactor

                                    let entityOblique: Double
                                    if let value = primitiveXData["dxf.textOblique"],
                                       case .double(let angle) = value {
                                        entityOblique = angle
                                    } else {
                                        entityOblique = 0
                                    }
                                    let obliqueOverride: Bool
                                    if !isMTextPrimitive,
                                       let value = primitiveXData["dxf.textObliqueOverride"],
                                       case .int(let flag) = value {
                                        obliqueOverride = flag != 0
                                    } else {
                                        obliqueOverride =
                                            !isMTextPrimitive && abs(entityOblique) > 1e-12
                                    }
                                    primitiveTextObliqueAngle = obliqueOverride
                                        ? entityOblique
                                        : textStyle.obliqueAngle

                                    let primitiveTextFitWidth: Double?
                                    if !isMTextPrimitive,
                                       let fitValue = primitiveXData["dxf.textFitWidth"],
                                       case .double(let span) = fitValue, span > 0 {
                                        primitiveTextFitWidth = span
                                    } else {
                                        primitiveTextFitWidth = nil
                                    }
                                    let primitiveGenFlags: Int = { if !isMTextPrimitive, let g = primitiveXData["dxf.textGenerationFlags"], case .int(let v) = g { return v }; return 0 }()
                                    primitiveMirrorX = !isMTextPrimitive && (primitiveGenFlags & 2) != 0
                                    primitiveMirrorY = !isMTextPrimitive && (primitiveGenFlags & 4) != 0
                                    primitiveVertical = { if isMTextPrimitive, let d = primitiveXData["dxf.mtextDirection"], case .int(let v) = d { return v == 3 }; return false }()
                                    primitiveLineSpacing = { if let s = primitiveXData["dxf.mtextLineSpacing"], case .double(let v) = s, v > 0 { return v }; return 1.0 }()

                                    let effectiveWidthFactor =
                                        primitiveTextWidthFactor * widthScale / heightScale
                                    let effectiveHeight =
                                        heightOverride || textStyle.fixedHeight <= 0
                                        ? height
                                        : textStyle.fixedHeight
                                    let worldHeight = effectiveHeight * heightScale
                                    // Sprite-route decision, computed before
                                    // the LOD gate: TTF text solidifies at
                                    // apply time with exact TTF metrics (see
                                    // `solidTextCorners`), not here.
                                    let formattedText: FormattedText?
                                    if let value = primitiveXData["dxf.formattedText"],
                                       case .string(let json) = value {
                                        formattedText = try? JSONDecoder().decode(
                                            FormattedText.self,
                                            from: Data(json.utf8))
                                    } else {
                                        formattedText = nil
                                    }
                                    let formattedTTFPath = CADFontManager.resolveFormattedTTFPath(
                                        formattedText,
                                        styleName: style,
                                        textStyleFonts: snapshot.textStyleFonts)
                                    let styleTTFPath = CADFontManager.getOrLoadSHXFont(
                                        filename: fontFile,
                                        allowFallback: false) == nil
                                        ? CADFontManager.getTTFEquivalent(filename: fontFile)
                                        : nil
                                    let willSprite = (formattedTTFPath ?? styleTTFPath) != nil
                                        && !(primitiveMirrorX || primitiveMirrorY || primitiveVertical)
                                    // Text flip boundary: SHX-regulated text is
                                    // recorded here at its post-transform world
                                    // height; TTF (`willSprite`) text records at
                                    // apply time and the two halves merge there.
                                    let solidifiesHere = curveTessellation.map {
                                        $0.allowSolidification && !willSprite && TextLOD.shouldSolidify(
                                            worldHeight: worldHeight,
                                            designZoom: $0.designZoom)
                                    } ?? false
                                    if !willSprite, curveTessellation != nil {
                                        chunkTextBoundary.record(
                                            worldHeight: worldHeight,
                                            drewSolid: solidifiesHere)
                                    }
                                    // Text LOD: sub-legible glyphs render as
                                    // one AutoCAD-style solid block instead of
                                    // nothing. Skips sprite emission and stroke
                                    // vectorization; the text-background mask is
                                    // subsumed. The block keeps the text-band Z
                                    // so draw order vs siblings is unchanged.
                                    if solidifiesHere {
                                        if let block = TextLOD.solidSpec(
                                            text: text,
                                            height: worldHeight,
                                            widthFactor: effectiveWidthFactor,
                                            alignH: alignH,
                                            alignV: alignV,
                                            maxWidth: mtextWidth.map { $0 * widthScale },
                                            fitWidth: primitiveTextFitWidth.map { $0 * widthScale },
                                            fontFile: fontFile,
                                            lineSpacingFactor: primitiveLineSpacing,
                                            vertical: primitiveVertical,
                                            obliqueAngle: primitiveTextObliqueAngle,
                                            origin: origin,
                                            rotation: finalRotation,
                                            minWorld: Self.textLODMinWorld(curveTessellation),
                                            renderOrigin: renderOrigin,
                                            z: primZ,
                                            color: (resolvedColor.r, resolvedColor.g,
                                                    resolvedColor.b, resolvedColor.a),
                                            isTrueColor: drawStyle.isTrueColor) {
                                            specs.append(block)
                                        }
                                        currentZ += 0.01
                                        continue
                                    }
                                    primitiveForRender = .text(
                                        position: pos,
                                        text: text,
                                        height: effectiveHeight,
                                        rotation: rotation,
                                        style: textStyle.name,
                                        alignH: alignH,
                                        alignV: alignV,
                                        mtextWidth: mtextWidth,
                                        color: nil)
                                    let worldWidth = mtextWidth.map { $0 * widthScale }
                                    let backgroundScale = primitiveStyle?.textBackgroundScale
                                        ?? v.textBackgroundScale
                                    let backgroundColor = primitiveStyle?.textBackgroundColor
                                        ?? v.textBackgroundColor
                                    let backgroundUsesViewportColor =
                                        primitiveStyle?.textBackgroundUsesViewportColor == true
                                        || v.textBackgroundUsesViewportColor

                                    if let ttfPath = formattedTTFPath ?? styleTTFPath, !(primitiveMirrorX || primitiveMirrorY || primitiveVertical) {
                                        let backgroundRGBA = backgroundColor.map {
                                            ($0.r, $0.g, $0.b, $0.a)
                                        }
                                        textSprites.append(TextSpriteSpec(
                                            text: text,
                                            fontPath: ttfPath,
                                            fontSize: 64.0,
                                            x: origin.x,
                                            y: origin.y,
                                            z: primZ,
                                            rotation: finalRotation,
                                            height: worldHeight,
                                            widthFactor: effectiveWidthFactor,
                                            obliqueAngle: primitiveTextObliqueAngle,
                                            maxWidth: worldWidth,
                                            alignH: alignH,
                                            alignV: alignV,
                                            color: spriteColor,
                                            backgroundScale: backgroundScale,
                                            backgroundColor: backgroundRGBA,
                                            backgroundUsesViewportColor: backgroundUsesViewportColor,
                                            formattedText: formattedText,
                                            fitWidth: primitiveTextFitWidth.map { $0 * widthScale }
                                        ))

                                        currentZ += 0.01
                                        continue
                                    }

                                    // SHX route (sprite route above handles fit in
                                    // EngineTextManager): pre-scale the primitive so
                                    // CADPrimitiveGenerator renders the fitted span.
                                    if let primitiveTextFitWidth,
                                       case .text(let fPos, let fText, let fHeight, let fRot, let fStyle, let fAlignH, let fAlignV, let fMWidth, let fColor) = primitiveForRender,
                                       let fitFont = CADFontManager.getOrLoadSHXFont(filename: fontFile) {
                                        let adj = fitFont.fitAdjustedMetrics(
                                            text: fText, height: fHeight,
                                            widthFactor: primitiveTextWidthFactor,
                                            alignH: fAlignH, fitWidth: primitiveTextFitWidth)
                                        primitiveTextWidthFactor = adj.widthFactor
                                        primitiveForRender = .text(
                                            position: fPos, text: fText, height: adj.height,
                                            rotation: fRot, style: fStyle, alignH: adj.alignH,
                                            alignV: fAlignV, mtextWidth: fMWidth, color: fColor)
                                    }

                                    if let backgroundScale,
                                       let mask = Self.makeTextBackgroundSpec(
                                        text: text,
                                        origin: origin,
                                        height: worldHeight,
                                        rotation: finalRotation,
                                        alignH: alignH,
                                        alignV: alignV,
                                        maxWidth: worldWidth,
                                        scale: backgroundScale,
                                        color: backgroundColor,
                                        usesViewportColor: backgroundUsesViewportColor,
                                        z: primZ - 0.02,
                                        renderOrigin: renderOrigin,
                                        fontFile: fontFile,
                                        widthFactor: effectiveWidthFactor,
                                        obliqueAngle: primitiveTextObliqueAngle,
                                        fitWidth: primitiveTextFitWidth.map { $0 * widthScale },
                                        mirrorX: primitiveMirrorX, mirrorY: primitiveMirrorY,
                                        textVertical: primitiveVertical,
                                        lineSpacingFactor: primitiveLineSpacing) {
                                        if let renderClipPolygon {
                                            specs.append(contentsOf: CADRenderClipper.clip(
                                                specs: [mask],
                                                polygon: renderClipPolygon,
                                                inverted: clipInverted))
                                        } else {
                                            specs.append(mask)
                                        }
                                    }
                                }

                                let isDimensionDefpoint: Bool
                                if case .point = primitiveForRender,
                                   case .int(let flag) = primitiveXData["dxf.dimensionDefpoint"],
                                   flag != 0 {
                                    isDimensionDefpoint = true
                                } else {
                                    isDimensionDefpoint = false
                                }

                                var s = CADPrimitiveGenerator.computePrimitiveSpecs(
                                    from: primitiveForRender,
                                    transform: v.transform,
                                    color: (drawStyle.color.r, drawStyle.color.g,
                                            drawStyle.color.b, drawStyle.color.a),
                                    z: primZ,
                                    lineType: drawStyle.lineType,
                                    lineWeight: drawStyle.lineWeight,
                                    lineTypeScale: drawStyle.lineTypeScale,
                                    geomWidth: drawStyle.geomWidth,
                                    textWidthFactor: primitiveTextWidthFactor,
                                    textObliqueAngle: primitiveTextObliqueAngle,
                                    textStyleFonts: snapshot.textStyleFonts,
                                    linetypePatterns: snapshot.linetypePatterns,
                                    opacityMultiplier: drawStyle.opacityMultiplier,
                                    penStrokeBrushSettings: v.penStrokeBrushSettings,
                                    penStrokeStabilizationSettings: v.penStrokeStabilizationSettings,
                                    penStrokeUnitScaleFromMM: snapshot.unit.scaleFromMM,
                                    renderOrigin: renderOrigin,
                                    splineTessellationDivisor: splineTessellationDivisor,
                                    curveTessellation: curveBudgetContext,
                                    diagnostics: &chunkDiagnostics,
                                    isTrueColor: drawStyle.isTrueColor,
                                    textMirrorX: primitiveMirrorX,
                                    textMirrorY: primitiveMirrorY,
                                    textVertical: primitiveVertical,
                                    textLineSpacing: primitiveLineSpacing,
                                    splineDecompositionCache: splineDecompositionCache,
                                    isDimensionDefpoint: isDimensionDefpoint)
                                if let renderClipPolygon {
                                    s = CADRenderClipper.clip(
                                        specs: s,
                                        polygon: renderClipPolygon,
                                        inverted: clipInverted)
                                }
                                if s.count > 10000 {
                                    let typeStr: String
                                    switch primitive {
                                    case .line: typeStr = "line"
                                    case .polygon(let pts, _): typeStr = "polygon(\(pts.count)pts)"
                                    case .polyline(let pts, _): typeStr = "polyline(\(pts.count)pts)"
                                    case .fillComplexPolygon(let outer, let holes, _): typeStr = "fillComplexPolygon(outer:\(outer.count),holes:\(holes.count))"
                                    case .fillPolygon(let pts, _): typeStr = "fillPolygon(\(pts.count)pts)"
                                    case .hatch, .hatchPath: typeStr = "hatch"
                                    case .spline: typeStr = "spline"
                                    case .penStroke: typeStr = "penStroke"
                                    case .circle: typeStr = "circle"
                                    case .arc: typeStr = "arc"
                                    case .text: typeStr = "text"
                                    case .ellipse: typeStr = "ellipse"
                                    case .point: typeStr = "point"
                                    case .gradient: typeStr = "gradient"
                                    case .ray: typeStr = "ray"
                                    case .xline: typeStr = "xline"
                                    case .rect: typeStr = "rect"
                                    case .fillRect: typeStr = "fillRect"
                                    case .image: typeStr = "image"
                                    case .table: typeStr = "table"
                                    }
                                    print("[CADBridge]   EXPLOSION: \(typeStr) → \(s.count) specs (lineType=\(drawStyle.lineType), lw=\(drawStyle.lineWeight), ltScale=\(drawStyle.lineTypeScale))")
                                }
                                let specStart = specs.count
                                specs.append(contentsOf: s)
                                let specEnd = specs.count
                                if curveBudgetContext != nil,
                                   CADPrimitiveGenerator.isCurveBearing(primitiveForRender) {
                                    lodHasCurve = true
                                    lodPrimitives.append(CurveLODPrimitive(
                                        primitive: primitiveForRender,
                                        color: (drawStyle.color.r, drawStyle.color.g,
                                                drawStyle.color.b, drawStyle.color.a),
                                        lineType: drawStyle.lineType,
                                        lineWeight: drawStyle.lineWeight,
                                        lineTypeScale: drawStyle.lineTypeScale,
                                        geomWidth: drawStyle.geomWidth,
                                        textWidthFactor: primitiveTextWidthFactor,
                                        textObliqueAngle: primitiveTextObliqueAngle,
                                        opacityMultiplier: drawStyle.opacityMultiplier,
                                        isTrueColor: drawStyle.isTrueColor,
                                        isDimensionDefpoint: isDimensionDefpoint,
                                        brush: v.penStrokeBrushSettings,
                                        stabilization: v.penStrokeStabilizationSettings,
                                        z: primZ,
                                        specRange: specStart..<specEnd))
                                }
                                currentZ += 0.01
                            }

                            // Collect image specs from .image primitives
                            var imageSpecs: [ImageSpec] = []
                            for (primitiveIndex, primitive) in v.geometry.enumerated() {
                                if case .image = primitive {
                                    let drawStyle = Self.resolvedPrimitiveStyle(
                                        primitive: primitive,
                                        style: v.primitiveStyles[primitiveIndex],
                                        entityColor: v.color,
                                        entityLineType: v.lineType,
                                        entityLineWeight: v.lineWeight,
                                        entityLineTypeScale: v.lineTypeScale,
                                        entityGeomWidth: v.geomWidth,
                                        entityLayerOpacity: v.layerOpacity,
                                        entityIsTrueColor: v.isTrueColor,
                                        layersByName: layersByName,
                                            display: display)
                                    if drawStyle.isVisible, let imgSpec = CADPrimitiveGenerator.computeImageSpec(
                                        from: primitive,
                                        transform: v.transform,
                                        z: baseZ + 500000.0,
                                        tint: Self.fadedTint(
                                            drawStyle.color,
                                            multiplier: v.imageFade),
                                        renderOrigin: renderOrigin
                                    ) {
                                        imageSpecs.append(imgSpec)
                                        // Missing file (unresolved media reference): render
                                        // nothing. The reference stays listed in the xref
                                        // palette, where its path can be repaired.
                                    }
                                }
                            }

                            if let renderClipPolygon, v.showClipFrame {
                                let frame = renderClipPolygon + [renderClipPolygon[0]]
                                specs.append(PrimitiveSpec(
                                    type: .lines,
                                    points: frame,
                                    rects: [],
                                    corners: [],
                                    z: baseZ + 1_500_000.0,
                                    color: (v.color.r, v.color.g, v.color.b, v.color.a),
                                    lineWeight: 0.0,
                                    geomWidth: 0.0))
                            }

                            if curveBudgetContext != nil, lodHasCurve, !lodPrimitives.isEmpty {
                                chunkCurvePlans.append(CurveLODEntityPlan(
                                    handle: v.handle,
                                    orderIndex: v.index,
                                    transform: v.transform,
                                    renderOrigin: renderOrigin,
                                    textStyleFonts: snapshot.textStyleFonts,
                                    linetypePatterns: snapshot.linetypePatterns,
                                    unitScaleFromMM: snapshot.unit.scaleFromMM,
                                    baseZ: baseZ,
                                    color: v.color,
                                    clipPolygonWorld: clipPolygonWorld,
                                    clipInverted: clipInverted,
                                    showClipFrame: v.showClipFrame,
                                    primitives: lodPrimitives))
                            }

                            chunkResults.append((
                                v.handle, specs, textSprites, imageSpecs,
                                clipPolygonWorld, clipInverted))
                        }
                        let gChunkNs = DispatchTime.now().uptimeNanoseconds &- chunkStart
                        chunkDiagnostics.recordChunk(
                            .geometry,
                            cpuNs: gChunkNs)
                        return (
                            results: chunkResults,
                            curvePlans: chunkCurvePlans,
                            unsupported: chunkUnsupportedCurves,
                            diagnostics: chunkDiagnostics,
                            textBoundary: chunkTextBoundary)
                    }
                }
            }
            
            // Chunk visibleText
            if !visibleText.isEmpty {
                let textChunks = max(1, chunkSplit.text)
                let chunkSize = (visibleText.count + textChunks - 1) / textChunks
                for chunkIdx in 0..<textChunks {
                    let start = chunkIdx * chunkSize
                    let end = min(start + chunkSize, visibleText.count)
                    guard start < end else { continue }
                    let chunk = Array(visibleText[start..<end])
                    
                    group.addTask {
                        let chunkStart = DispatchTime.now().uptimeNanoseconds
                        var chunkResults: [EntityResult] = []
                        var chunkTextBoundary = TextLOD.FlipBoundary()
                        var chunkDiagnostics = CurveTessellationDiagnostics()
                        for (chunkIter, vt) in chunk.enumerated() {
                            if (chunkIter & 0x3FF) == 0 && Task.isCancelled { break }
                            guard !hiddenHandles.contains(vt.handle) else { continue }
                            let baseZ = Double(vt.index) * zBand + 1000000.0
                            let color = (vt.color.r, vt.color.g, vt.color.b, vt.color.a)
                            let textStyle = CADTextStyle.resolve(vt.textStyle, in: snapshot.textStyles)
                            if CADFontManager.hasMissingBigFont(for: textStyle, formatted: vt.formattedText) {
                                continue
                            }
                            let fontFile = textStyle.fontFile
                            var specs: [PrimitiveSpec] = []
                            var textSprites: [TextSpriteSpec] = []
                            let origin = vt.transform.position
                            let localX = Vector3(x: 1, y: 0, z: 0)
                            let localY = Vector3(x: 0, y: 1, z: 0)
                            let worldX = vt.transform.transformPoint(localX) - origin
                            let worldY = vt.transform.transformPoint(localY) - origin
                            let heightScale = max(worldY.magnitude, 1e-12)
                            let widthScale = max(worldX.magnitude, 1e-12)
                            let baseWidthFactor = vt.widthFactorOverride
                                ? vt.widthFactor
                                : textStyle.widthFactor
                            let effectiveWidthFactor =
                                baseWidthFactor * widthScale / heightScale
                            let effectiveHeight =
                                vt.heightOverride || textStyle.fixedHeight <= 0
                                ? vt.height
                                : textStyle.fixedHeight
                            let worldHeight = effectiveHeight * heightScale
                            let worldWidth = vt.mtextWidth.map { $0 * widthScale }
                            let worldFitWidth = vt.fitWidth.map { $0 * widthScale }
                            let worldRotation = atan2(worldX.y, worldX.x)
                            // Font-route decision, computed before the LOD
                            // gate: TTF-routed text (no SHX face) solidifies
                            // at apply time with exact TTF metrics (see
                            // `solidTextCorners`), not here.
                            let formattedTTFPath = CADFontManager.resolveFormattedTTFPath(
                                vt.formattedText,
                                styleName: vt.textStyle,
                                textStyleFonts: snapshot.textStyleFonts)
                            let formattedSHXFont = formattedTTFPath == nil
                                ? CADFontManager.resolveFormattedSHXFont(
                                    vt.formattedText,
                                    styleName: vt.textStyle,
                                    textStyleFonts: snapshot.textStyleFonts)
                                : nil
                            let exactStyleSHXFont = CADFontManager.getOrLoadSHXFont(
                                filename: fontFile,
                                allowFallback: false)
                            let ttfPath = formattedTTFPath
                                ?? (exactStyleSHXFont == nil
                                    ? CADFontManager.getTTFEquivalent(filename: fontFile)
                                    : nil)
                            let shapeFont = formattedSHXFont
                                ?? (formattedTTFPath == nil ? exactStyleSHXFont : nil)
                                ?? (ttfPath == nil
                                    ? CADFontManager.getOrLoadSHXFont(filename: "simplex.shx")
                                    : nil)
                            let isTTFRoute = shapeFont == nil && ttfPath != nil
                            // Text flip boundary: SHX heights record here at
                            // post-transform world height; TTF records at
                            // apply time and merges there.
                            if !isTTFRoute, let lod = curveTessellation {
                                chunkTextBoundary.record(
                                    worldHeight: worldHeight,
                                    drewSolid: lod.allowSolidification && TextLOD.shouldSolidify(
                                        worldHeight: worldHeight,
                                        designZoom: lod.designZoom))
                            }
                            // Text LOD: sub-legible glyphs render as one
                            // AutoCAD-style solid block instead of nothing
                            // (see the block-geometry path); the background
                            // mask is subsumed. Bracket-formatted MTEXT lays
                            // out with per-run heights and per-paragraph
                            // alignment, so it measures the formatted union,
                            // not the plain-text estimate. Path-B SHX specs
                            // use the generator `isTrueColor` default
                            // (false); match it.
                            if let lod = curveTessellation, lod.allowSolidification, !isTTFRoute,
                               TextLOD.shouldSolidify(
                                   worldHeight: worldHeight,
                                   designZoom: lod.designZoom) {
                                let block: PrimitiveSpec?
                                if let ft = vt.formattedText, !ft.paragraphs.isEmpty,
                                   !(vt.mirrorX || vt.mirrorY || vt.textVertical),
                                   let styleFont = CADFontManager.resolveFormattedSHXFont(
                                       ft, styleName: vt.textStyle,
                                       textStyleFonts: snapshot.textStyleFonts)
                                       ?? CADFontManager.getOrLoadSHXFont(
                                           filename: fontFile, allowFallback: false) {
                                    // Mirrors the SHX-route face decision
                                    // (minus the simplex.shx fallback, which
                                    // keeps the plain estimate): first SHX
                                    // face wins, runs fall back to it.
                                    let localHeightScale = effectiveHeight / max(vt.height, 1e-12)
                                    block = TextLOD.formattedSolidSpec(
                                        formatted: ft,
                                        worldScale: localHeightScale * heightScale,
                                        defaultFontFile: fontFile,
                                        styleFont: styleFont,
                                        textStyleFonts: snapshot.textStyleFonts,
                                        entityWidthFactor: effectiveWidthFactor,
                                        entityAlignH: vt.alignH,
                                        entityAlignV: vt.alignV,
                                        maxWidth: worldWidth,
                                        lineSpacingFactor: vt.mtextLineSpacing,
                                        lineSpacingStyle: vt.mtextLineSpacingStyle,
                                        origin: origin,
                                        rotation: worldRotation,
                                        minWorld: Self.textLODMinWorld(curveTessellation),
                                        renderOrigin: renderOrigin,
                                        z: baseZ,
                                        color: color,
                                        isTrueColor: false)
                                        ?? TextLOD.solidSpec(
                                            text: vt.text,
                                            height: worldHeight,
                                            widthFactor: effectiveWidthFactor,
                                            alignH: vt.alignH,
                                            alignV: vt.alignV,
                                            maxWidth: worldWidth,
                                            fitWidth: worldFitWidth,
                                            fontFile: fontFile,
                                            lineSpacingFactor: vt.mtextLineSpacing,
                                            vertical: vt.textVertical,
                                            obliqueAngle: vt.obliqueOverride
                                                ? vt.oblique : textStyle.obliqueAngle,
                                            origin: origin,
                                            rotation: worldRotation,
                                            minWorld: Self.textLODMinWorld(curveTessellation),
                                            renderOrigin: renderOrigin,
                                            z: baseZ,
                                            color: color,
                                            isTrueColor: false)
                                } else {
                                    block = TextLOD.solidSpec(
                                        text: vt.text,
                                        height: worldHeight,
                                        widthFactor: effectiveWidthFactor,
                                        alignH: vt.alignH,
                                        alignV: vt.alignV,
                                        maxWidth: worldWidth,
                                        fitWidth: worldFitWidth,
                                        fontFile: fontFile,
                                        lineSpacingFactor: vt.mtextLineSpacing,
                                        vertical: vt.textVertical,
                                        obliqueAngle: vt.obliqueOverride
                                            ? vt.oblique : textStyle.obliqueAngle,
                                        origin: origin,
                                        rotation: worldRotation,
                                        minWorld: Self.textLODMinWorld(curveTessellation),
                                        renderOrigin: renderOrigin,
                                        z: baseZ,
                                        color: color,
                                        isTrueColor: false)
                                }
                                if let block {
                                    specs.append(block)
                                }
                                chunkResults.append((vt.handle, specs, textSprites, [ImageSpec](), nil, false))
                                continue
                            }
                            let effectiveOblique = vt.obliqueOverride
                                ? vt.oblique
                                : textStyle.obliqueAngle

                            if let font = shapeFont {
                                if let backgroundScale = vt.textBackgroundScale,
                                   let mask = Self.makeTextBackgroundSpec(
                                    text: vt.text,
                                    origin: origin,
                                    height: worldHeight,
                                    rotation: worldRotation,
                                    alignH: vt.alignH,
                                    alignV: vt.alignV,
                                    maxWidth: worldWidth,
                                    scale: backgroundScale,
                                    color: vt.textBackgroundColor,
                                    usesViewportColor: vt.textBackgroundUsesViewportColor,
                                    z: baseZ - 0.02,
                                    renderOrigin: renderOrigin,
                                    fontFile: fontFile,
                                    widthFactor: effectiveWidthFactor,
                                    obliqueAngle: effectiveOblique,
                                    fitWidth: worldFitWidth,
                                    mirrorX: vt.mirrorX, mirrorY: vt.mirrorY,
                                    textVertical: vt.textVertical,
                                    lineSpacingFactor: vt.mtextLineSpacing) {
                                    specs.append(mask)
                                }
                                let textPrims: [CADPrimitive]
                                if var formatted = vt.formattedText, !(vt.mirrorX || vt.mirrorY || vt.textVertical) {
                                    let localHeightScale = effectiveHeight / max(vt.height, 1e-12)
                                    let formattedScale = localHeightScale * heightScale
                                    formatted.styleName = textStyle.name
                                    formatted.defaultFont = fontFile
                                    formatted.defaultHeight *= formattedScale
                                    for paragraphIndex in formatted.paragraphs.indices {
                                        // \p indents/tab stops are drawing units in
                                        // the same space as the heights: rescale with them.
                                        if let indent = formatted.paragraphs[paragraphIndex].firstLineIndent {
                                            formatted.paragraphs[paragraphIndex].firstLineIndent = indent * formattedScale
                                        }
                                        if let indent = formatted.paragraphs[paragraphIndex].leftIndent {
                                            formatted.paragraphs[paragraphIndex].leftIndent = indent * formattedScale
                                        }
                                        if let indent = formatted.paragraphs[paragraphIndex].rightIndent {
                                            formatted.paragraphs[paragraphIndex].rightIndent = indent * formattedScale
                                        }
                                        if let stops = formatted.paragraphs[paragraphIndex].tabStops {
                                            formatted.paragraphs[paragraphIndex].tabStops = stops.map { $0 * formattedScale }
                                        }
                                        for runIndex in formatted.paragraphs[paragraphIndex].runs.indices {
                                            if let runHeight = formatted.paragraphs[paragraphIndex].runs[runIndex].height {
                                                formatted.paragraphs[paragraphIndex].runs[runIndex].height = runHeight * formattedScale
                                            }
                                            if formatted.paragraphs[paragraphIndex].runs[runIndex].oblique == nil {
                                                formatted.paragraphs[paragraphIndex].runs[runIndex].oblique =
                                                    effectiveOblique
                                            }
                                        }
                                    }
                                    textPrims = font.renderFormattedText(
                                        formatted,
                                        origin: origin,
                                        rotation: worldRotation,
                                        alignH: vt.alignH,
                                        alignV: vt.alignV,
                                        widthFactor: effectiveWidthFactor,
                                        maxWidth: worldWidth,
                                        lineSpacingFactor: vt.mtextLineSpacing,
                                        lineSpacingStyle: vt.mtextLineSpacingStyle,
                                        textStyleFonts: snapshot.textStyleFonts)
                                } else if vt.mirrorX || vt.mirrorY || vt.textVertical {
                                    textPrims = font.renderText(
                                        vt.text, origin: origin,
                                        height: worldHeight, rotation: worldRotation,
                                        alignH: vt.alignH, alignV: vt.alignV,
                                        widthFactor: effectiveWidthFactor,
                                        obliqueAngle: effectiveOblique,
                                        maxWidth: worldWidth, fitWidth: worldFitWidth,
                                        mirrorX: vt.mirrorX, mirrorY: vt.mirrorY,
                                        vertical: vt.textVertical,
                                        lineSpacingFactor: vt.mtextLineSpacing)
                                } else {
                                    textPrims = font.renderText(
                                        vt.text, origin: origin,
                                        height: worldHeight, rotation: worldRotation,
                                        alignH: vt.alignH, alignV: vt.alignV,
                                        widthFactor: effectiveWidthFactor,
                                        obliqueAngle: effectiveOblique,
                                        maxWidth: worldWidth, fitWidth: worldFitWidth,
                                        lineSpacingFactor: vt.mtextLineSpacing)
                                }
                                if textPrims.count > 500 {
                                    let preview = vt.text.prefix(40).replacingOccurrences(of: "\n", with: "\\n")
                                    print("[CADBridge] SHX text '\(preview)...' → \(textPrims.count) line primitives (height=\(vt.height))")
                                }
                                let strokeWidth = shapeFont.map {
                                    $0.strokeWidthRatio > 0 ? (worldHeight * $0.strokeWidthRatio * 1.05) : 0.0
                                } ?? 0.0
                                var z = baseZ
                                for prim in textPrims {
                                    let s = CADPrimitiveGenerator.computePrimitiveSpecs(
                                        from: prim, transform: .identity, color: color, z: z,
                                        geomWidth: strokeWidth,
                                        textStyleFonts: snapshot.textStyleFonts,
                                        linetypePatterns: snapshot.linetypePatterns,
                                        renderOrigin: renderOrigin,
                                        splineTessellationDivisor: splineTessellationDivisor)
                                    specs.append(contentsOf: s)
                                    z += 0.01
                                }
                            } else if let ttfPath {
                                let spec = TextSpriteSpec(
                                    text: vt.text,
                                    fontPath: ttfPath,
                                    fontSize: 64.0,
                                    x: origin.x,
                                    y: origin.y,
                                    z: baseZ,
                                    rotation: worldRotation,
                                    height: worldHeight,
                                    widthFactor: effectiveWidthFactor,
                                    obliqueAngle: effectiveOblique,
                                    maxWidth: worldWidth,
                                    alignH: vt.alignH,
                                    alignV: vt.alignV,
                                    color: color,
                                    lineSpacingFactor: vt.mtextLineSpacing,
                                    lineSpacingStyle: vt.mtextLineSpacingStyle,
                                    backgroundScale: vt.textBackgroundScale,
                                    backgroundColor: vt.textBackgroundColor.map {
                                        ($0.r, $0.g, $0.b, $0.a)
                                    },
                                    backgroundUsesViewportColor: vt.textBackgroundUsesViewportColor,
                                    formattedText: vt.formattedText,
                                    fitWidth: vt.fitWidth.map { $0 * widthScale }
                                )
                                textSprites.append(spec)
                            }
                            chunkResults.append((vt.handle, specs, textSprites, [ImageSpec](), nil, false))
                        }
                        let tChunkNs = DispatchTime.now().uptimeNanoseconds &- chunkStart
                        chunkDiagnostics.recordChunk(
                            .text,
                            cpuNs: tChunkNs)
                        return (
                            results: chunkResults,
                            curvePlans: [],
                            unsupported: 0,
                            diagnostics: chunkDiagnostics,
                            textBoundary: chunkTextBoundary)
                    }
                }
            }
            
            var collected: [EntityResult] = []
            var curvePlans: [CurveLODEntityPlan] = []
            var unsupportedCurveEntities = 0
            var lodDiagnostics = CurveTessellationDiagnostics()
            for await chunkOutput in group {
                for result in chunkOutput.results {
                    totalSpecs += result.specs.count
                    totalSprites += result.textSprites.count
                    if result.specs.count > maxSpecs {
                        maxSpecs = result.specs.count
                        maxSpecHandle = result.handle
                    }
                    collected.append(result)
                }
                curvePlans.append(contentsOf: chunkOutput.curvePlans)
                unsupportedCurveEntities += chunkOutput.unsupported
                lodDiagnostics.merge(chunkOutput.diagnostics)
                census.detachedTextFlipBoundary.merge(chunkOutput.textBoundary)
            }
            var resultCountByHandle: [UUID: Int] = [:]
            resultCountByHandle.reserveCapacity(collected.count)
            for result in collected {
                resultCountByHandle[result.handle, default: 0] += 1
            }
            var deduplicatedPlans: [CurveLODEntityPlan] = []
            deduplicatedPlans.reserveCapacity(curvePlans.count)
            var seenPlanHandles = Set<UUID>()
            for plan in curvePlans.sorted(by: { $0.orderIndex < $1.orderIndex }) {
                if resultCountByHandle[plan.handle] == 1,
                   seenPlanHandles.insert(plan.handle).inserted {
                    deduplicatedPlans.append(plan)
                } else {
                    unsupportedCurveEntities += 1
                }
            }
            curvePlans = deduplicatedPlans
            if lodDiagnostics.clampedCurves > 0 {
                print("[CADBridge] curve LOD budget clamped \(lodDiagnostics.clampedCurves)/\(lodDiagnostics.curves) curves (requested \(lodDiagnostics.requestedSegments), emitted \(lodDiagnostics.emittedSegments))")
            }
            if lodDiagnostics.hatchPatternBuilds > 0 || lodDiagnostics.hatchSolidBuilds > 0 {
                let patternMs = Double(lodDiagnostics.hatchPatternCpuNs) / 1_000_000.0
                let solidMs = Double(lodDiagnostics.hatchSolidCpuNs) / 1_000_000.0
                print("[ZoomPerf] regen hatch patternCpuMs=\(String(format: "%.2f", patternMs)) patterns=\(lodDiagnostics.hatchPatternBuilds) lines=\(lodDiagnostics.hatchPatternLines) solidCpuMs=\(String(format: "%.2f", solidMs)) solids=\(lodDiagnostics.hatchSolidBuilds)")
            }
            do {
                let splitWallMs = Double(DispatchTime.now().uptimeNanoseconds &- perfEntryNs) / 1_000_000.0
                let geomMs = Double(lodDiagnostics.geometryChunkCpuNs) / 1_000_000.0
                let textMs = Double(lodDiagnostics.textChunkCpuNs) / 1_000_000.0
                let maxChunkMs = Double(lodDiagnostics.maxChunkNs) / 1_000_000.0
                let serialMs = splitWallMs - maxChunkMs
                print("[ZoomPerf] regen split wallMs=\(String(format: "%.2f", splitWallMs)) geometryCpuMs=\(String(format: "%.2f", geomMs)) textCpuMs=\(String(format: "%.2f", textMs)) maxChunkMs=\(String(format: "%.2f", maxChunkMs)) outsideChunksMs=\(String(format: "%.2f", serialMs)) chunks=\(numChunks) split=g\(chunkSplit.geometry)+t\(chunkSplit.text) curves=\(lodDiagnostics.curves)")
            }
            // Diagnostic: primitive counts
            let textEntityCount = visibleText.count
            let geomEntityCount = visible.count
            print("[CADBridge] computeSpecs: \(geomEntityCount) geometry entities, \(textEntityCount) text entities → \(totalSpecs) specs, \(totalSprites) textSprites")
            if maxSpecs > 1000, let handle = maxSpecHandle {
                // Find the entity to log its detail
                if let v = visible.first(where: { $0.handle == handle }) {
                    print("[CADBridge]   culprit entity: \(v.geometry.count) prims, lineType=\(v.lineType), geomWidth=\(v.geomWidth), lineWeight=\(v.lineWeight), lineTypeScale=\(v.lineTypeScale)")
                    for (i, p) in v.geometry.enumerated() where i < 10 {
                        let typeStr: String
                        switch p {
                        case .line: typeStr = "line"
                        case .polygon(let pts, _): typeStr = "polygon(\(pts.count)pts)"
                        case .polyline(let pts, _): typeStr = "polyline(\(pts.count)pts)"
                        case .fillComplexPolygon(let outer, let holes, _): typeStr = "fillComplexPolygon(outer:\(outer.count),holes:\(holes.count))"
                        case .fillPolygon(let pts, _): typeStr = "fillPolygon(\(pts.count)pts)"
                        case .hatch, .hatchPath: typeStr = "hatch"
                        case .spline: typeStr = "spline"
                        case .penStroke: typeStr = "penStroke"
                        case .circle: typeStr = "circle"
                        case .arc: typeStr = "arc"
                        case .text: typeStr = "text"
                        case .ellipse: typeStr = "ellipse"
                        case .point: typeStr = "point"
                        case .gradient: typeStr = "gradient"
                        case .ray: typeStr = "ray"
                        case .xline: typeStr = "xline"
                        case .rect: typeStr = "rect"
                        case .fillRect: typeStr = "fillRect"
                        case .image: typeStr = "image"
                    case .table: typeStr = "table"
                        }
                        print("[CADBridge]     prim[\(i)]: \(typeStr)")
                    }
                    if v.geometry.count > 10 {
                        print("[CADBridge]     ... and \(v.geometry.count - 10) more primitives")
                    }
                }
                print("[CADBridge]   max specs from single entity = \(maxSpecs) (handle=\(handle.uuidString.prefix(8))...)")
            }
            return (
                results: collected,
                curvePlans: curvePlans,
                unsupportedCurveEntities: unsupportedCurveEntities,
                census: census,
                handleDrawOrders: handleDrawOrders)
        }
    }




    /// Apply computed specs to geometryManager. Must run on main actor.
    /// `glyphResetUsed` is the Step 3 single-reset latch: the first atlas
    /// overflow resets the atlas and replays the whole build once; a
    /// second overflow degrades the remaining text to sprites.
    private func applySpecs(
        _ results: [EntityResult],
        into geometryManager: GeometryManager,
        spriteManager: SpriteManager,
        imageStore: [String: CADImageAsset],
        viewportBackground: (UInt8, UInt8, UInt8, UInt8),
        splineTessellationDivisor: Double = 5000.0,
        engine: PhrostEngine,
        curveLODContext: CurveScreenTessellationContext? = nil,
        glyphResetUsed: Bool = false,
        detachedTextBoundary: TextLOD.FlipBoundary = TextLOD.FlipBoundary(),
        handleDrawOrders: [UUID: Int] = [:],
        skipSpatialGrid: Bool = false
    ) -> [UUID: UInt32] {
        // Clear old primitives atomically
        geometryManager.clearAll()
        for (_, oldSprites) in entitySpriteMap {
            for id in oldSprites {
                spriteManager.removeSprite(id: id)
            }
        }
        entityPrimitiveMap.removeAll()
        entitySpriteMap.removeAll()
        imageTessInputs.removeAll()
        glyphTessInputs.removeAll()
        cachedGlyphQuadCount = 0
        imageAssetsForGPU.removeAll()
        var newEntityIndexToHandle: [UInt32: UUID] = [:]
        var newHandleToEntityIndex: [UUID: UInt32] = [:]
        var nextEntityIndex: UInt32 = 1
        // Per-regen text-route census: where every text sprite spec landed
        // (glyph quads, far-zoom solid, sprite fallback by cause). Printed
        // once below as the `[CADBridge] textRoutes` line; the Issue 3
        // decision reads the fallback buckets off that line.
        var textSpriteTotal = 0
        // Start from the detached SHX boundary; TTF outcomes below merge in
        // post-transform sprite heights. Published to the bridge at the end
        // of apply so the gate never sees a half-merged boundary.
        var mergedTextBoundary = detachedTextBoundary
        var solidifiedTexts = 0
        var clippedTexts = 0
        var noGlyphPathTexts = 0
        var atlasOverflowSprites = 0
        var glyphFallbacks: [EngineTextManager.GlyphFallbackReason: Int] = [:]

        // Add new primitives
        for (entityIdx, res) in results.enumerated() {
            let entityDrawOrder = handleDrawOrders[res.handle] ?? 0
            let idx: UInt32
            if let existing = newHandleToEntityIndex[res.handle] {
                idx = existing
            } else {
                idx = nextEntityIndex
                nextEntityIndex &+= 1
                newHandleToEntityIndex[res.handle] = idx
                newEntityIndexToHandle[idx] = res.handle
            }
            var primIDs: [SpriteID] = []
            primIDs.reserveCapacity(res.specs.count)
            for spec in res.specs {
                let id = spec.addTo(
                    geometryManager,
                    viewportBackground: viewportBackground)
                // Tag the primitive with the entity index for GPU ID-buffer pass
                if let prim = geometryManager.getPrimitive(id: id) {
                    prim.entityIndex = idx
                    prim.drawOrder = entityDrawOrder
                }
                primIDs.append(id)
            }
            entityPrimitiveMap[res.handle, default: []].append(contentsOf: primIDs)

            var spriteIDs: [SpriteID] = []
            spriteIDs.reserveCapacity(res.textSprites.count)
            // Step 3 glyph pre-pass gate (mirrors the image gpuImagePath
            // gate): unclipped text takes interleaved atlas quads when the
            // unified pipeline + texture exist; clipped text has no
            // UV-aware clip in the GPU pass and keeps sprites.
            let glyphPathReady = engine.renderer.cadTrianglePipeline != nil
                && engine.renderer.unifiedAtlasTexture != nil
                && res.clipPolygon == nil
            func renderSprites(_ ts: TextSpriteSpec) {
                let rendered = engine.textManager.addCADTextSprites(
                    text: ts.text,
                    fontPath: ts.fontPath,
                    fontSize: ts.fontSize,
                    position: Vector3(x: ts.x, y: ts.y, z: ts.z),
                    rotation: ts.rotation,
                    height: ts.height,
                    widthFactor: ts.widthFactor,
                    obliqueAngle: ts.obliqueAngle,
                    maxWidth: ts.maxWidth,
                    fitWidth: ts.fitWidth,
                    alignH: ts.alignH,
                    alignV: ts.alignV,
                    lineSpacingFactor: ts.lineSpacingFactor,
                    lineSpacingStyle: ts.lineSpacingStyle,
                    formattedText: ts.formattedText,
                    color: ts.color,
                    backgroundScale: ts.backgroundScale,
                    backgroundColor: ts.backgroundUsesViewportColor
                        ? viewportBackground
                        : ts.backgroundColor,
                    backgroundUsesViewportColor: ts.backgroundUsesViewportColor,
                    z: ts.z,
                    geometryManager: geometryManager,
                    spriteManager: spriteManager,
                    renderer: engine.renderer,
                    gpuDevice: engine.gpuDevice
                )

                spriteIDs.append(contentsOf: rendered.spriteIDs)
                primIDs.append(contentsOf: rendered.primitiveIDs)
                if let clipPolygon = res.clipPolygon {
                    for spriteID in rendered.spriteIDs {
                        if let sprite = spriteManager.getSprite(for: spriteID) {
                            sprite.clipPolygon = clipPolygon
                            sprite.clipInverted = res.clipInverted
                            sprite.clipBasePosition = (sprite.position.0, sprite.position.1)
                        }
                    }
                }
            }
            for ts in res.textSprites {
                textSpriteTotal += 1
                // Far-zoom TTF solid block: measured with exact TTF
                // metrics on the main actor (see solidTextCorners);
                // computeSpecs deliberately lets TTF-routed text
                // through as sprite specs so this decision matches
                // the band that produced them. Clipped text keeps
                // sprites (no clip for a bare fill here).
                // Record boundary outcomes at the sprite's post-transform
                // world height. Clipped text never solidifies here, so it
                // stays out entirely. Text that wants solid but cannot
                // produce corners (missing font, complex script — all
                // deterministic per text) also stays out: recording it as
                // legible below the threshold would invert the boundary
                // and retrigger a regen at every band.
                let wantsSolid: Bool = {
                    guard let lod = curveLODContext, lod.allowSolidification, res.clipPolygon == nil else { return false }
                    return TextLOD.shouldSolidify(
                        worldHeight: ts.height, designZoom: lod.designZoom)
                }()
                let solidCorners: [SDL_FPoint]? = {
                    guard wantsSolid, let lod = curveLODContext else { return nil }
                    return engine.textManager.solidTextCorners(
                        spec: ts,
                        renderOrigin: geometryManager.renderOrigin,
                        minWorld: Self.textLODMinWorld(lod))
                }()
                if curveLODContext != nil, res.clipPolygon == nil {
                    if solidCorners != nil {
                        mergedTextBoundary.record(worldHeight: ts.height, drewSolid: true)
                    } else if !wantsSolid {
                        mergedTextBoundary.record(worldHeight: ts.height, drewSolid: false)
                    }
                }
                if let corners = solidCorners {
                    let blockID = geometryManager.addFillCorners(
                        corners, z: ts.z, color: ts.color)
                    if let prim = geometryManager.getPrimitive(id: blockID) {
                        prim.entityIndex = idx
                        prim.drawOrder = entityDrawOrder
                    }
                    // Unlike auxiliary mask prims, the block is this
                    // entity's sole geometry at far zoom: register it so
                    // per-entity update/removal paths can find it.
                    entityPrimitiveMap[res.handle, default: []].append(blockID)
                    solidifiedTexts += 1
                    continue
                }
                if glyphPathReady {
                    switch engine.textManager.layoutGlyphQuads(
                        spec: ts,
                        entityIndex: idx,
                        atlas: engine.renderer.unifiedAtlas,
                        renderOrigin: geometryManager.renderOrigin,
                        viewportBackground: viewportBackground)
                    {
                    case .quads(let laidOut):
                        // Masks + underlines are vector geometry shared by
                        // both paths; only the text quads differ.
                        if let corners = laidOut.maskCorners {
                            let maskID = geometryManager.addFillCorners(
                                corners, z: laidOut.maskZ, color: laidOut.maskColor)
                            if let mask = geometryManager.getPrimitive(id: maskID) {
                                mask.entityIndex = idx
                                mask.drawOrder = entityDrawOrder
                                mask.usesViewportBackgroundColor = laidOut.maskUsesViewportBackground
                            }
                            primIDs.append(maskID)
                        }
                        for (a, b) in laidOut.underlineSegments {
                            let underlineID = geometryManager.addLine(
                                x1: a.x, y1: a.y, x2: b.x, y2: b.y,
                                z: laidOut.underlineZ, color: laidOut.underlineColor)
                            if let prim = geometryManager.getPrimitive(id: underlineID) {
                                prim.entityIndex = idx
                                prim.drawOrder = entityDrawOrder
                            }
                            primIDs.append(underlineID)
                        }
                        glyphTessInputs.append(TessInput(
                            type: .fillRect,
                            points: [], rects: [], corners: [],
                            color: ts.color,
                            lineWeight: 0,
                            geomWidth: 0,
                            entityIndex: idx,
                            sortZ: laidOut.sortZ,
                            glyphs: laidOut.quads,
                            drawOrder: entityDrawOrder))
                        continue
                    case .fallback(let reason):
                        glyphFallbacks[reason, default: 0] += 1
                        break
                    case .overflow:
                        if !glyphResetUsed {
                            // Single-reset rule: evict stale drawings, drop
                            // every cached chunk, and replay the whole build
                            // so only current-build glyphs get packed.
                            let atlas = engine.renderer.unifiedAtlas
                            atlas.resetForCurrentBuild()
                            atlas.bumpGeneration()
                            engine.renderer.invalidateAllBuiltState()
                            // Drop this attempt's miss census: the replay
                            // re-runs every entity and only its outcomes count.
                            _ = engine.textManager.takeGlyphMissLog()
                            return applySpecs(
                                results,
                                into: geometryManager,
                                spriteManager: spriteManager,
                                imageStore: imageStore,
                                viewportBackground: viewportBackground,
                                splineTessellationDivisor: splineTessellationDivisor,
                                engine: engine,
                                curveLODContext: curveLODContext,
                                glyphResetUsed: true,
                                detachedTextBoundary: detachedTextBoundary,
                                handleDrawOrders: handleDrawOrders,
                                skipSpatialGrid: skipSpatialGrid)
                        }
                        atlasOverflowSprites += 1
                        break
                    }
                } else if res.clipPolygon != nil {
                    clippedTexts += 1
                } else {
                    noGlyphPathTexts += 1
                }
                renderSprites(ts)
            }
            if !spriteIDs.isEmpty {
                entitySpriteMap[res.handle, default: []].append(contentsOf: spriteIDs)
            }

            // Handle image specs: unclipped images become textured GPU quads
            // in draw order (see imageTessInputs); clipped images keep the
            // legacy sprite path because the GPU pass has no UV-aware clip.
            // So does everything when the textured pipeline failed to
            // create (older shader packaging) — GPU batches without a
            // pipeline would draw nothing at all.
            let gpuImagePath = engine.renderer.cadTexturedPipeline != nil
            for imgSpec in res.imageSpecs {
                guard imageStore[imgSpec.imageName] != nil else {
                    print("[CADBridge] Image asset '\(imgSpec.imageName)' not found in document imageStore")
                    continue
                }
                let clipped = imgSpec.clipPolygon != nil || imgSpec.clipInverted
                    || res.clipPolygon != nil
                if !clipped && gpuImagePath {
                    let tint = imgSpec.tint ?? (UInt8(255), UInt8(255), UInt8(255), UInt8(255))
                    imageTessInputs.append(TessInput(
                        type: .fillRects,
                        points: [],
                        rects: [],
                        corners: [imgSpec.c0, imgSpec.c1, imgSpec.c2, imgSpec.c3],
                        color: tint,
                        lineWeight: 0,
                        geomWidth: 0,
                        entityIndex: idx,
                        sortZ: imgSpec.z,
                        imageName: imgSpec.imageName,
                        drawOrder: entityDrawOrder))
                    continue
                }
                guard let asset = imageStore[imgSpec.imageName] else {
                    continue
                }
                let (tex, _, _) = engine.textureManager.loadTexture(
                    from: asset.data,
                    name: imgSpec.imageName,
                    mimeType: asset.mimeType
                )
                guard let texture = tex else {
                    print("[CADBridge] Failed to load GPU texture for image '\(imgSpec.imageName)'")
                    continue
                }
                // Sprite position is bottom-left corner (renderer adds hw/hh to get center).
                // c0 = insertion point = bottom-left for unrotated images.
                let w = sqrt(pow(Double(imgSpec.c1.x - imgSpec.c0.x), 2) + pow(Double(imgSpec.c1.y - imgSpec.c0.y), 2))
                let h = sqrt(pow(Double(imgSpec.c3.x - imgSpec.c0.x), 2) + pow(Double(imgSpec.c3.y - imgSpec.c0.y), 2))
                let spriteColor = imgSpec.tint ?? (UInt8(255), UInt8(255), UInt8(255), UInt8(255))
                let spriteID = SpriteID(id1: Int64(entityIdx) + 1000000, id2: 0)
                // The sprite holds its own reference to the cached
                // texture (released via textureReleaser on removal), so
                // an LRU eviction during this same apply pass — or any
                // later one — cannot free it while the sprite draws it.
                let existingOwnsTexture = spriteManager.getSprite(for: spriteID)
                    .map { $0.ownsTexture && $0.texture == texture } ?? false
                if !existingOwnsTexture {
                    engine.textureManager.retainDataTexture(texture)
                }
                // Use sprite system to render as textured quad
                spriteManager.addSprite(
                    id1: spriteID.id1, id2: spriteID.id2,
                    position: (
                        geometryManager.renderOrigin.worldX(imgSpec.c0.x),
                        geometryManager.renderOrigin.worldY(imgSpec.c0.y),
                        imgSpec.z),
                    size: (w, h),
                    color: spriteColor,
                    texture: texture
                )
                // Record the world quad so the sprite tracks the entity
                // through moves and pans.
                if let sprite = spriteManager.getSprite(for: spriteID) {
                    sprite.ownsTexture = true
                    sprite.textureIsRefCounted = true
                    let q0 = Vector3(
                        x: geometryManager.renderOrigin.worldX(imgSpec.c0.x),
                        y: geometryManager.renderOrigin.worldY(imgSpec.c0.y), z: imgSpec.z)
                    let q1 = Vector3(
                        x: geometryManager.renderOrigin.worldX(imgSpec.c1.x),
                        y: geometryManager.renderOrigin.worldY(imgSpec.c1.y), z: imgSpec.z)
                    let q2 = Vector3(
                        x: geometryManager.renderOrigin.worldX(imgSpec.c2.x),
                        y: geometryManager.renderOrigin.worldY(imgSpec.c2.y), z: imgSpec.z)
                    let q3 = Vector3(
                        x: geometryManager.renderOrigin.worldX(imgSpec.c3.x),
                        y: geometryManager.renderOrigin.worldY(imgSpec.c3.y), z: imgSpec.z)
                    sprite.worldQuad = [q0, q1, q2, q3]
                    sprite.worldQuadBasePosition = (q0.x, q0.y)
                    sprite.clipPolygon = res.clipPolygon ?? imgSpec.clipPolygon
                    sprite.clipInverted = res.clipPolygon == nil
                        ? imgSpec.clipInverted
                        : res.clipInverted
                    sprite.clipBasePosition = (sprite.position.0, sprite.position.1)
                }
                spriteIDs.append(spriteID)
            }
            if !spriteIDs.isEmpty {
                entitySpriteMap[res.handle, default: []].append(contentsOf: spriteIDs)
            }
        }

        // Image draw order for the GPU pass: stable sort keeps same-entity
        // multi-image order deterministic.
        if imageTessInputs.count > 1 {
            imageTessInputs.sort { $0.sortZ < $1.sortZ }
        }
        if !imageTessInputs.isEmpty {
            print("[CADBridge] \(imageTessInputs.count) image(s) in GPU pass (draw-ordered textured quads)")
        }
        // Glyph draw order likewise (stable sort keeps same-entity runs).
        if glyphTessInputs.count > 1 {
            glyphTessInputs.sort { $0.sortZ < $1.sortZ }
        }
        if !glyphTessInputs.isEmpty {
            print("[CADBridge] \(glyphTessInputs.count) text entit(ies) in GPU pass (draw-ordered SDF quads)")
        }
        if textSpriteTotal > 0 {
            let fallbackBits = EngineTextManager.GlyphFallbackReason.allCases.compactMap { reason in
                glyphFallbacks[reason].map { "\(reason.rawValue)=\($0)" }
            }.joined(separator: " ")
            print("[CADBridge] textRoutes total=\(textSpriteTotal) glyph=\(glyphTessInputs.count) solid=\(solidifiedTexts) clipped=\(clippedTexts) noPath=\(noGlyphPathTexts) overflow=\(atlasOverflowSprites) fallback={\(fallbackBits)}")
            let misses = engine.textManager.takeGlyphMissLog()
                .sorted { $0.count > $1.count }
            if !misses.isEmpty {
                let top = misses.prefix(12).map { entry in
                    let name = (entry.font as NSString).lastPathComponent
                    return "\(name):U+\(String(entry.codepoint, radix: 16, uppercase: true))=\(entry.count)"
                }.joined(separator: " ")
                print("[CADBridge] glyphMisses \(top)")
            }
        }
        imageAssetsForGPU = imageStore

        // Store entity index → handle mapping for GPU ID-buffer pass
        geometryManager.entityIndexToHandle = newEntityIndexToHandle
        geometryManager.handleToEntityIndex = newHandleToEntityIndex

        cachedGlyphQuadCount = glyphTessInputs.reduce(0) { $0 + $1.glyphs.count }

        // Build spatial grid for large datasets
        if !skipSpatialGrid {
            geometryManager.buildSpatialGridIfNeeded()
        }
        // Publish the merged SHX+TTF boundary only after the full apply, so
        // the zoom gate never evaluates against a detached-only half.
        appliedTextFlipBoundary = mergedTextBoundary
        return newHandleToEntityIndex
    }


    /// Remove all CAD-generated primitives from the geometry manager.
    public func clear(from geometryManager: GeometryManager, spriteManager: SpriteManager) {
        geometryManager.clearAll()
        for (_, oldSprites) in entitySpriteMap {
            for id in oldSprites {
                spriteManager.removeSprite(id: id)
            }
        }
        entityPrimitiveMap.removeAll()
        entitySpriteMap.removeAll()
        imageTessInputs.removeAll()
        glyphTessInputs.removeAll()
        cachedGlyphQuadCount = 0
        imageAssetsForGPU.removeAll()
    }

    /// Directly offset world-space primitives for the given entity handles.
    /// Much faster than full regenerate — no allocation, no geometry rebuild.
    /// Used during drag operations. Screen-space cache is invalidated automatically.
    /// Caller must finalize entity transforms + regenerate on mouse-up.
    public func movePrimitivesDirect(
        handles: Set<UUID>, by delta: (Double, Double),
        in gm: GeometryManager,
        spriteManager: SpriteManager? = nil
    ) {
        directPrimitiveMover.move(
            handles: handles,
            by: delta,
            primitiveIDs: entityPrimitiveMap,
            spriteIDs: entitySpriteMap,
            geometryManager: gm,
            spriteManager: spriteManager)
    }

    /// Directly offset a single vertex of an entity's primitive by its resolved-geometry index.
    /// During drag, provides real-time visual feedback. On mouse-up, caller must update
    /// the entity's CADPrimitive and trigger regeneration.
    public func moveVertexDirect(
        handle: UUID, vertexIndex: Int, by delta: (Double, Double),
        in gm: GeometryManager, document: CADDocument,
        spriteManager: SpriteManager? = nil
    ) {
        let dx = Float(delta.0)
        let dy = Float(delta.1)
        guard let entity = document.entity(for: handle),
              let geometry = document.resolvedGeometry(for: entity)
        else { return }

        // Phase 2: locked (and hidden) layers refuse direct manipulation.
        guard LayerAccess.isEditable(entity: entity, in: document) else { return }
        let ids = entityPrimitiveMap[handle] ?? []
        let invTransform = entity.transform.inverse()

        /// Dashed/styled lines are tessellated into multiple render primitives
        /// (one per dash segment). For start/end vertices we need the first or
        /// last render primitive, not just the one at `primIdx`.
        func firstRP() -> RenderPrimitive? {
            guard let firstID = ids.first else { return nil }
            return gm.getPrimitive(id: firstID)
        }
        func lastRP() -> RenderPrimitive? {
            guard let lastID = ids.last else { return nil }
            return gm.getPrimitive(id: lastID)
        }
        func updateFirstPointOfFirstRP() {
            guard let rp = firstRP(), rp.points.count >= 2 else { return }
            rp.points[0].x += dx
            rp.points[0].y += dy
            markPrimitiveDirty(rp, in: gm)
        }
        func updateLastPointOfLastRP() {
            guard let rp = lastRP(), rp.points.count >= 2 else { return }
            let last = rp.points.count - 1
            rp.points[last].x += dx
            rp.points[last].y += dy
            markPrimitiveDirty(rp, in: gm)
        }

        var offset = 0
        for (primIdx, prim) in geometry.enumerated() {
            let pts: [Vector3]
            if case .hatchPath(let boundary, _, _, _, _, _, _) = prim {
                pts = boundary.points.map { entity.transform.transformPoint($0) }
            } else {
                pts = CADGeometryMath.worldPointsForPrimitive(prim, transform: entity.transform)
            }
            let localIdx = vertexIndex - offset
            if localIdx >= 0 && localIdx < pts.count {
                var newGeom = geometry

                func writeLiveGeometry(_ updated: CADPrimitive) {
                    newGeom[primIdx] = updated
                    if let blockID = entity.blockID {
                        document.updateBlockGeometryLive(handle: blockID, geometry: newGeom)
                    } else {
                        document.updateEntityGeometryLive(for: handle, geometry: newGeom)
                    }
                }

                /// Returns the render primitive at `primIdx` for cases that don't
                /// do per-dash tessellation (circle, arc, spline, ellipse, hatch, ray).
                func rpForCurrentPrimitive() -> RenderPrimitive? {
                    guard primIdx < ids.count else { return nil }
                    return gm.getPrimitive(id: ids[primIdx])
                }

                switch prim {
                case .point(_, let c):
                    let wp = pts[localIdx]
                    let moved = Vector3(x: wp.x + Double(dx), y: wp.y + Double(dy), z: wp.z)
                    let local = invTransform.transformPoint(moved)
                    writeLiveGeometry(.point(position: local, color: c))
                    updateFirstPointOfFirstRP()
                    return

                case .line(let start, let end, let c):
                    var a = start
                    var b = end
                    let wp = pts[localIdx]
                    let moved = Vector3(x: wp.x + Double(dx), y: wp.y + Double(dy), z: wp.z)

                    if localIdx == 0 {
                        a = invTransform.transformPoint(moved)
                    } else {
                        b = invTransform.transformPoint(moved)
                    }

                    let needsStyledRebuild = shouldRebuildLiveStroke(for: entity, document: document)
                    writeLiveGeometry(.line(start: a, end: b, color: c))

                    if needsStyledRebuild, rebuildSinglePrimitiveEntityLive(handle: handle, in: gm, document: document) {
                        return
                    }

                    if localIdx == 0 {
                        updateFirstPointOfFirstRP()
                    } else {
                        updateLastPointOfLastRP()
                    }

                    return

                case .polygon(let points, let c):
                    guard localIdx < points.count else { return }
                    var movedPoints = points
                    let wp = pts[localIdx]
                    let moved = Vector3(x: wp.x + Double(dx), y: wp.y + Double(dy), z: wp.z)
                    let movedLocal = invTransform.transformPoint(moved)
                    let originalLocal = points[localIdx]
                    movedPoints[localIdx] = movedLocal

                    var updatedGeometry = newGeom
                    updatedGeometry[primIdx] = .polygon(points: movedPoints, color: c)

                    if isInvisibleEditBoundaryPolygon(color: c) {
                        updatedGeometry = updateVisibleHatchBoundaryFromEditBoundary(
                            geometry: updatedGeometry,
                            editPrimitiveIndex: primIdx,
                            editVertexIndex: localIdx,
                            originalLocalPoint: originalLocal,
                            movedLocalPoint: movedLocal)
                    }

                    if let blockID = entity.blockID {
                        document.updateBlockGeometryLive(handle: blockID, geometry: updatedGeometry)
                    } else {
                        document.updateEntityGeometryLive(for: handle, geometry: updatedGeometry)
                    }

                    if localIdx == 0 { updateFirstPointOfFirstRP() }
                    else if localIdx == points.count - 1 { updateLastPointOfLastRP() }
                    return

                case .polyline(let path, let c):
                    guard localIdx < path.vertices.count else { return }
                    var movedPath = path
                    let wp = pts[localIdx]
                    let moved = Vector3(x: wp.x + Double(dx), y: wp.y + Double(dy), z: wp.z)
                    movedPath.vertices[localIdx].position = invTransform.transformPoint(moved)
                    writeLiveGeometry(.polyline(path: movedPath, color: c))
                    if rebuildSinglePrimitiveEntityLive(
                        handle: handle, in: gm, document: document
                    ) {
                        return
                    }
                    if let rp = rpForCurrentPrimitive() {
                        rp.points = movedPath.tessellatedPoints().map {
                            let world = entity.transform.transformPoint($0)
                            return SDL_FPoint(
                                x: gm.renderOrigin.localX(world.x),
                                y: gm.renderOrigin.localY(world.y))
                        }
                        markPrimitiveDirty(rp, in: gm)
                    }
                    return

                case .fillPolygon(let points, let c):
                    guard localIdx < points.count else { return }
                    var movedPoints = points
                    let wp = pts[localIdx]
                    let moved = Vector3(x: wp.x + Double(dx), y: wp.y + Double(dy), z: wp.z)
                    movedPoints[localIdx] = invTransform.transformPoint(moved)
                    writeLiveGeometry(.fillPolygon(points: movedPoints, color: c))
                    if localIdx == 0 { updateFirstPointOfFirstRP() }
                    else if localIdx == points.count - 1 { updateLastPointOfLastRP() }
                    return

                case .fillComplexPolygon(let outer, let holes, let c):
                    guard localIdx < outer.count else { return }
                    var movedOuter = outer
                    let wp = pts[localIdx]
                    let moved = Vector3(x: wp.x + Double(dx), y: wp.y + Double(dy), z: wp.z)
                    movedOuter[localIdx] = invTransform.transformPoint(moved)
                    writeLiveGeometry(.fillComplexPolygon(outer: movedOuter, holes: holes, color: c))
                    if localIdx == 0 { updateFirstPointOfFirstRP() }
                    else if localIdx == outer.count - 1 { updateLastPointOfLastRP() }
                    return

                case .gradient(let outer, let holes, let gradientName, let angle, let color1, let color2):
                    guard localIdx < outer.count else { return }
                    var movedOuter = outer
                    let wp = pts[localIdx]
                    let moved = Vector3(x: wp.x + Double(dx), y: wp.y + Double(dy), z: wp.z)
                    movedOuter[localIdx] = invTransform.transformPoint(moved)
                    writeLiveGeometry(.gradient(outer: movedOuter, holes: holes, gradientName: gradientName, angle: angle, color1: color1, color2: color2))
                    if localIdx == 0 { updateFirstPointOfFirstRP() }
                    else if localIdx == outer.count - 1 { updateLastPointOfLastRP() }
                    return

                case .rect(let origin, let size, let c):
                    let worldCorners = pts
                    guard worldCorners.count >= 4 else { return }
                    var movedCorners = worldCorners
                    movedCorners[localIdx].x += Double(dx)
                    movedCorners[localIdx].y += Double(dy)
                    let localCorners = movedCorners.map { invTransform.transformPoint($0) }
                    let minX = localCorners.map { Double($0.x) }.min() ?? origin.x
                    let maxX = localCorners.map { Double($0.x) }.max() ?? origin.x + size.x
                    let minY = localCorners.map { Double($0.y) }.min() ?? origin.y
                    let maxY = localCorners.map { Double($0.y) }.max() ?? origin.y + size.y
                    writeLiveGeometry(.rect(origin: Vector3(x: minX, y: minY, z: origin.z), size: Vector3(x: maxX - minX, y: maxY - minY, z: size.z), color: c))
                    return

                case .fillRect(let origin, let size, let c):
                    let worldCorners = pts
                    guard worldCorners.count >= 4 else { return }
                    var movedCorners = worldCorners
                    movedCorners[localIdx].x += Double(dx)
                    movedCorners[localIdx].y += Double(dy)
                    let localCorners = movedCorners.map { invTransform.transformPoint($0) }
                    let minX = localCorners.map { Double($0.x) }.min() ?? origin.x
                    let maxX = localCorners.map { Double($0.x) }.max() ?? origin.x + size.x
                    let minY = localCorners.map { Double($0.y) }.min() ?? origin.y
                    let maxY = localCorners.map { Double($0.y) }.max() ?? origin.y + size.y
                    writeLiveGeometry(.fillRect(origin: Vector3(x: minX, y: minY, z: origin.z), size: Vector3(x: maxX - minX, y: maxY - minY, z: size.z), color: c))
                    return

                case .circle(_, _, let c):
                    var newWorldPts = pts
                    newWorldPts[localIdx].x += Double(dx)
                    newWorldPts[localIdx].y += Double(dy)
                    guard newWorldPts.count >= 5 else { return }
                    let newCenterLocal = invTransform.transformPoint(newWorldPts[0])
                    let r1 = hypot(newWorldPts[1].x - newWorldPts[0].x, newWorldPts[1].y - newWorldPts[0].y)
                    let r2 = hypot(newWorldPts[2].x - newWorldPts[0].x, newWorldPts[2].y - newWorldPts[0].y)
                    let r3 = hypot(newWorldPts[3].x - newWorldPts[0].x, newWorldPts[3].y - newWorldPts[0].y)
                    let r4 = hypot(newWorldPts[4].x - newWorldPts[0].x, newWorldPts[4].y - newWorldPts[0].y)
                    let newRadiusWorld = (r1 + r2 + r3 + r4) / 4.0
                    let s = entity.transform.scale
                    let scaleAvg = max(abs(s.x), abs(s.y))
                    let newRadius = scaleAvg > 1e-9 ? newRadiusWorld / scaleAvg : 1.0
                    if let rp = rpForCurrentPrimitive() {
                        CADGeometryMath.regenCirclePoints(
                            rp: rp, center: newCenterLocal, radius: newRadius,
                            transform: entity.transform, renderOrigin: gm.renderOrigin)
                        markPrimitiveDirty(rp, in: gm)
                    }
                    writeLiveGeometry(.circle(center: newCenterLocal, radius: newRadius, color: c))
                    return

                case .arc(_, let radius, let startAngle, let endAngle, let c):
                    var newWorldPts = pts
                    newWorldPts[localIdx].x += Double(dx)
                    newWorldPts[localIdx].y += Double(dy)

                    if localIdx == 0 {
                        let movedCenter = invTransform.transformPoint(newWorldPts[0])
                        if let rp = rpForCurrentPrimitive() {
                            CADGeometryMath.regenArcPoints(
                                rp: rp, center: movedCenter, radius: radius,
                                startAngle: startAngle, endAngle: endAngle,
                                transform: entity.transform, renderOrigin: gm.renderOrigin)
                            markPrimitiveDirty(rp, in: gm)
                        }
                        writeLiveGeometry(.arc(center: movedCenter, radius: radius, startAngle: startAngle, endAngle: endAngle, color: c))
                    } else if localIdx == 1 || localIdx == 2 || localIdx == 3 {
                        // Three-point constraint edit. The two grips NOT being dragged
                        // must stay pinned at their positions from the start of the drag,
                        // so they are snapshotted into an ArcEditSession on the first
                        // frame and reused on every subsequent frame. Only the dragged
                        // grip accumulates the per-frame delta.
                        //
                        // Previously start/end/mid were re-derived from the arc's current
                        // parameters every frame. Two bugs followed:
                        //   1. The mid grip is the *parametric* midpoint of the sweep, so
                        //      after each re-solve it relocates; feeding that relocated
                        //      point back in as the "fixed" mid made it drift toward the
                        //      dragged endpoint frame after frame.
                        //   2. arcAnglesIncludingMid swaps startAngle/endAngle to keep the
                        //      stored sweep CCW. After a swap, grip indices 1 and 2 refer
                        //      to the *other* physical point, so the delta was applied to
                        //      the wrong end mid-drag — the arc flipped / went negative.
                        let session = vertexEditor.arcSessionApplyingDelta(
                            handle: handle, vertexIndex: vertexIndex,
                            primitiveIndex: primIdx, gripIndex: localIdx,
                            currentStart: pts[1], currentEnd: pts[2], currentMid: pts[3],
                            dx: Double(dx), dy: Double(dy))

                        let startLocal = invTransform.transformPoint(session.startWorld)
                        let endLocal = invTransform.transformPoint(session.endWorld)
                        let midLocal = invTransform.transformPoint(session.midWorld)

                        if let solved = CADGeometryMath.circleThroughThreePoints(startLocal, midLocal, endLocal) {
                            let angles = CADGeometryMath.arcAnglesIncludingMid(center: solved.center, start: startLocal, mid: midLocal, end: endLocal)
                            if let rp = rpForCurrentPrimitive() {
                                CADGeometryMath.regenArcPoints(
                                    rp: rp, center: solved.center, radius: solved.radius,
                                    startAngle: angles.start, endAngle: angles.end,
                                    transform: entity.transform, renderOrigin: gm.renderOrigin)
                                markPrimitiveDirty(rp, in: gm)
                            }
                            writeLiveGeometry(.arc(center: solved.center, radius: solved.radius, startAngle: angles.start, endAngle: angles.end, color: c))
                        }
                        // Collinear (degenerate) configuration: keep the last valid arc
                        // on screen. The old fallback translated the whole arc by the
                        // mouse delta, which produced visible jumps while crossing the
                        // chord; doing nothing for that single frame is correct.
                    }
                    return

                case .spline(let originalCPs, let knots, let degree, let weights, let c):
                    guard localIdx < originalCPs.count else { return }
                    var newLocalCPs = originalCPs
                    let wp = pts[localIdx]
                    let newWP = Vector3(x: wp.x + Double(dx), y: wp.y + Double(dy), z: wp.z)
                    newLocalCPs[localIdx] = invTransform.transformPoint(newWP)
                    let w = weights ?? Array(repeating: 1.0, count: newLocalCPs.count)
                    let evaluated = NURBSEvaluator.evaluateByKnotSpans(degree: degree, knots: knots, controlPoints: newLocalCPs, weights: w, segmentsPerSpan: 12)
                    if let rp = rpForCurrentPrimitive() {
                        rp.points = evaluated.map {
                            let twp = entity.transform.transformPoint($0)
                            return SDL_FPoint(x: gm.renderOrigin.localX(twp.x), y: gm.renderOrigin.localY(twp.y))
                        }
                        markPrimitiveDirty(rp, in: gm)
                    }
                    writeLiveGeometry(.spline(controlPoints: newLocalCPs, knots: knots, degree: degree, weights: weights, color: c))
                    return

                case .penStroke(let vertices, let baseLineWeight, let c):
                    guard localIdx < vertices.count else { return }
                    var newVertices = vertices
                    let wp = pts[localIdx]
                    let newWP = Vector3(x: wp.x + Double(dx), y: wp.y + Double(dy), z: wp.z)
                    newVertices[localIdx].position = invTransform.transformPoint(newWP)
                    let worldPts = newVertices.map { entity.transform.transformPoint($0.position) }
                    if let rp = rpForCurrentPrimitive() {
                        rp.points = worldPts.map {
                            SDL_FPoint(x: gm.renderOrigin.localX($0.x), y: gm.renderOrigin.localY($0.y))
                        }
                        markPrimitiveDirty(rp, in: gm)
                    }
                    writeLiveGeometry(.penStroke(vertices: newVertices, baseLineWeight: baseLineWeight, color: c))
                    return

                case .text:
                    var t = entity.transform
                    t.position = Vector3(
                        x: t.position.x + Double(dx),
                        y: t.position.y + Double(dy),
                        z: t.position.z
                    )
                    document.updateTransformLive(for: handle, to: t)
                    
                    if let spriteIDs = entitySpriteMap[handle], let sm = spriteManager {
                        for id in spriteIDs {
                            if let sprite = sm.getSprite(for: id) {
                                sprite.position.0 += Double(dx)
                                sprite.position.1 += Double(dy)
                            }
                        }
                    }
                    if let ids = entityPrimitiveMap[handle] {
                        for id in ids {
                            if let rp = gm.getPrimitive(id: id) {
                                for i in 0..<rp.points.count {
                                    rp.points[i].x += dx
                                    rp.points[i].y += dy
                                }
                                markPrimitiveDirty(rp, in: gm)
                            }
                        }
                    }
                    return

                case .ellipse(let center, let majorAxis, let minorRatio, let c):
                    var newWorldPts = pts
                    newWorldPts[localIdx].x += Double(dx)
                    newWorldPts[localIdx].y += Double(dy)
                    guard newWorldPts.count >= 5 else { return }
                    if localIdx == 0 {
                        // Move center
                        let newCenter = invTransform.transformPoint(newWorldPts[0])
                        writeLiveGeometry(.ellipse(center: newCenter, majorAxis: majorAxis, minorRatio: minorRatio, color: c))
                        if let rp = rpForCurrentPrimitive() {
                            CADGeometryMath.regenEllipseRP(
                                rp, center: newCenter, majorAxis: majorAxis,
                                minorRatio: minorRatio, transform: entity.transform,
                                renderOrigin: gm.renderOrigin)
                            markPrimitiveDirty(rp, in: gm)
                        }
                    } else {
                        // Move quadrant point — recompute majorAxis and minorRatio
                        let wpMoved = newWorldPts[localIdx]
                        let wc = newWorldPts[0]
                        let dc = Vector3(x: wpMoved.x - wc.x, y: wpMoved.y - wc.y, z: 0)
                        let dist = dc.magnitude
                        let halfMajor = majorAxis.magnitude
                        let newMajorAxis: Vector3
                        let newMinorRatio: Double
                        if localIdx == 1 || localIdx == 2 {
                            // Major axis endpoint
                            let norm = dist > 1e-9 ? Vector3(x: dc.x / dist, y: dc.y / dist, z: 0) : Vector3(x: 1, y: 0, z: 0)
                            let sign = (localIdx == 1) ? 1.0 : -1.0
                            newMajorAxis = Vector3(x: norm.x * dist * sign, y: norm.y * dist * sign, z: 0)
                            newMinorRatio = minorRatio
                        } else {
                            // Minor axis endpoint — compute new ratio
                            newMajorAxis = majorAxis
                            newMinorRatio = dist > 1e-9 && halfMajor > 1e-9 ? dist / halfMajor : minorRatio
                        }
                        writeLiveGeometry(.ellipse(center: center, majorAxis: newMajorAxis, minorRatio: newMinorRatio, color: c))
                        if let rp = rpForCurrentPrimitive() {
                            CADGeometryMath.regenEllipseRP(
                                rp, center: center, majorAxis: newMajorAxis,
                                minorRatio: newMinorRatio, transform: entity.transform,
                                renderOrigin: gm.renderOrigin)
                            markPrimitiveDirty(rp, in: gm)
                        }
                    }
                    return

                case .hatch(let boundary, let pattern, let scale, let angle, let c, _):
                    var newWorldPts = pts
                    newWorldPts[localIdx].x += Double(dx)
                    newWorldPts[localIdx].y += Double(dy)
                    guard localIdx < boundary.count else { return }
                    var newBoundary = boundary
                    let wp = newWorldPts[localIdx]
                    let moved = Vector3(x: wp.x, y: wp.y, z: 0)
                    newBoundary[localIdx] = invTransform.transformPoint(moved)
                    writeLiveGeometry(.hatch(boundary: newBoundary, pattern: pattern, scale: scale, angle: angle, color: c, backgroundColor: nil))
                    if let rp = rpForCurrentPrimitive(), localIdx < rp.points.count {
                        rp.points[localIdx].x += dx
                        rp.points[localIdx].y += dy
                        markPrimitiveDirty(rp, in: gm)
                    }
                    return

                case .hatchPath(let boundary, let holes, let pattern, let scale, let angle, let c, let bg):
                    guard boundary.hatchEdges.isEmpty else { return }
                    var newWorldPts = pts
                    newWorldPts[localIdx].x += Double(dx)
                    newWorldPts[localIdx].y += Double(dy)
                    guard localIdx < boundary.vertices.count else { return }
                    var newBoundary = boundary
                    let wp = newWorldPts[localIdx]
                    let moved = Vector3(x: wp.x, y: wp.y, z: 0)
                    newBoundary.vertices[localIdx].position = invTransform.transformPoint(moved)
                    writeLiveGeometry(.hatchPath(boundary: newBoundary, holes: holes, pattern: pattern, scale: scale, angle: angle, color: c, backgroundColor: bg))
                    if rebuildSinglePrimitiveEntityLive(
                        handle: handle, in: gm, document: document
                    ) {
                        return
                    }
                    return

                case .ray(let start, let direction, let c):
                    var newWorldPts = pts
                    newWorldPts[localIdx].x += Double(dx)
                    newWorldPts[localIdx].y += Double(dy)
                    if localIdx == 0 {
                        let newStart = invTransform.transformPoint(newWorldPts[0])
                        writeLiveGeometry(.ray(start: newStart, direction: direction, color: c))
                        if let rp = rpForCurrentPrimitive(), 0 < rp.points.count {
                            rp.points[0].x += dx
                            rp.points[0].y += dy
                            markPrimitiveDirty(rp, in: gm)
                        }
                    } else {
                        let ws = newWorldPts[0]
                        let wp = newWorldPts[localIdx]
                        let nd = Vector3(x: wp.x - ws.x, y: wp.y - ws.y, z: 0)
                        let newDir = invTransform.transformPoint(Vector3(x: start.x + nd.x, y: start.y + nd.y, z: 0))
                        let dirVec = Vector3(x: newDir.x - start.x, y: newDir.y - start.y, z: 0)
                        writeLiveGeometry(.ray(start: start, direction: dirVec, color: c))
                        if let rp = rpForCurrentPrimitive(), localIdx < rp.points.count {
                            rp.points[localIdx].x += dx
                            rp.points[localIdx].y += dy
                            markPrimitiveDirty(rp, in: gm)
                        }
                    }
                    return
                case .xline(let point, let direction, let c):
                    var newWorldPts = pts
                    newWorldPts[localIdx].x += Double(dx)
                    newWorldPts[localIdx].y += Double(dy)
                    if localIdx == 0 {
                        let newPoint = invTransform.transformPoint(newWorldPts[0])
                        writeLiveGeometry(.xline(point: newPoint, direction: direction, color: c))
                        if let rp = rpForCurrentPrimitive(), 0 < rp.points.count {
                            rp.points[0].x += dx
                            rp.points[0].y += dy
                            markPrimitiveDirty(rp, in: gm)
                        }
                    } else {
                        let ws = newWorldPts[0]
                        let wp = newWorldPts[localIdx]
                        let nd = Vector3(x: wp.x - ws.x, y: wp.y - ws.y, z: 0)
                        let newDir = invTransform.transformPoint(Vector3(x: point.x + nd.x, y: point.y + nd.y, z: 0))
                        let dirVec = Vector3(x: newDir.x - point.x, y: newDir.y - point.y, z: 0)
                        writeLiveGeometry(.xline(point: point, direction: dirVec, color: c))
                        if let rp = rpForCurrentPrimitive(), localIdx < rp.points.count {
                            rp.points[localIdx].x += dx
                            rp.points[localIdx].y += dy
                            markPrimitiveDirty(rp, in: gm)
                        }
                    }
                    return
                case .image:
                    // Images cannot be vertex-edited directly
                    return
                case .table:
                    // Tables cannot be vertex-edited directly
                    return
                }
            }
            offset += pts.count
        }
    }

    private func isInvisibleEditBoundaryPolygon(color: ColorRGBA?) -> Bool {
        guard let color else { return false }
        return color.a == 0
    }

    private func updateVisibleHatchBoundaryFromEditBoundary(
        geometry: [CADPrimitive],
        editPrimitiveIndex: Int,
        editVertexIndex: Int,
        originalLocalPoint: Vector3,
        movedLocalPoint: Vector3
    ) -> [CADPrimitive] {
        guard editPrimitiveIndex >= 0 && editPrimitiveIndex < geometry.count else { return geometry }

        var editLoopIndex = 0
        if editPrimitiveIndex > 0 {
            for i in 0..<editPrimitiveIndex {
                if case .polygon(_, let color) = geometry[i], isInvisibleEditBoundaryPolygon(color: color) {
                    editLoopIndex += 1
                }
            }
        }

        guard let visibleIndex = geometry[..<editPrimitiveIndex].lastIndex(where: { prim in
            switch prim {
            case .fillPolygon, .fillComplexPolygon, .gradient, .hatch, .hatchPath:
                return true
            default:
                return false
            }
        }) else {
            return geometry
        }

        let delta = Vector3(
            x: movedLocalPoint.x - originalLocalPoint.x,
            y: movedLocalPoint.y - originalLocalPoint.y,
            z: movedLocalPoint.z - originalLocalPoint.z)

        func moveNearestPoint(in points: [Vector3]) -> [Vector3] {
            guard !points.isEmpty else { return points }
            var result = points
            let targetIndex: Int
            if editVertexIndex < points.count {
                targetIndex = editVertexIndex
            } else {
                var bestIndex = 0
                var bestDistance = Double.greatestFiniteMagnitude
                for i in points.indices {
                    let dx = points[i].x - originalLocalPoint.x
                    let dy = points[i].y - originalLocalPoint.y
                    let dz = points[i].z - originalLocalPoint.z
                    let d = dx * dx + dy * dy + dz * dz
                    if d < bestDistance {
                        bestDistance = d
                        bestIndex = i
                    }
                }
                targetIndex = bestIndex
            }
            result[targetIndex] = Vector3(
                x: result[targetIndex].x + delta.x,
                y: result[targetIndex].y + delta.y,
                z: result[targetIndex].z + delta.z)
            return result
        }

        var result = geometry
        switch geometry[visibleIndex] {
        case .fillPolygon(let points, let color):
            if editLoopIndex == 0 {
                result[visibleIndex] = .fillPolygon(points: moveNearestPoint(in: points), color: color)
            }

        case .fillComplexPolygon(let outer, let holes, let color):
            if editLoopIndex == 0 {
                result[visibleIndex] = .fillComplexPolygon(outer: moveNearestPoint(in: outer), holes: holes, color: color)
            } else {
                let holeIndex = editLoopIndex - 1
                if holeIndex >= 0 && holeIndex < holes.count {
                    var newHoles = holes
                    newHoles[holeIndex] = moveNearestPoint(in: newHoles[holeIndex])
                    result[visibleIndex] = .fillComplexPolygon(outer: outer, holes: newHoles, color: color)
                }
            }

        case .gradient(let outer, let holes, let gradientName, let angle, let color1, let color2):
            if editLoopIndex == 0 {
                result[visibleIndex] = .gradient(
                    outer: moveNearestPoint(in: outer), holes: holes,
                    gradientName: gradientName, angle: angle, color1: color1, color2: color2)
            } else {
                let holeIndex = editLoopIndex - 1
                if holeIndex >= 0 && holeIndex < holes.count {
                    var newHoles = holes
                    newHoles[holeIndex] = moveNearestPoint(in: newHoles[holeIndex])
                    result[visibleIndex] = .gradient(
                        outer: outer, holes: newHoles,
                        gradientName: gradientName, angle: angle, color1: color1, color2: color2)
                }
            }

        case .hatch(let boundary, let pattern, let scale, let angle, let color, _):
            if editLoopIndex == 0 {
                result[visibleIndex] = .hatch(boundary: moveNearestPoint(in: boundary), pattern: pattern, scale: scale, angle: angle, color: color, backgroundColor: nil)
            }

        case .hatchPath(let boundary, let holes, let pattern, let scale, let angle, let color, let bg):
            if editLoopIndex == 0, boundary.hatchEdges.isEmpty {
                var newBoundary = boundary
                let moved = moveNearestPoint(in: boundary.points)
                if moved.count == newBoundary.vertices.count {
                    for i in moved.indices { newBoundary.vertices[i].position = moved[i] }
                }
                result[visibleIndex] = .hatchPath(boundary: newBoundary, holes: holes, pattern: pattern, scale: scale, angle: angle, color: color, backgroundColor: bg)
            }

        default:
            break
        }

        return result
    }

    private struct LivePrimitiveStyle {
        let color: ColorRGBA
        let lineType: String
        let lineWeight: Double
        let lineTypeScale: Double
        let geomWidth: Double
        let layerOpacity: Double
        let isTrueColor: Bool
    }

    private func livePrimitiveStyle(for entity: CADEntity, document: CADDocument) -> LivePrimitiveStyle? {
        guard let layer = document.layer(for: entity.layerID) else { return nil }

        let entityColor: ColorRGBA
        if let cv = entity.xdata["dxf.color"], case .string(let hex) = cv, let c = ColorRGBA(hex: hex) {
            entityColor = c
        } else {
            entityColor = layer.color
        }

        let effectiveColor: ColorRGBA
        if layer.opacity < 1.0 {
            effectiveColor = ColorRGBA(
                r: entityColor.r,
                g: entityColor.g,
                b: entityColor.b,
                a: UInt8(min(255, Double(entityColor.a) * layer.opacity))
            )
        } else {
            effectiveColor = entityColor
        }

        let lineType: String
        if let ltv = entity.xdata["dxf.lineType"], case .string(let s) = ltv, s != "BYLAYER" {
            lineType = s
        } else {
            lineType = layer.lineType
        }

        let lineWeight: Double
        if let lwv = entity.xdata["dxf.lineWeight"], case .double(let d) = lwv, d >= 0 {
            lineWeight = d
        } else {
            lineWeight = layer.lineWeight
        }

        let lineTypeScale: Double
        if let ltsv = entity.xdata["dxf.lineTypeScale"], case .double(let d) = ltsv {
            lineTypeScale = d * document.globalLineTypeScale
                * CADDocument.paperLinetypeMultiplier(for: entity, psltscale: document.paperSpaceLinetypeScale)
        } else {
            lineTypeScale = 1.0 * document.globalLineTypeScale
                * CADDocument.paperLinetypeMultiplier(for: entity, psltscale: document.paperSpaceLinetypeScale)
        }

        let geomWidth: Double
        if let gwv = entity.xdata["dxf.polylineWidth"], case .double(let d) = gwv {
            geomWidth = d
        } else {
            geomWidth = 0.0
        }

        let isTrueColor: Bool = {
            if entity.xdata["dxf.color24"] != nil || entity.xdata["dxf.isTrueColor"]?.intValue == 1 {
                return true
            }
            if let cv = entity.xdata["dxf.color"], case .string(let hex) = cv, let c = ColorRGBA(hex: hex) {
                if entity.xdata["dxf.colorIndex"] != nil { return false }
                return !DXFColorTable.isACI(c)
            }
            return false
        }()

        return LivePrimitiveStyle(
            color: effectiveColor,
            lineType: lineType,
            lineWeight: lineWeight,
            lineTypeScale: lineTypeScale,
            geomWidth: geomWidth,
            layerOpacity: layer.opacity,
            isTrueColor: isTrueColor
        )
    }

    private func shouldRebuildLiveStroke(for entity: CADEntity, document: CADDocument) -> Bool {
        guard let style = livePrimitiveStyle(for: entity, document: document) else { return false }
        return CADPrimitiveGenerator.dashPattern(
            for: style.lineType,
            linetypePatterns: document.linetypePatterns
        ) != nil
    }

    @discardableResult
    private func rebuildSinglePrimitiveEntityLive(
        handle: UUID,
        in gm: GeometryManager,
        document: CADDocument
    ) -> Bool {
        guard let entity = document.entity(for: handle),
              let geometry = document.resolvedGeometry(for: entity),
              geometry.count == 1,
              let style = livePrimitiveStyle(for: entity, document: document),
              let oldIDs = entityPrimitiveMap[handle],
              !oldIDs.isEmpty
        else {
            return false
        }

        let oldPrimitives = oldIDs.compactMap { gm.getPrimitive(id: $0) }
        let mappedEntityIndex: UInt32?
        if let stored = gm.handleToEntityIndex[handle] {
            mappedEntityIndex = stored
        } else {
            mappedEntityIndex = nil
        }

        let primitiveEntityIndex: UInt32? = oldPrimitives
            .first(where: { $0.entityIndex != 0 })?
            .entityIndex

        let entityIndex: UInt32 = mappedEntityIndex ?? primitiveEntityIndex ?? 0

        let oldZ = oldPrimitives.first?.z ?? 0.0

        for id in oldIDs {
            gm.removePrimitive(id: id)
        }

        let primitive = geometry[0]
        let specs = CADPrimitiveGenerator.computePrimitiveSpecs(
            from: primitive,
            transform: entity.transform,
            color: (style.color.r, style.color.g, style.color.b, style.color.a),
            z: oldZ,
            lineType: style.lineType,
            lineWeight: style.lineWeight,
            lineTypeScale: style.lineTypeScale,
            geomWidth: style.geomWidth,
            linetypePatterns: document.linetypePatterns,
            opacityMultiplier: style.layerOpacity,
            penStrokeBrushSettings: PenStrokeBrushSettings.from(
                xdata: entity.xdata,
                fallbackBaseLineWeight: style.lineWeight),
            penStrokeStabilizationSettings: PenStrokeStabilizationSettings.from(
                xdata: entity.xdata),
            penStrokeUnitScaleFromMM: document.unit.scaleFromMM,
            renderOrigin: gm.renderOrigin,
            splineTessellationDivisor: 5000.0,
            isTrueColor: style.isTrueColor
        )

        var newIDs: [SpriteID] = []
        newIDs.reserveCapacity(specs.count)

        for spec in specs {
            let id = spec.addTo(gm)
            if let rp = gm.getPrimitive(id: id) {
                rp.entityIndex = entityIndex
            }
            newIDs.append(id)
        }

        entityPrimitiveMap[handle] = newIDs
        return true
    }

    private func markPrimitiveDirty(_ rp: RenderPrimitive, in gm: GeometryManager) {
        rp.computeWorldBounds(renderOrigin: gm.renderOrigin)
        rp.cameraGenerationPoints = -1
        rp.cameraGenerationRects = -1
        rp.cameraGenerationCorners = -1
    }


}
