import XCTest
import Foundation
@testable import ZephyrCore

/// Native DWG writer: record-level roundtrip through DWGObjectReader,
/// then a full AC1015 file read back through the native reader (and,
/// when ODA is installed, converted by ODA as an independent check).
final class DWGWriterTests: XCTestCase {

    func testLineRecordRoundtrip() throws {
        let writer = DWGObjectWriter(tier: .ac15, dxfVersionRaw: "AC1015")
        var common = DWGEntityWriteCommon(handle: 0x2A)
        common.entityMode = 2
        common.layerHandle = 0x10
        writer.writeLine(
            common: common,
            start: Vector3(x: 1, y: 2, z: 0), end: Vector3(x: 4, y: 6, z: 0))
        XCTAssertEqual(writer.handleMap.count, 1)
        XCTAssertEqual(writer.handleMap.first?.handle, 0x2A)
        XCTAssertEqual(writer.handleMap.first?.offset, 0)

        let reader = DWGObjectReader(
            data: writer.output, tier: .ac15, dxfVersionRaw: "AC1015",
            handleMap: [0x2A: 0])
        let record = try reader.readRecordAt(offset: 0)
        XCTAssertEqual(record.typeCode, DWGObjectType.line)
        let entityCommon = reader.readCommonEntityData(
            reader: record.reader, typeCode: record.typeCode)
        XCTAssertEqual(entityCommon.common.handle, 0x2A)
        XCTAssertEqual(entityCommon.entityMode, 2)
        XCTAssertEqual(entityCommon.layerHandle, 0x10)
        let line = DWGEntityDecoders.readLine(record.reader, r13_14Only: false)
        XCTAssertFalse(record.reader.hasError)
        XCTAssertEqual(line.start, Vector3(x: 1, y: 2, z: 0))
        XCTAssertEqual(line.end, Vector3(x: 4, y: 6, z: 0))
    }

    func testHandlesWriterRoundtrip() throws {
        let map: [(handle: UInt64, offset: Int64)] = [
            (1, 100), (2, 250), (5, 90), (300, 4000),
        ]
        let bytes = DWGHandlesWriter.writeHandles(map, sectionOffset: 1000)
        let read = try DWGHandleReader.readHandles(data: bytes)
        XCTAssertEqual(read.count, 4)
        XCTAssertEqual(read[1], 1100)
        XCTAssertEqual(read[2], 1250)
        XCTAssertEqual(read[5], 1090)
        XCTAssertEqual(read[300], 5000)
    }

    @MainActor
    func testWriteDimensionAndHatchRoundtrip() throws {
        let doc = CADDocument()
        let layer0 = Layer(name: "0")
        doc.importLayersBlocksEntities(layers: [layer0], blocks: [], entities: [])
        let hatch = CADEntity(
            layerID: layer0.handle,
            localGeometry: [.hatchPath(
                boundary: CADPolyline(points: [
                    Vector3(x: 0, y: 0, z: 0), Vector3(x: 4, y: 0, z: 0),
                    Vector3(x: 4, y: -4, z: 0), Vector3(x: 0, y: -4, z: 0),
                ], isClosed: true),
                holes: [], pattern: "SOLID", scale: 1, angle: 0)])
        let metadata = CADDimensionMetadata(
            styleName: "STANDARD", type: .linearOrRotated, measurement: 10,
            defPoint: Vector3(x: 5, y: -3, z: 0),
            defPoint2: Vector3(x: 0, y: 0, z: 0),
            defPoint3: Vector3(x: 10, y: 0, z: 0),
            textMidpoint: Vector3(x: 5, y: -3.5, z: 0))
        let dimension = CADEntity(
            layerID: layer0.handle,
            dimensionMetadata: CADDimensionMetadataBox(metadata))
        doc.importLayersBlocksEntities(layers: [], blocks: [], entities: [hatch, dimension])

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DWGWriterTests-dim-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("dimhatch-native.dwg")
        try NativeDWGCodec.writeViews(
            [DrawingView(name: "Model", kind: .model, document: doc)], to: url,
            dxfVersion: .r2013)
        let keepURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("dimhatch-native-keep.dwg")
        try? FileManager.default.removeItem(at: keepURL)
        try? FileManager.default.copyItem(at: url, to: keepURL)

        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        XCTAssertEqual(report.failedRecords, 0, "\(report)")
        var sawHatch = false
        var sawDimension = false
        for entity in result.entities {
            if let meta = entity.dimensionMetadata?.value {
                sawDimension = true
                XCTAssertEqual(meta.type, .linearOrRotated)
                XCTAssertEqual(meta.measurement, 10, accuracy: 1e-9)
                XCTAssertEqual(meta.defPoint, Vector3(x: 5, y: -3, z: 0))
            }
            for prim in entity.localGeometry ?? [] {
                if case .hatchPath(let boundary, _, let pattern, _, _, _, _) = prim {
                    sawHatch = true
                    XCTAssertEqual(pattern, "SOLID")
                    XCTAssertEqual(boundary.vertices.count, 4)
                }
            }
        }
        XCTAssertTrue(sawHatch, "\(report)")
        XCTAssertTrue(sawDimension, "\(report)")
    }

    @MainActor
    func testWriteLeaderRoundtrip() throws {
        let doc = CADDocument()
        let layer0 = Layer(name: "0")
        doc.importLayersBlocksEntities(layers: [layer0], blocks: [], entities: [])
        let style = CADLeaderStyle(name: "Standard", textHeight: 2.5)
        let leaderData = CADLeaderData(
            styleName: "Standard",
            branches: [CADLeaderBranch(vertices: [
                Vector3(x: 0, y: 0, z: 0), Vector3(x: 5, y: -5, z: 0),
                Vector3(x: 9, y: -5, z: 0)])],
            contentType: .mtext, text: "NOTE",
            contentPosition: Vector3(x: 9, y: -5, z: 0),
            styleOverrides: style)
        let geometry = CADLeaderGeometry.build(
            data: leaderData, style: style, blockResolver: { _ in nil })
        let leader = CADEntity(
            layerID: layer0.handle, localGeometry: geometry,
            leaderData: CADLeaderDataBox(leaderData))
        doc.importLayersBlocksEntities(layers: [], blocks: [], entities: [leader])

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DWGWriterTests-leader-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("leader-native.dwg")
        try NativeDWGCodec.writeViews(
            [DrawingView(name: "Model", kind: .model, document: doc)], to: url)
        let keep = FileManager.default.temporaryDirectory
            .appendingPathComponent("leader-native-keep.dwg")
        try? FileManager.default.removeItem(at: keep)
        try? FileManager.default.copyItem(at: url, to: keep)

        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        XCTAssertEqual(report.failedRecords, 0, "\(report)")
        let readLeader = result.entities.first { $0.leaderData != nil }
        let data = try XCTUnwrap(readLeader?.leaderData?.value, "\(report)")
        XCTAssertEqual(data.text, "NOTE")
        XCTAssertEqual(data.branches.first?.vertices.count, 3)
        XCTAssertEqual(data.branches.first?.vertices.first, Vector3(x: 0, y: 0, z: 0))

        if ODADWGConverter.isAvailable {
            let dxfURL = dir.appendingPathComponent("leader-oda.dxf")
            try ODADWGConverter.convertSync(input: url, output: dxfURL, toFormat: "DXF")
            let dxf = try String(contentsOf: dxfURL, encoding: .utf8)
            XCTAssertTrue(dxf.contains("LEADER"), "ODA DXF should contain the leader")
        }
    }

    @MainActor
    func testWriteViewsProducesReadableDWG() throws {
        let doc = CADDocument()
        let layer = Layer(name: "Walls", color: ColorRGBA(r: 255, g: 0, b: 0, a: 255))
        doc.importLayersBlocksEntities(layers: [layer], blocks: [], entities: [])
        let line = CADEntity(
            layerID: layer.handle,
            localGeometry: [.line(
                start: Vector3(x: 0, y: 0, z: 0), end: Vector3(x: 10, y: -5, z: 0))])
        let circle = CADEntity(
            layerID: layer.handle,
            localGeometry: [.circle(
                center: Vector3(x: 3, y: -4, z: 0), radius: 2.5)])
        doc.importLayersBlocksEntities(layers: [], blocks: [], entities: [line, circle])

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DWGWriterTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("native.dwg")

        try NativeDWGCodec.writeViews(
            [DrawingView(name: "Model", kind: .model, document: doc)], to: url,
            dxfVersion: .r2000)
        // Keep a copy outside the deleted temp dir for oracle/ODA diagnosis.
        let keepURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("native-keep.dwg")
        try? FileManager.default.removeItem(at: keepURL)
        try? FileManager.default.copyItem(at: url, to: keepURL)

        let data = try Data(contentsOf: url)
        XCTAssertEqual(String(data: data.prefix(6), encoding: .utf8), "AC1015")

        // Swift native read-back: DWG coords are Y-up, so the internal
        // (10,-5) endpoint round-trips back to (10,-5).
        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        XCTAssertEqual(report.failedRecords, 0, "\(report)")
        XCTAssertEqual(result.entities.count, 2, "\(report)")
        XCTAssertTrue(result.layers.contains(where: { $0.name == "Walls" }))
        var sawLine = false
        var sawCircle = false
        for entity in result.entities {
            for prim in entity.localGeometry ?? [] {
                switch prim {
                case .line(let s, let e, _):
                    sawLine = true
                    XCTAssertEqual(s, Vector3(x: 0, y: 0, z: 0))
                    XCTAssertEqual(e, Vector3(x: 10, y: -5, z: 0))
                case .circle(let c, let r, _):
                    sawCircle = true
                    XCTAssertEqual(c, Vector3(x: 3, y: -4, z: 0))
                    XCTAssertEqual(r, 2.5)
                default:
                    break
                }
            }
        }
        XCTAssertTrue(sawLine)
        XCTAssertTrue(sawCircle)

        // AC1018 (R2004) container via the default export version.
        let url18 = dir.appendingPathComponent("native18.dwg")
        try NativeDWGCodec.writeViews(
            [DrawingView(name: "Model", kind: .model, document: doc)], to: url18,
            dxfVersion: .r2004)
        let data18 = try Data(contentsOf: url18)
        XCTAssertEqual(String(data: data18.prefix(6), encoding: .utf8), "AC1018")
        let keep18 = FileManager.default.temporaryDirectory
            .appendingPathComponent("native18-keep.dwg")
        try? FileManager.default.removeItem(at: keep18)
        try? FileManager.default.copyItem(at: url18, to: keep18)
        let (result18, report18) = try NativeDWGCodec.readImportWithReport(from: url18)
        XCTAssertEqual(report18.failedRecords, 0, "\(report18)")
        XCTAssertEqual(result18.entities.count, 2, "\(report18)")

        // AC1021 (R2007) RS-encoded container.
        let url21 = dir.appendingPathComponent("native21.dwg")
        try NativeDWGCodec.writeViews(
            [DrawingView(name: "Model", kind: .model, document: doc)], to: url21,
            dxfVersion: .r2007)
        let data21 = try Data(contentsOf: url21)
        XCTAssertEqual(String(data: data21.prefix(6), encoding: .utf8), "AC1021")
        let keep21 = FileManager.default.temporaryDirectory
            .appendingPathComponent("native21-keep.dwg")
        try? FileManager.default.removeItem(at: keep21)
        try? FileManager.default.copyItem(at: url21, to: keep21)
        let (result21, report21) = try NativeDWGCodec.readImportWithReport(from: url21)
        XCTAssertEqual(report21.failedRecords, 0, "\(report21)")
        XCTAssertEqual(result21.entities.count, 2, "\(report21)")

        // AC1027 (R2013) three-stream records in the AC18 paged container.
        let url27 = dir.appendingPathComponent("native27.dwg")
        try NativeDWGCodec.writeViews(
            [DrawingView(name: "Model", kind: .model, document: doc)], to: url27,
            dxfVersion: .r2013)
        let data27 = try Data(contentsOf: url27)
        XCTAssertEqual(String(data: data27.prefix(6), encoding: .utf8), "AC1027")
        let keep27 = FileManager.default.temporaryDirectory
            .appendingPathComponent("native27-keep.dwg")
        try? FileManager.default.removeItem(at: keep27)
        try? FileManager.default.copyItem(at: url27, to: keep27)
        let (result27, report27) = try NativeDWGCodec.readImportWithReport(from: url27)
        XCTAssertEqual(report27.failedRecords, 0, "\(report27)")
        XCTAssertEqual(result27.entities.count, 2, "\(report27)")

        // AC1032 (R2018, the default export version).
        let url32 = dir.appendingPathComponent("native32.dwg")
        try NativeDWGCodec.writeViews(
            [DrawingView(name: "Model", kind: .model, document: doc)], to: url32)
        let data32 = try Data(contentsOf: url32)
        XCTAssertEqual(String(data: data32.prefix(6), encoding: .utf8), "AC1032")
        let keep32 = FileManager.default.temporaryDirectory
            .appendingPathComponent("native32-keep.dwg")
        try? FileManager.default.removeItem(at: keep32)
        try? FileManager.default.copyItem(at: url32, to: keep32)
        let (result32, report32) = try NativeDWGCodec.readImportWithReport(from: url32)
        XCTAssertEqual(report32.failedRecords, 0, "\(report32)")
        XCTAssertEqual(result32.entities.count, 2, "\(report32)")

        // Independent check: ODA converts the natively-written DWG to DXF.
        if ODADWGConverter.isAvailable {
            let dxfURL = dir.appendingPathComponent("native-oda.dxf")
            try ODADWGConverter.convertSync(input: url, output: dxfURL, toFormat: "DXF")
            let dxf = try String(contentsOf: dxfURL, encoding: .utf8)
            XCTAssertTrue(dxf.contains("LINE"), "ODA DXF should contain the line")
            XCTAssertTrue(dxf.contains("CIRCLE"), "ODA DXF should contain the circle")
            let dxf18URL = dir.appendingPathComponent("native18-oda.dxf")
            try ODADWGConverter.convertSync(input: url18, output: dxf18URL, toFormat: "DXF")
            let dxf18 = try String(contentsOf: dxf18URL, encoding: .utf8)
            XCTAssertTrue(dxf18.contains("LINE"), "ODA DXF (AC1018) should contain the line")
            XCTAssertTrue(dxf18.contains("CIRCLE"), "ODA DXF (AC1018) should contain the circle")
            let dxf27URL = dir.appendingPathComponent("native27-oda.dxf")
            try ODADWGConverter.convertSync(input: url27, output: dxf27URL, toFormat: "DXF")
            let dxf27 = try String(contentsOf: dxf27URL, encoding: .utf8)
            XCTAssertTrue(dxf27.contains("LINE"), "ODA DXF (AC1027) should contain the line")
            XCTAssertTrue(dxf27.contains("CIRCLE"), "ODA DXF (AC1027) should contain the circle")
            let dxf32URL = dir.appendingPathComponent("native32-oda.dxf")
            try ODADWGConverter.convertSync(input: url32, output: dxf32URL, toFormat: "DXF")
            let dxf32 = try String(contentsOf: dxf32URL, encoding: .utf8)
            XCTAssertTrue(dxf32.contains("LINE"), "ODA DXF (AC1032) should contain the line")
            XCTAssertTrue(dxf32.contains("CIRCLE"), "ODA DXF (AC1032) should contain the circle")
            let dxf21URL = dir.appendingPathComponent("native21-oda.dxf")
            try ODADWGConverter.convertSync(input: url21, output: dxf21URL, toFormat: "DXF")
            let dxf21 = try String(contentsOf: dxf21URL, encoding: .utf8)
            XCTAssertTrue(dxf21.contains("LINE"), "ODA DXF (AC1021) should contain the line")
            XCTAssertTrue(dxf21.contains("CIRCLE"), "ODA DXF (AC1021) should contain the circle")
        }
    }
}
