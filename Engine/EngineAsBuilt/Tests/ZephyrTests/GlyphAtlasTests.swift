import XCTest
@testable import ZephyrCore
import SwiftSDL
import SwiftSDL_ttf

// =========================================================================
// MARK: - Step 3 glyph atlas + emission tests
// =========================================================================

@MainActor
final class UnifiedAtlasPackerTests: XCTestCase {
    private func packOne(_ atlas: UnifiedAtlas, key: GlyphCacheKey, w: Int = 20, h: Int = 30) -> GlyphEntry? {
        atlas.pack(
            key: key,
            bytes: [UInt8](repeating: 200, count: w * h),
            w: w, h: h,
            padL: 8, padT: 8,
            padR: 8, padB: 8,
            bearingX: 5, bearingY: 46,
            advance: 43,
            measuredSpread: 8)
    }

    func testPackLookupAndDedup() {
        let atlas = UnifiedAtlas()
        let key = GlyphCacheKey(fontPath: "f.ttf", codepoint: 65)
        XCTAssertNil(atlas.entry(for: key))
        guard let e = packOne(atlas, key: key) else { XCTFail("pack"); return }
        XCTAssertEqual(atlas.packedGlyphCount, 1)
        guard let e2 = packOne(atlas, key: key) else { XCTFail("repack"); return }
        XCTAssertEqual(e2.uvX, e.uvX)
        XCTAssertEqual(e2.uvY, e.uvY)
        XCTAssertEqual(atlas.packedGlyphCount, 1)
        XCTAssertEqual(e.cellW, 20)
        XCTAssertEqual(e.advance, 43)
        XCTAssertTrue(atlas.hasPendingUploads)
    }

    func testWhiteBlockStripReserved() {
        let atlas = UnifiedAtlas()
        let key = GlyphCacheKey(fontPath: "f.ttf", codepoint: 65)
        guard let e = packOne(atlas, key: key, w: 20, h: 30) else { XCTFail("pack"); return }
        let ax = e.uvX * Float(UnifiedAtlas.size)
        let ay = e.uvY * Float(UnifiedAtlas.size)
        // First cell starts at cursor (8+margin, 0+margin): clear of the
        // 4px white block + 2px margin strip.
        XCTAssertGreaterThanOrEqual(ax, 6)
        XCTAssertGreaterThanOrEqual(ay, 2)
        XCTAssertLessThan(ax + Float(e.cellW), ax + Float(e.cellW) + 1) // sanity
        XCTAssertLessThanOrEqual(ax + Float(e.cellW), Float(UnifiedAtlas.size))
    }

    func testOversizedCellRejected() {
        let atlas = UnifiedAtlas()
        let key = GlyphCacheKey(fontPath: "f.ttf", codepoint: 65)
        XCTAssertNil(atlas.pack(
            key: key, bytes: [UInt8](repeating: 0, count: 100),
            w: 3000, h: 10, padL: 0, padT: 0, padR: 0, padB: 0,
            bearingX: 0, bearingY: 0, advance: 10, measuredSpread: 8))
        XCTAssertEqual(atlas.packedGlyphCount, 0)
    }

    func testResetClearsEntries() {
        let atlas = UnifiedAtlas()
        let key = GlyphCacheKey(fontPath: "f.ttf", codepoint: 65)
        XCTAssertNotNil(packOne(atlas, key: key))
        atlas.resetForCurrentBuild()
        XCTAssertNil(atlas.entry(for: key))
        XCTAssertEqual(atlas.packedGlyphCount, 0)
        _ = atlas.takeDirty()
        XCTAssertFalse(atlas.hasPendingUploads)
    }
}

final class GlyphTessellationTests: XCTestCase {
    private func glyphQuad(
        x: Float, y: Float, w: Float, h: Float,
        color: (UInt8, UInt8, UInt8, UInt8) = (255, 255, 255, 255)
    ) -> GlyphQuad {
        GlyphQuad(
            corners: [
                SDL_FPoint(x: x, y: y + h), SDL_FPoint(x: x + w, y: y + h),
                SDL_FPoint(x: x + w, y: y), SDL_FPoint(x: x, y: y),
            ],
            uv: SDL_FRect(x: 0, y: 0, w: 0.25, h: 0.25),
            color: color,
            entityIndex: 9)
    }

    private func glyphInput(_ quads: [GlyphQuad], sortZ: Double = 0) -> TessInput {
        TessInput(
            type: .fillRect, points: [], rects: [], corners: [],
            color: (255, 255, 255, 255),
            lineWeight: 0, geomWidth: 0,
            entityIndex: 9, sortZ: sortZ, glyphs: quads)
    }

    private func tessellate(
        _ inputs: [TessInput], cameraZoom: Double
    ) -> VertexBuildResult? {
        CADVertexBufferBuilder.tessellate(
            inputs,
            cameraZoom: cameraZoom,
            pixelScale: 1.0,
            antiAliasLines: false,
            hairlineQuads: true,
            region: (minX: -100, minY: -100, maxX: 100, maxY: 100),
            mutationGen: 0)
    }

    func testGlyphEmission() {
        // 10 world units at 10 px/unit = 100px tall: no fade.
        guard let result = tessellate([glyphInput([glyphQuad(x: 0, y: 0, w: 10, h: 10)])], cameraZoom: 10) else {
            XCTFail("tessellate"); return
        }
        XCTAssertEqual(result.batches.count, 1)
        XCTAssertEqual(result.batches.first?.pipelineType, .glyphs)
        XCTAssertEqual(result.batches.first?.vertexCount, 6)
        let v = result.vertices
        XCTAssertEqual(v.count, 6)
        XCTAssertEqual(v[0].u, 0)
        XCTAssertEqual(v[0].v, 0.25, accuracy: 1e-6)
        XCTAssertEqual(v[2].u, 0.25, accuracy: 1e-6)
        XCTAssertEqual(v[2].v, 0)
        XCTAssertTrue(v.allSatisfy { $0.entityIndex == 9 })
    }

    /// Regression (Vivienda DWG upside-down title text): the world is
    /// Y-down, so the quad's min-Y edge renders at the screen top and must
    /// sample the atlas cell's first rows (v == uv.y, glyph ink top), the
    /// same pairing the sprite renderer uses. The bearing edge (c0/c1,
    /// larger Y) takes the cell-bottom V.
    func testGlyphCellTopPairsWithMinYEdge() {
        let quad = glyphQuad(x: 0, y: 0, w: 10, h: 10)
        guard let result = tessellate([glyphInput([quad])], cameraZoom: 10) else {
            XCTFail("tessellate"); return
        }
        let v = result.vertices
        XCTAssertEqual(v.count, 6)
        guard let minY = v.map(\.y).min(), let maxY = v.map(\.y).max() else { return }
        for vertex in v {
            if vertex.y == minY {
                XCTAssertEqual(vertex.v, quad.uv.y, accuracy: 1e-6,
                               "min-Y (screen-top) edge must sample cell top rows")
            } else if vertex.y == maxY {
                XCTAssertEqual(vertex.v, quad.uv.y + quad.uv.h, accuracy: 1e-6,
                               "max-Y (screen-bottom) edge must sample cell bottom rows")
            }
        }
    }

    func testZoomFadeSkipsTinyGlyphs() {
        // 10 world units at 0.2 px/unit = 2px: unreadable speckle, skip.
        guard let result = tessellate([glyphInput([glyphQuad(x: 0, y: 0, w: 10, h: 10)])], cameraZoom: 0.2) else {
            XCTFail("tessellate"); return
        }
        XCTAssertTrue(result.batches.isEmpty)
        XCTAssertTrue(result.vertices.isEmpty)
    }

    func testZoomFadeDimsSmallGlyphs() {
        // 4px tall: alpha *= (4-3)/2 = 0.5.
        guard let result = tessellate(
            [glyphInput([glyphQuad(x: 0, y: 0, w: 10, h: 10, color: (255, 0, 0, 255))])],
            cameraZoom: 0.4)
        else { XCTFail("tessellate"); return }
        XCTAssertEqual(result.batches.count, 1)
        XCTAssertEqual(result.vertices[0].r, 1.0, accuracy: 1e-6)
        XCTAssertEqual(result.vertices[0].a, 0.5, accuracy: 1e-6)
    }

    func testInterleavedBatchOrder() {
        let fill = TessInput(
            type: .fillRect, points: [], rects: [SDL_FRect(x: 0, y: 0, w: 10, h: 10)],
            corners: [], color: (255, 255, 255, 255),
            lineWeight: 0.25, geomWidth: 0.0, entityIndex: 2)
        let thin = TessInput(
            type: .line,
            points: [SDL_FPoint(x: 0, y: 0), SDL_FPoint(x: 5, y: 5)],
            rects: [], corners: [],
            color: (255, 255, 255, 255),
            lineWeight: 0.25, geomWidth: 0.0, entityIndex: 3)
        let result = CADVertexBufferBuilder.tessellate(
            [fill, glyphInput([glyphQuad(x: 0, y: 0, w: 10, h: 10)], sortZ: 2), thin],
            cameraZoom: 10,
            pixelScale: 1.0,
            antiAliasLines: false,
            hairlineQuads: false,
            region: (minX: -100, minY: -100, maxX: 100, maxY: 100),
            mutationGen: 0)
        // Fill and glyph merge (same triangle pipeline); the plain-line run
        // still splits. Draw order is unchanged — the mode runs, not the
        // batches, carry the per-vertex shader mode.
        XCTAssertEqual(result?.batches.map(\.pipelineType), [.triangle, .line])
        XCTAssertEqual(result?.modeRuns.map(\.mode), [.solid, .sdfText, .solid])
        // Entity order preserved end to end: fill, glyph, line.
        XCTAssertEqual(result?.vertices.map(\.entityIndex),
                       [UInt32](repeating: 2, count: 6) + [UInt32](repeating: 9, count: 6) + [UInt32](repeating: 3, count: 2))
    }

    func testGlyphConverterTagsMode1() {
        let q = glyphQuad(x: 0, y: 0, w: 10, h: 10)
        let runs = [ModeRun(firstVertex: 0, vertexCount: 6, mode: .sdfText)]
        let legacy = (0..<6).map { i in
            CADVertex(x: Float(i), y: 0, r: 1, g: 1, b: 1, a: 1,
                      u: [0.0, 0.25, 0.25, 0.0, 0.25, 0.0][i],
                      v: [0.0, 0.0, 0.25, 0.0, 0.25, 0.25][i])
        }
        let uverts = UnifiedVertexConverter.convert(legacy, modeRuns: runs)
        XCTAssertEqual(uverts.count, 6)
        XCTAssertTrue(uverts.allSatisfy { $0.mode == UnifiedBatchMode.sdfText.rawValue })
        XCTAssertEqual(uverts[2].u, 0.25, accuracy: 1e-6)
        XCTAssertEqual(q.uv.w, 0.25, accuracy: 1e-6)
    }
}

@MainActor
final class GlyphMergeTests: XCTestCase {
    func testGlyphMergeCullsAndAdjusts() {
        let bridge = CADRendererBridge()
        let far = GlyphQuad(
            corners: [
                SDL_FPoint(x: 1000, y: 1010), SDL_FPoint(x: 1010, y: 1010),
                SDL_FPoint(x: 1010, y: 1000), SDL_FPoint(x: 1000, y: 1000),
            ],
            uv: SDL_FRect(x: 0, y: 0, w: 0.1, h: 0.1),
            color: (255, 255, 255, 255), entityIndex: 4)
        let near = GlyphQuad(
            corners: [
                SDL_FPoint(x: 0, y: 10), SDL_FPoint(x: 10, y: 10),
                SDL_FPoint(x: 10, y: 0), SDL_FPoint(x: 0, y: 0),
            ],
            uv: SDL_FRect(x: 0.1, y: 0.1, w: 0.1, h: 0.1),
            color: (255, 255, 255, 255), entityIndex: 4)
        bridge.glyphTessInputs = [TessInput(
            type: .fillRect, points: [], rects: [], corners: [],
            color: (255, 255, 255, 255),
            lineWeight: 0, geomWidth: 0,
            entityIndex: 4, sortZ: 5, glyphs: [far, near])]
        // Light background: pure white text maps to dark charcoal, exactly
        // like the sprite path's displayAdjusted rule.
        let out = EngineRenderer.mergeImageInputs(
            [], region: (minX: -100, minY: -100, maxX: 100, maxY: 100),
            bridge: bridge, origin: .zero, useLightDisplayPalette: true)
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out.first?.glyphs.count, 1)
        XCTAssertEqual(out.first?.glyphs.first?.color.0, 24)
        XCTAssertEqual(out.first?.glyphs.first?.color.3, 255)
        XCTAssertEqual(out.first?.sortZ, 5)
        // Dark background: white stays white.
        let outDark = EngineRenderer.mergeImageInputs(
            [], region: (minX: -100, minY: -100, maxX: 100, maxY: 100),
            bridge: bridge, origin: .zero, useLightDisplayPalette: false)
        XCTAssertEqual(outDark.first?.glyphs.first?.color.0, 255)
    }
}

@MainActor
final class GlyphLayoutTests: XCTestCase {
    /// Spaces must not sink the whole entity to sprites: this repo's
    /// arial.ttf renders space as a non-white blank SDF surface, which the
    /// old fail-closed scan rejected (see the `glyphMisses …:U+20` census on
    /// Vivienda Unifamiliar 2). Blank means advance-only, whatever the
    /// clear color; the other seven glyphs still pack as quads.
    func testSpaceInTextKeepsGlyphPath() throws {
        XCTAssertTrue(TTF_Init())
        let url = try arialURL()
        let tm = EngineTextManager()
        let atlas = UnifiedAtlas()
        let outcome = tm.layoutGlyphQuads(
            spec: spec(text: "Hi There", fontPath: url.path),
            entityIndex: 7, atlas: atlas,
            renderOrigin: .zero, viewportBackground: (255, 255, 255, 255))
        guard case .quads(let laid) = outcome else {
            XCTFail("space must not force fallback, got \(outcome)"); return
        }
        XCTAssertEqual(laid.quads.count, 7)
        XCTAssertTrue(tm.takeGlyphMissLog().isEmpty)
    }

    func testGlyphMissLogCountsTakesAndClears() {
        let tm = EngineTextManager()
        tm.recordGlyphMiss(fontPath: "a.ttf", codepoint: 65)
        tm.recordGlyphMiss(fontPath: "a.ttf", codepoint: 65)
        tm.recordGlyphMiss(fontPath: "b.ttf", codepoint: 66)
        XCTAssertEqual(tm.glyphMissLog.count, 2)
        let taken = tm.takeGlyphMissLog()
        XCTAssertEqual(taken.count, 2)
        XCTAssertTrue(taken.contains { $0.font == "a.ttf" && $0.codepoint == 65 && $0.count == 2 })
        XCTAssertTrue(tm.glyphMissLog.isEmpty)
        XCTAssertTrue(tm.takeGlyphMissLog().isEmpty)
    }

    private func arialURL() throws -> URL {
        let thisFile = URL(fileURLWithPath: #filePath)
        let root = thisFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let url = root.appendingPathComponent("Fonts/arial.ttf")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        return url
    }

    private func spec(text: String, fontPath: String) -> TextSpriteSpec {
        TextSpriteSpec(
            text: text, fontPath: fontPath, fontSize: 48,
            x: 10, y: 20, z: 0, rotation: 0, height: 2.5,
            maxWidth: nil, alignH: 0, alignV: 0,
            color: (255, 0, 0, 255))
    }

    func testSimpleLatinLayout() throws {
        XCTAssertTrue(TTF_Init())
        let url = try arialURL()
        let tm = EngineTextManager()
        let atlas = UnifiedAtlas()
        let outcome = tm.layoutGlyphQuads(
            spec: spec(text: "Hi", fontPath: url.path),
            entityIndex: 7,
            atlas: atlas,
            renderOrigin: .zero,
            viewportBackground: (255, 255, 255, 255))
        guard case .quads(let result) = outcome else {
            XCTFail("expected quads, got \(outcome)"); return
        }
        XCTAssertEqual(result.entityIndex, 7)
        XCTAssertEqual(result.quads.count, 2)
        XCTAssertEqual(result.sortZ, 0, accuracy: 1e-9)
        // Raw entity color rides the quads (merge adjusts); entity index set.
        XCTAssertTrue(result.quads.allSatisfy { $0.color.0 == 255 && $0.entityIndex == 7 })
        // UVs are normalized atlas rects inside the page.
        for q in result.quads {
            XCTAssertGreaterThanOrEqual(q.uv.x, 0)
            XCTAssertGreaterThanOrEqual(q.uv.y, 0)
            XCTAssertGreaterThan(q.uv.w, 0)
            XCTAssertGreaterThan(q.uv.h, 0)
            XCTAssertLessThanOrEqual(q.uv.x + q.uv.w, 1)
            XCTAssertLessThanOrEqual(q.uv.y + q.uv.h, 1)
        }
        // Pen advances left to right for the unrotated layout.
        let x0 = result.quads[0].corners.map(\.x).min()!
        let x1 = result.quads[1].corners.map(\.x).min()!
        XCTAssertGreaterThan(x1, x0)
        XCTAssertEqual(atlas.packedGlyphCount, 2)
    }

    func testRotatedLayoutKeepsQuads() throws {
        XCTAssertTrue(TTF_Init())
        let url = try arialURL()
        let tm = EngineTextManager()
        let atlas = UnifiedAtlas()
        var s = spec(text: "Hi", fontPath: url.path)
        s = TextSpriteSpec(
            text: "Hi", fontPath: url.path, fontSize: 48,
            x: 10, y: 20, z: 0, rotation: 0.5, height: 2.5,
            maxWidth: nil, alignH: 1, alignV: 1,
            color: (255, 0, 0, 255))
        let outcome = tm.layoutGlyphQuads(
            spec: s, entityIndex: 7, atlas: atlas,
            renderOrigin: .zero, viewportBackground: (255, 255, 255, 255))
        guard case .quads(let result) = outcome else {
            XCTFail("expected quads"); return
        }
        XCTAssertEqual(result.quads.count, 2)
    }

    func testComplexScriptFallsBack() throws {
        XCTAssertTrue(TTF_Init())
        let url = try arialURL()
        let tm = EngineTextManager()
        let atlas = UnifiedAtlas()
        let outcome = tm.layoutGlyphQuads(
            spec: spec(text: "مرحبا", fontPath: url.path),
            entityIndex: 7, atlas: atlas,
            renderOrigin: .zero, viewportBackground: (255, 255, 255, 255))
        guard case .fallback(let reason) = outcome else {
            XCTFail("expected fallback, got \(outcome)"); return
        }
        XCTAssertEqual(reason, .unsupportedScript)
        XCTAssertEqual(atlas.packedGlyphCount, 0)
    }

    func testMissingFontFallsBack() throws {
        XCTAssertTrue(TTF_Init())
        let tm = EngineTextManager()
        let atlas = UnifiedAtlas()
        let outcome = tm.layoutGlyphQuads(
            spec: spec(text: "Hi", fontPath: "C:\\nonexistent\\x.ttf"),
            entityIndex: 7, atlas: atlas,
            renderOrigin: .zero, viewportBackground: (255, 255, 255, 255))
        guard case .fallback(let reason) = outcome else {
            XCTFail("expected fallback"); return
        }
        XCTAssertEqual(reason, .sdfFontOpen)
    }

    // MARK: Measure-only solid block (far-zoom TTF LOD)

    private func aabb(_ pts: [SDL_FPoint]) -> (cx: Double, cy: Double, w: Double, h: Double) {
        let xs = pts.map { Double($0.x) }, ys = pts.map { Double($0.y) }
        return ((xs.min()! + xs.max()!) / 2, (ys.min()! + ys.max()!) / 2,
                xs.max()! - xs.min()!, ys.max()! - ys.min()!)
    }

    func testSolidCornersTrackGlyphLayout() throws {
        XCTAssertTrue(TTF_Init())
        let url = try arialURL()
        let tm = EngineTextManager()
        let atlas = UnifiedAtlas()
        // No spaces: this repo Arial's space glyph fails the SDF
        // white+alpha validation in the glyph path (falls back whole).
        let s = spec(text: "ABBAABBA", fontPath: url.path) // h=2.5 at (10,20)
        let outcome = tm.layoutGlyphQuads(
            spec: s, entityIndex: 7, atlas: atlas,
            renderOrigin: .zero, viewportBackground: (255, 255, 255, 255))
        guard case .quads(let laid) = outcome else {
            XCTFail("expected quads, got \(outcome)"); return
        }
        let corners = try XCTUnwrap(tm.solidTextCorners(
            spec: s, renderOrigin: .zero, minWorld: 0))
        XCTAssertEqual(corners.count, 4)
        let quadBox = aabb(laid.quads.flatMap(\.corners))
        let solidBox = aabb(corners)
        // Same placement: centers agree well within a cap height (quad
        // corners include SDF spread margins, the solid box does not).
        XCTAssertEqual(solidBox.cx, quadBox.cx, accuracy: 0.3 * 2.5)
        XCTAssertEqual(solidBox.cy, quadBox.cy, accuracy: 0.3 * 2.5)
        XCTAssertLessThanOrEqual(solidBox.w, quadBox.w + 0.05)
        XCTAssertGreaterThanOrEqual(solidBox.w, quadBox.w - 1.5)
        XCTAssertLessThanOrEqual(solidBox.h, quadBox.h + 0.05)
    }

    func testSolidCornersTopAnchoredWrap() throws {
        XCTAssertTrue(TTF_Init())
        let url = try arialURL()
        let tm = EngineTextManager()
        let atlas = UnifiedAtlas()
        // Top-anchored MTEXT wrapping to two lines in a 9-wide rect: the
        // exact case whose SHX-convention box sat ~half a line off.
        let s = TextSpriteSpec(
            text: "AAAA BBBB", fontPath: url.path, fontSize: 48,
            x: 10, y: 20, z: 0, rotation: 0, height: 2.5,
            maxWidth: 9.0, alignH: 0, alignV: 3,
            color: (255, 0, 0, 255))
        let outcome = tm.layoutGlyphQuads(
            spec: s, entityIndex: 7, atlas: atlas,
            renderOrigin: .zero, viewportBackground: (255, 255, 255, 255))
        guard case .quads(let laid) = outcome else {
            XCTFail("expected quads, got \(outcome)"); return
        }
        // Two wrapped lines: glyphs from both words present.
        XCTAssertEqual(laid.quads.count, 8)
        let corners = try XCTUnwrap(tm.solidTextCorners(
            spec: s, renderOrigin: .zero, minWorld: 0))
        let quadBox = aabb(laid.quads.flatMap(\.corners))
        let solidBox = aabb(corners)
        XCTAssertEqual(solidBox.cx, quadBox.cx, accuracy: 0.3 * 2.5)
        XCTAssertEqual(solidBox.cy, quadBox.cy, accuracy: 0.3 * 2.5)
        XCTAssertGreaterThan(solidBox.h, 2.5, "two lines must exceed one cap height")
    }

    func testSolidCornersFallbacks() throws {
        XCTAssertTrue(TTF_Init())
        let url = try arialURL()
        let tm = EngineTextManager()
        XCTAssertNil(tm.solidTextCorners(
            spec: spec(text: "مرحبا", fontPath: url.path),
            renderOrigin: .zero, minWorld: 0), "complex script keeps sprites")
        XCTAssertNil(tm.solidTextCorners(
            spec: spec(text: "Hi", fontPath: "C:\\nonexistent\\x.ttf"),
            renderOrigin: .zero, minWorld: 0), "missing font keeps sprites")
        XCTAssertNil(tm.solidTextCorners(
            spec: spec(text: "Hi", fontPath: "simplex.shx"),
            renderOrigin: .zero, minWorld: 0), "SHX styles never take this path")
    }

    func testParagraphIndentShiftsGlyphQuads() throws {
        // MTEXT `\pi` first-line indents are drawing units. Title-block
        // labels center themselves with a negative indent of half the
        // text width; the glyph path must shift ink by the raw value
        // at any text height (regression: CADTextFormatter dropped
        // indents entirely, so such labels rendered left-aligned from
        // the anchor instead of centered on it).
        XCTAssertTrue(TTF_Init())
        let url = try arialURL()
        let tm = EngineTextManager()
        func inkMinX(raw: String, height: Double) throws -> Double {
            let formatted = MTEXTFormatter.parse(
                raw, defaultFont: "arial.ttf", defaultHeight: height)
            let s = TextSpriteSpec(
                text: formatted.toPlainText(), fontPath: url.path, fontSize: 48,
                x: 100, y: 20, z: 0, rotation: 0, height: height,
                maxWidth: nil, alignH: 0, alignV: 2,
                color: (255, 0, 0, 255), formattedText: formatted)
            let outcome = tm.layoutGlyphQuads(
                spec: s, entityIndex: 7, atlas: UnifiedAtlas(),
                renderOrigin: .zero, viewportBackground: (255, 255, 255, 255))
            guard case .quads(let laid) = outcome else {
                XCTFail("expected quads, got \(outcome)")
                return .nan
            }
            return laid.quads.flatMap(\.corners).map { Double($0.x) }.min() ?? .nan
        }
        for height in [0.6, 2.5] {
            let base = try inkMinX(raw: "E-01", height: height)
            let indented = try inkMinX(raw: "\\pi-0.63499;E-01", height: height)
            XCTAssertTrue(base.isFinite && indented.isFinite, "ink expected")
            XCTAssertEqual(indented - base, -0.63499, accuracy: 0.02,
                "indent must shift glyph ink by the raw drawing-unit value at height \(height)")
        }
    }

    private func inkBoundsByChar(
        text: String,
        fontPath: String,
        alignV: Int = 0
    ) throws -> [(char: Unicode.Scalar, quad: GlyphQuad, entry: GlyphEntry, inkTopY: Double, inkBottomY: Double, wpp: Double)] {
        let tm = EngineTextManager()
        let atlas = UnifiedAtlas()
        let s = TextSpriteSpec(
            text: text, fontPath: fontPath, fontSize: 48,
            x: 10, y: 20, z: 0, rotation: 0, height: 2.5,
            maxWidth: nil, alignH: 0, alignV: alignV,
            color: (255, 0, 0, 255))
        let outcome = tm.layoutGlyphQuads(
            spec: s, entityIndex: 7, atlas: atlas,
            renderOrigin: .zero, viewportBackground: (255, 255, 255, 255))
        guard case .quads(let laid) = outcome else {
            XCTFail("expected quads for '\(text)', got \(outcome)")
            return []
        }
        let visibleScalars = text.unicodeScalars.filter { $0 != " " }
        XCTAssertEqual(laid.quads.count, visibleScalars.count)
        var out: [(char: Unicode.Scalar, quad: GlyphQuad, entry: GlyphEntry, inkTopY: Double, inkBottomY: Double, wpp: Double)] = []
        for (scalar, quad) in zip(visibleScalars, laid.quads) {
            let entry = try XCTUnwrap(atlas.entry(for: GlyphCacheKey(fontPath: fontPath, codepoint: scalar.value)))
            let cellTopY = Double(quad.corners[3].y)
            let cellBottomY = Double(quad.corners[0].y)
            XCTAssertLessThan(cellTopY, cellBottomY)
            let wpp = (cellBottomY - cellTopY) / Double(entry.cellH)
            let inkTopY = cellTopY + Double(entry.padT) * wpp
            let inkBottomY = cellBottomY - Double(entry.padB) * wpp
            out.append((scalar, quad, entry, inkTopY, inkBottomY, wpp))
        }
        return out
    }

    func testAccentedCapitalSharesBaselineWithUnaccentedCapitals() throws {
        XCTAssertTrue(TTF_Init())
        var fontPaths = [try arialURL().path]
        let gothicPath = "C:\\Windows\\Fonts\\GOTHIC.TTF"
        if FileManager.default.fileExists(atPath: gothicPath) {
            fontPaths.append(gothicPath)
        }

        for fontPath in fontPaths {
            for sample in ["PLANTA DE CIMENTACIÓN", "OÓ"] {
                let items = try inkBoundsByChar(text: sample, fontPath: fontPath)
                let capItems = items.filter { $0.char == "O" || $0.char == "I" || $0.char == "N" || $0.char == "T" }
                let oAcute = try XCTUnwrap(items.first { $0.char == "Ó" })
                let refCap = try XCTUnwrap(items.first { $0.char == "O" } ?? items.first { $0.char == "I" })
                for cap in capItems {
                    XCTAssertEqual(
                        oAcute.inkBottomY, cap.inkBottomY,
                        accuracy: 0.05 * 2.5,
                        "Ó baseline must align with \(cap.char) in \(fontPath) (\(sample))")
                }
                if let refO = items.first(where: { $0.char == "O" }) {
                    XCTAssertEqual(
                        oAcute.inkBottomY, refO.inkBottomY,
                        accuracy: max(refO.wpp, 1e-6),
                        "Ó and O ink bottoms must agree within 1 canonical px in \(fontPath)")
                }
                XCTAssertLessThan(
                    oAcute.inkTopY, refCap.inkTopY - 0.05 * 2.5,
                    "Ó acute accent must extend above \(refCap.char) cap top (smaller Y) in \(fontPath)")
            }
        }
    }

    func testLowercaseAndDescenderBaselineAlignment() throws {
        XCTAssertTrue(TTF_Init())
        let url = try arialURL()
        let items = try inkBoundsByChar(text: "HOag", fontPath: url.path)
        let h = items[0], o = items[1], a = items[2], g = items[3]
        // H, O, a sit on the same baseline (O has slight overshoot).
        XCTAssertEqual(o.inkBottomY, h.inkBottomY, accuracy: 0.05 * 2.5)
        XCTAssertEqual(a.inkBottomY, h.inkBottomY, accuracy: 0.05 * 2.5)
        // Lowercase 'a' is x-height: its top sits lower on screen (larger Y) than 'H'.
        XCTAssertGreaterThan(a.inkTopY, h.inkTopY + 0.1 * 2.5)
        // Descender 'g' extends below (larger Y than) the baseline.
        XCTAssertGreaterThan(g.inkBottomY, h.inkBottomY + 0.1 * 2.5)
    }

    func testTopAlignmentPinsCapTopAndAllowsAccentAbove() throws {
        XCTAssertTrue(TTF_Init())
        let url = try arialURL()
        let items = try inkBoundsByChar(text: "OÓ", fontPath: url.path, alignV: 3)
        let o = items[0], oAcute = items[1]
        XCTAssertEqual(o.inkTopY, 20.0, accuracy: 0.06 * 2.5)
        XCTAssertEqual(o.inkBottomY, 22.5, accuracy: 0.06 * 2.5)
        XCTAssertEqual(oAcute.inkBottomY, o.inkBottomY, accuracy: o.wpp)
        XCTAssertLessThan(oAcute.inkTopY, 20.0 - 0.05 * 2.5)
    }
}
