import XCTest
@testable import ZephyrCore
import SwiftSDL

/// Focused coverage for zoom-gated block LOD (`BlockLOD`).
///
/// Manual `SIMPLIFY` must stay zoom-independent (hollow outline, never an
/// opaque wall); auto-collapse must catch even small (<50 primitive) blocks
/// once they are sub-pixel, and never thrash across zoom-band edges.
@MainActor
final class BlockLODTests: XCTestCase {
    private func autoContext(ppu: Double) -> BlockLODContext {
        BlockLODContext(pixelsPerUnit: ppu, autoEnabled: true)
    }

    // MARK: Collapse decision

    func testManualSimplifyCollapsesHollowWhenZoomedIn() {
        // 600px-wide kitchen block with SIMPLIFY ON: hollow, not solid.
        let kind = autoContext(ppu: 2.0).kind(
            worldDiagonal: 300.0, geometryCount: 60,
            isXref: false, manualSimplify: true)
        XCTAssertEqual(kind, .hollowOutline)
    }

    func testManualSimplifyKeepsThreshold() {
        // Auto disabled to isolate the manual boundary (a 1px entity would
        // otherwise auto-collapse regardless of the >50 rule).
        let ctx = BlockLODContext(pixelsPerUnit: 0.001, autoEnabled: false)
        XCTAssertNil(ctx.kind(
            worldDiagonal: 1.0, geometryCount: 50,
            isXref: false, manualSimplify: true), "needs strictly more than 50")
        XCTAssertEqual(ctx.kind(
            worldDiagonal: 1.0, geometryCount: 51,
            isXref: false, manualSimplify: true), .hollowOutline)
    }

    func testManualSimplifyWinsOverAutoWhenTiny() {
        // Manual takes precedence even below the pixel threshold: the hollow
        // strips clamp to >=1px instead of turning into a solid wall.
        let kind = autoContext(ppu: 0.01).kind(
            worldDiagonal: 0.05, geometryCount: 80,
            isXref: false, manualSimplify: true)
        XCTAssertEqual(kind, .hollowOutline)
    }

    func testAutoCollapseCatchesSmallBlocks() {
        // 12-primitive fixture block at 3px on screen collapses even though
        // it is far below the manual >50 rule.
        let kind = autoContext(ppu: 0.5).kind(
            worldDiagonal: 6.0, geometryCount: 12,
            isXref: false, manualSimplify: false)
        XCTAssertEqual(kind, .solidBox, "3px diagonal must auto-collapse")
    }

    func testAutoCollapseLeavesLargeBlocksAlone() {
        let kind = autoContext(ppu: 0.5).kind(
            worldDiagonal: 200.0, geometryCount: 12,
            isXref: false, manualSimplify: false)
        XCTAssertNil(kind, "100px diagonal must keep full detail")
    }

    func testTrivialBlocksNeverCollapse() {
        let kind = autoContext(ppu: 0.0001).kind(
            worldDiagonal: 0.001, geometryCount: 2,
            isXref: false, manualSimplify: false)
        XCTAssertNil(kind, "a box saves nothing over 2 primitives")
    }

    func testXrefExemptFromBothPaths() {
        let ctx = autoContext(ppu: 0.0001)
        XCTAssertNil(ctx.kind(
            worldDiagonal: 0.001, geometryCount: 200,
            isXref: true, manualSimplify: true))
        XCTAssertNil(ctx.kind(
            worldDiagonal: 0.001, geometryCount: 200,
            isXref: true, manualSimplify: false))
    }

    func testAutoDisabledCollapsesNothingAutomatically() {
        let ctx = BlockLODContext(pixelsPerUnit: 0.0001, autoEnabled: false)
        XCTAssertNil(ctx.kind(
            worldDiagonal: 0.001, geometryCount: 12,
            isXref: false, manualSimplify: false))
        // Manual still works with auto off.
        XCTAssertEqual(ctx.kind(
            worldDiagonal: 500.0, geometryCount: 60,
            isXref: false, manualSimplify: true), .hollowOutline)
    }

    func testUsesBoundingBoxShortcutMirrorsKind() {
        let ctx = autoContext(ppu: 0.1)
        XCTAssertTrue(ctx.usesBoundingBoxShortcut(
            geometryCount: 12, isXref: false,
            manualSimplify: false, worldDiagonal: 10.0), "1px entity takes the shortcut")
        XCTAssertFalse(ctx.usesBoundingBoxShortcut(
            geometryCount: 12, isXref: false,
            manualSimplify: false, worldDiagonal: 2000.0))
        XCTAssertFalse(autoContext(ppu: 0.1).usesBoundingBoxShortcut(
            geometryCount: 12, isXref: true,
            manualSimplify: true, worldDiagonal: 1.0),
            "xref never takes the shortcut")
    }

    // MARK: Band hysteresis

    func testStickyBandPromotesImmediatelyDemotesLate() {
        // Band 3 spans [8, 16) px/unit; demotion waits for the 1.15 margin.
        XCTAssertEqual(BlockLOD.stickyBand(pixelsPerUnit: 16.0, current: 3), 4,
                       "promotion is immediate at the band edge")
        XCTAssertEqual(BlockLOD.stickyBand(pixelsPerUnit: 7.5, current: 3), 3,
                       "7.5 is within 15% below the lower edge 8: stays")
        XCTAssertEqual(BlockLOD.stickyBand(pixelsPerUnit: 6.0, current: 3), 2,
                       "well below the edge demotes to the nominal band")
        XCTAssertEqual(BlockLOD.stickyBand(pixelsPerUnit: 0.5, current: nil),
                        CurveScreenTessellation.zoomBand(for: 0.5),
                        "no current band falls back to the nominal band")
    }

    // MARK: Collapsed shapes stay on the triangle pipeline

    func testSolidBoxIsOneFillRect() {
        let box = BoundingBox3D(
            min: Vector3(x: 0, y: 0, z: 0), max: Vector3(x: 10, y: 5, z: 0))
        let prims = BlockLOD.collapsedPrimitives(kind: .solidBox, box: box, color: nil)
        XCTAssertEqual(prims.count, 1)
        guard case .fillRect(let origin, let size, _) = prims[0] else {
            XCTFail("solid box must be a fillRect (triangle pipeline)"); return
        }
        XCTAssertEqual(origin.x, 0)
        XCTAssertEqual(size.x, 10)
        XCTAssertEqual(size.y, 5)
    }

    func testHollowOutlineIsFourFillRects() {
        let box = BoundingBox3D(
            min: Vector3(x: 0, y: 0, z: 0), max: Vector3(x: 100, y: 40, z: 0))
        let prims = BlockLOD.collapsedPrimitives(kind: .hollowOutline, box: box, color: nil)
        XCTAssertEqual(prims.count, 4, "hollow outline is 4 thin triangle quads")
        var covered = 0.0
        for prim in prims {
            guard case .fillRect(_, let size, _) = prim else {
                XCTFail("every outline strip must be a fillRect"); return
            }
            covered += size.x * size.y
        }
        XCTAssertLessThan(covered, 100 * 40, "frame must not cover the whole box")
        XCTAssertGreaterThan(covered, 0)
    }

    func testHollowOutlineUsesScreenConstantBorder() {
        let box = BoundingBox3D(
            min: Vector3(x: 0, y: 0, z: 0), max: Vector3(x: 100, y: 40, z: 0))
        // 2px border requested explicitly: bottom strip is exactly (100, 2).
        let prims = BlockLOD.collapsedPrimitives(
            kind: .hollowOutline, box: box, color: nil, minBorderWorld: 2.0)
        XCTAssertEqual(prims.count, 4)
        guard case .fillRect(_, let size, _) = prims[0] else {
            XCTFail("expected fillRect strips"); return
        }
        XCTAssertEqual(size.x, 100, accuracy: 1e-9)
        XCTAssertEqual(size.y, 2.0, accuracy: 1e-9)
    }

    func testHollowOutlineTooSmallGoesSolid() {
        let box = BoundingBox3D(
            min: Vector3(x: 0, y: 0, z: 0), max: Vector3(x: 100, y: 40, z: 0))
        // 50px border exceeds the 15%-of-min-dim cap: solid, not strips.
        let prims = BlockLOD.collapsedPrimitives(
            kind: .hollowOutline, box: box, color: nil, minBorderWorld: 50.0)
        XCTAssertEqual(prims.count, 1)
        guard case .fillRect = prims[0] else {
            XCTFail("expected a single solid fillRect"); return
        }
    }

    func testDegenerateBoxCollapsesToSinglePrim() {
        let box = BoundingBox3D(
            min: Vector3(x: 4, y: 4, z: 0), max: Vector3(x: 4, y: 9, z: 0))
        XCTAssertEqual(
            BlockLOD.collapsedPrimitives(kind: .hollowOutline, box: box, color: nil).count, 1)
    }

    // MARK: Sub-pixel clamp

    func testClampExpandsSubPixelBox() {
        let tiny = BoundingBox3D(
            min: Vector3(x: 0, y: 0, z: 0), max: Vector3(x: 0.01, y: 0.01, z: 0))
        let clamped = BlockLOD.clampedToMinPixels(
            localBox: tiny, worldBox: tiny,
            scale: Vector3(x: 1, y: 1, z: 1), pixelsPerUnit: 10.0)
        XCTAssertEqual(clamped.size.x, 0.1, accuracy: 1e-9, "must cover >=1px world")
        XCTAssertEqual(clamped.size.y, 0.1, accuracy: 1e-9)
        XCTAssertEqual((clamped.min.x + clamped.max.x) / 2, 0.005, accuracy: 1e-9,
                       "expansion stays centered")
    }

    func testClampLeavesLargeBoxAlone() {
        let big = BoundingBox3D(
            min: Vector3(x: 0, y: 0, z: 0), max: Vector3(x: 50, y: 20, z: 0))
        let clamped = BlockLOD.clampedToMinPixels(
            localBox: big, worldBox: big,
            scale: Vector3(x: 1, y: 1, z: 1), pixelsPerUnit: 10.0)
        XCTAssertEqual(clamped.min.x, 0)
        XCTAssertEqual(clamped.max.x, 50)
    }

    func testSpriteFadeAlphaBounds() {
        XCTAssertEqual(BlockLOD.spriteFadeAlpha(sizePx: 0.0), 0.0)
        XCTAssertEqual(BlockLOD.spriteFadeAlpha(sizePx: 3.0), 0.0)
        XCTAssertEqual(BlockLOD.spriteFadeAlpha(sizePx: 5.0), 1.0)
        XCTAssertEqual(BlockLOD.spriteFadeAlpha(sizePx: 100.0), 1.0)
        XCTAssertEqual(BlockLOD.spriteFadeAlpha(sizePx: 4.0), 0.5, accuracy: 1e-9)
        XCTAssertEqual(BlockLOD.spriteFadeAlpha(sizePx: .nan), 1.0, "non-finite never culls")
    }

    private func fpoint(_ x: Double, _ y: Double) -> SDL_FPoint {
        SDL_FPoint(x: Float(x), y: Float(y))
    }

    func testDecimatedPolylineKeepsEndpoints() {
        // Dense open polyline inside 1px: endpoints survive, interior drops.
        var pts: [SDL_FPoint] = []
        for i in 0...100 {
            pts.append(fpoint(Double(i) * 0.01, sin(Double(i) * 0.1) * 0.01))
        }
        let kept = BlockLOD.decimatedPolyline(pts, pixelsPerUnit: 1.0)
        XCTAssertGreaterThanOrEqual(kept.count, 2)
        XCTAssertEqual(kept.first!.x, pts.first!.x, accuracy: 1e-6)
        XCTAssertEqual(kept.last!.x, pts.last!.x, accuracy: 1e-6)
        XCTAssertLessThan(kept.count, pts.count, "sub-pixel interior must collapse")
    }

    func testDecimatedPolylineLeavesShortInputsAlone() {
        let dash: [SDL_FPoint] = [fpoint(0, 0), fpoint(0.1, 0)]
        let kept = BlockLOD.decimatedPolyline(dash, pixelsPerUnit: 1.0)
        XCTAssertEqual(kept.count, 2, "open dash fragments always survive")
    }

    func testDecimatedPolylineCollapsesTinyClosedLoopsToDot() {
        // Closed 0.4px square: every edge is below R, so it collapses to
        // a one-segment dot instead of a zero-length (v0, v0) segment —
        // and instead of nothing, so an isolated loop stays visible.
        let loop: [SDL_FPoint] = [
            fpoint(0, 0), fpoint(0.4, 0), fpoint(0.4, 0.4),
            fpoint(0, 0.4), fpoint(0, 0),
        ]
        let dot = BlockLOD.decimatedPolyline(loop, pixelsPerUnit: 1.0)
        XCTAssertEqual(dot.count, 2, "sub-pixel loop keeps one dot segment")
        XCTAssertEqual(dot.first!.x, loop.first!.x, accuracy: 1e-6)
        // Degenerate closed spike: everything within R of first.
        let spike: [SDL_FPoint] = [
            fpoint(0, 0), fpoint(0.4, 0), fpoint(0.3, 0.1), fpoint(0, 0),
        ]
        XCTAssertEqual(
            BlockLOD.decimatedPolyline(spike, pixelsPerUnit: 1.0).count, 2)
        // Deep zoom-out: a sparse 10-unit parcel is 0.1px, still a dot —
        // this is the reported dropout (no overlapping line covers it).
        let parcel: [SDL_FPoint] = [
            fpoint(0, 0), fpoint(10, 0), fpoint(10, 10),
            fpoint(0, 10), fpoint(0, 0),
        ]
        let far = BlockLOD.decimatedPolyline(parcel, pixelsPerUnit: 0.01)
        XCTAssertEqual(far.count, 2, "zoomed-out parcel keeps its dot")
        XCTAssertEqual(far.first!.x, parcel.first!.x, accuracy: 1e-6)
    }

    func testDecimatedPolylineKeepsNeedleClosedLoops() {
        // Closed loop collapsing to [first, kept, first] with a real span
        // survives as a needle (no zero-length segment after the merge).
        let needle: [SDL_FPoint] = [
            fpoint(0, 0), fpoint(10, 0), fpoint(10.05, 0.05), fpoint(0, 0),
        ]
        let kept = BlockLOD.decimatedPolyline(needle, pixelsPerUnit: 1.0)
        XCTAssertEqual(kept.count, 3)
        XCTAssertEqual(kept.first!.x, kept.last!.x, accuracy: 1e-6)
    }

    func testDecimatedPolylineKeepsLargeClosedLoops() {
        let loop: [SDL_FPoint] = [
            fpoint(0, 0), fpoint(100, 0), fpoint(100, 100),
            fpoint(0, 100), fpoint(0, 0),
        ]
        let kept = BlockLOD.decimatedPolyline(loop, pixelsPerUnit: 1.0)
        XCTAssertEqual(kept.count, 5, "readable footprints keep every corner")
    }

    func testDecimatedPolylineKeepsSharpCorners() {
        // Sparse zigzag wider than R keeps its corners.
        let pts: [SDL_FPoint] = [
            fpoint(0, 0), fpoint(10, 0), fpoint(10, 10), fpoint(20, 10),
        ]
        let kept = BlockLOD.decimatedPolyline(pts, pixelsPerUnit: 1.0)
        XCTAssertEqual(kept.count, 4)
    }

    func testTessellateSkipsSubPixelHatch() {
        // Hatch lines at 0.1px spacing vanish; readable spacing survives.
        func hatchInput(spacing: Double) -> TessInput {
            TessInput(
                type: .lines,
                points: [fpoint(0, 0), fpoint(100, 0), fpoint(100, 100)],
                rects: [], corners: [],
                color: (255, 255, 255, 255),
                lineWeight: 0.0, geomWidth: 0.0,
                entityIndex: 1,
                isHatchLine: true, hatchSpacing: spacing)
        }
        let region = (minX: -1000.0, minY: -1000.0, maxX: 1000.0, maxY: 1000.0)
        let dense = CADVertexBufferBuilder.tessellate(
            [hatchInput(spacing: 10.0)],
            cameraZoom: 0.01, pixelScale: 1.0,
            antiAliasLines: false, hairlineQuads: false,
            region: region, mutationGen: 0)
        XCTAssertEqual(dense?.vertexCount, 0, "0.1px hatch spacing must emit nothing")
        XCTAssertEqual(dense?.hatchVerts, 0)
        let readable = CADVertexBufferBuilder.tessellate(
            [hatchInput(spacing: 10.0)],
            cameraZoom: 1.0, pixelScale: 1.0,
            antiAliasLines: false, hairlineQuads: false,
            region: region, mutationGen: 0)
        XCTAssertGreaterThan(readable?.vertexCount ?? 0, 0)
        XCTAssertGreaterThan(readable?.hatchVerts ?? 0, 0)
    }

    func testTessellateDecimatesDensePolyline() {
        var pts: [SDL_FPoint] = []
        for i in 0...200 {
            pts.append(fpoint(Double(i) * 0.005, sin(Double(i) * 0.2) * 0.005))
        }
        let input = TessInput(
            type: .lines, points: pts, rects: [], corners: [],
            color: (255, 255, 255, 255),
            lineWeight: 0.0, geomWidth: 0.0, entityIndex: 1)
        let region = (minX: -1000.0, minY: -1000.0, maxX: 1000.0, maxY: 1000.0)
        let result = CADVertexBufferBuilder.tessellate(
            [input],
            cameraZoom: 1.0, pixelScale: 1.0,
            antiAliasLines: false, hairlineQuads: false,
            region: region, mutationGen: 0)
        XCTAssertLessThan(result?.vertexCount ?? Int.max, pts.count * 2)
        XCTAssertGreaterThan(result?.vertexCount ?? 0, 0, "endpoints always survive")
    }

    func testTessellateClampsSubPixelLineToOnePixel() {
        // A 0.01-world-unit segment at 0.01 zoom is 0.0001px: emitted as-is
        // it loses the GPU rasterization lottery most of the time, leaving
        // sparse speckle where AutoCAD draws every entity. Clamped to 1px
        // (100 world units here) centered on the segment midpoint.
        let input = TessInput(
            type: .line, points: [fpoint(0, 0), fpoint(0.01, 0)], rects: [], corners: [],
            color: (255, 255, 255, 255),
            lineWeight: 0.0, geomWidth: 0.0, entityIndex: 1)
        let region = (minX: -100000.0, minY: -100000.0, maxX: 100000.0, maxY: 100000.0)
        let result = CADVertexBufferBuilder.tessellate(
            [input],
            cameraZoom: 0.01, pixelScale: 1.0,
            antiAliasLines: false, hairlineQuads: false,
            region: region, mutationGen: 0)
        XCTAssertEqual(result?.vertexCount, 2, "clamp moves verts, never adds them")
        let xs = (result?.vertices ?? []).map { Double($0.x) }
        XCTAssertEqual((xs.max() ?? 0) - (xs.min() ?? 0), 100.0, accuracy: 0.5)
        XCTAssertEqual(((xs.max() ?? 0) + (xs.min() ?? 0)) * 0.5, 0.005, accuracy: 0.5)
    }

    func testTessellateClampsZeroLengthLineToOnePixelDot() {
        // Degenerate segments have no direction: extend along +x from the point.
        let input = TessInput(
            type: .line, points: [fpoint(5, 5), fpoint(5, 5)], rects: [], corners: [],
            color: (255, 255, 255, 255),
            lineWeight: 0.0, geomWidth: 0.0, entityIndex: 1)
        let region = (minX: -100000.0, minY: -100000.0, maxX: 100000.0, maxY: 100000.0)
        let result = CADVertexBufferBuilder.tessellate(
            [input],
            cameraZoom: 0.01, pixelScale: 1.0,
            antiAliasLines: false, hairlineQuads: false,
            region: region, mutationGen: 0)
        XCTAssertEqual(result?.vertexCount, 2)
        let xs = (result?.vertices ?? []).map { Double($0.x) }
        let ys = (result?.vertices ?? []).map { Double($0.y) }
        XCTAssertEqual((xs.max() ?? 0) - (xs.min() ?? 0), 100.0, accuracy: 0.5)
        XCTAssertEqual(((xs.max() ?? 0) + (xs.min() ?? 0)) * 0.5, 5.0, accuracy: 0.5)
        XCTAssertEqual((ys.max() ?? 0) - (ys.min() ?? 0), 0.0, accuracy: 1e-6)
    }

    func testTessellateLeavesReadableLinesAlone() {
        // A 1000-world-unit segment at zoom 1 is 1000px: no clamp applies.
        let input = TessInput(
            type: .line, points: [fpoint(0, 0), fpoint(1000, 0)], rects: [], corners: [],
            color: (255, 255, 255, 255),
            lineWeight: 0.0, geomWidth: 0.0, entityIndex: 1)
        let region = (minX: -100000.0, minY: -100000.0, maxX: 100000.0, maxY: 100000.0)
        let result = CADVertexBufferBuilder.tessellate(
            [input],
            cameraZoom: 1.0, pixelScale: 1.0,
            antiAliasLines: false, hairlineQuads: false,
            region: region, mutationGen: 0)
        XCTAssertEqual(result?.vertexCount, 2)
        let xs = (result?.vertices ?? []).map { Double($0.x) }
        XCTAssertEqual((xs.max() ?? 0) - (xs.min() ?? 0), 1000.0, accuracy: 1e-3)
    }

    private func textSnapshot() -> CADDocumentSnapshot {
        let layerID = UUID()
        let layer = Layer(name: "NOTES")
        var ent = CADEntity(
            layerID: layerID, blockID: nil, localGeometry: nil,
            transform: .identity, drawOrder: 1)
        ent.xdata["dxf.text"] = .string("HELLO")
        ent.xdata["dxf.textHeight"] = .double(2.5)
        return CADDocumentSnapshot(
            layers: [layerID: layer],
            blocks: [:],
            entities: [ent.handle: ent],
            constraints: [:],
            solvedTransforms: [:],
            activeLayerID: layerID,
            unit: .millimeter,
            textStyleFonts: [:])
    }

    private func lodContext(designZoom: Double) -> CurveScreenTessellationContext {
        CurveScreenTessellationContext(
            pixelsPerUnit: designZoom,
            band: CurveScreenTessellation.zoomBand(for: designZoom),
            designZoom: designZoom)
    }

    func testTinyTextSolidifiesToBlock() async {
        let snapshot = textSnapshot()
        // 2.5-unit text at 0.02 design zoom = 0.05px: one solid block, no glyphs.
        let tiny = await CADRendererBridge.computeSpecs(
            fromSnapshot: snapshot, simplifyComplexBlocks: false,
            curveTessellation: lodContext(designZoom: 0.02))
        let specs = tiny.flatMap(\.specs)
        XCTAssertEqual(specs.count, 1, "sub-legible text must emit exactly one solid block")
        guard let block = specs.first else { return }
        XCTAssertEqual(block.type, .fillRect, "the block rides the triangle pipeline")
        XCTAssertEqual(block.corners.count, 4)
        XCTAssertTrue(tiny.flatMap(\.textSprites).isEmpty, "solidified text must emit no sprites")
        // >=1px clamp at live 0.02 ppu: the block spans ~50 world units.
        let xs = block.corners.map { Double($0.x) }
        let ys = block.corners.map { Double($0.y) }
        XCTAssertEqual(xs.max()! - xs.min()!, 50.0, accuracy: 0.5)
        XCTAssertEqual(ys.max()! - ys.min()!, 50.0, accuracy: 0.5)
    }

    func testSolidBlockLegibilityBoundary() async {
        let snapshot = textSnapshot()
        // 2.5 units at 1.5 design zoom = 3.75px: still a lone block.
        let far = await CADRendererBridge.computeSpecs(
            fromSnapshot: snapshot, simplifyComplexBlocks: false,
            curveTessellation: lodContext(designZoom: 1.5))
        let farSpecs = far.flatMap(\.specs)
        XCTAssertEqual(farSpecs.count, 1)
        XCTAssertTrue(far.flatMap(\.textSprites).isEmpty)
        // 2.5 units at 2.0 design zoom = 5px: legible output, not a lone block.
        let near = await CADRendererBridge.computeSpecs(
            fromSnapshot: snapshot, simplifyComplexBlocks: false,
            curveTessellation: lodContext(designZoom: 2.0))
        let nearSpecs = near.flatMap(\.specs)
        let nearSprites = near.flatMap(\.textSprites)
        XCTAssertFalse(
            nearSpecs.count == 1 && nearSprites.isEmpty && nearSpecs.first?.type == .fillRect,
            "legible text must not collapse to a lone block (got \(nearSpecs.count) specs, \(nearSprites.count) sprites)")
        XCTAssertGreaterThan(
            nearSpecs.count + nearSprites.count, 0,
            "legible text must emit glyphs or sprites")
    }

    func testBlockEmbeddedTextSolidifies() async {
        let layerID = UUID()
        let layer = Layer(name: "NOTES")
        let block = CADBlock(
            name: "T",
            geometry: [.text(position: .zero, text: "HI", height: 2.5,
                              rotation: 0, style: nil, alignH: 0, alignV: 0,
                              mtextWidth: nil, color: nil)])
        let ent = CADEntity(
            layerID: layerID, blockID: block.handle, localGeometry: nil,
            transform: .identity, drawOrder: 1)
        let snapshot = CADDocumentSnapshot(
            layers: [layerID: layer],
            blocks: [block.handle: block],
            entities: [ent.handle: ent],
            constraints: [:],
            solvedTransforms: [:],
            activeLayerID: layerID,
            unit: .millimeter,
            textStyleFonts: [:])
        // 2.5-unit block text at 0.02 design zoom: one solid block, no glyphs.
        let tiny = await CADRendererBridge.computeSpecs(
            fromSnapshot: snapshot, simplifyComplexBlocks: false,
            curveTessellation: lodContext(designZoom: 0.02))
        let specs = tiny.flatMap(\.specs)
        XCTAssertEqual(specs.count, 1, "block-embedded far text must emit one block")
        XCTAssertEqual(specs.first?.type, .fillRect)
        XCTAssertEqual(specs.first?.corners.count, 4)
        XCTAssertTrue(tiny.flatMap(\.textSprites).isEmpty)
    }

    func testTTFTextDefersSolidToApply() async throws {
        // TTF-routed text must NOT solidify in computeSpecs (its metrics
        // live in the TTF layout path); it flows through as a sprite spec
        // and applySpecs turns it into a block with exact metrics.
        try XCTSkipIf(
            CADFontManager.getTTFEquivalent(filename: "arial.ttf") == nil,
            "arial.ttf not resolvable in this environment")
        let layerID = UUID()
        let layer = Layer(name: "NOTES")
        var ent = CADEntity(
            layerID: layerID, blockID: nil, localGeometry: nil,
            transform: .identity, drawOrder: 1)
        ent.xdata["dxf.text"] = .string("HELLO")
        ent.xdata["dxf.textHeight"] = .double(2.5)
        ent.xdata["dxf.textStyle"] = .string("Standard")
        let snapshot = CADDocumentSnapshot(
            layers: [layerID: layer],
            blocks: [:],
            entities: [ent.handle: ent],
            constraints: [:],
            solvedTransforms: [:],
            activeLayerID: layerID,
            unit: .millimeter,
            textStyleFonts: ["Standard": "arial.ttf"])
        let far = await CADRendererBridge.computeSpecs(
            fromSnapshot: snapshot, simplifyComplexBlocks: false,
            curveTessellation: lodContext(designZoom: 0.02))
        XCTAssertTrue(
            far.flatMap(\.specs).isEmpty,
            "TTF far text must not emit a worker-side block")
        XCTAssertEqual(
            far.flatMap(\.textSprites).count, 1,
            "TTF far text must defer as one sprite spec for apply-time solidification")
    }

    func testReadableTextSurvivesRegenCull() async {
        let snapshot = textSnapshot()
        // Same text at 100x design zoom = 250px: full output (control arm —
        // proves the fixture vectorizes when legible).
        let big = await CADRendererBridge.computeSpecs(
            fromSnapshot: snapshot, simplifyComplexBlocks: false,
            curveTessellation: lodContext(designZoom: 100.0))
        let specCount = big.flatMap(\.specs).count
        let spriteCount = big.flatMap(\.textSprites).count
        XCTAssertGreaterThan(
            specCount + spriteCount, 0,
            "legible text must emit specs or sprites (got \(specCount) specs, \(spriteCount) sprites)")
    }

    // MARK: TextLOD decision

    func testShouldSolidifyBoundary() {
        XCTAssertFalse(
            TextLOD.shouldSolidify(worldHeight: 4.0, designZoom: 1.0),
            "4px is the flip point (strict <)")
        XCTAssertTrue(TextLOD.shouldSolidify(worldHeight: 3.999, designZoom: 1.0))
        XCTAssertFalse(TextLOD.shouldSolidify(worldHeight: 2.5, designZoom: 0.0))
        XCTAssertFalse(TextLOD.shouldSolidify(worldHeight: -1.0, designZoom: 1.0))
        XCTAssertFalse(TextLOD.shouldSolidify(worldHeight: .nan, designZoom: 1.0))
        XCTAssertFalse(TextLOD.shouldSolidify(worldHeight: 2.5, designZoom: .infinity))
        XCTAssertFalse(TextLOD.shouldSolidify(worldHeight: 2.5, designZoom: 1.0, thresholdPx: 0.0))
    }

    // MARK: TextLOD flip boundary

    func testFlipBoundaryMatchesBruteForce() {
        let heights = [0.25, 1.0, 2.0, 3.999, 4.0, 7.5, 40.0]
        let appliedZoom = 1.0
        var boundary = TextLOD.FlipBoundary()
        for height in heights {
            boundary.record(
                worldHeight: height,
                drewSolid: TextLOD.shouldSolidify(
                    worldHeight: height, designZoom: appliedZoom))
        }
        for newZoom in [0.01, 0.1, 0.5, 0.99, 1.0, 1.01, 2.0, 16.0, 100.0] {
            let bruteForce = heights.contains {
                TextLOD.shouldSolidify(worldHeight: $0, designZoom: appliedZoom)
                    != TextLOD.shouldSolidify(worldHeight: $0, designZoom: newZoom)
            }
            XCTAssertEqual(
                boundary.wouldFlip(atDesignZoom: newZoom), bruteForce,
                "boundary must match per-height flip scan at zoom \(newZoom)")
        }
    }

    func testFlipBoundaryOneSidedCases() {
        // All legible: zooming in can never flip, zooming out can.
        var legibleOnly = TextLOD.FlipBoundary()
        legibleOnly.record(worldHeight: 8.0, drewSolid: false)
        XCTAssertFalse(legibleOnly.wouldFlip(atDesignZoom: 100.0))
        XCTAssertTrue(legibleOnly.wouldFlip(atDesignZoom: 0.25))
        // All solid: zooming out can never flip, zooming in can.
        var solidOnly = TextLOD.FlipBoundary()
        solidOnly.record(worldHeight: 2.0, drewSolid: true)
        XCTAssertFalse(solidOnly.wouldFlip(atDesignZoom: 0.01))
        XCTAssertTrue(solidOnly.wouldFlip(atDesignZoom: 2.0),
                      "exactly 4px is legible (strict <), so equality flips")
        // No text at all never flips; degenerate heights are ignored.
        var empty = TextLOD.FlipBoundary()
        empty.record(worldHeight: 0, drewSolid: true)
        empty.record(worldHeight: .nan, drewSolid: false)
        empty.record(worldHeight: -3, drewSolid: true)
        XCTAssertFalse(empty.wouldFlip(atDesignZoom: 0.001))
        XCTAssertFalse(empty.wouldFlip(atDesignZoom: 1000.0))
        XCTAssertFalse(empty.wouldFlip(atDesignZoom: 0))
        XCTAssertFalse(empty.wouldFlip(atDesignZoom: .nan))
    }

    func testFlipBoundaryMergeKeepsExtremes() {
        let shxHalf = TextLOD.FlipBoundary(
            largestSolidHeight: 1.0, smallestLegibleHeight: 20.0)
        let ttfHalf = TextLOD.FlipBoundary(
            largestSolidHeight: 3.0, smallestLegibleHeight: 9.0)
        let merged = shxHalf.merged(with: ttfHalf)
        XCTAssertEqual(merged.largestSolidHeight, 3.0)
        XCTAssertEqual(merged.smallestLegibleHeight, 9.0)
        let mergedReverse = ttfHalf.merged(with: shxHalf)
        XCTAssertEqual(merged, mergedReverse)
    }

    // MARK: Zoom-band gates

    func testBlockBandGateIgnoresTextOnlyCensus() {
        let bridge = CADRendererBridge()
        bridge.lastContentCensus = BlockLOD.ContentCensus(textEntities: 10)
        bridge.appliedBlockLODBand = CurveScreenTessellation.zoomBand(for: 1.0)
        XCTAssertNil(
            bridge.desiredBlockLODBand(pixelsPerUnit: 64.0, autoEnabled: true),
            "text alone must not arm the block collapse gate")
    }

    func testTextBandGateFiresOnlyOnProvenFlip() {
        let bridge = CADRendererBridge()
        // Applied at band 0 (designZoom 2): heights 0.5 (solid, 1px) and 10
        // (legible, 20px). Band 1 designZoom is 4: still solid/legible.
        bridge.appliedTextBand = CurveScreenTessellation.zoomBand(for: 1.0)
        var boundary = TextLOD.FlipBoundary()
        boundary.record(worldHeight: 0.5, drewSolid: true)
        boundary.record(worldHeight: 10.0, drewSolid: false)
        bridge.appliedTextFlipBoundary = boundary
        XCTAssertNil(bridge.desiredTextBand(pixelsPerUnit: 2.0),
                     "band 1 flips neither boundary height")
        // Band 2 designZoom is 8: height 0.5 reaches exactly 4px (legible).
        XCTAssertEqual(bridge.desiredTextBand(pixelsPerUnit: 4.0), 2)
        // In-flight coverage silences the gate.
        bridge.textBandInFlight = 2
        XCTAssertNil(bridge.desiredTextBand(pixelsPerUnit: 4.0))
        bridge.textBandInFlight = nil
        // Far zoom-out flips the legible side solid.
        XCTAssertNotNil(bridge.desiredTextBand(pixelsPerUnit: 0.01))
        // Degenerate zooms never fire.
        XCTAssertNil(bridge.desiredTextBand(pixelsPerUnit: 0))
        XCTAssertNil(bridge.desiredTextBand(pixelsPerUnit: .nan))
        XCTAssertNil(bridge.desiredTextBand(pixelsPerUnit: .infinity))
    }

    func testSpecChunkSplitWeightsText() {
        // Housing-plan shape: count-proportional splitting strands all
        // 1,174 texts on one of 16 chunks; the weighted split must not.
        let split = CADRendererBridge.specChunkCounts(
            visibleCount: 9992, textCount: 1174, totalChunks: 16)
        XCTAssertGreaterThanOrEqual(split.text, 4)
        XCTAssertGreaterThanOrEqual(split.geometry, 8)
        // Empty sides take no chunks; the other side still gets work.
        let textOnly = CADRendererBridge.specChunkCounts(
            visibleCount: 0, textCount: 10, totalChunks: 4)
        XCTAssertEqual(textOnly.geometry, 0)
        XCTAssertEqual(textOnly.text, 4)
        let geometryOnly = CADRendererBridge.specChunkCounts(
            visibleCount: 10, textCount: 0, totalChunks: 4)
        XCTAssertEqual(geometryOnly.geometry, 4)
        XCTAssertEqual(geometryOnly.text, 0)
    }

    func testTextBandGateQuietBeforeFirstApply() {
        let bridge = CADRendererBridge()
        XCTAssertNil(bridge.desiredTextBand(pixelsPerUnit: 100.0),
                     "no applied boundary yet; first regen arrives by generation")
    }

    // MARK: TextLOD bounds (legacy tier, font: nil)

    private func legacyBounds(
        _ text: String, height: Double = 2.0,
        alignH: Int = 0, alignV: Int = 0,
        maxWidth: Double? = nil, fitWidth: Double? = nil,
        lineSpacing: Double = 1.0, vertical: Bool = false
    ) -> (minX: Double, maxX: Double, minY: Double, maxY: Double)? {
        TextLOD.solidLocalBounds(
            text: text, height: height, widthFactor: 1.0,
            alignH: alignH, alignV: alignV, maxWidth: maxWidth, fitWidth: fitWidth,
            font: nil, lineSpacingFactor: lineSpacing, vertical: vertical)
    }

    func testSolidBoundsAlignments() {
        // "AB" at h=2: legacy width 0.6*2*2 = 2.4, baseline box y in (-2, 0).
        let left = legacyBounds("AB")!
        XCTAssertEqual(left.minX, 0, accuracy: 1e-9)
        XCTAssertEqual(left.maxX, 2.4, accuracy: 1e-9)
        XCTAssertEqual(left.minY, -2, accuracy: 1e-9)
        XCTAssertEqual(left.maxY, 0, accuracy: 1e-9)
        let center = legacyBounds("AB", alignH: 1)!
        XCTAssertEqual(center.minX, -1.2, accuracy: 1e-9)
        XCTAssertEqual(center.maxX, 1.2, accuracy: 1e-9)
        let right = legacyBounds("AB", alignH: 2)!
        XCTAssertEqual(right.minX, -2.4, accuracy: 1e-9)
        XCTAssertEqual(right.maxX, 0, accuracy: 1e-9)
        let middle = legacyBounds("AB", alignV: 2)!
        XCTAssertEqual(middle.minY, -1, accuracy: 1e-9)
        XCTAssertEqual(middle.maxY, 1, accuracy: 1e-9)
        let top = legacyBounds("AB", alignV: 3)!
        XCTAssertEqual(top.minY, 0, accuracy: 1e-9)
        XCTAssertEqual(top.maxY, 2, accuracy: 1e-9)
    }

    func testSolidBoundsMultilineAndSpacing() {
        // Three lines at h=1: pitch 1.666, top baseline at 0.
        let three = legacyBounds("A\nB\nC", height: 1.0)!
        XCTAssertEqual(three.minY, -(2 * 1.666 + 1), accuracy: 1e-9)
        XCTAssertEqual(three.maxY, 0, accuracy: 1e-9)
        // Double spacing doubles the pitch.
        let spaced = legacyBounds("A\nB\nC", height: 1.0, lineSpacing: 2.0)!
        XCTAssertEqual(spaced.minY, -(2 * 3.332 + 1), accuracy: 1e-9)
    }

    func testSolidBoundsFitAndMText() {
        // Fit spans the width; Aligned also scales cap height by span/advance
        // (legacy advance 2.4 here, so hEff = 2*10/2.4).
        let fit = legacyBounds("AB", alignH: 5, fitWidth: 10.0)!
        XCTAssertEqual(fit.minX, 0, accuracy: 1e-9)
        XCTAssertEqual(fit.maxX, 10.0, accuracy: 1e-9)
        XCTAssertEqual(fit.minY, -2, accuracy: 1e-9)
        let aligned = legacyBounds("AB", alignH: 3, fitWidth: 10.0)!
        XCTAssertEqual(aligned.maxX, 10.0, accuracy: 1e-9)
        XCTAssertEqual(aligned.maxY - aligned.minY, 2 * 10.0 / 2.4, accuracy: 1e-9)
        // MTEXT hugs the widest wrapped line, not the reference rectangle:
        // "HELLO" at h=2 is 0.6*2*5 = 6 wide inside a 100-wide rect.
        let mtext = legacyBounds("HELLO", height: 2.0, maxWidth: 100.0)!
        XCTAssertEqual(mtext.maxX - mtext.minX, 6.0, accuracy: 1e-9)
        // A single overlong word stays one overflowing line (word wrap,
        // not a ceil estimate): 100 chars in a 10-wide rect is 1 line.
        let longWord = legacyBounds(String(repeating: "A", count: 100), height: 1.0, maxWidth: 10.0)!
        XCTAssertEqual(longWord.minY, -1.0, accuracy: 1e-9)
        XCTAssertEqual(longWord.maxX - longWord.minX, 60.0, accuracy: 1e-9)
        // Multi-word wrap: three 4-char words fit a 10-wide rect at h=1
        // (8.4 with spaces), the fourth wraps: 2 lines, widest 8.4.
        let wrapped = legacyBounds("AAAA AAAA AAAA AAAA", height: 1.0, maxWidth: 10.0)!
        XCTAssertEqual(wrapped.minY, -(1.666 + 1), accuracy: 1e-9)
        XCTAssertEqual(wrapped.maxX - wrapped.minX, 8.4, accuracy: 1e-9)
    }

    func testSolidBoundsVertical() {
        // Two columns, two rows at h=2: wide 3.6, tall 4 — a column, not a bar.
        let v = legacyBounds("AB\nC", height: 2.0, vertical: true)!
        XCTAssertEqual(v.maxX - v.minX, 3.6, accuracy: 1e-9)
        XCTAssertEqual(v.minY, -4, accuracy: 1e-9)
        XCTAssertEqual(v.maxY, 0, accuracy: 1e-9)
    }

    func testSolidBoundsFontAdvanceTier() throws {
        let font = try loadIsocpFixture()
        let h = 2.5
        let adv = font.measuredAdvanceWidth("HELLO", height: h, widthFactor: 1.0)
        XCTAssertGreaterThan(adv, 0)
        let b = TextLOD.solidLocalBounds(
            text: "HELLO", height: h, widthFactor: 1.0,
            alignH: 0, alignV: 0, maxWidth: nil, fitWidth: nil,
            font: font, lineSpacingFactor: 1.0, vertical: false)!
        XCTAssertEqual(b.maxX - b.minX, adv, accuracy: 1e-9)
        XCTAssertNotEqual(
            b.maxX - b.minX, 0.6 * h * Double("HELLO".count), accuracy: 1e-6,
            "the SHX tier must differ from the legacy estimate for a real face")
    }

    // MARK: TextLOD corners and spec

    func testSolidCornersRotationAndShear() {
        let bounds = (minX: 0.0, maxX: 10.0, minY: 0.0, maxY: 5.0)
        // 90 degrees maps (x, y) -> (-y, x).
        let rotated = TextLOD.solidCorners(
            bounds: bounds, origin: .zero, rotation: .pi / 2,
            obliqueAngle: 0, minWorld: 0, renderOrigin: .zero)
        let mapped: [(Double, Double)] = rotated.map { (Double($0.x), Double($0.y)) }
        let pts = mapped.sorted(by: { a, b in
            if a.0 != b.0 { return a.0 < b.0 }
            return a.1 < b.1
        })
        XCTAssertEqual(pts.count, 4)
        XCTAssertEqual(pts[0].0, -5, accuracy: 1e-6)
        XCTAssertEqual(pts[0].1, 0, accuracy: 1e-6)
        XCTAssertEqual(pts[3].0, 0, accuracy: 1e-6)
        XCTAssertEqual(pts[3].1, 10, accuracy: 1e-6)
        // 45-degree oblique shears x by -y (matches renderText).
        let sheared = TextLOD.solidCorners(
            bounds: bounds, origin: .zero, rotation: 0,
            obliqueAngle: 45, minWorld: 0, renderOrigin: .zero)
        XCTAssertEqual(sheared.count, 4)
        XCTAssertEqual(Double(sheared[2].x), 10 - 5, accuracy: 1e-6)
        XCTAssertEqual(Double(sheared[2].y), 5, accuracy: 1e-6)
    }

    func testSolidCornersClamp() {
        let tiny = TextLOD.solidCorners(
            bounds: (minX: 0, maxX: 0.1, minY: 0, maxY: 0.1),
            origin: .zero, rotation: 0, obliqueAngle: 0,
            minWorld: 1.0, renderOrigin: .zero)
        let xs = tiny.map { Double($0.x) }, ys = tiny.map { Double($0.y) }
        XCTAssertEqual(xs.max()! - xs.min()!, 1.0, accuracy: 1e-6)
        XCTAssertEqual(ys.max()! - ys.min()!, 1.0, accuracy: 1e-6)
        XCTAssertEqual((xs.min()! + xs.max()!) / 2, 0.05, accuracy: 1e-6,
                       "clamp expansion stays centered")
    }

    func testSolidSpecDegenerate() {
        XCTAssertNil(TextLOD.solidSpec(
            text: "", height: 2.5, widthFactor: 1, alignH: 0, alignV: 0,
            maxWidth: nil, fitWidth: nil, fontFile: "simplex.shx",
            lineSpacingFactor: 1, vertical: false, obliqueAngle: 0,
            origin: .zero, rotation: 0, minWorld: 0, renderOrigin: .zero,
            z: 0, color: (255, 255, 255, 255), isTrueColor: false))
        XCTAssertNil(TextLOD.solidSpec(
            text: "A", height: 0, widthFactor: 1, alignH: 0, alignV: 0,
            maxWidth: nil, fitWidth: nil, fontFile: "simplex.shx",
            lineSpacingFactor: 1, vertical: false, obliqueAngle: 0,
            origin: .zero, rotation: 0, minWorld: 0, renderOrigin: .zero,
            z: 0, color: (255, 255, 255, 255), isTrueColor: false))
    }

    func testSolidSpecTTFTierNeedsNoFont() {
        // A TTF face never resolves to SHX (no filesystem access): the
        // legacy tier still yields a block.
        let spec = TextLOD.solidSpec(
            text: "AB", height: 2.0, widthFactor: 1, alignH: 0, alignV: 0,
            maxWidth: nil, fitWidth: nil, fontFile: "arial.ttf",
            lineSpacingFactor: 1, vertical: false, obliqueAngle: 0,
            origin: .zero, rotation: 0, minWorld: 0, renderOrigin: .zero,
            z: 7, color: (10, 20, 30, 255), isTrueColor: false)
        XCTAssertNotNil(spec)
        XCTAssertEqual(spec?.type, .fillRect)
        XCTAssertEqual(spec?.corners.count, 4)
        XCTAssertEqual(spec?.z, 7)
        XCTAssertEqual(spec?.corners.first?.x ?? -1, 0, accuracy: 1e-6)
        XCTAssertEqual(spec?.corners.first?.y ?? 1, -2, accuracy: 1e-6,
                       "legacy box starts at (0, -height) for left/baseline")
    }

    private func loadIsocpFixture() throws -> SHXShapeFont {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while dir.path != "/" {
            let candidate = dir.appendingPathComponent("Fonts/isocp.shx")
            if FileManager.default.fileExists(atPath: candidate.path) {
                let font = try SHXShapeFont(url: candidate)
                XCTAssertTrue(font.isUsable)
                return font
            }
            dir = dir.deletingLastPathComponent()
        }
        throw NSError(domain: "BlockLODTests", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Fonts/isocp.shx not found"])
    }

    // MARK: Formatted (bracket-coded) MTEXT

    private func formattedTextSnapshot() throws -> CADDocumentSnapshot {
        let layerID = UUID()
        let layer = Layer(name: "NOTES")
        // Title run at 2x height: the union must use per-run heights, not
        // the nominal 2.5 pitch.
        let ft = FormattedText(
            styleName: nil, defaultFont: "simplex.shx", defaultHeight: 2.5,
            defaultColor: .white,
            paragraphs: [
                FormattedParagraph(
                    alignment: 0,
                    runs: [FormattedTextRun(text: "TITLE", height: 5.0)]),
                FormattedParagraph(
                    alignment: 0,
                    runs: [FormattedTextRun(text: "body text here")]),
            ])
        var ent = CADEntity(
            layerID: layerID, blockID: nil, localGeometry: nil,
            transform: .identity, drawOrder: 1)
        ent.xdata["dxf.text"] = .string("TITLE\nbody text here")
        ent.xdata["dxf.textHeight"] = .double(2.5)
        ent.xdata["dxf.textHeightOverride"] = .int(1)
        ent.xdata["dxf.textEntityType"] = .string("MTEXT")
        ent.xdata["dxf.textStyle"] = .string("Standard")
        ent.xdata["dxf.mtextWidth"] = .double(50.0)
        ent.xdata["dxf.formattedText"] = .string(
            String(data: try JSONEncoder().encode(ft), encoding: .utf8)!)
        return CADDocumentSnapshot(
            layers: [layerID: layer],
            blocks: [:],
            entities: [ent.handle: ent],
            constraints: [:],
            solvedTransforms: [:],
            activeLayerID: layerID,
            unit: .millimeter,
            textStyleFonts: [:])
    }

    func testFormattedTitleBlockMatchesLayout() async throws {
        let snapshot = try formattedTextSnapshot()
        // 2.5-unit nominal at 1.0 design zoom: solid, unclamped (minWorld 1).
        let far = await CADRendererBridge.computeSpecs(
            fromSnapshot: snapshot, simplifyComplexBlocks: false,
            curveTessellation: lodContext(designZoom: 1.0))
        let specs = far.flatMap(\.specs)
        XCTAssertEqual(specs.count, 1, "formatted far text must emit one block")
        XCTAssertEqual(specs.first?.type, .fillRect)
        XCTAssertTrue(far.flatMap(\.textSprites).isEmpty)
        let corners = specs.first?.corners ?? []
        XCTAssertEqual(corners.count, 4)
        let xs = corners.map { Double($0.x) }
        let ys = corners.map { Double($0.y) }
        // Title line (h=5) advances the second line by 5*5/3; content is
        // 8.333 + 2.5 tall, baseline-anchored at 0. The plain-text estimate
        // would stop at -6.7.
        XCTAssertEqual(ys.min()!, -(5.0 * 5.0 / 3.0 + 2.5), accuracy: 0.05)
        XCTAssertEqual(ys.max()!, 0, accuracy: 1e-3)
        // Left-aligned, no indents: starts at the insertion point.
        XCTAssertEqual(xs.min()!, 0, accuracy: 1e-3)
        let simplex = try loadFontFixture("simplex.shx")
        let titleAdv = simplex.measuredAdvanceWidth("TITLE", height: 5.0, widthFactor: 1.0)
        let bodyAdv = simplex.measuredAdvanceWidth(
            "body text here", height: 2.5, widthFactor: 1.0)
        XCTAssertGreaterThan(titleAdv, 0)
        XCTAssertGreaterThan(bodyAdv, 0)
        XCTAssertEqual(xs.max()!, max(titleAdv, bodyAdv), accuracy: 0.05)
    }

    func testFormattedSolidIndentsAreDrawingUnits() throws {
        // The LOD box must apply \p indents as drawing units scaled by
        // worldScale — not multiplied by the text height — or the
        // far-zoom block drifts from the glyph ink it stands in for.
        let font = try loadFontFixture("simplex.shx")
        func solidMinX(firstLineIndent: Double?, worldScale: Double) throws -> Double {
            let ft = FormattedText(
                styleName: nil, defaultFont: "simplex.shx", defaultHeight: 0.6,
                defaultColor: .white,
                paragraphs: [FormattedParagraph(
                    alignment: 0, firstLineIndent: firstLineIndent,
                    runs: [FormattedTextRun(text: "E-01")])])
            let spec = try XCTUnwrap(TextLOD.formattedSolidSpec(
                formatted: ft, worldScale: worldScale,
                defaultFontFile: "simplex.shx", styleFont: font,
                textStyleFonts: [:], entityWidthFactor: 1,
                entityAlignH: 0, entityAlignV: 2, maxWidth: nil,
                lineSpacingFactor: 1, lineSpacingStyle: 1,
                origin: Vector3(x: 100, y: 0, z: 0), rotation: 0,
                minWorld: 0, renderOrigin: .zero, z: 0,
                color: (255, 255, 255, 255), isTrueColor: false))
            return spec.corners.map { Double($0.x) }.min()!
        }
        for worldScale in [1.0, 2.0] {
            let base = try solidMinX(firstLineIndent: nil, worldScale: worldScale)
            let indented = try solidMinX(
                firstLineIndent: -0.63499, worldScale: worldScale)
            XCTAssertEqual(indented - base, -0.63499 * worldScale, accuracy: 0.02,
                "LOD box must shift by indent * worldScale at scale \(worldScale)")
        }
    }

    func testFormattedBlockCoversLegibleInk() async throws {
        let snapshot = try formattedTextSnapshot()
        let far = await CADRendererBridge.computeSpecs(
            fromSnapshot: snapshot, simplifyComplexBlocks: false,
            curveTessellation: lodContext(designZoom: 1.0))
        let blockBox = aabb(of: far.flatMap(\.specs).first?.corners ?? [])
        // Legible SHX vectorization at high zoom: the ground-truth ink.
        let near = await CADRendererBridge.computeSpecs(
            fromSnapshot: snapshot, simplifyComplexBlocks: false,
            curveTessellation: lodContext(designZoom: 100.0))
        XCTAssertTrue(near.flatMap(\.textSprites).isEmpty, "fixture must take the SHX path")
        var ink = near.flatMap(\.specs).flatMap { $0.points.map { (Double($0.x), Double($0.y)) } }
        ink += near.flatMap(\.specs).flatMap { $0.corners.map { (Double($0.x), Double($0.y)) } }
        XCTAssertGreaterThan(ink.count, 10, "legible text must vectorize")
        let inkMinX = ink.map(\.0).min()!
        let inkMaxX = ink.map(\.0).max()!
        let inkMinY = ink.map(\.1).min()!
        let inkMaxY = ink.map(\.1).max()!
        // Advance-based extents cover the cap box exactly; SHX ascenders
        // overshoot it by ~1/3 cap height (same accepted slop as the
        // background-mask estimate tier — this text's 'b/d/h' reach +0.83).
        XCTAssertLessThanOrEqual(blockBox.minX, inkMinX + 0.75)
        XCTAssertGreaterThanOrEqual(blockBox.maxX, inkMaxX - 0.75)
        XCTAssertLessThanOrEqual(blockBox.minY, inkMinY + 0.75)
        XCTAssertGreaterThanOrEqual(blockBox.maxY, inkMaxY - 1.0)
    }

    func testUnformattedMTEXTKeepsPlainBox() async throws {
        let layerID = UUID()
        let layer = Layer(name: "NOTES")
        var ent = CADEntity(
            layerID: layerID, blockID: nil, localGeometry: nil,
            transform: .identity, drawOrder: 1)
        ent.xdata["dxf.text"] = .string("HELLO")
        ent.xdata["dxf.textHeight"] = .double(2.5)
        ent.xdata["dxf.textEntityType"] = .string("MTEXT")
        ent.xdata["dxf.mtextWidth"] = .double(50.0)
        let snapshot = CADDocumentSnapshot(
            layers: [layerID: layer],
            blocks: [:],
            entities: [ent.handle: ent],
            constraints: [:],
            solvedTransforms: [:],
            activeLayerID: layerID,
            unit: .millimeter,
            textStyleFonts: [:])
        let far = await CADRendererBridge.computeSpecs(
            fromSnapshot: snapshot, simplifyComplexBlocks: false,
            curveTessellation: lodContext(designZoom: 1.0))
        let specs = far.flatMap(\.specs)
        XCTAssertEqual(specs.count, 1)
        let box = aabb(of: specs.first?.corners ?? [])
        // No formatted value: plain tier hugs the wrapped line extent
        // (simplex advance of "HELLO"), not the 50-wide reference rect.
        let simplex = try loadFontFixture("simplex.shx")
        let adv = simplex.measuredAdvanceWidth("HELLO", height: 2.5, widthFactor: 1.0)
        XCTAssertGreaterThan(adv, 0)
        XCTAssertEqual(box.maxX - box.minX, adv, accuracy: 0.05)
        XCTAssertEqual(box.maxY - box.minY, 2.5, accuracy: 0.5)
    }

    func testFormattedUnionCenterAndJustify() throws {
        let font = try loadIsocpFixture()
        func run(_ text: String, height: Double = 2.0) -> TextLOD.FormattedRunInput {
            TextLOD.FormattedRunInput(
                text: text, height: height, widthFactor: 1.0,
                tracking: 1.0, font: font, underline: false)
        }
        let advAB = font.measuredAdvanceWidth("AB", height: 2.0, widthFactor: 1.0)
        // Centered paragraph without a reference rect: symmetric on origin.
        let centered = TextLOD.formattedUnionBounds(
            paragraphs: [TextLOD.FormattedParagraphInput(
                alignment: 1, runs: [run("AB")])],
            defaultHeight: 2.0, entityAlignH: 0, entityAlignV: 0,
            maxWidth: nil, lineSpacingFactor: 1.0, lineSpacingStyle: 1)!
        XCTAssertEqual(centered.minX, -advAB / 2, accuracy: 1e-6)
        XCTAssertEqual(centered.maxX, advAB / 2, accuracy: 1e-6)
        // Justified paragraph spans the full reference width.
        let justified = TextLOD.formattedUnionBounds(
            paragraphs: [TextLOD.FormattedParagraphInput(
                alignment: 4, runs: [run("A B")])],
            defaultHeight: 2.0, entityAlignH: 0, entityAlignV: 0,
            maxWidth: 100.0, lineSpacingFactor: 1.0, lineSpacingStyle: 1)!
        XCTAssertEqual(justified.minX, 0, accuracy: 1e-6)
        XCTAssertEqual(justified.maxX, 100.0, accuracy: 1e-6)
    }

    func testFormattedUnionExactSpacing() throws {
        let font = try loadIsocpFixture()
        func para(_ text: String, _ height: Double) -> TextLOD.FormattedParagraphInput {
            TextLOD.FormattedParagraphInput(runs: [TextLOD.FormattedRunInput(
                text: text, height: height, widthFactor: 1.0,
                tracking: 1.0, font: font, underline: false)])
        }
        let pars = [para("A", 5.0), para("B", 2.5)]
        // At-least spacing follows the tall first line.
        let atLeast = TextLOD.formattedUnionBounds(
            paragraphs: pars, defaultHeight: 2.5,
            entityAlignH: 0, entityAlignV: 0,
            maxWidth: nil, lineSpacingFactor: 1.0, lineSpacingStyle: 1)!
        XCTAssertEqual(atLeast.minY, -(5.0 * 5.0 / 3.0 + 2.5), accuracy: 1e-6)
        // Exact spacing uses the default advance regardless of run height.
        let exact = TextLOD.formattedUnionBounds(
            paragraphs: pars, defaultHeight: 2.5,
            entityAlignH: 0, entityAlignV: 0,
            maxWidth: nil, lineSpacingFactor: 1.0, lineSpacingStyle: 2)!
        XCTAssertEqual(exact.minY, -(2.5 * 5.0 / 3.0 + 2.5), accuracy: 1e-6)
    }

    func testFormattedRunFontFallback() throws {
        let styleFont = try loadIsocpFixture()
        let spec = TextLOD.formattedSolidSpec(
            formatted: FormattedText(
                defaultFont: "simplex.shx", defaultHeight: 2.5,
                paragraphs: [FormattedParagraph(runs: [FormattedTextRun(
                    text: "HELLO", fontName: "missing-face.shx")])]),
            worldScale: 1.0,
            defaultFontFile: "simplex.shx",
            styleFont: styleFont,
            textStyleFonts: [:],
            entityWidthFactor: 1.0,
            entityAlignH: 0, entityAlignV: 0,
            maxWidth: nil,
            lineSpacingFactor: 1.0, lineSpacingStyle: 1,
            origin: .zero, rotation: 0,
            minWorld: 0, renderOrigin: .zero,
            z: 3, color: (255, 255, 255, 255), isTrueColor: false)
        XCTAssertNotNil(spec, "unresolvable run face must fall back to the style face")
        let adv = styleFont.measuredAdvanceWidth("HELLO", height: 2.5, widthFactor: 1.0)
        let box = aabb(of: spec?.corners ?? [])
        XCTAssertEqual(box.maxX - box.minX, adv, accuracy: 1e-6)
    }

    private func aabb(of corners: [SDL_FPoint]) -> (
        minX: Double, maxX: Double, minY: Double, maxY: Double
    ) {
        let xs = corners.map { Double($0.x) }
        let ys = corners.map { Double($0.y) }
        return (xs.min()!, xs.max()!, ys.min()!, ys.max()!)
    }

    private func loadFontFixture(_ name: String) throws -> SHXShapeFont {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while dir.path != "/" {
            let candidate = dir.appendingPathComponent("Fonts/\(name)")
            if FileManager.default.fileExists(atPath: candidate.path) {
                let font = try SHXShapeFont(url: candidate)
                XCTAssertTrue(font.isUsable)
                return font
            }
            dir = dir.deletingLastPathComponent()
        }
        throw NSError(domain: "BlockLODTests", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Fonts/\(name) not found"])
    }

    private func hairlineInput(points: [SDL_FPoint]) -> TessInput {
        TessInput(
            type: .lines, points: points, rects: [], corners: [],
            color: (255, 255, 255, 255),
            lineWeight: 0.0, geomWidth: 0.0, entityIndex: 1)
    }

    private var testRegion: (minX: Double, minY: Double, maxX: Double, maxY: Double) {
        (minX: -100000.0, minY: -100000.0, maxX: 100000.0, maxY: 100000.0)
    }

    func testHairlineBudgetBoundary() {
        let pts = [fpoint(0, 0), fpoint(10, 0), fpoint(10, 10)]
        let input = hairlineInput(points: pts)
        // Estimate is 3 pts * 6 = 18 verts.
        let under = CADVertexBufferBuilder.tessellate(
            [input], cameraZoom: 1.0, pixelScale: 1.0,
            antiAliasLines: false, hairlineQuads: true,
            region: testRegion, mutationGen: 0,
            hairlineBudgetOverride: 1000000)
        XCTAssertTrue(under?.batches.allSatisfy { $0.pipelineType == .triangle } ?? false,
                      "under budget, hairlines stay quads (batch unification preserved)")
        let over = CADVertexBufferBuilder.tessellate(
            [input], cameraZoom: 1.0, pixelScale: 1.0,
            antiAliasLines: false, hairlineQuads: true,
            region: testRegion, mutationGen: 0,
            hairlineBudgetOverride: 10)
        XCTAssertTrue(over?.batches.allSatisfy { $0.pipelineType == .line } ?? false,
                      "over budget, hairlines fall back to 1px line pairs")
        XCTAssertEqual(over?.vertexCount, 4, "one segment = one line pair")
    }

    func testWeightedLinesIgnoreHairlineBudget() {
        let input = TessInput(
            type: .lines, points: [fpoint(0, 0), fpoint(10, 0)], rects: [], corners: [],
            color: (255, 255, 255, 255),
            lineWeight: 0.5, geomWidth: 0.0, entityIndex: 1)
        let result = CADVertexBufferBuilder.tessellate(
            [input], cameraZoom: 1.0, pixelScale: 1.0,
            antiAliasLines: false, hairlineQuads: true,
            region: testRegion, mutationGen: 0,
            hairlineBudgetOverride: 1)
        XCTAssertTrue(result?.batches.allSatisfy { $0.pipelineType == .triangle } ?? false,
                      "weighted lines keep quads regardless of budget")
    }

    func testHardCapDropsTailAndFlags() {
        var inputs: [TessInput] = []
        for i in 0..<200 {
            inputs.append(hairlineInput(points: [fpoint(Double(i), 0), fpoint(Double(i) + 1, 0)]))
        }
        let capped = CADVertexBufferBuilder.tessellate(
            inputs, cameraZoom: 1.0, pixelScale: 1.0,
            antiAliasLines: false, hairlineQuads: false,
            region: testRegion, mutationGen: 0,
            maxTotalVertsOverride: 100)
        XCTAssertTrue(capped?.capped ?? false, "over-budget build must flag capped")
        XCTAssertLessThanOrEqual(capped?.vertexCount ?? Int.max, 102,
                                 "build stops near the cap instead of tessellating everything")
        let full = CADVertexBufferBuilder.tessellate(
            inputs, cameraZoom: 1.0, pixelScale: 1.0,
            antiAliasLines: false, hairlineQuads: false,
            region: testRegion, mutationGen: 0)
        XCTAssertFalse(full?.capped ?? true)
        XCTAssertEqual(full?.vertexCount, 400, "uncapped build emits every segment")
    }

    func testLAShapeFixture() {
        // 300 open dash-like snippets + one tiny closed parcel + one dense
        // open contour, as in los-angeles.dxf at deep zoom-out.
        var inputs: [TessInput] = []
        for i in 0..<300 {
            let x = Double(i) * 10.0
            inputs.append(hairlineInput(points: [fpoint(x, 0), fpoint(x + 0.1, 0)]))
        }
        inputs.append(hairlineInput(points: [
            fpoint(0, 0), fpoint(0.4, 0), fpoint(0.4, 0.4),
            fpoint(0, 0.4), fpoint(0, 0),
        ]))
        var dense: [SDL_FPoint] = []
        for i in 0...200 {
            dense.append(fpoint(Double(i) * 0.005, sin(Double(i) * 0.2) * 0.005))
        }
        inputs.append(hairlineInput(points: dense))
        let result = CADVertexBufferBuilder.tessellate(
            inputs, cameraZoom: 0.01, pixelScale: 1.0,
            antiAliasLines: false, hairlineQuads: false,
            region: testRegion, mutationGen: 0)
        // Dashes survive as 2 verts each (600); the closed parcel keeps
        // one dot segment (2); the dense contour decimates well below its
        // 400-vert undecimated size. Total must stay far below the naive
        // 300*2 + 8 + 400 = 1008.
        XCTAssertLessThan(result?.vertexCount ?? Int.max, 1008)
        XCTAssertGreaterThanOrEqual(result?.vertexCount ?? 0, 600)
        XCTAssertFalse(result?.capped ?? true)
    }

    func testScreenDiagonalPx() {
        let box = BoundingBox3D(
            min: Vector3(x: 0, y: 0, z: 0), max: Vector3(x: 3, y: 4, z: 0))
        XCTAssertEqual(BlockLOD.screenDiagonalPx(worldBox: box, pixelsPerUnit: 2.0), 10.0)
        XCTAssertNil(BlockLOD.screenDiagonalPx(worldBox: nil, pixelsPerUnit: 2.0))
    }

    // MARK: Visible-only box and representative color

    private func layersForFidelity() -> (
        layersByName: [String: Layer], shown: Layer, hidden: Layer
    ) {
        let shown = Layer(name: "A-FURN", color: ColorRGBA(r: 255, g: 0, b: 0, a: 255))
        let hidden = Layer(name: "CLEAR", isVisible: false)
        return (["A-FURN": shown, "CLEAR": hidden], shown, hidden)
    }

    func testVisibleBoundingBoxSkipsHiddenLayers() {
        let fix = layersForFidelity()
        let geometry: [CADPrimitive] = [
            .line(start: Vector3(x: 0, y: 0, z: 0), end: Vector3(x: 10, y: 0, z: 0), color: nil),
            .line(start: Vector3(x: 0, y: 0, z: 0), end: Vector3(x: 100, y: 0, z: 0), color: nil),
        ]
        let styles: [Int: CADPrimitiveStyle] = [
            0: CADPrimitiveStyle(layerName: "A-FURN"),
            1: CADPrimitiveStyle(layerName: "CLEAR"),
        ]
        let box = BlockLOD.visibleBoundingBox(
            geometry: geometry, styles: styles, layersByName: fix.layersByName)
        XCTAssertNotNil(box)
        XCTAssertEqual(box?.max.x ?? -1, 10.0, accuracy: 1e-9,
                       "hidden construction line must not inflate the box")
    }

    func testVisibleBoundingBoxNilWhenAllHidden() {
        let fix = layersForFidelity()
        let geometry: [CADPrimitive] = [
            .line(start: Vector3(x: 0, y: 0, z: 0), end: Vector3(x: 10, y: 0, z: 0), color: nil),
        ]
        let styles: [Int: CADPrimitiveStyle] = [0: CADPrimitiveStyle(layerName: "CLEAR")]
        XCTAssertNil(BlockLOD.visibleBoundingBox(
            geometry: geometry, styles: styles, layersByName: fix.layersByName))
    }

    func testRepresentativeColorPrefersInternalLayerOverLayerZero() {
        let fix = layersForFidelity()
        let entityColor = ColorRGBA.white
        let geometry: [CADPrimitive] = [
            .line(start: Vector3(x: 0, y: 0, z: 0), end: Vector3(x: 1, y: 0, z: 0), color: nil),
        ]
        let styles: [Int: CADPrimitiveStyle] = [0: CADPrimitiveStyle(layerName: "A-FURN")]
        XCTAssertEqual(
            BlockLOD.representativeColor(
                geometry: geometry, styles: styles,
                layersByName: fix.layersByName, entityColor: entityColor),
            ColorRGBA(r: 255, g: 0, b: 0, a: 255),
            "Layer-0 white insert must not bleach the collapsed box")
    }

    func testRepresentativeColorFallsBackToEntityColor() {
        let fix = layersForFidelity()
        let entityColor = ColorRGBA.white
        let geometry: [CADPrimitive] = [
            .line(start: Vector3(x: 0, y: 0, z: 0), end: Vector3(x: 1, y: 0, z: 0), color: nil),
        ]
        XCTAssertEqual(
            BlockLOD.representativeColor(
                geometry: geometry, styles: [:],
                layersByName: fix.layersByName, entityColor: entityColor),
            entityColor)
    }
}
