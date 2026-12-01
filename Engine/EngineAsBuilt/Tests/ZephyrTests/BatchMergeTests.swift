import XCTest
@testable import ZephyrCore
import SwiftSDL

/// Batch merging must collapse consecutive same-pipeline inputs however
/// their line weights differ (width is baked per-vertex; the batch key
/// must not fragment it), while never reordering across pipelines.
@MainActor
final class BatchMergeTests: XCTestCase {

    private func lineInput(weight: Double) -> TessInput {
        TessInput(
            type: .line,
            points: [SDL_FPoint(x: 0, y: 0), SDL_FPoint(x: 10, y: 0)],
            rects: [],
            corners: [],
            color: (255, 255, 255, 255),
            lineWeight: weight,
            geomWidth: 0.0,
            entityIndex: 1)
    }

    private func fillInput() -> TessInput {
        TessInput(
            type: .fillRect,
            points: [],
            rects: [SDL_FRect(x: 0, y: 0, w: 10, h: 10)],
            corners: [],
            color: (255, 255, 255, 255),
            lineWeight: 0.25,
            geomWidth: 0.0,
            entityIndex: 2)
    }

    private func tessellate(_ inputs: [TessInput]) -> VertexBuildResult? {
        CADVertexBufferBuilder.tessellate(
            inputs,
            cameraZoom: 1.0,
            pixelScale: 1.0,
            antiAliasLines: false,
            hairlineQuads: false,
            region: (minX: -100, minY: -100, maxX: 100, maxY: 100),
            mutationGen: 0)
    }

    /// Same pipeline (wide-line quads), different weights: one draw call.
    /// Width lives in the vertices; the batch key must not split it.
    func testSamePipelineDifferentWeightsMerge() {
        let result = tessellate([lineInput(weight: 0.5), lineInput(weight: 1.0)])
        XCTAssertEqual(result?.batches.count, 1)
        XCTAssertEqual(result?.batches.first?.pipelineType, .triangle)
    }

    /// Different pipelines must never merge or reorder: fill, hairline,
    /// fill stays three batches in order (plain-line path).
    func testDifferentPipelinesNeverMergeOrReorder() {
        let hairline = TessInput(
            type: .line,
            points: [SDL_FPoint(x: 0, y: 0), SDL_FPoint(x: 5, y: 5)],
            rects: [],
            corners: [],
            color: (255, 255, 255, 255),
            lineWeight: 0.25,
            geomWidth: 0.0,
            entityIndex: 3)
        let result = tessellate([fillInput(), hairline, fillInput()])
        XCTAssertEqual(result?.batches.count, 3)
        XCTAssertEqual(result?.batches.map(\.pipelineType),
                       [.triangle, .line, .triangle])
    }

    /// Triangle fills, AA lines, and SDF glyphs draw through the same
    /// triangle pipeline object, so consecutive runs merge into one draw
    /// call. The batch keeps the first input's type; per-vertex shader
    /// modes ride the mode runs, and the converter tags each vertex from
    /// its own run — never from the merged batch.
    func testTriangleAALineGlyphMergeIntoOneBatchWithModeRuns() {
        let glyph = TessInput(
            type: .fillRect,
            points: [], rects: [], corners: [],
            color: (255, 255, 255, 255),
            lineWeight: 0, geomWidth: 0,
            entityIndex: 9, sortZ: 1,
            glyphs: [GlyphQuad(
                corners: [
                    SDL_FPoint(x: 0, y: 10), SDL_FPoint(x: 10, y: 10),
                    SDL_FPoint(x: 10, y: 0), SDL_FPoint(x: 0, y: 0),
                ],
                uv: SDL_FRect(x: 0, y: 0, w: 0.25, h: 0.25),
                color: (255, 255, 255, 255),
                entityIndex: 9)])
        let result = CADVertexBufferBuilder.tessellate(
            [fillInput(), lineInput(weight: 1.0), glyph],
            cameraZoom: 10.0,
            pixelScale: 1.0,
            antiAliasLines: true,
            hairlineQuads: true,
            region: (minX: -100, minY: -100, maxX: 100, maxY: 100),
            mutationGen: 0)
        // Fill (triangle) + wide AA line + glyph: one batch, first type wins.
        XCTAssertEqual(result?.batches.count, 1)
        XCTAssertEqual(result?.batches.first?.pipelineType, .triangle)
        // One run per input, in order, with the input's own mode.
        XCTAssertEqual(result?.modeRuns.map(\.mode),
                       [.solid, .aaLine, .sdfText])
        // Converter tags each vertex from its run: solid fill, AA line,
        // SDF glyph — order and modes exact.
        guard let result else { return XCTFail("tessellate") }
        let uverts = UnifiedVertexConverter.convert(
            result.vertices, modeRuns: result.modeRuns)
        XCTAssertEqual(uverts.count, result.vertices.count)
        XCTAssertTrue(uverts[0..<6].allSatisfy { $0.mode == UnifiedBatchMode.solid.rawValue })
        XCTAssertTrue(uverts[6..<12].allSatisfy { $0.mode == UnifiedBatchMode.aaLine.rawValue })
        XCTAssertTrue(uverts[12..<18].allSatisfy { $0.mode == UnifiedBatchMode.sdfText.rawValue })
        XCTAssertEqual(uverts.map(\.entityIndex),
                       [UInt32](repeating: 2, count: 6) + [UInt32](repeating: 1, count: 6) + [UInt32](repeating: 9, count: 6))
    }

    /// With hairline quads (the app's rendering path), thin lines, fills,
    /// and points all share the triangle pipeline and merge into ONE draw
    /// call, preserving input order. This is the 24k-draws-to-1 collapse.
    func testHairlineQuadsCollapseEverythingIntoOneBatch() {
        let thin = TessInput(
            type: .line,
            points: [SDL_FPoint(x: 0, y: 0), SDL_FPoint(x: 5, y: 5)],
            rects: [],
            corners: [],
            color: (255, 255, 255, 255),
            lineWeight: 0.25,
            geomWidth: 0.0,
            entityIndex: 3)
        let point = TessInput(
            type: .point,
            points: [SDL_FPoint(x: 1, y: 1)],
            rects: [],
            corners: [],
            color: (255, 255, 255, 255),
            lineWeight: 0.0,
            geomWidth: 0.0,
            entityIndex: 4)
        let result = CADVertexBufferBuilder.tessellate(
            [fillInput(), thin, point, lineInput(weight: 0.0)],
            cameraZoom: 1.0,
            pixelScale: 1.0,
            antiAliasLines: false,
            hairlineQuads: true,
            region: (minX: -100, minY: -100, maxX: 100, maxY: 100),
            mutationGen: 0)
        XCTAssertEqual(result?.batches.count, 1)
        XCTAssertEqual(result?.batches.first?.pipelineType, .triangle)
        // Order preserved: fill verts come before thin-line verts.
        let entityOrder = (result?.vertices ?? []).map(\.entityIndex)
        XCTAssertEqual(entityOrder.first, 2)
        XCTAssertEqual(entityOrder.last, 1)
    }

    /// `.rect` emission appends raw corner vertices as line pairs (never
    /// quads, at any weight), so it must stay on the LINELIST pipeline at
    /// every weight - routing it to triangles would reinterpret segment
    /// endpoints as triangle corners.
    func testRectStaysOnLinePipelineWhenWeighted() {
        let input = TessInput(
            type: .rect,
            points: [], rects: [],
            corners: [
                SDL_FPoint(x: 0, y: 0), SDL_FPoint(x: 4, y: 0),
                SDL_FPoint(x: 4, y: 3), SDL_FPoint(x: 0, y: 3),
            ],
            color: (255, 255, 255, 255),
            lineWeight: 0.5, geomWidth: 0.0,
            entityIndex: 5)
        let result = tessellate([input])
        XCTAssertEqual(result?.batches.count, 1)
        XCTAssertEqual(result?.batches.first?.pipelineType, .line)
        XCTAssertEqual(result?.batches.first?.vertexCount, 8)
    }

    /// Thin rects stay on the plain line pipeline (emission is segments).
    func testThinRectStaysOnLinePipeline() {
        let input = TessInput(
            type: .rect,
            points: [], rects: [],
            corners: [
                SDL_FPoint(x: 0, y: 0), SDL_FPoint(x: 4, y: 0),
                SDL_FPoint(x: 4, y: 3), SDL_FPoint(x: 0, y: 3),
            ],
            color: (255, 255, 255, 255),
            lineWeight: 0.25, geomWidth: 0.0,
            entityIndex: 5)
        let result = tessellate([input])
        XCTAssertEqual(result?.batches.count, 1)
        XCTAssertEqual(result?.batches.first?.pipelineType, .line)
    }

}
