import XCTest
@testable import ZephyrCore

/// Locks the Step 1 vertex contract: 32-byte stride, exact field
/// offsets, little-endian RGBA8 packing, and clamp/NaN safety in the
/// compatibility init (UInt32 conversion traps out of range).
final class UnifiedVertexTests: XCTestCase {
    func testStrideIs32() {
        XCTAssertEqual(MemoryLayout<UnifiedCADVertex>.stride, 32)
    }

    func testFieldOffsets() {
        XCTAssertEqual(MemoryLayout<UnifiedCADVertex>.offset(of: \.x), 0)
        XCTAssertEqual(MemoryLayout<UnifiedCADVertex>.offset(of: \.y), 4)
        XCTAssertEqual(MemoryLayout<UnifiedCADVertex>.offset(of: \.u), 8)
        XCTAssertEqual(MemoryLayout<UnifiedCADVertex>.offset(of: \.v), 12)
        XCTAssertEqual(MemoryLayout<UnifiedCADVertex>.offset(of: \.color), 16)
        XCTAssertEqual(MemoryLayout<UnifiedCADVertex>.offset(of: \.entityIndex), 20)
        XCTAssertEqual(MemoryLayout<UnifiedCADVertex>.offset(of: \.mode), 24)
        XCTAssertEqual(MemoryLayout<UnifiedCADVertex>.offset(of: \.aux), 28)
    }

    /// Asymmetric channels catch RGBA-vs-ABGR byte swaps; pure red is
    /// palindromic and would pass either way.
    func testAsymmetricPacking() {
        let packed = UnifiedCADVertex.packColor(r: 0x11 / 255.0, g: 0x22 / 255.0, b: 0x33 / 255.0, a: 0x44 / 255.0)
        XCTAssertEqual(packed, 0x44_33_22_11)
    }

    func testOutOfRangeClamp() {
        let packed = UnifiedCADVertex.packColor(r: -0.001, g: 1.05, b: 0.5, a: 1.0)
        XCTAssertEqual(packed & 0xFF, 0x00)
        XCTAssertEqual((packed >> 8) & 0xFF, 0xFF)
        XCTAssertEqual((packed >> 16) & 0xFF, 0x80)
    }

    func testNaNMapsToZero() {
        let packed = UnifiedCADVertex.packColor(r: .nan, g: .nan, b: .nan, a: .nan)
        XCTAssertEqual(packed, 0)
    }

    /// Step 3 fragment uniform: 16 bytes, atlas size first, spread second
    /// (matches space3/[[buffer(0)]] declarations in both shaders).
    func testFragUniformLayout() {
        XCTAssertEqual(MemoryLayout<UnifiedFragUniform>.stride, 16)
        XCTAssertEqual(MemoryLayout<UnifiedFragUniform>.offset(of: \.atlasSize), 0)
        XCTAssertEqual(MemoryLayout<UnifiedFragUniform>.offset(of: \.sdfSpreadPx), 4)
    }
}

final class UnifiedConverterTests: XCTestCase {
    private func legacyVertex(
        x: Float, y: Float, r: Float, g: Float, b: Float, a: Float, entity: UInt32 = 7
    ) -> CADVertex {
        CADVertex(x: x, y: y, r: r, g: g, b: b, a: a, entityIndex: entity)
    }

    func testLegacyConversionPreservesGeometryAndEntity() {
        let legacy = legacyVertex(x: 3.5, y: -2.25, r: 1.0, g: 0.0, b: 0.0, a: 1.0)
        let uni = UnifiedCADVertex(converting: legacy)
        XCTAssertEqual(uni.x, 3.5)
        XCTAssertEqual(uni.y, -2.25)
        XCTAssertEqual(uni.color, 0xFF_00_00_FF)
        XCTAssertEqual(uni.entityIndex, 7)
        XCTAssertEqual(uni.mode, UnifiedBatchMode.solid.rawValue)
        XCTAssertEqual(uni.aux, 0)
    }

    func testConverterPreservesOrderAndGeometry() {
        let tri = [legacyVertex(x: 0, y: 0, r: 1, g: 1, b: 1, a: 1),
                   legacyVertex(x: 1, y: 0, r: 1, g: 1, b: 1, a: 1),
                   legacyVertex(x: 0, y: 1, r: 1, g: 1, b: 1, a: 1)]
        let line = [legacyVertex(x: 5, y: 5, r: 0, g: 1, b: 0, a: 1),
                    legacyVertex(x: 9, y: 9, r: 0, g: 1, b: 0, a: 1)]
        let vertices = tri + line
        let runs = [
            ModeRun(firstVertex: 0, vertexCount: 3, mode: .solid),
            ModeRun(firstVertex: 3, vertexCount: 2, mode: .solid),
        ]
        // Position-preserving: every tessellated vertex converts in place,
        // so chunk-local batch offsets index the unified array directly.
        let uverts = UnifiedVertexConverter.convert(vertices, modeRuns: runs)
        XCTAssertEqual(uverts.count, 5)
        XCTAssertEqual(uverts[2].x, 0)
        XCTAssertEqual(uverts[2].y, 1)
        XCTAssertEqual(uverts[3].x, 5)
        XCTAssertTrue(uverts.allSatisfy { $0.mode == UnifiedBatchMode.solid.rawValue })
    }

    func testConverterTagsAALineRunsWithMode2() {
        // AA quads keep the tessellator's (coreHalf, signedDist) uv pair;
        // the converter must tag them aaLine so the uber-shader applies
        // the analytical coverage formula instead of solid fill.
        let quad = (0..<6).map { i in
            CADVertex(x: Float(i), y: 0, r: 1, g: 1, b: 1, a: 1, u: 0.5, v: Float(i) - 2.5)
        }
        let runs = [ModeRun(firstVertex: 0, vertexCount: 6, mode: .aaLine)]
        let uverts = UnifiedVertexConverter.convert(quad, modeRuns: runs)
        XCTAssertEqual(uverts.count, 6)
        XCTAssertTrue(uverts.allSatisfy { $0.mode == UnifiedBatchMode.aaLine.rawValue })
        XCTAssertEqual(uverts[0].u, 0.5)
        XCTAssertEqual(uverts[0].v, -2.5)
    }

    func testConverterOrdersMixedRunsAndTags() {
        let fill = [CADVertex(x: 0, y: 0, r: 1, g: 0, b: 0, a: 1),
                    CADVertex(x: 1, y: 0, r: 1, g: 0, b: 0, a: 1),
                    CADVertex(x: 0, y: 1, r: 1, g: 0, b: 0, a: 1)]
        let line = [CADVertex(x: 5, y: 5, r: 0, g: 1, b: 0, a: 1),
                    CADVertex(x: 9, y: 9, r: 0, g: 1, b: 0, a: 1)]
        let aa = (0..<6).map { CADVertex(x: 2, y: Float($0), r: 0, g: 0, b: 1, a: 0.5, u: 1.0, v: 0.0) }
        let vertices = fill + line + aa
        let runs = [
            ModeRun(firstVertex: 0, vertexCount: 3, mode: .solid),
            ModeRun(firstVertex: 3, vertexCount: 2, mode: .solid),
            ModeRun(firstVertex: 5, vertexCount: 6, mode: .aaLine),
        ]
        let uverts = UnifiedVertexConverter.convert(vertices, modeRuns: runs)
        XCTAssertEqual(uverts.count, 11)
        XCTAssertTrue(uverts.prefix(3).allSatisfy { $0.mode == UnifiedBatchMode.solid.rawValue })
        XCTAssertTrue(uverts[3..<5].allSatisfy { $0.mode == UnifiedBatchMode.solid.rawValue })
        XCTAssertTrue(uverts.suffix(6).allSatisfy { $0.mode == UnifiedBatchMode.aaLine.rawValue })
        // Order preserved end to end.
        XCTAssertEqual(uverts[4].x, 9)
        XCTAssertEqual(uverts[5].x, 2)
    }

    func testConverterSkipsEmptyAndOutOfRangeRuns() {
        let one = [legacyVertex(x: 1, y: 2, r: 1, g: 1, b: 1, a: 1)]
        let runs = [
            ModeRun(firstVertex: 0, vertexCount: 0, mode: .aaLine),
            ModeRun(firstVertex: 0, vertexCount: 1, mode: .sdfText),
            ModeRun(firstVertex: 99, vertexCount: 4, mode: .solid),
        ]
        let uverts = UnifiedVertexConverter.convert(one, modeRuns: runs)
        XCTAssertEqual(uverts.count, 1)
        XCTAssertEqual(uverts[0].mode, UnifiedBatchMode.sdfText.rawValue)
    }
}

@MainActor
final class UnifiedAtlasTests: XCTestCase {
    func testGenerationBumpClearsDirtyRects() {
        let atlas = UnifiedAtlas()
        let gen = atlas.generation
        atlas.queueDirty(x: 0, y: 0, w: 8, h: 8)
        XCTAssertTrue(atlas.hasPendingUploads)
        atlas.bumpGeneration()
        XCTAssertEqual(atlas.generation, gen &+ 1)
        XCTAssertFalse(atlas.hasPendingUploads)
        XCTAssertTrue(atlas.takeDirty().isEmpty)
    }

    func testWhiteUVIsInsideWhiteBlock() {
        let atlas = UnifiedAtlas()
        let white = atlas.whiteUV
        let s = Float(UnifiedAtlas.size)
        XCTAssertGreaterThan(white.u, 0)
        XCTAssertLessThan(white.u, 4.0 / s + 1e-6)
        XCTAssertGreaterThan(white.v, 0)
        XCTAssertLessThan(white.v, 4.0 / s + 1e-6)
    }
}
