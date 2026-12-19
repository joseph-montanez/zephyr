import XCTest
@testable import ZephyrCore
import SwiftSDL

@MainActor
final class GPUStrokeTests: XCTestCase {

    func testStrokeInstanceMemoryLayoutAndOffsets() {
        XCTAssertEqual(MemoryLayout<CADStrokeInstance>.stride, 32)
        XCTAssertEqual(MemoryLayout<CADStrokeInstance>.size, 32)
        XCTAssertEqual(MemoryLayout<CADStrokeInstance>.offset(of: \.ax), CADStrokeInstance.offAx)
        XCTAssertEqual(MemoryLayout<CADStrokeInstance>.offset(of: \.ay), CADStrokeInstance.offAy)
        XCTAssertEqual(MemoryLayout<CADStrokeInstance>.offset(of: \.bx), CADStrokeInstance.offBx)
        XCTAssertEqual(MemoryLayout<CADStrokeInstance>.offset(of: \.by), CADStrokeInstance.offBy)
        XCTAssertEqual(MemoryLayout<CADStrokeInstance>.offset(of: \.color), CADStrokeInstance.offColor)
        XCTAssertEqual(MemoryLayout<CADStrokeInstance>.offset(of: \.widthPx), CADStrokeInstance.offWidthPx)
        XCTAssertEqual(MemoryLayout<CADStrokeInstance>.offset(of: \.entityIndex), CADStrokeInstance.offEntityIndex)
        XCTAssertEqual(MemoryLayout<CADStrokeInstance>.offset(of: \.flags), CADStrokeInstance.offFlags)
    }

    func testGPUStrokesEmitInstancesAndPreserveInterleavedDrawOrder() {
        let fill = TessInput(
            type: .fillRect,
            points: [],
            rects: [SDL_FRect(x: 0, y: 0, w: 10, h: 10)],
            corners: [],
            color: (255, 0, 0, 255),
            lineWeight: 0.0,
            geomWidth: 0.0,
            entityIndex: 1)
        let thinLine = TessInput(
            type: .line,
            points: [SDL_FPoint(x: 0, y: 0), SDL_FPoint(x: 20, y: 5)],
            rects: [],
            corners: [],
            color: (0, 255, 0, 255),
            lineWeight: 0.25,
            geomWidth: 0.0,
            entityIndex: 2)
        let widePolyline = TessInput(
            type: .lines,
            points: [SDL_FPoint(x: 0, y: 0), SDL_FPoint(x: 5, y: 0), SDL_FPoint(x: 10, y: 5)],
            rects: [],
            corners: [],
            color: (0, 0, 255, 255),
            lineWeight: 0.5,
            geomWidth: 0.0,
            entityIndex: 3)
        let dot = TessInput(
            type: .point,
            points: [SDL_FPoint(x: 3, y: 4)],
            rects: [],
            corners: [],
            color: (255, 255, 0, 255),
            lineWeight: 0.0,
            geomWidth: 0.0,
            entityIndex: 4,
            pointStyle: 0)
        let fill2 = TessInput(
            type: .fillRect,
            points: [],
            rects: [SDL_FRect(x: 20, y: 20, w: 5, h: 5)],
            corners: [],
            color: (255, 255, 255, 255),
            lineWeight: 0.0,
            geomWidth: 0.0,
            entityIndex: 5)

        guard let result = CADVertexBufferBuilder.tessellate(
            [fill, thinLine, widePolyline, dot, fill2],
            cameraZoom: 2.0,
            pixelScale: 1.0,
            antiAliasLines: true,
            hairlineQuads: true,
            region: (minX: -100, minY: -100, maxX: 100, maxY: 100),
            mutationGen: 1,
            gpuStrokes: true)
        else {
            return XCTFail("tessellate returned nil")
        }

        // Only the 2 fills emit CADVertex (6 verts each); strokes emit 1 + 2 + 1 = 4 instances.
        XCTAssertEqual(result.vertexCount, 12)
        XCTAssertEqual(result.strokeCount, 4)
        XCTAssertFalse(result.hasZoomDependentGeometry)

        // modeRuns must strictly tile [0, vertices.count).
        var cursor: UInt32 = 0
        for run in result.modeRuns {
            XCTAssertEqual(run.firstVertex, cursor)
            cursor += run.vertexCount
        }
        XCTAssertEqual(cursor, UInt32(result.vertices.count))

        // Batches stay in exact interleaved draw order: fill, merged gpuStroke, fill.
        XCTAssertEqual(result.batches.map(\.pipelineType), [.triangle, .gpuStroke, .triangle])
        XCTAssertEqual(result.batches[0].firstVertex, 0)
        XCTAssertEqual(result.batches[0].vertexCount, 6)
        XCTAssertEqual(result.batches[1].firstVertex, 0)
        XCTAssertEqual(result.batches[1].vertexCount, 4)
        XCTAssertEqual(result.batches[2].firstVertex, 6)
        XCTAssertEqual(result.batches[2].vertexCount, 6)

        XCTAssertEqual(result.strokes[0].entityIndex, 2)
        XCTAssertEqual(result.strokes[0].flags, CADStrokeInstance.flagAntiAlias)
        XCTAssertEqual(result.strokes[1].entityIndex, 3)
        XCTAssertEqual(result.strokes[2].entityIndex, 3)
        XCTAssertEqual(result.strokes[3].entityIndex, 4)
        XCTAssertEqual(result.strokes[3].flags, CADStrokeInstance.flagDot)
    }

    func testWorldWidthAndVariableWidthStayOnCPUQuadPath() {
        let geomLine = TessInput(
            type: .line,
            points: [SDL_FPoint(x: 0, y: 0), SDL_FPoint(x: 10, y: 0)],
            rects: [],
            corners: [],
            color: (255, 255, 255, 255),
            lineWeight: 0.0,
            geomWidth: 2.0,
            entityIndex: 10)
        let tapered = TessInput(
            type: .lines,
            points: [SDL_FPoint(x: 0, y: 0), SDL_FPoint(x: 10, y: 0)],
            rects: [],
            corners: [],
            color: (255, 255, 255, 255),
            lineWeight: 0.0,
            geomWidth: 0.0,
            segmentLineWeights: [1.5],
            entityIndex: 11)

        guard let result = CADVertexBufferBuilder.tessellate(
            [geomLine, tapered],
            cameraZoom: 1.0,
            pixelScale: 1.0,
            antiAliasLines: true,
            hairlineQuads: true,
            region: (minX: -100, minY: -100, maxX: 100, maxY: 100),
            mutationGen: 1,
            gpuStrokes: true)
        else {
            return XCTFail("tessellate returned nil")
        }

        XCTAssertEqual(result.strokeCount, 0)
        XCTAssertEqual(result.vertexCount, 12)
        XCTAssertTrue(result.hasZoomDependentGeometry)
        XCTAssertEqual(result.batches.map(\.pipelineType), [.aaLine])
    }

    func testDualStreamChunkBatchesSplitWithIndependentLocalOffsets() {
        let batches = [
            CADDrawBatch(pipelineType: .triangle, firstVertex: 0, vertexCount: 6),
            CADDrawBatch(pipelineType: .gpuStroke, firstVertex: 0, vertexCount: 10),
            CADDrawBatch(pipelineType: .triangle, firstVertex: 6, vertexCount: 6),
        ]
        let chunks = CADVertexBufferBuilder.chunkBatches(
            batches,
            maxVertsPerChunk: 9,
            maxStrokesPerChunk: 4)

        // Chunk 0: tri(0,6) + stroke(0,4)
        // Chunk 1: stroke(0,4)
        // Chunk 2: stroke(0,2) + tri(0,6)
        XCTAssertEqual(chunks.count, 3)

        XCTAssertEqual(chunks[0].map(\.pipelineType), [.triangle, .gpuStroke])
        XCTAssertEqual(chunks[0][0].firstVertex, 0)
        XCTAssertEqual(chunks[0][0].vertexCount, 6)
        XCTAssertEqual(chunks[0][1].firstVertex, 0)
        XCTAssertEqual(chunks[0][1].vertexCount, 4)

        XCTAssertEqual(chunks[1].map(\.pipelineType), [.gpuStroke])
        XCTAssertEqual(chunks[1][0].firstVertex, 0)
        XCTAssertEqual(chunks[1][0].vertexCount, 4)

        XCTAssertEqual(chunks[2].map(\.pipelineType), [.gpuStroke, .triangle])
        XCTAssertEqual(chunks[2][0].firstVertex, 0)
        XCTAssertEqual(chunks[2][0].vertexCount, 2)
        XCTAssertEqual(chunks[2][1].firstVertex, 0)
        XCTAssertEqual(chunks[2][1].vertexCount, 6)
    }

    func testZoomStabilityWithGPUStrokes() {
        // Pure GPU strokes (no zoom-dependent geometry): never invalidate on zoom.
        XCTAssertTrue(EngineRenderer.isZoomStable(1000.0, 1.0, hasZoomDependentGeometry: false, gpuStrokes: true))
        XCTAssertTrue(EngineRenderer.isZoomStable(0.001, 1.0, hasZoomDependentGeometry: false, gpuStrokes: true))
        XCTAssertFalse(EngineRenderer.isZoomStable(0.0, 1.0, hasZoomDependentGeometry: false, gpuStrokes: true))

        // Zoom-dependent geometry widens to full octave (2x) with 15% hysteresis.
        XCTAssertTrue(EngineRenderer.isZoomStable(1.8, 1.0, hasZoomDependentGeometry: true, gpuStrokes: true))
        XCTAssertFalse(EngineRenderer.isZoomStable(2.0, 1.0, hasZoomDependentGeometry: true, gpuStrokes: true))
        XCTAssertTrue(EngineRenderer.isZoomStable(1.08, 0.98, hasZoomDependentGeometry: true, gpuStrokes: true))
    }
}
