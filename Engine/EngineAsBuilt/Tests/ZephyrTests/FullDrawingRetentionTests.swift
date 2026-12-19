import XCTest
@testable import ZephyrCore
import SwiftSDL

@MainActor
final class FullDrawingRetentionTests: XCTestCase {

    private var background: (UInt8, UInt8, UInt8, UInt8) { (12, 14, 18, 255) }

    func testGatherNilRegionReturnsAllPrimitivesInZOrder() {
        let geometry = GeometryManager()
        let total = 4100
        for i in 0..<total {
            let gx = Float((i % 100) * 10)
            let gy = Float((i / 100) * 10)
            _ = geometry.addLine(
                x1: gx, y1: gy, x2: gx + 8, y2: gy + 3,
                z: Double(i % 7),
                color: (UInt8(i % 251), UInt8((i * 3) % 251), 200, 255))
        }
        let expectedOrder = geometry.getPrimitivesForRendering().map {
            "\($0.points[0].x.bitPattern),\($0.points[0].y.bitPattern)"
        }
        geometry.buildSpatialGridIfNeeded()

        let culled = geometry.gatherTessInputs(
            region: (minX: 0, minY: 0, maxX: 50, maxY: 50),
            useLightDisplayPalette: false,
            viewportBackground: background)
        XCTAssertTrue(culled.usedGrid)
        XCTAssertLessThan(culled.inputs.count, total)

        let full = geometry.gatherTessInputs(
            region: nil,
            useLightDisplayPalette: false,
            viewportBackground: background)
        XCTAssertFalse(full.usedGrid)
        XCTAssertEqual(full.inputs.count, total)
        let fullOrder = full.inputs.map {
            "\($0.points[0].x.bitPattern),\($0.points[0].y.bitPattern)"
        }
        XCTAssertEqual(fullOrder, expectedOrder)
    }

    func testGatherCacheFullDrawingSatisfiesAllRegions() {
        let input = TessInput(
            type: .line,
            points: [SDL_FPoint(x: 0, y: 0), SDL_FPoint(x: 5, y: 5)],
            rects: [], corners: [], color: (255, 255, 255, 255),
            lineWeight: 0.25, geomWidth: 0, entityIndex: 1)

        var finiteCache = TessGatherCache()
        let finiteRegion = (minX: 0.0, minY: 0.0, maxX: 100.0, maxY: 100.0)
        finiteCache.store(
            inputs: [input],
            region: finiteRegion,
            mutationGen: 3,
            primitiveCount: 1,
            useLightDisplayPalette: false,
            autoContrastTrueColor: true,
            pointStyle: 0,
            pointSize: 0,
            viewportBackground: background,
            usedGrid: true)
        XCTAssertNil(finiteCache.lookup(
            region: nil,
            mutationGen: 3,
            primitiveCount: 1,
            useLightDisplayPalette: false,
            autoContrastTrueColor: true,
            pointStyle: 0,
            pointSize: 0,
            viewportBackground: background))

        var fullCache = TessGatherCache()
        fullCache.store(
            inputs: [input],
            region: nil,
            mutationGen: 3,
            primitiveCount: 1,
            useLightDisplayPalette: false,
            autoContrastTrueColor: true,
            pointStyle: 0,
            pointSize: 0,
            viewportBackground: background,
            usedGrid: false)

        let fullHit = fullCache.lookup(
            region: nil,
            mutationGen: 3,
            primitiveCount: 1,
            useLightDisplayPalette: false,
            autoContrastTrueColor: true,
            pointStyle: 0,
            pointSize: 0,
            viewportBackground: background)
        XCTAssertEqual(fullHit?.inputs.count, 1)
        XCTAssertEqual(fullHit?.usedGrid, false)

        let farRegion = (minX: -50_000.0, minY: -50_000.0, maxX: 50_000.0, maxY: 50_000.0)
        let arbitraryHit = fullCache.lookup(
            region: farRegion,
            mutationGen: 3,
            primitiveCount: 1,
            useLightDisplayPalette: false,
            autoContrastTrueColor: true,
            pointStyle: 0,
            pointSize: 0,
            viewportBackground: background)
        XCTAssertEqual(arbitraryHit?.inputs.count, 1)

        // Mutation or display scalar changes still miss.
        XCTAssertNil(fullCache.lookup(
            region: nil,
            mutationGen: 4,
            primitiveCount: 1,
            useLightDisplayPalette: false,
            autoContrastTrueColor: true,
            pointStyle: 0,
            pointSize: 0,
            viewportBackground: background))
        XCTAssertNil(fullCache.lookup(
            region: nil,
            mutationGen: 3,
            primitiveCount: 1,
            useLightDisplayPalette: true,
            autoContrastTrueColor: true,
            pointStyle: 0,
            pointSize: 0,
            viewportBackground: background))
    }

    func testMergeImageInputsNilRegionKeepsAllImagesAndGlyphs() {
        let bridge = CADRendererBridge()
        func makeQuad(x: Float, color: (UInt8, UInt8, UInt8, UInt8)) -> GlyphQuad {
            GlyphQuad(
                corners: [
                    SDL_FPoint(x: x, y: 10),
                    SDL_FPoint(x: x + 8, y: 10),
                    SDL_FPoint(x: x + 8, y: 0),
                    SDL_FPoint(x: x, y: 0),
                ],
                uv: SDL_FRect(x: 0, y: 0, w: 0.25, h: 0.25),
                color: color,
                entityIndex: 2)
        }
        bridge.imageTessInputs = [
            TessInput(
                type: .fillRect,
                points: [],
                rects: [],
                corners: [
                    SDL_FPoint(x: 10_000, y: 10_000),
                    SDL_FPoint(x: 10_010, y: 10_000),
                    SDL_FPoint(x: 10_010, y: 10_010),
                    SDL_FPoint(x: 10_000, y: 10_010),
                ],
                color: (255, 255, 255, 255),
                lineWeight: 0,
                geomWidth: 0,
                entityIndex: 1,
                sortZ: 50,
                imageName: "farImg"),
        ]
        bridge.glyphTessInputs = [
            TessInput(
                type: .fillRect,
                points: [],
                rects: [],
                corners: [],
                color: (255, 255, 255, 255),
                lineWeight: 0,
                geomWidth: 0,
                entityIndex: 2,
                sortZ: 150,
                glyphs: [makeQuad(x: -50_000, color: (255, 255, 255, 255))]),
        ]

        let vec0 = TessInput(
            type: .line,
            points: [SDL_FPoint(x: 0, y: 0), SDL_FPoint(x: 1, y: 1)],
            rects: [], corners: [], color: (255, 255, 255, 255),
            lineWeight: 0.25, geomWidth: 0, entityIndex: 3, sortZ: 0)
        let vec1 = TessInput(
            type: .line,
            points: [SDL_FPoint(x: 2, y: 2), SDL_FPoint(x: 3, y: 3)],
            rects: [], corners: [], color: (255, 255, 255, 255),
            lineWeight: 0.25, geomWidth: 0, entityIndex: 4, sortZ: 100)

        let merged = EngineRenderer.mergeImageInputs(
            [vec0, vec1],
            region: nil,
            bridge: bridge,
            origin: .zero,
            useLightDisplayPalette: true)
        XCTAssertEqual(merged.map(\.sortZ), [0, 50, 100, 150])
        XCTAssertEqual(merged[1].imageName, "farImg")
        XCTAssertEqual(merged[3].glyphs.count, 1)
        let glyphColor = merged[3].glyphs[0].color
        XCTAssertEqual(glyphColor.0, 24)
        XCTAssertEqual(glyphColor.1, 24)
        XCTAssertEqual(glyphColor.2, 24)
    }

    func testEstimatedGPUElemCountTracksGPUStrokesAndMutations() {
        let geometry = GeometryManager()
        for i in 0..<10 {
            _ = geometry.addLine(x1: Float(i), y1: 0, x2: Float(i + 1), y2: 1)
        }
        let quadCount = geometry.estimatedGPUElemCount(usingAA: true, gpuStrokes: false)
        let strokeCount = geometry.estimatedGPUElemCount(usingAA: true, gpuStrokes: true)
        XCTAssertEqual(quadCount, 60)
        XCTAssertEqual(strokeCount, 10)

        // PDMODE 1 emits 0; PDMODE 0 dot emits 1 stroke vs 6 verts; PDMODE 3+32 emits 26 segs.
        geometry.pointDisplayMode = 1
        _ = geometry.addPoint(x: 5, y: 5)
        XCTAssertEqual(geometry.estimatedGPUElemCount(usingAA: true, gpuStrokes: true), 10)

        geometry.pointDisplayMode = 0
        XCTAssertEqual(geometry.estimatedGPUElemCount(usingAA: true, gpuStrokes: true), 11)
        XCTAssertEqual(geometry.estimatedGPUElemCount(usingAA: true, gpuStrokes: false), 66)

        geometry.pointDisplayMode = 3 + 32
        XCTAssertEqual(geometry.estimatedGPUElemCount(usingAA: true, gpuStrokes: true), 10 + 26)
        XCTAssertEqual(geometry.estimatedGPUElemCount(usingAA: true, gpuStrokes: false), 60 + 26 * 6)
    }

    func testPreconvertUnifiedMatchesConverterAndDropsRawVertices() {
        let fill = TessInput(
            type: .fillRect,
            points: [],
            rects: [SDL_FRect(x: 0, y: 0, w: 10, h: 10)],
            corners: [],
            color: (200, 100, 50, 255),
            lineWeight: 0,
            geomWidth: 0,
            entityIndex: 1)
        let aaLine = TessInput(
            type: .line,
            points: [SDL_FPoint(x: 0, y: 0), SDL_FPoint(x: 20, y: 0)],
            rects: [],
            corners: [],
            color: (0, 255, 0, 255),
            lineWeight: 0.5,
            geomWidth: 0.5,
            entityIndex: 2)
        let strokeLine = TessInput(
            type: .line,
            points: [SDL_FPoint(x: 0, y: 10), SDL_FPoint(x: 20, y: 10)],
            rects: [],
            corners: [],
            color: (255, 255, 255, 255),
            lineWeight: 0.25,
            geomWidth: 0,
            entityIndex: 3)
        let glyph = TessInput(
            type: .fillRect,
            points: [],
            rects: [],
            corners: [],
            color: (255, 255, 255, 255),
            lineWeight: 0,
            geomWidth: 0,
            entityIndex: 4,
            glyphs: [GlyphQuad(
                corners: [
                    SDL_FPoint(x: 0, y: 20),
                    SDL_FPoint(x: 10, y: 20),
                    SDL_FPoint(x: 10, y: 0),
                    SDL_FPoint(x: 0, y: 0),
                ],
                uv: SDL_FRect(x: 0, y: 0, w: 0.5, h: 0.5),
                color: (255, 255, 255, 255),
                entityIndex: 4)])

        let region = (minX: -100.0, minY: -100.0, maxX: 100.0, maxY: 100.0)
        guard let legacy = CADVertexBufferBuilder.tessellate(
            [fill, aaLine, strokeLine, glyph],
            cameraZoom: 2.0,
            pixelScale: 1.0,
            antiAliasLines: true,
            hairlineQuads: true,
            region: region,
            mutationGen: 1,
            gpuStrokes: true,
            coversEntireDrawing: true,
            preconvertUnified: false),
              let preconverted = CADVertexBufferBuilder.tessellate(
                [fill, aaLine, strokeLine, glyph],
                cameraZoom: 2.0,
                pixelScale: 1.0,
                antiAliasLines: true,
                hairlineQuads: true,
                region: region,
                mutationGen: 1,
                gpuStrokes: true,
                coversEntireDrawing: true,
                preconvertUnified: true)
        else {
            return XCTFail("tessellate returned nil")
        }

        let expectedUnified = UnifiedVertexConverter.convert(legacy.vertices, modeRuns: legacy.modeRuns)
        XCTAssertTrue(preconverted.coversEntireDrawing)
        XCTAssertEqual(preconverted.vertexCount, legacy.vertexCount)
        XCTAssertGreaterThan(preconverted.vertexCount, 0)
        XCTAssertTrue(preconverted.vertices.isEmpty)
        XCTAssertTrue(preconverted.modeRuns.isEmpty)
        XCTAssertEqual(preconverted.strokeCount, legacy.strokeCount)
        guard let actualUnified = preconverted.unifiedVertices else {
            return XCTFail("preconverted unifiedVertices is nil")
        }
        XCTAssertEqual(actualUnified.count, expectedUnified.count)
        let bytesMatch = actualUnified.withUnsafeBytes { a in
            expectedUnified.withUnsafeBytes { b in
                a.count == b.count && memcmp(a.baseAddress!, b.baseAddress!, a.count) == 0
            }
        }
        XCTAssertTrue(bytesMatch, "preconverted UnifiedCADVertex buffer differed from UnifiedVertexConverter.convert")
    }

    func testFullDrawingRelativePointSizeUsesPointReferenceHeight() {
        let pt = TessInput(
            type: .point,
            points: [SDL_FPoint(x: 10, y: 20)],
            rects: [],
            corners: [],
            color: (255, 255, 255, 255),
            lineWeight: 0.25,
            geomWidth: 0,
            entityIndex: 1,
            pointStyle: 3,
            pointSize: -5)

        guard let result = CADVertexBufferBuilder.tessellate(
            [pt],
            cameraZoom: 1.0,
            pixelScale: 1.0,
            antiAliasLines: true,
            hairlineQuads: true,
            region: (minX: -10, minY: -10, maxX: 10, maxY: 10),
            mutationGen: 1,
            gpuStrokes: true,
            coversEntireDrawing: true,
            pointReferenceHeight: 200.0)
        else {
            return XCTFail("tessellate returned nil")
        }

        XCTAssertTrue(result.hasZoomDependentGeometry)
        XCTAssertEqual(result.strokeCount, 2)
        // 5% of 200 = 10 world units total => half-size = 5.0 around (10, 20).
        XCTAssertEqual(result.strokes[0].ax, 5.0, accuracy: 1e-4)
        XCTAssertEqual(result.strokes[0].ay, 15.0, accuracy: 1e-4)
        XCTAssertEqual(result.strokes[0].bx, 15.0, accuracy: 1e-4)
        XCTAssertEqual(result.strokes[0].by, 25.0, accuracy: 1e-4)
    }

    func testFullDrawingCappedFlagPropagates() {
        let inputs = (0..<5).map { i in
            TessInput(
                type: .fillRect,
                points: [],
                rects: [SDL_FRect(x: Float(i * 10), y: 0, w: 5, h: 5)],
                corners: [],
                color: (255, 255, 255, 255),
                lineWeight: 0,
                geomWidth: 0,
                entityIndex: UInt32(i + 1))
        }
        guard let result = CADVertexBufferBuilder.tessellate(
            inputs,
            cameraZoom: 1.0,
            pixelScale: 1.0,
            antiAliasLines: false,
            hairlineQuads: true,
            region: (minX: -100, minY: -100, maxX: 100, maxY: 100),
            mutationGen: 7,
            maxTotalVertsOverride: 4,
            gpuStrokes: true,
            coversEntireDrawing: true,
            preconvertUnified: true)
        else {
            return XCTFail("tessellate returned nil")
        }

        XCTAssertTrue(result.coversEntireDrawing)
        XCTAssertTrue(result.capped)
        XCTAssertFalse(EngineRenderer.shouldRetainFullDrawing(
            estimatedElements: 100, budget: 1000, enabled: true, cappedForCurrentMutation: true))
    }

    func testBatchCoalescingCollapsesInterleavedStreamsAndPreservesMasksAndGlyphs() {
        var inputs: [TessInput] = []
        for i in 0..<20 {
            let x = Float(i * 10)
            inputs.append(TessInput(
                type: .fillRect,
                points: [],
                rects: [SDL_FRect(x: x, y: 0, w: 5, h: 5)],
                corners: [],
                color: (200, 50, 50, 255),
                lineWeight: 0,
                geomWidth: 0,
                entityIndex: UInt32(i * 4 + 1),
                sortZ: Double(i * 4 + 1)))
            inputs.append(TessInput(
                type: .line,
                points: [SDL_FPoint(x: x, y: 0), SDL_FPoint(x: x + 8, y: 8)],
                rects: [],
                corners: [],
                color: (0, 255, 0, 255),
                lineWeight: 0.25,
                geomWidth: 0,
                entityIndex: UInt32(i * 4 + 2),
                sortZ: Double(i * 4 + 2)))
            inputs.append(TessInput(
                type: .fillRect,
                points: [],
                rects: [SDL_FRect(x: x, y: 10, w: 6, h: 6)],
                corners: [],
                color: (10, 10, 10, 255),
                lineWeight: 0,
                geomWidth: 0,
                entityIndex: UInt32(i * 4 + 3),
                sortZ: Double(i * 4 + 3),
                isBackgroundMask: true))
            inputs.append(TessInput(
                type: .fillRect,
                points: [],
                rects: [],
                corners: [],
                color: (255, 255, 255, 255),
                lineWeight: 0,
                geomWidth: 0,
                entityIndex: UInt32(i * 4 + 4),
                sortZ: Double(i * 4 + 4),
                glyphs: [GlyphQuad(
                    corners: [
                        SDL_FPoint(x: x, y: 16),
                        SDL_FPoint(x: x + 6, y: 16),
                        SDL_FPoint(x: x + 6, y: 10),
                        SDL_FPoint(x: x, y: 10),
                    ],
                    uv: SDL_FRect(x: 0, y: 0, w: 0.25, h: 0.25),
                    color: (255, 255, 255, 255),
                    entityIndex: UInt32(i * 4 + 4))]))
        }

        let region = (minX: -100.0, minY: -100.0, maxX: 500.0, maxY: 100.0)
        guard let uncoalesced = CADVertexBufferBuilder.tessellate(
            inputs, cameraZoom: 2.0, pixelScale: 1.0,
            antiAliasLines: true, hairlineQuads: true, region: region,
            mutationGen: 1, gpuStrokes: true, coalesceBatches: false),
              let coalesced = CADVertexBufferBuilder.tessellate(
                inputs, cameraZoom: 2.0, pixelScale: 1.0,
                antiAliasLines: true, hairlineQuads: true, region: region,
                mutationGen: 1, gpuStrokes: true, coalesceBatches: true)
        else {
            return XCTFail("tessellate returned nil")
        }

        XCTAssertGreaterThanOrEqual(uncoalesced.batches.count, 20)
        XCTAssertEqual(coalesced.batches.map(\.pipelineType), [.triangle, .gpuStroke, .triangle])
        XCTAssertEqual(coalesced.vertexCount, uncoalesced.vertexCount)
        XCTAssertEqual(coalesced.strokeCount, uncoalesced.strokeCount)
        // Batch 0 = 20 fills (120 verts); Batch 1 = 20 strokes; Batch 2 = 20 masks + 20 glyphs (240 verts).
        XCTAssertEqual(coalesced.batches[0].vertexCount, 20 * 6)
        XCTAssertEqual(coalesced.batches[1].vertexCount, 20)
        XCTAssertEqual(coalesced.batches[2].vertexCount, 40 * 6)
    }

    func testBatchCoalescingIgnoresSequentialDrawOrderAndPreservesImageBarriers() {
        let baseStroke = TessInput(
            type: .line,
            points: [SDL_FPoint(x: 0, y: 0), SDL_FPoint(x: 10, y: 0)],
            rects: [], corners: [], color: (255, 255, 255, 255),
            lineWeight: 0.25, geomWidth: 0, entityIndex: 1, sortZ: 1, drawOrder: 0)
        let baseFill = TessInput(
            type: .fillRect,
            points: [], rects: [SDL_FRect(x: 0, y: 0, w: 4, h: 4)],
            corners: [], color: (255, 0, 0, 255),
            lineWeight: 0, geomWidth: 0, entityIndex: 2, sortZ: 2, drawOrder: 1)
        let baseStroke2 = TessInput(
            type: .line,
            points: [SDL_FPoint(x: 0, y: 2), SDL_FPoint(x: 10, y: 2)],
            rects: [], corners: [], color: (255, 255, 0, 255),
            lineWeight: 0.25, geomWidth: 0, entityIndex: 3, sortZ: 3, drawOrder: 2)
        let img = TessInput(
            type: .fillRect,
            points: [], rects: [],
            corners: [
                SDL_FPoint(x: 0, y: 0), SDL_FPoint(x: 10, y: 0),
                SDL_FPoint(x: 10, y: 10), SDL_FPoint(x: 0, y: 10),
            ],
            color: (255, 255, 255, 255),
            lineWeight: 0, geomWidth: 0, entityIndex: 4, sortZ: 4,
            imageName: "photo", drawOrder: 3)
        let topStroke = TessInput(
            type: .line,
            points: [SDL_FPoint(x: 0, y: 5), SDL_FPoint(x: 10, y: 5)],
            rects: [], corners: [], color: (0, 255, 0, 255),
            lineWeight: 0.25, geomWidth: 0, entityIndex: 5, sortZ: 5, drawOrder: 4)
        let topFill = TessInput(
            type: .fillRect,
            points: [], rects: [SDL_FRect(x: 1, y: 1, w: 4, h: 4)],
            corners: [], color: (0, 0, 255, 255),
            lineWeight: 0, geomWidth: 0, entityIndex: 6, sortZ: 6, drawOrder: 5)
        let topStroke2 = TessInput(
            type: .line,
            points: [SDL_FPoint(x: 0, y: 7), SDL_FPoint(x: 10, y: 7)],
            rects: [], corners: [], color: (0, 255, 255, 255),
            lineWeight: 0.25, geomWidth: 0, entityIndex: 7, sortZ: 7, drawOrder: 6)

        guard let result = CADVertexBufferBuilder.tessellate(
            [baseStroke, baseFill, baseStroke2, img, topStroke, topFill, topStroke2],
            cameraZoom: 1.0, pixelScale: 1.0,
            antiAliasLines: true, hairlineQuads: true,
            region: (minX: -10, minY: -10, maxX: 20, maxY: 20),
            mutationGen: 1, gpuStrokes: true, coalesceBatches: true)
        else {
            return XCTFail("tessellate returned nil")
        }

        // Sequential drawOrder values must NOT split batches; only the raster image acts as a barrier.
        XCTAssertEqual(result.batches.map(\.pipelineType), [.triangle, .gpuStroke, .textured, .triangle, .gpuStroke])
        XCTAssertEqual(result.batches[2].imageName, "photo")
        XCTAssertEqual(result.strokes.map(\.entityIndex), [1, 3, 5, 7])
    }

    func testMergeImageInputsLinearMergeMatchesSortedOrder() {
        func makeVec(z: Double) -> TessInput {
            TessInput(
                type: .line,
                points: [SDL_FPoint(x: 0, y: 0), SDL_FPoint(x: 1, y: 1)],
                rects: [], corners: [], color: (255, 255, 255, 255),
                lineWeight: 0.25, geomWidth: 0, entityIndex: 1, sortZ: z)
        }
        let images = [
            TessInput(
                type: .fillRect, points: [], rects: [],
                corners: [
                    SDL_FPoint(x: 0, y: 0), SDL_FPoint(x: 5, y: 0),
                    SDL_FPoint(x: 5, y: 5), SDL_FPoint(x: 0, y: 5),
                ],
                color: (255, 255, 255, 255), lineWeight: 0, geomWidth: 0,
                entityIndex: 2, sortZ: 25, imageName: "imgA"),
            TessInput(
                type: .fillRect, points: [], rects: [],
                corners: [
                    SDL_FPoint(x: 0, y: 0), SDL_FPoint(x: 5, y: 0),
                    SDL_FPoint(x: 5, y: 5), SDL_FPoint(x: 0, y: 5),
                ],
                color: (255, 255, 255, 255), lineWeight: 0, geomWidth: 0,
                entityIndex: 3, sortZ: 5, imageName: "imgB"),
        ]
        let glyphs = [
            TessInput(
                type: .fillRect, points: [], rects: [], corners: [],
                color: (255, 255, 255, 255), lineWeight: 0, geomWidth: 0,
                entityIndex: 4, sortZ: 15,
                glyphs: [GlyphQuad(
                    corners: [
                        SDL_FPoint(x: 0, y: 5), SDL_FPoint(x: 5, y: 5),
                        SDL_FPoint(x: 5, y: 0), SDL_FPoint(x: 0, y: 0),
                    ],
                    uv: SDL_FRect(x: 0, y: 0, w: 0.25, h: 0.25),
                    color: (255, 255, 255, 255), entityIndex: 4)]),
        ]

        let sortedMerged = EngineRenderer.mergeImageInputs(
            [makeVec(z: 0), makeVec(z: 10), makeVec(z: 20), makeVec(z: 30)],
            images: images, glyphs: glyphs, region: nil, origin: .zero)
        XCTAssertEqual(sortedMerged.map(\.sortZ), [0, 5, 10, 15, 20, 25, 30])

        let unsortedMerged = EngineRenderer.mergeImageInputs(
            [makeVec(z: 30), makeVec(z: 0), makeVec(z: 20), makeVec(z: 10)],
            images: images, glyphs: glyphs, region: nil, origin: .zero)
        XCTAssertEqual(unsortedMerged.map(\.sortZ), [0, 5, 10, 15, 20, 25, 30])
    }

    func testCurveLODUnboundedAppliedSatisfiesSameBandAnyViewport() {
        let box = ScreenTessellationViewport(minX: 0, minY: 0, maxX: 100, maxY: 100)
        func ctx(band: Int, vp: ScreenTessellationViewport?) -> CurveScreenTessellationContext {
            CurveScreenTessellationContext(
                pixelsPerUnit: 100, band: band,
                designZoom: CurveScreenTessellation.designZoom(for: band), viewport: vp)
        }
        XCTAssertTrue(CADRendererBridge.isCurveLODContainedSatisfied(
            applied: ctx(band: 6, vp: nil), desired: ctx(band: 6, vp: nil)))
        XCTAssertTrue(CADRendererBridge.isCurveLODContainedSatisfied(
            applied: ctx(band: 6, vp: nil), desired: ctx(band: 6, vp: box)))
        XCTAssertFalse(CADRendererBridge.isCurveLODContainedSatisfied(
            applied: ctx(band: 6, vp: nil), desired: ctx(band: 7, vp: box)))
        XCTAssertFalse(CADRendererBridge.isCurveLODContainedSatisfied(
            applied: ctx(band: 6, vp: box), desired: ctx(band: 6, vp: nil)))
    }

    func testReplacePayloadInPlaceSkipsNoOpMutationGenBump() {
        let geometry = GeometryManager()
        let id = geometry.addLine(x1: 1, y1: 2, x2: 3, y2: 4)
        let genAfterAdd = geometry.mutationGeneration

        let unchanged = geometry.replacePayloadInPlace(
            id: id,
            points: [SDL_FPoint(x: 1, y: 2), SDL_FPoint(x: 3, y: 4)],
            rects: [], corners: [])
        XCTAssertEqual(unchanged, .swapped)
        XCTAssertEqual(geometry.mutationGeneration, genAfterAdd)

        let changed = geometry.replacePayloadInPlace(
            id: id,
            points: [SDL_FPoint(x: 1, y: 2), SDL_FPoint(x: 5, y: 6)],
            rects: [], corners: [])
        XCTAssertEqual(changed, .swapped)
        XCTAssertEqual(geometry.mutationGeneration, genAfterAdd + 1)
    }

    func testZoomFreeGPUSkipsPolylineDecimationHatchBackstopAndGlyphFade() {
        // Dense sub-pixel polyline (100 points inside 1 world unit at zoom=1).
        let densePts = (0..<100).map { i in
            SDL_FPoint(x: Float(i) * 0.005, y: Float(i % 2) * 0.005)
        }
        let densePoly = TessInput(
            type: .lines,
            points: densePts,
            rects: [], corners: [],
            color: (255, 255, 255, 255),
            lineWeight: 0.25, geomWidth: 0,
            entityIndex: 1)
        // Hatch line well below 1px spacing at zoom=1.
        let denseHatch = TessInput(
            type: .line,
            points: [SDL_FPoint(x: 0, y: 0), SDL_FPoint(x: 10, y: 0)],
            rects: [], corners: [],
            color: (200, 200, 200, 255),
            lineWeight: 0.25, geomWidth: 0,
            entityIndex: 2,
            isHatchLine: true,
            hatchSpacing: 0.1)
        // Tiny SDF glyph (< 3px at zoom=1).
        let tinyGlyph = TessInput(
            type: .fillRect,
            points: [], rects: [], corners: [],
            color: (255, 255, 255, 255),
            lineWeight: 0, geomWidth: 0,
            entityIndex: 3,
            glyphs: [GlyphQuad(
                corners: [
                    SDL_FPoint(x: 0, y: 1),
                    SDL_FPoint(x: 1, y: 1),
                    SDL_FPoint(x: 1, y: 0),
                    SDL_FPoint(x: 0, y: 0),
                ],
                uv: SDL_FRect(x: 0, y: 0, w: 0.25, h: 0.25),
                color: (255, 255, 255, 255),
                entityIndex: 3)])

        guard let result = CADVertexBufferBuilder.tessellate(
            [densePoly, denseHatch, tinyGlyph],
            cameraZoom: 1.0,
            pixelScale: 1.0,
            antiAliasLines: true,
            hairlineQuads: true,
            region: (minX: -10, minY: -10, maxX: 20, maxY: 20),
            mutationGen: 1,
            gpuStrokes: true,
            zoomFreeGPU: true)
        else {
            return XCTFail("tessellate returned nil")
        }

        XCTAssertFalse(result.hasZoomDependentGeometry)
        // All 99 polyline segments + 1 dense hatch segment emitted undecimated.
        XCTAssertEqual(result.strokeCount, 100)
        // Tiny glyph quad emitted at full alpha (GPU shader handles 3-5px fade).
        XCTAssertEqual(result.vertexCount, 6)
        XCTAssertEqual(result.vertices[0].a, 1.0, accuracy: 1e-5)
    }

    func testAllowSolidificationFalseDisablesSolidificationFlagAndUniformLayout() {
        let defaultCtx = CurveScreenTessellationContext.forPixelsPerUnit(10.0)
        XCTAssertEqual(defaultCtx?.allowSolidification, true)
        let noSolidCtx = CurveScreenTessellationContext.forPixelsPerUnit(10.0, allowSolidification: false)
        XCTAssertEqual(noSolidCtx?.allowSolidification, false)

        XCTAssertEqual(MemoryLayout<UnifiedFragUniform>.size, 16)
        let u = UnifiedFragUniform(
            atlasSize: 2048, sdfSpreadPx: 8,
            glyphFadeMinScale: 3.0 / 64.0, glyphFadeMaxScale: 5.0 / 64.0)
        XCTAssertEqual(u.glyphFadeMinScale, 3.0 / 64.0, accuracy: 1e-6)
        XCTAssertEqual(u.glyphFadeMaxScale, 5.0 / 64.0, accuracy: 1e-6)
    }

    func testBlockNestedSHXTextDoesNotSolidifyWhenAllowSolidificationFalse() async {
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

        let solidifyCtx = CurveScreenTessellationContext(
            pixelsPerUnit: 0.02, band: 0, designZoom: 0.02,
            allowSolidification: true)
        let solidPlan = await CADRendererBridge.computeSpecsWithCurvePlan(
            fromSnapshot: snapshot, simplifyComplexBlocks: false,
            curveTessellation: solidifyCtx)
        let solidSpecs = solidPlan.results.flatMap(\.specs)
        XCTAssertEqual(solidSpecs.count, 1)
        XCTAssertEqual(solidSpecs.first?.type, .fillRect)

        let noSolidCtx = CurveScreenTessellationContext(
            pixelsPerUnit: 0.02, band: 0, designZoom: 0.02,
            allowSolidification: false)
        let textPlan = await CADRendererBridge.computeSpecsWithCurvePlan(
            fromSnapshot: snapshot, simplifyComplexBlocks: false,
            curveTessellation: noSolidCtx)
        let textSpecs = textPlan.results.flatMap(\.specs)
        XCTAssertFalse(textSpecs.contains { $0.type == .fillRect },
                       "block-nested SHX text must not emit solid fill block when allowSolidification is false")
        XCTAssertGreaterThan(textSpecs.count, 0,
                             "block-nested SHX text must emit stroke geometry when allowSolidification is false")
    }

    func testUUIDLessThanMatchesStringOrder() {
        let uuids = (0..<200).map { _ in UUID() }
        for a in uuids {
            XCTAssertFalse(CADRendererBridge.uuidLessThan(a, a))
        }
        for i in 0..<(uuids.count - 1) {
            let a = uuids[i]
            let b = uuids[i + 1]
            XCTAssertEqual(
                CADRendererBridge.uuidLessThan(a, b),
                a.uuidString < b.uuidString,
                "Mismatch for \(a.uuidString) vs \(b.uuidString)")
        }
    }

    func testComputeSpecsPreservesDrawOrderAndTieBreakAndRespectsCancellation() async {
        let layerID = UUID()
        let layer = Layer(name: "0", color: .white)
        let hA = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let hB = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let hC = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
        var eA = CADEntity(handle: hA, layerID: layerID, localGeometry: [.line(start: .zero, end: Vector3(x: 10, y: 0, z: 0))])
        var eB = CADEntity(handle: hB, layerID: layerID, localGeometry: [.line(start: .zero, end: Vector3(x: 20, y: 0, z: 0))])
        var eC = CADEntity(handle: hC, layerID: layerID, localGeometry: [.line(start: .zero, end: Vector3(x: 30, y: 0, z: 0))])
        eA.drawOrder = 20
        eB.drawOrder = 10
        eC.drawOrder = 10
        let snapshot = CADDocumentSnapshot(
            layers: [layerID: layer],
            blocks: [:],
            entities: [hA: eA, hB: eB, hC: eC],
            constraints: [:],
            solvedTransforms: [:],
            activeLayerID: layerID,
            unit: .millimeter,
            textStyleFonts: [:])

        let result = await CADRendererBridge.computeSpecsWithCurvePlan(
            fromSnapshot: snapshot, simplifyComplexBlocks: false)
        let ordered = result.results.sorted {
            let za = $0.specs.first?.z ?? 0
            let zb = $1.specs.first?.z ?? 0
            return za < zb
        }
        XCTAssertEqual(ordered.map { $0.handle }, [hB, hC, hA])
        XCTAssertEqual(result.handleDrawOrders[hA], 20)
        XCTAssertEqual(result.handleDrawOrders[hB], 10)
        XCTAssertEqual(result.handleDrawOrders[hC], 10)

        let cancelledTask = Task { () -> Int in
            withUnsafeCurrentTask { $0?.cancel() }
            let out = await CADRendererBridge.computeSpecsWithCurvePlan(
                fromSnapshot: snapshot, simplifyComplexBlocks: false)
            return out.results.count
        }
        let cancelledCount = await cancelledTask.value
        XCTAssertEqual(cancelledCount, 0)
    }

    func testDefaultFullDrawingBudgetRetainsNormalButCullsMegaDrawings() {
        XCTAssertEqual(EngineRenderer.defaultFullDrawingElementBudget, 1_000_000)
        XCTAssertTrue(EngineRenderer.shouldRetainFullDrawing(
            estimatedElements: 350_000,
            budget: EngineRenderer.defaultFullDrawingElementBudget,
            enabled: true,
            cappedForCurrentMutation: false))
        XCTAssertFalse(EngineRenderer.shouldRetainFullDrawing(
            estimatedElements: 5_104_967,
            budget: EngineRenderer.defaultFullDrawingElementBudget,
            enabled: true,
            cappedForCurrentMutation: false))
    }

    func testDenseHairlineDegradeUsesLineListOnViewportCulledMegaBuild() {
        var hairlines: [TessInput] = []
        for i in 0..<4 {
            let x0 = Float(i * 100)
            let x1 = x0 + Float(50)
            hairlines.append(TessInput(
                type: .lines,
                points: [SDL_FPoint(x: x0, y: 0), SDL_FPoint(x: x1, y: 0)],
                rects: [],
                corners: [],
                color: (255, 255, 255, 255),
                lineWeight: 0.25,
                geomWidth: 0,
                entityIndex: UInt32(i + 1)))
        }
        let weighted = TessInput(
            type: .line,
            points: [SDL_FPoint(x: 0, y: 50), SDL_FPoint(x: 100, y: 50)],
            rects: [],
            corners: [],
            color: (255, 0, 0, 255),
            lineWeight: 0.5,
            geomWidth: 0,
            entityIndex: 99)
        let region = (minX: -1000.0, minY: -1000.0, maxX: 1000.0, maxY: 1000.0)

        guard let degraded = CADVertexBufferBuilder.tessellate(
            hairlines + [weighted],
            cameraZoom: 1.0,
            pixelScale: 1.0,
            antiAliasLines: true,
            hairlineQuads: true,
            region: region,
            mutationGen: 1,
            hairlineBudgetOverride: 12,
            gpuStrokes: true,
            coversEntireDrawing: false)
        else {
            return XCTFail("degraded tessellate returned nil")
        }
        XCTAssertTrue(degraded.batches.contains { $0.pipelineType == CADPipelineType.line })
        XCTAssertTrue(degraded.batches.contains { $0.pipelineType == CADPipelineType.gpuStroke })
        XCTAssertEqual(degraded.strokeCount, 1)
        XCTAssertEqual(degraded.vertexCount, 8)
        XCTAssertTrue(degraded.hasZoomDependentGeometry)

        guard let retained = CADVertexBufferBuilder.tessellate(
            hairlines + [weighted],
            cameraZoom: 1.0,
            pixelScale: 1.0,
            antiAliasLines: true,
            hairlineQuads: true,
            region: region,
            mutationGen: 1,
            hairlineBudgetOverride: 12,
            gpuStrokes: true,
            coversEntireDrawing: true)
        else {
            return XCTFail("retained tessellate returned nil")
        }
        XCTAssertFalse(retained.batches.contains { $0.pipelineType == CADPipelineType.line })
        XCTAssertEqual(retained.strokeCount, 5)
    }

    func testBlockLODFlipBoundaryAndMegaDrawingAutoCollapseGate() {
        var boundary = BlockLOD.FlipBoundary()
        boundary.record(worldDiagonal: 10.0, collapsed: true)
        boundary.record(worldDiagonal: 100.0, collapsed: false)

        // At zoom 0.2: 10*0.2 = 2 < 6 (stays collapsed), 100*0.2 = 20 >= 6 (stays expanded)
        XCTAssertFalse(boundary.wouldFlip(atDesignZoom: 0.2))
        // At zoom 0.8: 10*0.8 = 8 >= 6 (collapsed block would expand)
        XCTAssertTrue(boundary.wouldFlip(atDesignZoom: 0.8))
        // At zoom 0.05: 100*0.05 = 5 < 6 (expanded block would collapse)
        XCTAssertTrue(boundary.wouldFlip(atDesignZoom: 0.05))

        XCTAssertFalse(BlockLOD.shouldAutoCollapse(entityCount: 926_318, blockInsertCount: 282))
        XCTAssertTrue(BlockLOD.shouldAutoCollapse(entityCount: 11_000, blockInsertCount: 657))
        XCTAssertTrue(BlockLOD.shouldAutoCollapse(entityCount: 100_000, blockInsertCount: 10_000))
    }
}
