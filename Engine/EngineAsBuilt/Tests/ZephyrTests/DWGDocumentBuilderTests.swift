import XCTest
import Foundation
@testable import ZephyrCore

/// End-to-end native DWG decode vs dwgoracle (acadrust `DwgReader::read`)
/// entity counts. Corpus files hold exactly two LINEs:
/// (0,0,0)-(10,5,0) and (1,2,0)-(3,4,0) in DWG coordinates, which Zephyr
/// stores Y-negated like the DXF importer.
final class DWGDocumentBuilderTests: XCTestCase {

    private func goldenURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Tools/bench/golden", isDirectory: true)
            .appendingPathComponent(name)
    }

    private func linePrims(_ entities: [CADEntity]) -> [(Vector3, Vector3)] {
        entities.flatMap { entity in
            (entity.localGeometry ?? []).compactMap { prim -> (Vector3, Vector3)? in
                if case .line(let s, let e, _) = prim { return (s, e) }
                return nil
            }
        }.sorted { $0.0.x < $1.0.x }
    }

    private func checkTwoLines(fixture: String) throws {
        let url = goldenURL(fixture)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("missing fixture \(fixture)")
        }
        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        XCTAssertEqual(report.decodedEntities, 2, "\(fixture): \(report)")
        XCTAssertEqual(result.entities.count, 2, "\(fixture) model entities")
        XCTAssertTrue(result.layers.contains(where: { $0.name == "0" }), "\(fixture) layer 0")
        let lines = linePrims(result.entities)
        XCTAssertEqual(lines.count, 2, "\(fixture) line prims")
        guard lines.count == 2 else { return }
        XCTAssertEqual(lines[0].0, Vector3(x: 0, y: 0, z: 0))
        XCTAssertEqual(lines[0].1, Vector3(x: 10, y: -5, z: 0))
        XCTAssertEqual(lines[1].0, Vector3(x: 1, y: -2, z: 0))
        XCTAssertEqual(lines[1].1, Vector3(x: 3, y: -4, z: 0))
    }

    func testCorpusAC1021TwoLines() throws { try checkTwoLines(fixture: "twolines-AC1021.dwg") }
    func testCorpusAC1015TwoLines() throws { try checkTwoLines(fixture: "twolines-AC1015.dwg") }
    func testCorpusAC1018TwoLines() throws { try checkTwoLines(fixture: "twolines-AC1018.dwg") }
    func testCorpusAC1024TwoLines() throws { try checkTwoLines(fixture: "twolines-AC1024.dwg") }
    func testCorpusAC1027TwoLines() throws { try checkTwoLines(fixture: "twolines-AC1027.dwg") }
    func testCorpusAC1032TwoLines() throws { try checkTwoLines(fixture: "twolines-AC1032.dwg") }

    func testEntitiesCorpusAC1018() throws { try checkEntitiesCorpus(fixture: "entities-AC1018.dwg") }
    func testEntitiesCorpusAC1027() throws { try checkEntitiesCorpus(fixture: "entities-AC1027.dwg") }
    func testEntitiesCorpusAC1015() throws { try checkEntitiesCorpus(fixture: "entities-AC1015.dwg") }

    private func checkEntitiesCorpus(fixture: String) throws {
        let url = goldenURL(fixture)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("missing fixture \(fixture)")
        }
        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        XCTAssertEqual(report.failedRecords, 0, "\(fixture): \(report)")
        var lines = 0, polylines = 0, texts: [String] = [], fills = 0, splines = 0
        var closedPolyline = false
        var bulgedVertex = false
        for entity in result.entities {
            for prim in entity.localGeometry ?? [] {
                switch prim {
                case .line: lines += 1
                case .polyline(let path, _):
                    polylines += 1
                    closedPolyline = path.isClosed
                    bulgedVertex = path.vertices.contains { abs($0.bulge - (-0.5)) < 1e-9 }
                case .text(_, let text, _, _, _, _, _, _, _): texts.append(text)
                case .fillPolygon: fills += 1
                case .spline: splines += 1
                default: break
                }
            }
        }
        XCTAssertEqual(lines, 1, fixture)
        XCTAssertEqual(polylines, 1, fixture)
        XCTAssertTrue(closedPolyline, fixture)
        XCTAssertTrue(bulgedVertex, "\(fixture): Y-flip negates bulge")
        XCTAssertEqual(fills, 1, fixture)
        XCTAssertEqual(splines, 1, fixture)
        XCTAssertEqual(Set(texts), ["Hello", "Multi"], fixture)
    }

    func testInsertCorpusAC1018() throws { try checkInsertCorpus(fixture: "insert-AC1018.dwg") }
    func testInsertCorpusAC1027() throws { try checkInsertCorpus(fixture: "insert-AC1027.dwg") }

    private func checkInsertCorpus(fixture: String) throws {
        let url = goldenURL(fixture)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("missing fixture \(fixture)")
        }
        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        XCTAssertEqual(report.failedRecords, 0, "\(fixture): \(report)")

        let block = try XCTUnwrap(
            result.blocks.first { $0.name.uppercased() == "TESTBLK" },
            "\(fixture) block definition: \(result.blocks.map(\.name))")
        let lines = block.geometry.compactMap { prim -> (Vector3, Vector3)? in
            if case .line(let start, let end, _) = prim { return (start, end) }
            return nil
        }
        XCTAssertEqual(lines.count, 1, fixture)
        if let line = lines.first {
            XCTAssertEqual(line.0, Vector3(x: 0, y: 0, z: 0), fixture)
            XCTAssertEqual(line.1, Vector3(x: 2, y: 0, z: 0), fixture)
        }

        XCTAssertEqual(result.entities.count, 2, "\(fixture): model line + insert")
        let insert = try XCTUnwrap(
            result.entities.first { $0.blockID == block.handle },
            "\(fixture) insert entity")
        XCTAssertEqual(insert.transform.position.x, 5, accuracy: 1e-9)
        XCTAssertEqual(insert.transform.position.y, -6, accuracy: 1e-9)
        XCTAssertEqual(insert.transform.position.z, 0, accuracy: 1e-9)
        XCTAssertEqual(insert.transform.scale.x, 2, accuracy: 1e-9)
        XCTAssertEqual(insert.transform.scale.y, 3, accuracy: 1e-9)
        XCTAssertEqual(insert.transform.scale.z, 1, accuracy: 1e-9)
    }

    func testDimensionHatchCorpusAC1018() throws {
        try checkDimensionHatchCorpus(fixture: "dimhatch-AC1018.dwg")
    }

    func testDimensionHatchCorpusAC1027() throws {
        try checkDimensionHatchCorpus(fixture: "dimhatch-AC1027.dwg")
    }

    private func checkDimensionHatchCorpus(fixture: String) throws {
        let url = goldenURL(fixture)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("missing fixture \(fixture)")
        }
        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        XCTAssertEqual(report.failedRecords, 0, "\(fixture): \(report)")
        XCTAssertEqual(result.entities.count, 2, "\(fixture): dimension + hatch")

        let dimension = try XCTUnwrap(
            result.entities.first { $0.dimensionMetadata != nil },
            "\(fixture) dimension entity: \(report)")
        let metadata = try XCTUnwrap(dimension.dimensionMetadata).value
        XCTAssertEqual(metadata.type, .linearOrRotated)
        XCTAssertEqual(metadata.measurement, 10, accuracy: 1e-9)
        XCTAssertEqual(metadata.defPoint, Vector3(x: 5, y: -3, z: 0))
        XCTAssertEqual(metadata.defPoint2, Vector3(x: 0, y: 0, z: 0))
        XCTAssertEqual(metadata.defPoint3, Vector3(x: 10, y: 0, z: 0))
        XCTAssertEqual(metadata.textMidpoint, Vector3(x: 5, y: -3.5, z: 0))

        let hatchPrims = result.entities.flatMap { $0.localGeometry ?? [] }
        let hatches = hatchPrims.compactMap { prim -> (CADPolyline, String)? in
            if case .hatchPath(let boundary, _, let pattern, _, _, _, _) = prim {
                return (boundary, pattern)
            }
            return nil
        }
        XCTAssertEqual(hatches.count, 1, fixture)
        if let hatch = hatches.first {
            XCTAssertEqual(hatch.1, "SOLID")
            XCTAssertTrue(hatch.0.isClosed)
            XCTAssertEqual(
                hatch.0.vertices.map(\.position),
                [
                    Vector3(x: 0, y: 0, z: 0),
                    Vector3(x: 4, y: 0, z: 0),
                    Vector3(x: 4, y: -4, z: 0),
                    Vector3(x: 0, y: -4, z: 0),
                ])
        }
    }

    func testRealWorldSupportedCounts() throws {
        let url = URL(fileURLWithPath: "C:/dev/tmp_dwg/in.dwg")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("external sample C:/dev/tmp_dwg/in.dwg not present")
        }
        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        // Oracle totals: Line 1788, Circle 57, Arc 124, Ellipse 269,
        // LwPolyline 1, MText 164, Polyline2D 96, Solid 63, Table 1.
        var lines = 0, circles = 0, arcs = 0, ellipseLike = 0, texts = 0, fills = 0
        func count(_ prims: [CADPrimitive]) {
            for prim in prims {
                switch prim {
                case .line: lines += 1
                case .circle: circles += 1
                case .arc: arcs += 1
                case .ellipse, .polyline: ellipseLike += 1
                case .text: texts += 1
                case .fillPolygon: fills += 1
                default: break
                }
            }
        }
        for view in result.views {
            for entity in view.entities {
                // Sheet views carry projected copies of model
                // entities (viewport + synthetic fit projection);
                // oracle totals count source entities once.
                if entity.xdata["dxf.viewport.projected"] == .bool(true) { continue }
                count(entity.localGeometry ?? [])
            }
        }
        for block in result.blocks { count(block.geometry) }
        XCTAssertEqual(lines, 1788, "report: \(report)")
        XCTAssertEqual(circles, 57, "report: \(report)")
        XCTAssertEqual(arcs, 124, "report: \(report)")
        // Ellipses (269; partials tessellate to polylines) + LwPolyline (1)
        // + Polyline2D (96) all surface as ellipse/polyline prims.
        XCTAssertEqual(ellipseLike, 269 + 1 + 96, "report: \(report)")
        XCTAssertEqual(texts, 164, "report: \(report)")
        XCTAssertEqual(fills, 63, "report: \(report)")
        XCTAssertEqual(report.failedRecords, 0, "report: \(report)")
    }

    func testDWGReadHatchPreservesStyleAndLoopFlagsAndExcludesStraddlingTextbox() throws {
        // Encode a synthetic AC1018 (R2004) HATCH record with style=1 (Outer)
        // and 3 polyline loops: two abutting outer rects and one bit-8 textbox.
        let w = DWGBitWriter(tier: .ac18, dxfVersionRaw: "AC1018")
        // r2004Plus gradient header
        w.writeBitLong(0) // gradient flag
        w.writeBitLong(0) // reserved
        w.writeBitDouble(0) // gradient angle
        w.writeBitDouble(0) // gradient shift
        w.writeBitLong(0) // singleColorGrad
        w.writeBitDouble(0) // gradient tint
        w.writeBitLong(0) // numColors
        w.writeVariableText("") // gradient name
        // common hatch fields
        w.writeBitDouble(0) // elevation
        w.write3BitDouble(Vector3(x: 0, y: 0, z: 1)) // normal
        w.writeVariableText("ANSI31")
        w.writeBit(false) // isSolid
        w.writeBit(false) // associative
        w.writeBitLong(3) // numPaths

        func writePolyLoop(flags: Int32, points: [(Double, Double)]) {
            w.writeBitLong(flags)
            w.writeBit(false) // hasBulge
            w.writeBit(true) // closed
            w.writeBitLong(Int32(points.count))
            for (x, y) in points {
                w.write2RawDouble(DWGPoint2(x, y))
            }
            w.writeBitLong(0) // boundary handles
        }

        writePolyLoop(flags: 2 | 1, points: [(0, 3), (10, 3), (10, 10), (0, 10)])
        writePolyLoop(flags: 2 | 1, points: [(0, 0), (10, 0), (10, 3), (0, 3)])
        writePolyLoop(flags: 2 | 8 | 128, points: [(3, 1), (7, 1), (7, 8), (3, 8)])

        w.writeBitShort(1) // style = Outer
        w.writeBitShort(1) // pattern type = predefined
        w.writeBitDouble(0.0) // angle
        w.writeBitDouble(1.0) // scale
        w.writeBit(false) // double
        w.writeBitShort(0) // numLines
        w.writeBitLong(0) // numSeeds

        let mainReader = DWGBitReader(data: w.toBytes(), tier: .ac18, dxfVersionRaw: "AC1018")
        let merged = DWGMergedReader(main: mainReader, text: nil, handle: nil, dxfVersionRaw: "AC1018")
        let decoded = DWGEntityDecoders.readHatch(merged, r2004Plus: true, r2010Plus: false)

        XCTAssertEqual(decoded.style, 1)
        XCTAssertEqual(decoded.loops.count, 3)
        XCTAssertEqual((decoded.loops[0].hatchLoopType ?? 0) & 8, 0)
        XCTAssertEqual((decoded.loops[1].hatchLoopType ?? 0) & 8, 0)
        XCTAssertNotEqual((decoded.loops[2].hatchLoopType ?? 0) & 8, 0)

        // Mirror DWGDocumentBuilder Y-flip + shared region classification
        let flippedLoops = decoded.loops.map { loop in
            CADPolyline(
                vertices: loop.vertices.map { v in
                    CADPolylineVertex(position: Vector3(x: v.position.x, y: -v.position.y, z: v.position.z), bulge: -v.bulge)
                },
                isClosed: loop.isClosed,
                hatchLoopType: loop.hatchLoopType)
        }
        let (regions, didSubtract) = DXFEntityConverter.classifyHatchPathRegionsWithExclusionStatus(
            paths: flippedLoops,
            islandStyle: decoded.style,
            requireClosed: true)
        XCTAssertTrue(didSubtract)
        XCTAssertEqual(regions.count, 2)

        for region in regions {
            let lines = DXFHatchGenerator.generatePatternHatch(
                outer: region.outer.tessellatedPoints(),
                holes: region.holes.map { $0.tessellatedPoints() },
                patternName: decoded.patternName,
                scale: decoded.patternScale,
                angleDegrees: -decoded.patternAngle * 180.0 / .pi
            )
            XCTAssertFalse(lines.isEmpty)
            for prim in lines {
                guard case .line(let s, let e, _) = prim else { continue }
                let mid = Vector3(x: (s.x + e.x) * 0.5, y: (s.y + e.y) * 0.5, z: 0)
                let inTextbox = mid.x > 3.01 && mid.x < 6.99 && mid.y > -7.99 && mid.y < -1.01
                XCTAssertFalse(inTextbox, "DWG hatch line midpoint inside textbox: \(mid)")
            }
        }
    }

    func testDWGReadLWPolylinePreservesConstantWidth() throws {
        let w = DWGBitWriter(tier: .ac18, dxfVersionRaw: "AC1018")
        w.writeBitShort(0x4) // flag: hasConstantWidth
        w.writeBitDouble(0.75) // constantWidth
        w.writeBitLong(2) // numPts
        w.writeRawDouble(0.0); w.writeRawDouble(0.0)
        w.writeBitDoubleWithDefault(10.0, default: 0.0)
        w.writeBitDoubleWithDefault(0.0, default: 0.0)

        let mainReader = DWGBitReader(data: w.toBytes(), tier: .ac18, dxfVersionRaw: "AC1018")
        let merged = DWGMergedReader(main: mainReader, text: nil, handle: nil, dxfVersionRaw: "AC1018")
        let decoded = DWGEntityDecoders.readLWPolyline(merged, r13_14Only: false)

        XCTAssertFalse(merged.hasError)
        XCTAssertEqual(decoded.constantWidth, 0.75, accuracy: 1e-9)
        XCTAssertEqual(decoded.vertices.count, 2)
    }

    /// OCS handles, saved view, and transforms for planar DWG entities
    /// whose stored coordinates are OCS (Vivienda Unifamiliar 2.dwg:
    /// LWPOLYLINEs with extrusion (0,0,-1) previously landed mirrored
    /// at the opposite X, outside AutoCAD's rendered bounds).
    func testCorpusAC1027StampsDXFHandlesAndSavedView() throws {
        let url = goldenURL("twolines-AC1027.dwg")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("missing fixture twolines-AC1027.dwg")
        }
        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        XCTAssertEqual(report.handleMismatches, 0)
        XCTAssertEqual(report.invisibleEntities, 0)
        // Handles verified against ODA's independent DXF conversion
        // of the same fixture (LINE records 32 and 33).
        let handles = Set(result.entities.compactMap { entity -> String? in
            if case .string(let h)? = entity.xdata["dxf.handle"] { return h }
            return nil
        })
        XCTAssertEqual(handles, ["32", "33"])
        XCTAssertEqual(
            result.modelSavedView,
            SavedModelView(centerX: 0, centerY: 0, height: 10))
    }

    func testDWGReadLWPolylinePreservesExtrusionNormal() throws {
        let w = DWGBitWriter(tier: .ac18, dxfVersionRaw: "AC1018")
        w.writeBitShort(0x11) // flags: hasNormal | hasBulges
        w.write3BitDouble(Vector3(x: 0, y: 0, z: -1)) // normal
        w.writeBitLong(2) // numPts
        w.writeBitLong(2) // numBulges
        w.writeRawDouble(-10.0); w.writeRawDouble(20.0)
        w.writeBitDoubleWithDefault(-4.0, default: -10.0)
        w.writeBitDoubleWithDefault(20.0, default: 20.0)
        w.writeBitDouble(0.5) // bulge[0]
        w.writeBitDouble(0.0) // bulge[1]

        let mainReader = DWGBitReader(data: w.toBytes(), tier: .ac18, dxfVersionRaw: "AC1018")
        let merged = DWGMergedReader(main: mainReader, text: nil, handle: nil, dxfVersionRaw: "AC1018")
        let decoded = DWGEntityDecoders.readLWPolyline(merged, r13_14Only: false)

        XCTAssertFalse(merged.hasError)
        XCTAssertEqual(decoded.normal.x, 0, accuracy: 1e-9)
        XCTAssertEqual(decoded.normal.y, 0, accuracy: 1e-9)
        XCTAssertEqual(decoded.normal.z, -1, accuracy: 1e-9)
        XCTAssertEqual(decoded.vertices.count, 2)
        XCTAssertEqual(decoded.vertices[0].position, Vector3(x: -10, y: 20, z: 0))
        XCTAssertEqual(decoded.vertices[0].bulge, 0.5, accuracy: 1e-9)
    }

    func testCadOCSPointTransforms() throws {
        // Default extrusion: plain Y-flip.
        XCTAssertEqual(
            DWGDocumentBuilder.cadOCSPoint(
                Vector3(x: -10, y: 20, z: 0), normal: Vector3(x: 0, y: 0, z: 1)),
            Vector3(x: -10, y: -20, z: 0))
        // (0,0,-1): OCS X mirrors into WCS (+10,20), then Y-flip.
        XCTAssertEqual(
            DWGDocumentBuilder.cadOCSPoint(
                Vector3(x: -10, y: 20, z: 0), normal: Vector3(x: 0, y: 0, z: -1)),
            Vector3(x: 10, y: -20, z: 0))
        // (1,0,0): arbitrary-axis basis maps (x,y,z)->(z,x,y), then flip.
        XCTAssertEqual(
            DWGDocumentBuilder.cadOCSPoint(
                Vector3(x: 2, y: 3, z: 4), normal: Vector3(x: 1, y: 0, z: 0)),
            Vector3(x: 4, y: -2, z: 3))
        XCTAssertFalse(DWGDocumentBuilder.isMirroredOCS(Vector3(x: 0, y: 0, z: 1)))
        XCTAssertTrue(DWGDocumentBuilder.isMirroredOCS(Vector3(x: 0, y: 0, z: -1)))
        XCTAssertFalse(DWGDocumentBuilder.isMirroredOCS(Vector3(x: 1, y: 0, z: 0)))
    }

    func testSavedModelViewGates() throws {
        func vport(
            center: Vector3 = Vector3(x: 100, y: 200, z: 0),
            direction: Vector3 = Vector3(x: 0, y: 0, z: 1),
            height: Double = 50, twist: Double = 0
        ) -> DWGVPortData {
            DWGVPortData(
                name: "*ACTIVE", viewHeight: height, viewCenter: center,
                viewDirection: direction, twistAngle: twist)
        }
        XCTAssertEqual(
            DWGDocumentBuilder.savedModelView(from: vport()),
            SavedModelView(centerX: 100, centerY: -200, height: 50))
        // Non-unit direction (converter-emitted magnitude) still gates in.
        XCTAssertNotNil(DWGDocumentBuilder.savedModelView(
            from: vport(direction: Vector3(x: 0, y: 0, z: 579))))
        XCTAssertNil(DWGDocumentBuilder.savedModelView(
            from: vport(direction: Vector3(x: 1, y: 0, z: 0))))
        XCTAssertNil(DWGDocumentBuilder.savedModelView(
            from: vport(direction: Vector3(x: 0, y: 0, z: -1))))
        XCTAssertNil(DWGDocumentBuilder.savedModelView(
            from: vport(twist: 0.5)))
        XCTAssertNil(DWGDocumentBuilder.savedModelView(
            from: vport(height: 0)))
    }

    @MainActor
    func testNativeDWGRoundtripStampsHandlesAndSavedView() throws {
        let doc = CADDocument()
        let layer0 = Layer(name: "0")
        doc.importLayersBlocksEntities(layers: [layer0], blocks: [], entities: [])
        let line = CADEntity(layerID: layer0.handle, localGeometry: [
            .line(start: Vector3(x: 0, y: 0, z: 0), end: Vector3(x: 10, y: 0, z: 0))])
        let polyline = CADEntity(layerID: layer0.handle, localGeometry: [
            .polyline(path: CADPolyline(points: [
                Vector3(x: 0, y: 0, z: 0), Vector3(x: 5, y: 0, z: 0),
            ], isClosed: false))])
        doc.importLayersBlocksEntities(layers: [], blocks: [], entities: [line, polyline])

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DWGBuilderTests-handles-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("handles.dwg")
        try NativeDWGCodec.writeViews(
            [DrawingView(name: "Model", kind: .model, document: doc)], to: url)

        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        XCTAssertEqual(report.failedRecords, 0, "\(report)")
        XCTAssertEqual(report.handleMismatches, 0)
        XCTAssertEqual(result.entities.count, 2)
        var handles: [String] = []
        for entity in result.entities {
            guard case .string(let h)? = entity.xdata["dxf.handle"] else {
                XCTFail("entity missing dxf.handle stamp")
                continue
            }
            XCTAssertFalse(h.isEmpty)
            XCTAssertNotNil(UInt64(h, radix: 16))
            XCTAssertNotEqual(h, "0")
            handles.append(h)
        }
        XCTAssertEqual(Set(handles).count, handles.count, "handles must be unique")
        // The writer's default *Active VPORT (center 0,0 height 10)
        // round-trips through the new VPORT reader.
        XCTAssertEqual(
            result.modelSavedView,
            SavedModelView(centerX: 0, centerY: 0, height: 10))
    }

    func testDWGReadPolyline2DHeaderPreservesDefaultWidths() throws {
        let w = DWGBitWriter(tier: .ac18, dxfVersionRaw: "AC1018")
        w.writeBitShort(1) // flags (closed)
        w.writeBitShort(0) // smooth surface
        w.writeBitDouble(0.40) // startWidth
        w.writeBitDouble(0.80) // endWidth
        w.writeBitThickness(0.0)
        w.writeBitDouble(2.5) // elevation
        w.writeBitExtrusion(Vector3(x: 0, y: 0, z: 1))
        w.writeBitLong(0) // owned count (r2004Plus)

        let mainReader = DWGBitReader(data: w.toBytes(), tier: .ac18, dxfVersionRaw: "AC1018")
        let merged = DWGMergedReader(main: mainReader, text: nil, handle: nil, dxfVersionRaw: "AC1018")
        let header = DWGEntityDecoders.readPolyline2DHeader(merged, r2004Plus: true)

        XCTAssertFalse(merged.hasError)
        XCTAssertEqual(header.flags, 1)
        XCTAssertEqual(header.elevation, 2.5, accuracy: 1e-9)
        XCTAssertEqual(header.startWidth, 0.40, accuracy: 1e-9)
        XCTAssertEqual(header.endWidth, 0.80, accuracy: 1e-9)
    }

    func testDWGLineWeightTableAndR13Fallback() throws {
        XCTAssertEqual(DWGDocumentBuilder.lineWeightMM(index: 0), 0.0, accuracy: 1e-9)
        XCTAssertEqual(DWGDocumentBuilder.lineWeightMM(index: 1), 0.05, accuracy: 1e-9)
        XCTAssertEqual(DWGDocumentBuilder.lineWeightMM(index: 7), 0.25, accuracy: 1e-9)
        XCTAssertEqual(DWGDocumentBuilder.lineWeightMM(index: 13), 0.60, accuracy: 1e-9)
        XCTAssertEqual(DWGDocumentBuilder.lineWeightMM(index: 23), 2.11, accuracy: 1e-9)

        // R13/R14 common entity header has no lineweight byte and must default to ByLayer (29), not 0.00 mm (0).
        func makeR14CommonBytes(mainSizeBits: Int32) -> (bytes: [UInt8], mainEndBits: Int64) {
            let rw = DWGBitWriter(tier: .ac12, dxfVersionRaw: "AC1014")
            rw.writeHandle(refType: .undefined, handle: 0x10) // entity handle
            rw.writeBitShort(0) // EED terminator
            rw.writeBit(false) // hasGraphic
            rw.writeRawLong(mainSizeBits)
            rw.write2Bits(2) // entityMode = modelSpace
            rw.writeBitLong(0) // reactorCount
            rw.writeBit(true) // byLayer linetype
            rw.writeBit(true) // no prev/next handles
            rw.writeBitShort(256) // color ByLayer
            rw.writeBitDouble(1.0) // linetypeScale
            rw.writeBitShort(0) // invisible = false
            let endBits = rw.positionInBits()
            rw.writeHandle(refType: .undefined, handle: 0) // xdictionaryHandle
            rw.writeHandle(refType: .softPointer, handle: 0x5) // layerHandle
            return (rw.toBytes(), endBits)
        }
        let measured = makeR14CommonBytes(mainSizeBits: 0)
        let bytes = makeR14CommonBytes(mainSizeBits: Int32(measured.mainEndBits)).bytes
        let objReader = DWGObjectReader(
            data: [], tier: .ac12, dxfVersionRaw: "AC1014", handleMap: [:], objectsBaseOffset: 0)
        let mainR = DWGBitReader(data: bytes, tier: .ac12, dxfVersionRaw: "AC1014")
        let handleR = DWGBitReader(data: bytes, tier: .ac12, dxfVersionRaw: "AC1014")
        let merged = DWGMergedReader(main: mainR, text: nil, handle: handleR, dxfVersionRaw: "AC1014")
        let common = objReader.readCommonEntityData(reader: merged, typeCode: DWGObjectType.line)
        XCTAssertFalse(merged.hasError)
        XCTAssertEqual(common.lineWeight, 29)
    }

    func testDWGReadDimensionPreservesInsertionPoint() {
        let w = DWGBitWriter(tier: .ac12, dxfVersionRaw: "AC1014")
        w.write3BitDouble(Vector3(x: 0, y: 0, z: 1)) // normal
        w.write2RawDouble(DWGPoint2(5.0, 6.0)) // textMid
        w.writeBitDouble(0.0) // textMidZ
        w.writeByte(32) // flagsByte
        w.writeVariableText(".30\\PTIPICO") // text
        w.writeBitDouble(0.0) // textRotation
        w.writeBitDouble(0.0) // horizontal direction
        w.write3BitDouble(Vector3(x: 1, y: 1, z: 1)) // insertion scale
        w.writeBitDouble(0.0) // insertion rotation
        w.write2RawDouble(DWGPoint2(-1617.669, -1779.164)) // insertionPoint (12/22)
        w.writeHandle(refType: .softPointer, handle: 0x10) // dimstyleHandle
        w.writeHandle(refType: .softPointer, handle: 0x11) // blockHandle
        w.write3BitDouble(Vector3(x: 1, y: 2, z: 0)) // first (13)
        w.write3BitDouble(Vector3(x: 3, y: 2, z: 0)) // second (14)
        w.write3BitDouble(Vector3(x: 3, y: 5, z: 0)) // definition (10)
        w.writeBitDouble(0.0) // extLineRotation
        w.writeBitDouble(0.0) // rotation
        let bytes = w.toBytes()
        let mainR = DWGBitReader(data: bytes, tier: .ac12, dxfVersionRaw: "AC1014")
        let merged = DWGMergedReader(main: mainR, text: nil, handle: nil, dxfVersionRaw: "AC1014")
        let decoded = DWGEntityDecoders.readDimension(merged, typeCode: 21)
        XCTAssertFalse(merged.hasError)
        XCTAssertEqual(decoded.insertionPoint.x, -1617.669, accuracy: 1e-6)
        XCTAssertEqual(decoded.insertionPoint.y, -1779.164, accuracy: 1e-6)
        XCTAssertEqual(decoded.dimstyleHandle, 0x10)
        XCTAssertEqual(decoded.blockHandle, 0x11)
        XCTAssertEqual(decoded.definition.y, 5.0, accuracy: 1e-6)
    }

    /// Verify detection of dimension-block `Defpoints` `POINT` entities so
    /// DWG import tags them with `dxf.dimensionDefpoint` rather than dropping them.
    func testDWGDimensionDefpointsPointFilter() {
        let dimBlocks: Set<UInt64> = [0x100]
        let defpointsLayers: Set<UInt64> = [0x200]

        XCTAssertTrue(DWGDocumentBuilder.isDimensionDefpointsPoint(
            isPointBody: true, entityMode: 0, ownerHandle: 0x100, layerHandle: 0x200,
            dimensionBlockHandles: dimBlocks, defpointsLayerHandles: defpointsLayers))
        // Model space (`entityMode == 2`) POINT on Defpoints is preserved.
        XCTAssertFalse(DWGDocumentBuilder.isDimensionDefpointsPoint(
            isPointBody: true, entityMode: 2, ownerHandle: 0x100, layerHandle: 0x200,
            dimensionBlockHandles: dimBlocks, defpointsLayerHandles: defpointsLayers))
        // POINT inside a regular (non-dimension) block is preserved.
        XCTAssertFalse(DWGDocumentBuilder.isDimensionDefpointsPoint(
            isPointBody: true, entityMode: 0, ownerHandle: 0x101, layerHandle: 0x200,
            dimensionBlockHandles: dimBlocks, defpointsLayerHandles: defpointsLayers))
        // POINT inside a dimension block on another layer is preserved.
        XCTAssertFalse(DWGDocumentBuilder.isDimensionDefpointsPoint(
            isPointBody: true, entityMode: 0, ownerHandle: 0x100, layerHandle: 0x201,
            dimensionBlockHandles: dimBlocks, defpointsLayerHandles: defpointsLayers))
        // Non-point geometry (e.g. Defpoints boundary line) is preserved.
        XCTAssertFalse(DWGDocumentBuilder.isDimensionDefpointsPoint(
            isPointBody: false, entityMode: 0, ownerHandle: 0x100, layerHandle: 0x200,
            dimensionBlockHandles: dimBlocks, defpointsLayerHandles: defpointsLayers))
    }

    func testTextStyleBigFontPreservedAcrossDXFAndDWG() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DWGBuilderTests-bigfont-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dxfURL = dir.appendingPathComponent("bigfont_style.dxf")
        let dxfContent = """
          0
        SECTION
          2
        TABLES
          0
        TABLE
          2
        STYLE
         70
             2
          0
        STYLE
          2
        Standard
         70
             0
         40
        0.0
         41
        1.0
         50
        0.0
         71
             0
         42
        2.5
          3
        txt.shx
          4

          0
        STYLE
          2
        HZTXT
         70
             0
         40
        0.0
         41
        0.8
         50
        0.0
         71
             0
         42
        2.5
          3
        txt.shx
          4
        hztxt.shx
          0
        ENDTAB
          0
        ENDSEC
          0
        SECTION
          2
        ENTITIES
          0
        TEXT
          8
        0
         10
        10.0
         20
        20.0
         30
        0.0
         40
        1.0
          1
        25x25
          7
        HZTXT
          0
        ENDSEC
          0
        EOF
        """
        try dxfContent.write(to: dxfURL, atomically: true, encoding: .utf8)

        let dxfImported = try DXFImporter.importDXFViews(filePath: dxfURL.path)
        XCTAssertEqual(dxfImported.textStyles["HZTXT"]?.bigFontFile, "hztxt.shx")
        XCTAssertEqual(dxfImported.textStyles["Standard"]?.bigFontFile, "")

        let doc = CADDocument()
        doc.textStyles = dxfImported.textStyles
        doc.importLayersBlocksEntities(
            layers: dxfImported.layers,
            blocks: dxfImported.blocks,
            entities: dxfImported.entities)
        let dwgBytes = try DWGFileWriter.write(
            views: [DrawingView(name: "Model", kind: .model, document: doc)],
            target: .ac1015)
        let (dwgImported, report) = try DWGDocumentBuilder.build(bytes: dwgBytes)
        XCTAssertEqual(report.failedRecords, 0)
        XCTAssertEqual(dwgImported.textStyles["HZTXT"]?.bigFontFile, "hztxt.shx")
        XCTAssertEqual(dwgImported.textStyles["Standard"]?.bigFontFile, "")
    }

    func testMissingBigFontDetectionAndFormattedOverride() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DWGBuilderTests-bf-dir-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let presentName = "zephyr_test_present_bf_\(UUID().uuidString.prefix(8)).shx"
        let presentURL = dir.appendingPathComponent(presentName)
        try Data("AutoCAD-86 bigfont 1.0\r\n".utf8).write(to: presentURL)
        CADFontManager.registerFontDirectory(dir)

        let missingStyle = CADTextStyle(
            name: "HZTXT", fontFile: "txt.shx", bigFontFile: "no_such_bigfont_9e3a1.shx")
        let emptyStyle = CADTextStyle(
            name: "PLAIN", fontFile: "txt.shx", bigFontFile: "")
        let presentStyle = CADTextStyle(
            name: "PRESENT_BF", fontFile: "txt.shx", bigFontFile: presentName)

        XCTAssertTrue(CADFontManager.hasMissingBigFont(for: missingStyle))
        XCTAssertFalse(CADFontManager.hasMissingBigFont(for: emptyStyle))
        XCTAssertFalse(CADFontManager.hasMissingBigFont(for: presentStyle))

        let plainFormatted = MTEXTFormatter.parse("plain text", defaultFont: "HZTXT", defaultHeight: 1.0)
        XCTAssertTrue(CADFontManager.hasMissingBigFont(for: missingStyle, formatted: plainFormatted))

        let overriddenFormatted = MTEXTFormatter.parse(
            "{\\fArial|b0|i0;override}", defaultFont: "HZTXT", defaultHeight: 1.0)
        XCTAssertFalse(CADFontManager.hasMissingBigFont(for: missingStyle, formatted: overriddenFormatted))
    }

    @MainActor
    func testMissingBigFontTextExcludedFromBoundsHitTestAndRectSelect() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DWGBuilderTests-bf-supp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let presentName = "zephyr_test_present_bf2_\(UUID().uuidString.prefix(8)).shx"
        try Data("AutoCAD-86 bigfont 1.0\r\n".utf8).write(
            to: dir.appendingPathComponent(presentName))
        CADFontManager.registerFontDirectory(dir)

        let missingName = "no_such_bigfont_supp_\(UUID().uuidString.prefix(8)).shx"
        let missingStyle = CADTextStyle(name: "HZTXT", fontFile: "txt.shx", bigFontFile: missingName)
        let presentStyle = CADTextStyle(name: "GOODBF", fontFile: "txt.shx", bigFontFile: presentName)
        let normalStyle = CADTextStyle(name: "Standard", fontFile: "simplex.shx", bigFontFile: "")

        let layer0 = Layer(name: "0")
        let styles: [String: CADTextStyle] = [
            "Standard": normalStyle,
            "HZTXT": missingStyle,
            "GOODBF": presentStyle,
        ]
        let styleFonts = Dictionary(uniqueKeysWithValues: styles.values.map { ($0.name, $0.fontFile) })

        let missingText = CADEntity(
            layerID: layer0.handle,
            localGeometry: [.text(
                position: .zero, text: "25x25", height: 1.0, rotation: 0,
                style: "HZTXT", alignH: 0, alignV: 0, mtextWidth: nil, color: nil)],
            transform: .translated(by: Vector3(x: 100, y: 100, z: 0)),
            xdata: ["dxf.text": .string("25x25"), "dxf.textHeight": .double(1.0), "dxf.textStyle": .string("HZTXT")])

        let plainMTextFormatted = MTEXTFormatter.parse("PLAIN", defaultFont: "HZTXT", defaultHeight: 1.0)
        let plainMTextJSON = String(data: try JSONEncoder().encode(plainMTextFormatted), encoding: .utf8)!
        let missingMText = CADEntity(
            layerID: layer0.handle,
            localGeometry: [.text(
                position: .zero, text: "PLAIN", height: 1.0, rotation: 0,
                style: "HZTXT", alignH: 0, alignV: 3, mtextWidth: 10.0, color: nil)],
            transform: .translated(by: Vector3(x: 200, y: 100, z: 0)),
            xdata: [
                "dxf.text": .string("PLAIN"),
                "dxf.textEntityType": .string("MTEXT"),
                "dxf.textHeight": .double(1.0),
                "dxf.textStyle": .string("HZTXT"),
                "dxf.mtextWidth": .double(10.0),
                "dxf.formattedText": .string(plainMTextJSON),
            ])

        let overrideFormatted = MTEXTFormatter.parse("{\\fArial|b0|i0;OVR}", defaultFont: "HZTXT", defaultHeight: 1.0)
        let overrideJSON = String(data: try JSONEncoder().encode(overrideFormatted), encoding: .utf8)!
        let overrideMText = CADEntity(
            layerID: layer0.handle,
            localGeometry: [.text(
                position: .zero, text: "OVR", height: 1.0, rotation: 0,
                style: "HZTXT", alignH: 0, alignV: 3, mtextWidth: 10.0, color: nil)],
            transform: .translated(by: Vector3(x: 300, y: 0, z: 0)),
            xdata: [
                "dxf.text": .string("OVR"),
                "dxf.textEntityType": .string("MTEXT"),
                "dxf.textHeight": .double(1.0),
                "dxf.textStyle": .string("HZTXT"),
                "dxf.mtextWidth": .double(10.0),
                "dxf.formattedText": .string(overrideJSON),
            ])

        let presentBFText = CADEntity(
            layerID: layer0.handle,
            localGeometry: [.text(
                position: .zero, text: "OK", height: 1.0, rotation: 0,
                style: "GOODBF", alignH: 0, alignV: 0, mtextWidth: nil, color: nil)],
            transform: .translated(by: Vector3(x: 10, y: 0, z: 0)),
            xdata: ["dxf.text": .string("OK"), "dxf.textHeight": .double(1.0), "dxf.textStyle": .string("GOODBF")])

        let blockPrimCtx = CADTextBoundsContext(textStyleFonts: styleFonts, textStyles: styles)
        let block = CADBlock(
            name: "B_MISS",
            geometry: [.text(
                position: .zero, text: "BLK", height: 1.0, rotation: 0,
                style: "HZTXT", alignH: 0, alignV: 0, mtextWidth: nil, color: nil)],
            textContext: blockPrimCtx)
        let blockInsert = CADEntity(
            layerID: layer0.handle,
            blockID: block.handle,
            transform: .translated(by: Vector3(x: 400, y: 100, z: 0)),
            localBoundingBox: block.localBoundingBox)

        let doc = CADDocument()
        doc.textStyles = styles
        doc.importLayersBlocksEntities(
            layers: [layer0],
            blocks: [block],
            entities: [missingText, missingMText, overrideMText, presentBFText, blockInsert])

        let bounds = try XCTUnwrap(doc.renderableWorldBoundingBox())
        XCTAssertLessThan(bounds.max.y, 50.0, "missing-BigFont entities at Y=100 must not expand renderable bounds")
        XCTAssertGreaterThan(bounds.max.x, 299.0, "override MTEXT at X=300 must stay in bounds")

        XCTAssertNil(CADHitTesting.hitTest(worldX: 100.5, worldY: 99.5, document: doc, threshold: 2.0))
        XCTAssertNil(CADHitTesting.hitTest(worldX: 200.5, worldY: 99.5, document: doc, threshold: 2.0))
        XCTAssertNil(CADHitTesting.hitTest(worldX: 400.5, worldY: 99.5, document: doc, threshold: 2.0))
        XCTAssertEqual(CADHitTesting.hitTest(worldX: 10.5, worldY: -0.5, document: doc, threshold: 2.0), presentBFText.handle)

        var selected = Set<UUID>()
        CADRectSelect.selectInRect(
            worldX: 95, worldY: 95, worldW: 20, worldH: 10,
            document: doc, mode: .replace, style: .crossing, into: &selected)
        XCTAssertFalse(selected.contains(missingText.handle))

        selected.removeAll()
        CADRectSelect.selectInRect(
            worldX: 195, worldY: 95, worldW: 20, worldH: 10,
            document: doc, mode: .replace, style: .crossing, into: &selected)
        XCTAssertFalse(selected.contains(missingMText.handle))

        selected.removeAll()
        CADRectSelect.selectInRect(
            worldX: 5, worldY: -5, worldW: 15, worldH: 10,
            document: doc, mode: .replace, style: .crossing, into: &selected)
        XCTAssertTrue(selected.contains(presentBFText.handle))
    }
}
