import Foundation
import SwiftSDL

// =========================================================================
// MARK: - BlockLOD
//
// Zoom-gated block level-of-detail + batch-friendly manual simplify boxes.
//
// Manual `SIMPLIFY` collapses complex blocks to bounding boxes. The legacy
// shape (`.rect` outline) tessellates on the `.line` pipeline while
// surrounding weighted geometry tessellates on `.triangle`, splitting draw
// batches. Both shapes below are `.fillRect`, so they merge with the
// dominant triangle runs in `CADVertexBufferBuilder.tessellate`.
//
// Two shapes, one pipeline:
//   - `.hollowOutline`: manual SIMPLIFY (zoom-independent). Four thin
//     `.fillRect` strips (24 verts) so a zoomed-in box never renders as an
//     opaque wall over grid lines and overlapping geometry.
//   - `.solidBox`: zoom-gated auto-collapse. One `.fillRect` (6 verts) for
//     inserts smaller than `collapseThresholdPx` — visually identical to a
//     thick outline at that size.
// =========================================================================

/// Which collapsed-box shape to emit for an entity, if any.
public enum BlockLODKind: Sendable, Hashable {
    /// Manual SIMPLIFY: hollow outline built from 4 thin triangle quads.
    case hollowOutline
    /// Auto-LOD: solid triangle quad for sub-pixel inserts.
    case solidBox
}

/// Zoom context for the auto-collapse decision.
///
/// - Regen path: `pixelsPerUnit` is the curve band's `designZoom` (stable
///   within a band, so the collapse set cannot thrash mid-band).
/// - Interaction path (hit-test/hover): live `pixelsPerUnit`.
public struct BlockLODContext: Sendable, Hashable {
    public var pixelsPerUnit: Double
    public var collapseThresholdPx: Double
    public var autoEnabled: Bool

    /// Curve-band this context was built for (regen path only; the
    /// collapse decision uses `pixelsPerUnit`, the band gates regen).
    public var band: Int?

    public init(
        pixelsPerUnit: Double,
        collapseThresholdPx: Double = BlockLOD.collapseThresholdPx,
        autoEnabled: Bool = true,
        band: Int? = nil
    ) {
        self.pixelsPerUnit = pixelsPerUnit
        self.collapseThresholdPx = collapseThresholdPx
        self.autoEnabled = autoEnabled
        self.band = band
    }

    /// Collapse decision for one entity. Manual SIMPLIFY wins when zoomed in;
    /// auto-collapse applies only below the pixel threshold.
    public func kind(
        worldDiagonal: Double?,
        geometryCount: Int,
        isXref: Bool,
        manualSimplify: Bool
    ) -> BlockLODKind? {
        BlockLOD.collapseKind(
            worldDiagonal: worldDiagonal,
            geometryCount: geometryCount,
            isXref: isXref,
            manualSimplify: manualSimplify,
            context: self)
    }

    /// Hit-test/hover shortcut predicate: true when the rendered form is a
    /// collapsed box, so per-primitive testing is wasted work.
    public func usesBoundingBoxShortcut(
        geometryCount: Int,
        isXref: Bool,
        manualSimplify: Bool,
        worldDiagonal: Double?
    ) -> Bool {
        kind(
            worldDiagonal: worldDiagonal,
            geometryCount: geometryCount,
            isXref: isXref,
            manualSimplify: manualSimplify) != nil
    }
}

public enum BlockLOD: Sendable {
    /// Screen-space diagonal below which an insert auto-collapses.
    public static let collapseThresholdPx = 6.0
    /// Blocks at or below this size never collapse: a box saves nothing.
    public static let minCollapsiblePrimitives = 2
    /// Manual SIMPLIFY trigger, unchanged from the legacy behavior.
    public static let manualSimplifyThreshold = 50
    /// Collapsed boxes always cover at least this many pixels, so
    /// sub-pixel boxes cannot twinkle across pixel centers while panning.
    public static let minBoxPixels = 1.0

    /// Shared collapse decision used by regen and hit-testing.
    public static func collapseKind(
        worldDiagonal: Double?,
        geometryCount: Int,
        isXref: Bool,
        manualSimplify: Bool,
        context: BlockLODContext?
    ) -> BlockLODKind? {
        guard !isXref, geometryCount > minCollapsiblePrimitives else { return nil }
        if manualSimplify && geometryCount > manualSimplifyThreshold {
            return .hollowOutline
        }
        guard let context, context.autoEnabled else { return nil }
        guard let diag = worldDiagonal, diag.isFinite, diag > 0 else { return nil }
        let ppu = context.pixelsPerUnit
        guard ppu.isFinite, ppu > 0 else { return nil }
        return diag * ppu < context.collapseThresholdPx ? .solidBox : nil
    }

    /// Sticky 2x zoom band for the auto-collapse key. Mirrors the curve-LOD
    /// hysteresis (`bandHysteresis`): promotion is immediate, demotion waits,
    /// so hovering near a band edge cannot flap full regens.
    public static func stickyBand(pixelsPerUnit: Double, current: Int?) -> Int {
        if let current {
            return CurveScreenTessellation.zoomBand(
                for: pixelsPerUnit, currentBand: current)
        }
        return CurveScreenTessellation.zoomBand(for: pixelsPerUnit)
    }

    /// Exact flip boundary for zoom-gated block auto-collapse, mirroring
    /// `TextLOD.FlipBoundary`. Avoids regenerating mega-drawings on 2x zoom
    /// steps where no block insert crosses `collapseThresholdPx`.
    public struct FlipBoundary: Sendable, Hashable {
        public var largestCollapsedDiag: Double? = nil
        public var smallestExpandedDiag: Double? = nil

        public init(
            largestCollapsedDiag: Double? = nil,
            smallestExpandedDiag: Double? = nil
        ) {
            self.largestCollapsedDiag = largestCollapsedDiag
            self.smallestExpandedDiag = smallestExpandedDiag
        }

        public mutating func record(worldDiagonal: Double, collapsed: Bool) {
            guard worldDiagonal.isFinite, worldDiagonal > 0 else { return }
            if collapsed {
                if let prev = largestCollapsedDiag {
                    if worldDiagonal > prev { largestCollapsedDiag = worldDiagonal }
                } else {
                    largestCollapsedDiag = worldDiagonal
                }
            } else {
                if let prev = smallestExpandedDiag {
                    if worldDiagonal < prev { smallestExpandedDiag = worldDiagonal }
                } else {
                    smallestExpandedDiag = worldDiagonal
                }
            }
        }

        public mutating func merge(_ other: FlipBoundary) {
            if let d = other.largestCollapsedDiag { record(worldDiagonal: d, collapsed: true) }
            if let d = other.smallestExpandedDiag { record(worldDiagonal: d, collapsed: false) }
        }

        public func wouldFlip(
            atDesignZoom designZoom: Double,
            collapseThresholdPx: Double = BlockLOD.collapseThresholdPx
        ) -> Bool {
            guard designZoom.isFinite, designZoom > 0 else { return false }
            if let collapsed = largestCollapsedDiag, collapsed * designZoom >= collapseThresholdPx {
                return true
            }
            if let expanded = smallestExpandedDiag, expanded * designZoom < collapseThresholdPx {
                return true
            }
            return false
        }
    }

    /// Gate for block auto-collapse on mega-drawings. Small/normal drawings
    /// (<= 50k entities) always allow auto-collapse; larger drawings skip it
    /// when block inserts represent less than 5% of all entities.
    public static func shouldAutoCollapse(entityCount: Int, blockInsertCount: Int) -> Bool {
        entityCount <= 50_000 || blockInsertCount * 20 >= entityCount
    }

    /// Per-regen content census: what the drawing is made of. Drives the
    /// zoom-band regen gates (collapsed blocks by count, hatches by count,
    /// text by exact flip boundary) and the `PerfStats` breakdown.
    public struct ContentCensus: Sendable, Hashable {
        public var blockInserts: Int = 0
        public var textEntities: Int = 0
        public var hatchEntities: Int = 0
        public var dashedEntities: Int = 0
        /// Detached-pass (SHX) text flip boundary for this regen. The TTF
        /// half is merged later during `applySpecs`.
        public var detachedTextFlipBoundary = TextLOD.FlipBoundary()
        /// Exact block auto-collapse flip boundary for this regen.
        public var blockFlipBoundary = BlockLOD.FlipBoundary()
        public init(
            blockInserts: Int = 0,
            textEntities: Int = 0,
            hatchEntities: Int = 0,
            dashedEntities: Int = 0,
            detachedTextFlipBoundary: TextLOD.FlipBoundary = TextLOD.FlipBoundary(),
            blockFlipBoundary: BlockLOD.FlipBoundary = BlockLOD.FlipBoundary()
        ) {
            self.blockInserts = blockInserts
            self.textEntities = textEntities
            self.hatchEntities = hatchEntities
            self.dashedEntities = dashedEntities
            self.detachedTextFlipBoundary = detachedTextFlipBoundary
            self.blockFlipBoundary = blockFlipBoundary
        }
    }

    /// Running-anchor decimation for polylines in screen space. Keeps the
    /// first and last vertices always; keeps an interior vertex only when
    /// it is at least `radiusPx` (default 0.5px) from the last kept vertex.
    /// Open inputs always keep their endpoints (a sub-pixel dash still
    /// draws its dot, so dashed lines can never vanish). Closed inputs
    /// (`first == last`, which `tessellatedPoints()` guarantees for closed
    /// paths) collapse to a one-segment dot when fewer than 3 distinct
    /// vertices survive — an isolated sub-pixel loop stays visible exactly
    /// like a sub-pixel dash, since no overlapping line covers its pixel.
    /// This also swallows the zero-length closing segment that would
    /// otherwise feed degenerate quads.
    public static func decimatedPolyline(
        _ points: [SDL_FPoint],
        pixelsPerUnit: Double,
        radiusPx: Double = 0.5
    ) -> [SDL_FPoint] {
        guard points.count >= 3 else { return points }
        guard pixelsPerUnit.isFinite, pixelsPerUnit > 0,
              radiusPx.isFinite, radiusPx > 0 else { return points }
        let r = radiusPx / pixelsPerUnit
        let r2 = r * r
        let first = points[0]
        let last = points[points.count - 1]
        let closed = first.x == last.x && first.y == last.y
        var kept: [SDL_FPoint] = [first]
        kept.reserveCapacity(points.count)
        for i in 1..<(points.count - 1) {
            let dx = Double(points[i].x - kept[kept.count - 1].x)
            let dy = Double(points[i].y - kept[kept.count - 1].y)
            if dx * dx + dy * dy >= r2 {
                kept.append(points[i])
            }
        }
        kept.append(last)
        guard closed else { return kept }
        // Merge a near-zero closing segment into its endpoint so the quad
        // path never sees a degenerate normal.
        let eps = (0.1 / pixelsPerUnit) * (0.1 / pixelsPerUnit)
        if kept.count >= 3 {
            let a = kept[kept.count - 2]
            let dx = Double(a.x - last.x)
            let dy = Double(a.y - last.y)
            if dx * dx + dy * dy < eps {
                kept[kept.count - 2] = last
                kept.removeLast()
            }
        }
        // `first` is duplicated at the end: fewer than 4 entries means
        // fewer than 3 distinct vertices. Collapse to a one-segment dot
        // only when the whole loop is sub-pixel — a larger collapsed
        // needle still draws (and has no zero-length segment after the
        // merge above). The dot keeps an isolated loop visible exactly
        // like a sub-pixel open dash; dense loops still shrink from N
        // verts to one tiny segment.
        if kept.count < 4 {
            var mnx = kept[0].x, mxx = kept[0].x
            var mny = kept[0].y, mxy = kept[0].y
            for p in kept {
                if p.x < mnx { mnx = p.x }
                if p.x > mxx { mxx = p.x }
                if p.y < mny { mny = p.y }
                if p.y > mxy { mxy = p.y }
            }
            let diag = hypot(Double(mxx - mnx), Double(mxy - mny))
            if diag * pixelsPerUnit < 1.0 {
                for p in points where p.x != first.x || p.y != first.y {
                    return [first, p]
                }
                return []
            }
        }
        return kept
    }

    /// Alpha fade for TTF sprites by on-screen size: fully transparent at
    /// or below `minPx`, fully opaque at or above `maxPx`. Render-time use
    /// only — no regen state, so no popping hysteresis is needed.
    public static func spriteFadeAlpha(
        sizePx: Double, minPx: Double = 3.0, maxPx: Double = 5.0
    ) -> Double {
        guard sizePx.isFinite else { return 1.0 }
        if sizePx <= minPx { return 0.0 }
        if sizePx >= maxPx { return 1.0 }
        return (sizePx - minPx) / max(maxPx - minPx, 1e-9)
    }

    /// Live pixels-per-unit from camera zoom and display scale.
    public static func livePixelsPerUnit(zoom: Double, scaleX: Double, scaleY: Double) -> Double {
        zoom * max(1.0, max(scaleX, scaleY))
    }

    /// Interaction-time context (hover/hit-test/highlight) from live camera
    /// state. Uses live pixels-per-unit, not the band design zoom.
    public static func liveContext(
        zoom: Double, scaleX: Double, scaleY: Double, autoEnabled: Bool
    ) -> BlockLODContext {
        BlockLODContext(
            pixelsPerUnit: livePixelsPerUnit(zoom: zoom, scaleX: scaleX, scaleY: scaleY),
            autoEnabled: autoEnabled)
    }

    /// Bounding box over visible primitives only. Hidden/off-layer
    /// construction geometry (clearance circles, DEFPOINTS frames) must not
    /// inflate the collapsed box. Returns nil when nothing is visible.
    public static func visibleBoundingBox(
        geometry: [CADPrimitive],
        styles: [Int: CADPrimitiveStyle],
        layersByName: [String: Layer]
    ) -> BoundingBox3D? {
        var box: BoundingBox3D?
        for (index, prim) in geometry.enumerated() {
            guard CADPrimitiveVisibility.isVisible(
                style: styles[index], layersByName: layersByName) else { continue }
            let primBox = CADBlock.computeBoundingBox(from: [prim])
            box = box?.union(with: primBox) ?? primBox
        }
        return box
    }

    /// Representative color for the collapsed box. Layer-`0` INSERT entities
    /// usually resolve to the foreground color while the geometry inside the
    /// block lives on semantic layers — using the INSERT color would turn
    /// the zoomed-out drawing monochrome. Prefer the first decisive
    /// internal color; fall back to the entity color only when nothing
    /// inside overrides it (faithful to what the renderer would draw).
    public static func representativeColor(
        geometry: [CADPrimitive],
        styles: [Int: CADPrimitiveStyle],
        layersByName: [String: Layer],
        entityColor: ColorRGBA
    ) -> ColorRGBA {
        for (index, prim) in geometry.enumerated() {
            let style = styles[index]
            guard CADPrimitiveVisibility.isVisible(
                style: style, layersByName: layersByName) else { continue }
            if let explicit = explicitColor(of: prim) { return explicit }
            if let c = style?.color { return c }
            // ByBlock and style-less primitives resolve to the entity color
            // in the renderer: not decisive, keep looking for an internal
            // layer color that distinguishes the block.
            if style?.isColorByBlock == true { continue }
            if let name = style?.effectiveLayerUppercased,
               let layer = layersByName[name] { return layer.color }
        }
        return entityColor
    }

    /// Emit the collapsed box as `.fillRect` primitives (triangle pipeline).
    /// - `minBorderWorld`: world-space width for the hollow border (pass
    ///   `2/ppu` for a screen-constant 2px frame); `scale` converts it to
    ///   local units. Boxes too small for a frame go solid instead.
    public static func collapsedPrimitives(
        kind: BlockLODKind,
        box: BoundingBox3D,
        color: ColorRGBA?,
        minBorderWorld: Double = 0,
        scale: Vector3 = Vector3(x: 1, y: 1, z: 1)
    ) -> [CADPrimitive] {
        let w = box.size.x
        let h = box.size.y
        guard w > 0, h > 0 else {
            return [.fillRect(origin: box.min, size: Vector3(x: w, y: h, z: 0), color: color)]
        }
        switch kind {
        case .solidBox:
            return [.fillRect(origin: box.min, size: Vector3(x: w, y: h, z: 0), color: color)]
        case .hollowOutline:
            let minScale = max(min(abs(scale.x), abs(scale.y)), 1e-12)
            let maxT = 0.15 * min(w, h)
            guard maxT > 0 else {
                return [.fillRect(origin: box.min, size: Vector3(x: w, y: h, z: 0), color: color)]
            }
            // Screen-constant frame; boxes too small for a frame go solid
            // instead of shimmering sub-pixel strips.
            let minBorderLocal = (minBorderWorld.isFinite ? minBorderWorld : 0) / minScale
            let t: Double
            if minBorderLocal > 0 {
                guard minBorderLocal <= maxT else {
                    return [.fillRect(origin: box.min, size: Vector3(x: w, y: h, z: 0), color: color)]
                }
                t = minBorderLocal
            } else {
                // No zoom info (tests, export): legacy proportional frame.
                t = min(0.04 * min(w, h), maxT)
            }
            let minX = box.min.x, minY = box.min.y, maxX = box.max.x, maxY = box.max.y
            let z = box.min.z
            let innerH = h - 2 * t
            if innerH <= 0 {
                return [.fillRect(origin: box.min, size: Vector3(x: w, y: h, z: 0), color: color)]
            }
            return [
                .fillRect(origin: Vector3(x: minX, y: minY, z: z),
                           size: Vector3(x: w, y: t, z: 0), color: color),
                .fillRect(origin: Vector3(x: minX, y: maxY - t, z: z),
                           size: Vector3(x: w, y: t, z: 0), color: color),
                .fillRect(origin: Vector3(x: minX, y: minY + t, z: z),
                           size: Vector3(x: t, y: innerH, z: 0), color: color),
                .fillRect(origin: Vector3(x: maxX - t, y: minY + t, z: z),
                           size: Vector3(x: t, y: innerH, z: 0), color: color),
            ]
        }
    }

    /// Expand a local-space box so its world-space extent covers at least
    /// `minPixels` on screen. Prevents sub-pixel triangle dropout
    /// ("twinkling") while panning at extreme zoom-out.
    public static func clampedToMinPixels(
        localBox: BoundingBox3D,
        worldBox: BoundingBox3D,
        scale: Vector3,
        pixelsPerUnit: Double,
        minPixels: Double = minBoxPixels
    ) -> BoundingBox3D {
        guard pixelsPerUnit.isFinite, pixelsPerUnit > 0 else { return localBox }
        let minWorld = minPixels / pixelsPerUnit
        let sx = max(abs(scale.x), 1e-12)
        let sy = max(abs(scale.y), 1e-12)
        var minX = localBox.min.x, minY = localBox.min.y
        var maxX = localBox.max.x, maxY = localBox.max.y
        let needX = minWorld - worldBox.size.x
        if needX > 0 {
            let ex = needX / sx / 2
            minX -= ex; maxX += ex
        }
        let needY = minWorld - worldBox.size.y
        if needY > 0 {
            let ey = needY / sy / 2
            minY -= ey; maxY += ey
        }
        return BoundingBox3D(
            min: Vector3(x: minX, y: minY, z: localBox.min.z),
            max: Vector3(x: maxX, y: maxY, z: localBox.max.z))
    }

    /// Screen-space diagonal of a world box in pixels.
    public static func screenDiagonalPx(worldBox: BoundingBox3D?, pixelsPerUnit: Double) -> Double? {
        guard let worldBox, pixelsPerUnit.isFinite, pixelsPerUnit > 0 else { return nil }
        let s = worldBox.size
        return hypot(s.x, s.y) * pixelsPerUnit
    }

    private static func explicitColor(of primitive: CADPrimitive) -> ColorRGBA? {
        switch primitive {
        case .point(_, let c): return c
        case .line(_, _, let c): return c
        case .rect(_, _, let c): return c
        case .fillRect(_, _, let c): return c
        case .polygon(_, let c): return c
        case .polyline(_, let c): return c
        case .fillPolygon(_, let c): return c
        case .fillComplexPolygon(_, _, let c): return c
        case .gradient: return nil
        case .circle(_, _, let c): return c
        case .arc(_, _, _, _, let c): return c
        case .spline(_, _, _, _, let c): return c
        case .penStroke(_, _, let c): return c
        case .text(_, _, _, _, _, _, _, _, let c): return c
        case .ellipse(_, _, _, let c): return c
        case .hatch(_, _, _, _, let c, _): return c
        case .hatchPath(_, _, _, _, _, let c, _): return c
        case .ray(_, _, let c): return c
        case .xline(_, _, let c): return c
        case .image(_, _, _, _, _, let c): return c
        case .table(_, _, let c): return c
        }
    }
}

// =========================================================================
// MARK: - HatchLOD
//
// Zoom-gated dense-hatch solidification (screen viewport only).
//
// Patterned hatches whose on-screen line spacing is too small to read
// render as their boundary silhouette (outer loop minus holes) instead of
// thousands of sub-pixel lines — or instead of vanishing at the tessellate
// `<1px` skip. The decision is anchored at the curve band's `designZoom`
// (band upper edge, stable within the band), so it cannot flap mid-band.
//
// With the default `solidifyThresholdPx = 4.0` design-px, a hatch solidifies
// while its live on-screen spacing is somewhere in the ~2-4px window
// (2x band width, plus the 1.15 hysteresis dip below the lower edge). The
// cutoff stays above 2.3 design-px on purpose: the worst in-band live
// spacing (`threshold / 2.3`) never drops below the tessellate `<1px`
// skip, so there is no zoom window where a pattern both fails to solidify
// and gets culled to nothing.
//
// Print/export paths (PDF, DXF, explode, thumbnails) never consult this:
// they have no screen zoom and must keep faithful pattern lines.
// =========================================================================

public enum HatchLOD: Sendable {
    /// Design-zoom spacing below which a patterned hatch renders solid.
    /// Aggressive vs the tessellate `<1px` vanish threshold by design.
    public static let solidifyThresholdPx = 4.0

    /// True when `nominalSpacing` (authored world spacing from
    /// `DXFHatchGenerator.effectiveSpacing`, *not* the `diag/4096`-capped
    /// generation spacing) is unreadable at `designZoom`.
    /// Nil/degenerate inputs never solidify (pattern path is the safe
    /// fallback for previews and tests without a zoom context).
    public static func shouldSolidify(
        nominalSpacing: Double,
        designZoom: Double,
        thresholdPx: Double = solidifyThresholdPx
    ) -> Bool {
        guard nominalSpacing.isFinite, designZoom.isFinite,
              thresholdPx.isFinite,
              nominalSpacing > 0, designZoom > 0, thresholdPx > 0 else { return false }
        return nominalSpacing * designZoom < thresholdPx
    }
}

// =========================================================================
// MARK: - TextLOD
//
// Zoom-gated far-text solidification (AutoCAD-style solid blocks).
//
// Replaces the legacy far-text cull (emit nothing below legibility) with one
// solid `.fillRect` quad per text object covering the text's footprint. The
// glyph work skipped is identical to the cull — no SHX stroke
// vectorization, no sprite/atlas layout — while the drawing keeps its text
// footprint at every zoom.
//
// The decision is anchored at the curve band's `designZoom` (stable within
// the band), so it cannot flap mid-band; a band regen fires only when the
// recorded `FlipBoundary` proves some height flips there. Nil LOD context
// (export, PDF, thumbnails, tests) never solidifies, exactly as it never
// culled.
//
// Width tiers: fitted span, widest wrapped line (MTEXT reference width
// only wraps; the block hugs the lines), SHX advance sum, legacy 0.6/char
// estimate. TTF-routed text solidifies at apply time instead (exact TTF
// metrics, see `EngineTextManager.solidTextCorners`). Ink bounds
// (`measuredLocalBounds` runs full
// `renderText` vectorization, which is exactly the cost this skips) are
// never consulted. A mirrored rect is the same rect, so mirroring needs no
// handling. The text-background mask is subsumed: a solidified block covers
// glyphs and mask together.
// =========================================================================

public enum TextLOD: Sendable {
    /// Design-zoom cap-height in px below which text renders as a solid
    /// block. Same flip point as the legacy cull this replaces.
    public static let solidifyThresholdPx = 4.0
    /// Horizontal line pitch in cap-heights (matches
    /// `SHXShapeFont.renderText` and the legacy
    /// `CADEntity.estimateTextLocalBounds`).
    public static let linePitchFactor = 1.666
    /// Vertical row pitch in cap-heights (matches `renderVerticalText`: one
    /// cap-height per row, no 1.666 leading).
    public static let verticalPitchFactor = 1.0
    /// Legacy average glyph advance in cap-heights (matches
    /// `estimateTextLocalBounds`).
    public static let legacyCharWidthFactor = 0.6

    /// True when `worldHeight` (cap height in world units) is sub-legible at
    /// `designZoom`. Non-finite and degenerate inputs never solidify.
    public static func shouldSolidify(
        worldHeight: Double,
        designZoom: Double,
        thresholdPx: Double = solidifyThresholdPx
    ) -> Bool {
        guard worldHeight.isFinite, designZoom.isFinite, thresholdPx.isFinite,
              worldHeight > 0, designZoom > 0, thresholdPx > 0 else { return false }
        return worldHeight * designZoom < thresholdPx
    }

    /// Nearest solid/legible heights at the applied band. Because the solid
    /// decision is a pure function of world height and design zoom, a new
    /// band flips some text exactly when it flips one of these boundaries.
    /// Nil sides mean no text on that side, so moves that way never flip.
    public struct FlipBoundary: Sendable, Hashable {
        /// Largest recorded post-transform world height that drew solid.
        public private(set) var largestSolidHeight: Double?
        /// Smallest recorded post-transform world height that drew legible.
        public private(set) var smallestLegibleHeight: Double?
        public init(
            largestSolidHeight: Double? = nil,
            smallestLegibleHeight: Double? = nil
        ) {
            self.largestSolidHeight = largestSolidHeight
            self.smallestLegibleHeight = smallestLegibleHeight
        }

        public mutating func record(worldHeight: Double, drewSolid: Bool) {
            guard worldHeight.isFinite, worldHeight > 0 else { return }
            if drewSolid {
                largestSolidHeight = max(largestSolidHeight ?? worldHeight, worldHeight)
            } else {
                smallestLegibleHeight = min(smallestLegibleHeight ?? worldHeight, worldHeight)
            }
        }

        public mutating func merge(_ other: FlipBoundary) {
            if let height = other.largestSolidHeight {
                record(worldHeight: height, drewSolid: true)
            }
            if let height = other.smallestLegibleHeight {
                record(worldHeight: height, drewSolid: false)
            }
        }

        public func merged(with other: FlipBoundary) -> FlipBoundary {
            var out = self
            out.merge(other)
            return out
        }

        /// True when any recorded text would change solid state at a new
        /// design zoom. Matches `shouldSolidify` exactly, including the
        /// strict comparison at the threshold.
        public func wouldFlip(
            atDesignZoom newDesignZoom: Double,
            thresholdPx: Double = solidifyThresholdPx
        ) -> Bool {
            guard newDesignZoom.isFinite, newDesignZoom > 0,
                  thresholdPx.isFinite, thresholdPx > 0 else { return false }
            if let solid = largestSolidHeight, solid * newDesignZoom >= thresholdPx {
                return true
            }
            if let legible = smallestLegibleHeight, legible * newDesignZoom < thresholdPx {
                return true
            }
            return false
        }
    }

    /// Local-frame solid box in world units: insertion point, unrotated, x
    /// right / y up — the same frame as
    /// `CADTextMeasurement.measuredBoundsDirect`. Returns nil for empty
    /// text or degenerate height.
    public static func solidLocalBounds(
        text: String,
        height: Double,
        widthFactor: Double,
        alignH: Int,
        alignV: Int,
        maxWidth: Double?,
        fitWidth: Double?,
        font: SHXShapeFont?,
        lineSpacingFactor: Double,
        vertical: Bool
    ) -> (minX: Double, maxX: Double, minY: Double, maxY: Double)? {
        guard !text.isEmpty, height.isFinite, height > 0 else { return nil }
        let wf = max(widthFactor, 1e-9)
        let spacing = max(lineSpacingFactor, 0.01)
        if vertical {
            // Columns run left-to-right, glyphs top-to-bottom (mirrors
            // `renderVerticalText`, which ignores fit/reference widths).
            // Legacy per-column width: no font metrics without vectorizing.
            return verticalBounds(
                text: text, height: height, widthFactor: wf,
                alignH: alignH, alignV: alignV, spacing: spacing)
        }
        // Fitted span wins for Fit/Aligned text (mirrors
        // `fitAdjustedMetrics`, which only honors a span for 72 = 3/5).
        // Aligned text also scales cap height so the advance exactly spans
        // it; without a loaded font the legacy advance estimates that
        // scale (sub-pixel error at solidification sizes).
        let span: Double? = {
            guard alignH == 3 || alignH == 5,
                  let s = fitWidth, s.isFinite, s > 0 else { return nil }
            return s
        }()
        let paragraphs = text.components(separatedBy: "\n")
        var hEff = height
        let W: Double
        let numLines: Int
        if let span {
            if alignH == 3 {
                let natural = naturalAdvance(
                    text: text, height: height, widthFactor: wf, font: font)
                if natural.isFinite, natural > 1e-12 {
                    hEff = height * (span / natural)
                }
            }
            W = span
            numLines = max(paragraphs.count, 1)
        } else if let mw = maxWidth, mw.isFinite, mw > 0 {
            // Word-wrap like `renderText`, then hug the widest wrapped line
            // (a short line inside a wide reference rect must not stretch
            // the block across the empty rect). A single overlong word
            // stays one overflowing line, as in the renderer — a
            // ceil(total/maxW) estimate would invent phantom lines.
            let wrapped = wrappedLineWidths(
                paragraphs: paragraphs, height: height, widthFactor: wf,
                font: font, maxWidth: mw)
            W = wrapped.max() ?? 0
            numLines = max(wrapped.count, 1)
        } else {
            W = naturalAdvance(
                text: text, height: height, widthFactor: wf, font: font)
            numLines = max(paragraphs.count, 1)
        }
        let pitch = linePitchFactor * hEff * spacing
        let n = Double(numLines)
        let blockOffsetY: Double
        if alignH == 4 {
            blockOffsetY = 0.5 * (n - 1) * pitch - 0.5 * hEff
        } else {
            switch alignV {
            case 1: blockOffsetY = (n - 1) * pitch + 0.2 * hEff
            case 2: blockOffsetY = 0.5 * (n - 1) * pitch - 0.5 * hEff
            case 3: blockOffsetY = -hEff
            default: blockOffsetY = (n - 1) * pitch
            }
        }
        let minY = -(blockOffsetY + hEff)
        let maxY = -(blockOffsetY - (n - 1) * pitch)
        if span != nil {
            // Fit/Aligned anchors at the first definition point (mirrors
            // `fitAdjustedMetrics`, which resets alignment to 0).
            return (minX: 0, maxX: W, minY: minY, maxY: maxY)
        }
        switch alignH {
        case 1, 4: return (minX: -0.5 * W, maxX: 0.5 * W, minY: minY, maxY: maxY)
        case 2: return (minX: -W, maxX: 0, minY: minY, maxY: maxY)
        default: return (minX: 0, maxX: W, minY: minY, maxY: maxY)
        }
    }

    /// World-space corners for a local box: ≥1px clamp in the text frame
    /// (rotation preserves lengths, so clamping pre-rotation holds
    /// post-rotation), oblique shear exactly like `renderText`
    /// (`sx = lx - ly*tan(oblique)`), rotation, then `renderOrigin` mapping
    /// (same order as `makeTextBackgroundSpec`).
    public static func solidCorners(
        bounds: (minX: Double, maxX: Double, minY: Double, maxY: Double),
        origin: Vector3,
        rotation: Double,
        obliqueAngle: Double,
        minWorld: Double,
        renderOrigin: CADRenderOrigin
    ) -> [SDL_FPoint] {
        var (minX, maxX, minY, maxY) = bounds
        if minWorld.isFinite, minWorld > 0 {
            if maxX - minX < minWorld {
                let c = (minX + maxX) / 2
                minX = c - minWorld / 2; maxX = c + minWorld / 2
            }
            if maxY - minY < minWorld {
                let c = (minY + maxY) / 2
                minY = c - minWorld / 2; maxY = c + minWorld / 2
            }
        }
        var shear = tan(obliqueAngle * .pi / 180.0)
        if !shear.isFinite { shear = 0 }
        let cosR = cos(rotation), sinR = sin(rotation)
        return [(minX, minY), (maxX, minY), (maxX, maxY), (minX, maxY)].map { (lx, ly) in
            let sx = lx - ly * shear
            return SDL_FPoint(
                x: renderOrigin.localX(origin.x + sx * cosR - ly * sinR),
                y: renderOrigin.localY(origin.y + sx * sinR + ly * cosR))
        }
    }

    /// One solid-block spec for sub-legible text, or nil for empty /
    /// degenerate input (the caller then culls, as before). The SHX font
    /// loads for every advance-measured tier (all but Fit and vertical);
    /// TTF files early-return nil in the loader, so sprite-bound text
    /// never walks the font dirs here.
    public static func solidSpec(
        text: String,
        height: Double,
        widthFactor: Double,
        alignH: Int,
        alignV: Int,
        maxWidth: Double?,
        fitWidth: Double?,
        fontFile: String?,
        lineSpacingFactor: Double,
        vertical: Bool,
        obliqueAngle: Double,
        origin: Vector3,
        rotation: Double,
        minWorld: Double,
        renderOrigin: CADRenderOrigin,
        z: Double,
        color: (UInt8, UInt8, UInt8, UInt8),
        isTrueColor: Bool
    ) -> PrimitiveSpec? {
        guard !text.isEmpty, height.isFinite, height > 0 else { return nil }
        let spanApplies = !vertical && (alignH == 3 || alignH == 5)
            && (fitWidth ?? 0) > 0 && (fitWidth ?? 0).isFinite
        // Advances are measured for every tier except Fit (pure span) and
        // vertical (legacy by design); aligned text also needs the natural
        // advance for its height scale. TTF files early-return nil in the
        // loader, so sprite-bound text never walks the font dirs here.
        let font: SHXShapeFont? = {
            guard !vertical, alignH != 5 || !spanApplies,
                  let file = fontFile, !file.isEmpty else { return nil }
            return CADFontManager.getOrLoadSHXFont(filename: file, allowFallback: false)
        }()
        guard let bounds = solidLocalBounds(
            text: text, height: height, widthFactor: widthFactor,
            alignH: alignH, alignV: alignV, maxWidth: maxWidth, fitWidth: fitWidth,
            font: font, lineSpacingFactor: lineSpacingFactor, vertical: vertical)
        else { return nil }
        let corners = solidCorners(
            bounds: bounds, origin: origin, rotation: rotation,
            obliqueAngle: obliqueAngle, minWorld: minWorld, renderOrigin: renderOrigin)
        return PrimitiveSpec(
            type: .fillRect, points: [], rects: [], corners: corners,
            z: z, color: color, isTrueColor: isTrueColor)
    }

    /// SHX advance sum when a font is loaded, else the legacy 0.6/char
    /// estimate (matches `estimateTextLocalBounds`).
    private static func naturalAdvance(
        text: String, height: Double, widthFactor: Double, font: SHXShapeFont?
    ) -> Double {
        if let font {
            let adv = font.measuredAdvanceWidth(
                text, height: height, widthFactor: widthFactor)
            if adv.isFinite, adv > 1e-12 { return adv }
        }
        return legacyTotalWidth(text: text, height: height)
    }

    private static func legacyTotalWidth(text: String, height: Double) -> Double {
        legacyCharWidthFactor * height * Double(text.count)
    }

    /// Advance width of each wrapped line, mirroring `renderText`'s word
    /// wrap (greedy candidate test with 1e-9 slack; empty paragraphs
    /// contribute no line when a reference width is set). Widths use the
    /// caller's tier: SHX advance sum, else the legacy 0.6/char estimate.
    private static func wrappedLineWidths(
        paragraphs: [String],
        height: Double,
        widthFactor: Double,
        font: SHXShapeFont?,
        maxWidth: Double
    ) -> [Double] {
        func adv(_ s: String) -> Double {
            naturalAdvance(text: s, height: height, widthFactor: widthFactor, font: font)
        }
        var widths: [Double] = []
        for paragraph in paragraphs {
            let words = paragraph.components(separatedBy: " ")
            var current = ""
            for word in words {
                let candidate = current.isEmpty ? word : current + " " + word
                if !current.isEmpty && adv(candidate) > maxWidth * (1.0 + 1e-9) {
                    widths.append(adv(current))
                    current = word
                } else {
                    current = candidate
                }
            }
            if !current.isEmpty {
                widths.append(adv(current))
            }
        }
        return widths
    }

    private static func verticalBounds(
        text: String, height: Double, widthFactor: Double,
        alignH: Int, alignV: Int, spacing: Double
    ) -> (minX: Double, maxX: Double, minY: Double, maxY: Double) {
        let columns = text.components(separatedBy: "\n")
        let rows = max(columns.map { $0.unicodeScalars.count }.max() ?? 0, 1)
        // Column width plus one inter-column gap each (mirrors the
        // `renderVerticalText` totalW structure).
        let colUnit = legacyCharWidthFactor * height * widthFactor
        let totalW = colUnit * Double(2 * columns.count - 1)
        let minX: Double, maxX: Double
        switch alignH {
        case 1, 3, 4, 5: minX = -0.5 * totalW; maxX = 0.5 * totalW
        case 2: minX = -totalW; maxX = 0
        default: minX = 0; maxX = totalW
        }
        let pitch = verticalPitchFactor * height * spacing
        let totalH = Double(rows - 1) * pitch + height
        let baseTop: Double
        switch alignV {
        case 1: baseTop = totalH - 0.2 * height
        case 2: baseTop = totalH * 0.5 - 0.5 * height
        case 3: baseTop = -height
        default:
            if alignH == 4 { baseTop = totalH * 0.5 - 0.5 * height }
            else { baseTop = Double(rows - 1) * pitch }
        }
        return (minX: minX, maxX: maxX,
                minY: -(baseTop + height),
                maxY: -(baseTop - Double(rows - 1) * pitch))
    }

    // MARK: Formatted union (vectorization-free layout mirror)

    /// One run's metrics for the formatted union: world-scaled height,
    /// entity-folded width factor, and the resolved SHX face. Advances come
    /// from `measuredAdvanceWidth` (pen sums, no segment walk).
    public struct FormattedRunInput: Sendable {
        public var text: String
        public var height: Double
        public var widthFactor: Double
        public var tracking: Double
        public var font: SHXShapeFont
        public var underline: Bool
        public init(
            text: String, height: Double, widthFactor: Double,
            tracking: Double, font: SHXShapeFont, underline: Bool
        ) {
            self.text = text
            self.height = height
            self.widthFactor = widthFactor
            self.tracking = tracking
            self.font = font
            self.underline = underline
        }
    }

    /// One paragraph's metrics for the formatted union: world-scaled
    /// indents (already multiplied by the paragraph unit) and tab stops.
    public struct FormattedParagraphInput: Sendable {
        public var alignment: Int
        public var firstLineIndent: Double
        public var leftIndent: Double
        public var rightIndent: Double
        public var tabStops: [Double]
        public var runs: [FormattedRunInput]
        public init(
            alignment: Int = 0,
            firstLineIndent: Double = 0,
            leftIndent: Double = 0,
            rightIndent: Double = 0,
            tabStops: [Double] = [],
            runs: [FormattedRunInput] = []
        ) {
            self.alignment = alignment
            self.firstLineIndent = firstLineIndent
            self.leftIndent = leftIndent
            self.rightIndent = rightIndent
            self.tabStops = tabStops
            self.runs = runs
        }
    }

    /// Union of the placed formatted lines in the local frame (insertion
    /// point, unrotated, x right / y up). Mirrors the layout half of
    /// `SHXShapeFont.renderFormattedText` — line breaking, per-line max
    /// heights, `lineTops`/`contentHeight`, and per-line `offsetX` including
    /// justification — while measuring advances only. Per-run oblique shear
    /// and tab-stop-exact tabs are ignored (sub-pixel at solidification
    /// sizes); like the text-background mask, the box hugs cap height, so
    /// descenders may extend slightly past it. Returns nil for a degenerate
    /// default height.
    public static func formattedUnionBounds(
        paragraphs: [FormattedParagraphInput],
        defaultHeight: Double,
        entityAlignH: Int,
        entityAlignV: Int,
        maxWidth: Double?,
        lineSpacingFactor: Double,
        lineSpacingStyle: Int
    ) -> (minX: Double, maxX: Double, minY: Double, maxY: Double)? {
        guard defaultHeight.isFinite, defaultHeight > 0 else { return nil }
        struct Item {
            var advance: Double
            var isWhitespace: Bool
            var height: Double
            var underline: Bool
            var spaces: Int
        }
        struct Line {
            var items: [Item]
            var leftIndent: Double
            var rightIndent: Double
            var alignment: Int
            var isLast: Bool
        }
        func advSum(_ list: [Item]) -> Double {
            list.reduce(0.0) { $0 + $1.advance }
        }
        var lines: [Line] = []
        for paragraph in paragraphs {
            var items: [Item] = []
            for run in paragraph.runs {
                guard run.height.isFinite, run.height > 0 else { continue }
                for (piece, ws) in splitWhitespacePieces(run.text) {
                    var adv = run.font.measuredAdvanceWidth(
                        piece, height: run.height, widthFactor: run.widthFactor)
                    if !adv.isFinite { adv = 0 }
                    items.append(Item(
                        advance: adv * max(run.tracking, 0.0),
                        isWhitespace: ws,
                        height: run.height,
                        underline: run.underline,
                        spaces: piece.unicodeScalars.filter { $0.value == 0x20 }.count))
                }
            }
            let firstLineLeft = paragraph.leftIndent + paragraph.firstLineIndent
            guard let maxWidth, maxWidth > 0 else {
                lines.append(Line(
                    items: items, leftIndent: firstLineLeft,
                    rightIndent: paragraph.rightIndent,
                    alignment: paragraph.alignment, isLast: true))
                continue
            }
            // Merge consecutive same-kind pieces: widths are additive, so
            // word-level grouping matches the renderer's scalar runs.
            var runs: [[Item]] = []
            for it in items {
                if let last = runs.last, last.first?.isWhitespace == it.isWhitespace {
                    runs[runs.count - 1].append(it)
                } else {
                    runs.append([it])
                }
            }
            if runs.isEmpty {
                lines.append(Line(
                    items: [], leftIndent: firstLineLeft,
                    rightIndent: paragraph.rightIndent,
                    alignment: paragraph.alignment, isLast: true))
                continue
            }
            var current: [Item] = []
            var pendingWS: [Item] = []
            var currentLeft = firstLineLeft
            for run in runs {
                if run.first?.isWhitespace == true {
                    if current.isEmpty { current.append(contentsOf: run) }
                    else { pendingWS.append(contentsOf: run) }
                    continue
                }
                let candidate = current + pendingWS + run
                let currentHasText = current.contains { !$0.isWhitespace }
                let availableWidth = max(0.0, maxWidth - currentLeft - paragraph.rightIndent)
                let candidateWidth = advSum(candidate)
                // Additive approximation of the renderer's cursor walk over
                // the separator (exact only for cursor-free advances).
                let separatorWidth = advSum(pendingWS)
                let leadingOverflow = !currentHasText && !current.isEmpty
                    && advSum(current) > availableWidth * (1.0 + 1e-9)
                let limit = availableWidth * (1.0 + 1e-9)
                if (currentHasText && (candidateWidth > limit || separatorWidth > limit)) || leadingOverflow {
                    lines.append(Line(
                        items: current, leftIndent: currentLeft,
                        rightIndent: paragraph.rightIndent,
                        alignment: paragraph.alignment, isLast: false))
                    current = run
                    currentLeft = paragraph.leftIndent
                } else {
                    current = candidate
                }
                pendingWS.removeAll(keepingCapacity: true)
            }
            // Trailing whitespace stays on the paragraph's last line.
            lines.append(Line(
                items: current + pendingWS, leftIndent: currentLeft,
                rightIndent: paragraph.rightIndent,
                alignment: paragraph.alignment, isLast: true))
        }
        if lines.isEmpty {
            lines = [Line(
                items: [], leftIndent: 0, rightIndent: 0,
                alignment: 0, isLast: true)]
        }
        // Per-line ink extents from advances: leading whitespace offsets the
        // start, trailing whitespace is ink-free (mirrors drawableBounds,
        // whose fallback is exactly this).
        struct PlacedLine {
            var inkMin: Double
            var inkMax: Double
            var height: Double
            var underlineHeight: Double
            var leftIndent: Double
            var rightIndent: Double
            var alignment: Int
            var isLast: Bool
            var spaces: Int
        }
        var placed: [PlacedLine] = []
        placed.reserveCapacity(lines.count)
        for line in lines {
            let firstText = line.items.firstIndex { !$0.isWhitespace }
            let lastText = line.items.lastIndex { !$0.isWhitespace }
            let inkMin: Double
            let inkMax: Double
            if let first = firstText, let last = lastText {
                let leading = advSum(Array(line.items[..<first]))
                let middle = advSum(Array(line.items[first...last]))
                inkMin = line.leftIndent + leading
                inkMax = inkMin + middle
            } else {
                inkMin = line.leftIndent
                inkMax = line.leftIndent + advSum(line.items)
            }
            let height = line.items.map(\.height).max() ?? defaultHeight
            let underlineHeight = line.items
                .filter(\.underline).map(\.height).max() ?? 0
            placed.append(PlacedLine(
                inkMin: inkMin, inkMax: inkMax,
                height: height, underlineHeight: underlineHeight,
                leftIndent: line.leftIndent, rightIndent: line.rightIndent,
                alignment: line.alignment, isLast: line.isLast,
                spaces: line.items.reduce(0) { $0 + $1.spaces }))
        }
        let lineHeights = placed.map(\.height)
        let spacingFactor = max(lineSpacingFactor, 0.01)
        let defaultLineAdvance = defaultHeight * (5.0 / 3.0) * spacingFactor
        var lineTops = [Double](repeating: 0, count: placed.count)
        if placed.count > 1 {
            for index in 1..<placed.count {
                let previousHeight = lineHeights[index - 1]
                let requestedAdvance: Double
                if lineSpacingStyle == 2 {
                    requestedAdvance = defaultLineAdvance
                } else {
                    requestedAdvance = previousHeight * (5.0 / 3.0) * spacingFactor
                }
                lineTops[index] = lineTops[index - 1]
                    + (lineSpacingStyle == 2
                        ? requestedAdvance
                        : max(previousHeight, requestedAdvance))
            }
        }
        let contentHeight = (lineTops.last ?? 0) + (lineHeights.last ?? defaultHeight)
        let verticalOffset: Double
        switch entityAlignV {
        case 1: verticalOffset = -contentHeight
        case 2, 4: verticalOffset = -contentHeight * 0.5
        case 3: verticalOffset = 0
        default: verticalOffset = -contentHeight
        }
        var gMinX = Double.infinity
        var gMaxX = -Double.infinity
        var gMaxY = -Double.infinity
        for (index, line) in placed.enumerated() {
            let paragraphAlignment = line.alignment != 0 ? line.alignment : entityAlignH
            let effectiveAlignment = paragraphAlignment == 5 ? 0 : paragraphAlignment
            let lineMin: Double
            let lineMax: Double
            if let maxWidth, maxWidth > 0 {
                let referenceBoxLeft: Double
                switch entityAlignH {
                case 1, 4: referenceBoxLeft = -maxWidth * 0.5
                case 2: referenceBoxLeft = -maxWidth
                default: referenceBoxLeft = 0
                }
                let contentLeft = referenceBoxLeft + line.leftIndent
                let contentRight = referenceBoxLeft + maxWidth - line.rightIndent
                let shouldJustify = effectiveAlignment == 4
                    || (effectiveAlignment == 3 && !line.isLast)
                if shouldJustify, line.spaces > 0 {
                    lineMin = contentLeft
                    lineMax = contentRight
                } else {
                    let offsetX: Double
                    switch effectiveAlignment {
                    case 1:
                        offsetX = (contentLeft + contentRight) * 0.5
                            - 0.5 * (line.inkMin + line.inkMax)
                    case 2:
                        offsetX = contentRight - line.inkMax
                    default:
                        offsetX = contentLeft - line.inkMin
                    }
                    lineMin = offsetX + line.inkMin
                    lineMax = offsetX + line.inkMax
                }
            } else {
                switch effectiveAlignment {
                case 1:
                    lineMin = -0.5 * (line.inkMin + line.inkMax) + line.inkMin
                    lineMax = lineMin + (line.inkMax - line.inkMin)
                case 2:
                    lineMin = -line.inkMax + line.inkMin
                    lineMax = lineMin + (line.inkMax - line.inkMin)
                default:
                    lineMin = line.inkMin
                    lineMax = line.inkMax
                }
            }
            gMinX = min(gMinX, lineMin)
            gMaxX = max(gMaxX, lineMax)
            let top = verticalOffset + lineTops[index]
            // Underline strokes sit above the cap box (mirrors the renderer).
            gMaxY = max(gMaxY, top + max(line.height, line.underlineHeight * 1.23))
        }
        guard gMinX.isFinite, gMaxX.isFinite, gMaxY.isFinite else { return nil }
        return (minX: gMinX, maxX: gMaxX,
                minY: verticalOffset,
                maxY: gMaxY)
    }

    /// One solid-block spec from a formatted (bracket-coded) MTEXT value, or
    /// nil when the input is degenerate or no SHX face resolves (the caller
    /// falls back to the plain-text box). `formatted` is at snapshot-local
    /// scale and is scaled here by `worldScale`, exactly like the SHX render
    /// branch scales it before `renderFormattedText`. Entity-level oblique
    /// has no formatted-renderer equivalent (runs carry their own), so the
    /// block is unsheared.
    public static func formattedSolidSpec(
        formatted: FormattedText,
        worldScale: Double,
        defaultFontFile: String,
        styleFont: SHXShapeFont,
        textStyleFonts: [String: String],
        entityWidthFactor: Double,
        entityAlignH: Int,
        entityAlignV: Int,
        maxWidth: Double?,
        lineSpacingFactor: Double,
        lineSpacingStyle: Int,
        origin: Vector3,
        rotation: Double,
        minWorld: Double,
        renderOrigin: CADRenderOrigin,
        z: Double,
        color: (UInt8, UInt8, UInt8, UInt8),
        isTrueColor: Bool
    ) -> PrimitiveSpec? {
        guard worldScale.isFinite, worldScale > 0,
              formatted.defaultHeight.isFinite else { return nil }
        let scaledDefault = max(formatted.defaultHeight * worldScale, 1e-9)
        var inputs: [FormattedParagraphInput] = []
        inputs.reserveCapacity(formatted.paragraphs.count)
        for paragraph in formatted.paragraphs {
            // \p indents/tab stops are drawing units at snapshot scale,
            // so they scale with worldScale like the run heights (not
            // by the height itself).
            let unit = worldScale
            var runs: [FormattedRunInput] = []
            runs.reserveCapacity(paragraph.runs.count)
            for run in paragraph.runs {
                let runHeight = max((run.height ?? formatted.defaultHeight) * worldScale, 1e-9)
                // Mirrors `renderFormattedText.resolvedFont`: first SHX face
                // wins, falling back to the style face.
                let filename = CADFontManager.resolveFontReference(
                    run.fontName ?? defaultFontFile,
                    textStyleFonts: textStyleFonts,
                    fallback: "")
                let font = CADFontManager.getOrLoadSHXFont(
                    filename: filename, allowFallback: false) ?? styleFont
                let text: String
                if let stack = run.stack {
                    text = stack.numerator + "/" + stack.denominator
                } else {
                    text = run.text
                }
                runs.append(FormattedRunInput(
                    text: text,
                    height: runHeight,
                    widthFactor: max(run.widthFactor ?? 1.0, 1e-9) * entityWidthFactor,
                    tracking: max(run.tracking ?? 1.0, 0.0),
                    font: font,
                    underline: run.underline))
            }
            inputs.append(FormattedParagraphInput(
                alignment: paragraph.alignment,
                firstLineIndent: (paragraph.firstLineIndent ?? 0.0) * unit,
                leftIndent: (paragraph.leftIndent ?? 0.0) * unit,
                rightIndent: max(0.0, (paragraph.rightIndent ?? 0.0) * unit),
                tabStops: (paragraph.tabStops ?? []).map { $0 * unit }.sorted(),
                runs: runs))
        }
        guard let bounds = formattedUnionBounds(
            paragraphs: inputs,
            defaultHeight: scaledDefault,
            entityAlignH: entityAlignH,
            entityAlignV: entityAlignV,
            maxWidth: maxWidth,
            lineSpacingFactor: lineSpacingFactor,
            lineSpacingStyle: lineSpacingStyle)
        else { return nil }
        let corners = solidCorners(
            bounds: bounds, origin: origin, rotation: rotation,
            obliqueAngle: 0, minWorld: minWorld, renderOrigin: renderOrigin)
        return PrimitiveSpec(
            type: .fillRect, points: [], rects: [], corners: corners,
            z: z, color: color, isTrueColor: isTrueColor)
    }

    /// Split text into maximal whitespace/non-whitespace pieces, keeping the
    /// separators. Newlines are whitespace here (paragraph structure lives
    /// one level up); the renderer draws an embedded newline as a space.
    private static func splitWhitespacePieces(_ text: String) -> [(String, Bool)] {
        var out: [(String, Bool)] = []
        var current = ""
        var currentWS: Bool? = nil
        for scalar in text.unicodeScalars {
            let v = scalar.value
            let ws = v == 0x20 || v == 0x09 || v == 0x0A || v == 0x0D
            if currentWS == nil { currentWS = ws }
            if ws != currentWS {
                out.append((current, currentWS!))
                current = ""
                currentWS = ws
            }
            current.unicodeScalars.append(scalar)
        }
        if let w = currentWS { out.append((current, w)) }
        return out
    }
}
