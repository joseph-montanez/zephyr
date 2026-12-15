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
    func testLayerColorsAndTextStyleRoundtrip() throws {
        // ACI colors must survive (regression: color24 sentinel made
        // every indexed color black), as must text style metrics.
        let doc = CADDocument()
        let layer0 = Layer(name: "0")
        let orange = Layer(name: "Walls", color: ColorRGBA(r: 255, g: 191, b: 0))
        let yellow = Layer(name: "Notes", color: ColorRGBA(r: 255, g: 255, b: 0))
        doc.importLayersBlocksEntities(
            layers: [layer0, orange, yellow], blocks: [], entities: [])
        doc.textStyles["NARROW"] = CADTextStyle(
            name: "NARROW", fontFile: "simplex.shx",
            fixedHeight: 3.5, widthFactor: 0.7, obliqueAngle: 12)
        let line = CADEntity(layerID: orange.handle, localGeometry: [
            .line(start: Vector3(x: 0, y: 0, z: 0), end: Vector3(x: 10, y: 0, z: 0))])
        let text = CADEntity(layerID: yellow.handle, localGeometry: [
            .text(position: Vector3(x: 1, y: -1, z: 0), text: "HELLO",
                  height: 2.5, rotation: 0, style: "NARROW",
                  alignH: 1, alignV: 2, mtextWidth: nil)])
        doc.importLayersBlocksEntities(layers: [], blocks: [], entities: [line, text])

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DWGWriterTests-colors-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("colors.dwg")
        try NativeDWGCodec.writeViews(
            [DrawingView(name: "Model", kind: .model, document: doc)], to: url)

        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        XCTAssertEqual(report.failedRecords, 0, "\(report)")
        let walls = result.layers.first { $0.name == "Walls" }
        XCTAssertEqual(walls?.color, ColorRGBA(r: 255, g: 191, b: 0))
        let notes = result.layers.first { $0.name == "Notes" }
        XCTAssertEqual(notes?.color, ColorRGBA(r: 255, g: 255, b: 0))
        // ByLayer line prims resolve against the (now correct) layer color.
        var lineColor: ColorRGBA?
        for e in result.entities {
            for prim in e.localGeometry ?? [] {
                if case .line(_, _, let c) = prim { lineColor = c }
            }
        }
        XCTAssertEqual(lineColor, ColorRGBA(r: 255, g: 191, b: 0))
        // Read-back standalone text is transform-positioned (not 0,0).
        let readText = result.entities.first { entity in
            (entity.localGeometry ?? []).contains {
                if case .text = $0 { return true }
                return false
            }
        }
        XCTAssertEqual(
            readText?.transform.transformPoint(.zero), Vector3(x: 1, y: -1, z: 0))
        let narrow = result.textStyles["NARROW"]
        XCTAssertEqual(narrow?.widthFactor ?? 0, 0.7, accuracy: 1e-9)
        XCTAssertEqual(narrow?.fixedHeight ?? 0, 3.5, accuracy: 1e-9)
        XCTAssertEqual(narrow?.obliqueAngle ?? 0, 12, accuracy: 1e-6)
    }

    @MainActor
    func testReadODATextWidthFactorAndFit() throws {
        // Ground truth: Zephyr DXF (TEXT with width scale + fit
        // alignment) -> ODA DWG -> native read must carry the text
        // layout xdata the renderer consumes.
        let doc = CADDocument()
        let layer0 = Layer(name: "0")
        doc.importLayersBlocksEntities(layers: [layer0], blocks: [], entities: [])
        var narrow = CADEntity(layerID: layer0.handle, localGeometry: [
            .text(position: Vector3(x: 30, y: -40, z: 0), text: "NARROW",
                  height: 2.5, rotation: 0, style: "Standard",
                  alignH: 0, alignV: 0, mtextWidth: nil)])
        narrow.xdata["dxf.textEntityType"] = .string("TEXT")
        narrow.xdata["dxf.textWidthScale"] = .double(0.6)
        narrow.xdata["dxf.textWidthScaleOverride"] = .int(1)
        doc.importLayersBlocksEntities(layers: [], blocks: [], entities: [narrow])

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DWGWriterTests-textw-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dxfURL = dir.appendingPathComponent("textw.dxf")
        try DXFWriterBridge.export(document: doc, to: dxfURL, dxfVersion: .r2018)

        try XCTSkipUnless(ODADWGConverter.isAvailable, "ODA not installed")
        let dwgURL = dir.appendingPathComponent("textw-oda.dwg")
        try ODADWGConverter.convertSync(input: dxfURL, output: dwgURL, toFormat: "DWG")

        let (result, report) = try NativeDWGCodec.readImportWithReport(from: dwgURL)
        XCTAssertEqual(report.failedRecords, 0, "\(report)")
        let read = result.entities.first { entity in
            (entity.localGeometry ?? []).contains {
                if case .text = $0 { return true }
                return false
            }
        }
        let entity = try XCTUnwrap(read, "\(report)")
        // Standalone texts are normalized DXF-style: placement in the
        // entity transform, prim at the origin (renderer requirement).
        XCTAssertEqual(
            entity.transform.transformPoint(.zero), Vector3(x: 30, y: -40, z: 0))
        if case .text(let pos, _, _, _, _, _, _, _, _)? = entity.localGeometry?.first {
            XCTAssertEqual(pos, .zero)
        } else {
            XCTFail("expected a text prim")
        }
        guard case .double(let w)? = entity.xdata["dxf.textWidthScale"] else {
            XCTFail("missing dxf.textWidthScale: \(entity.xdata)")
            return
        }
        XCTAssertEqual(w, 0.6, accuracy: 1e-9)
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

        // ODA DWG->DWG rewrite must preserve the dimension (same
        // block-header ownership requirement as leaders).
        if ODADWGConverter.isAvailable {
            let roundtripURL = dir.appendingPathComponent("dimhatch-oda-rt.dwg")
            try ODADWGConverter.convertSync(
                input: url, output: roundtripURL, toFormat: "DWG")
            let (rtResult, rtReport) = try NativeDWGCodec.readImportWithReport(
                from: roundtripURL)
            XCTAssertEqual(rtReport.failedRecords, 0, "\(rtReport)")
            XCTAssertTrue(
                rtResult.entities.contains { $0.dimensionMetadata != nil },
                "dimension must survive ODA DWG->DWG")
        }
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

            // ODA DWG->DWG rewrite must preserve the leader: mode-2
            // entities are linked to their space only through the block
            // header's owned-entity list, and ODA purges unlisted ones.
            let roundtripURL = dir.appendingPathComponent("leader-oda-rt.dwg")
            try ODADWGConverter.convertSync(
                input: url, output: roundtripURL, toFormat: "DWG")
            let (rtResult, rtReport) = try NativeDWGCodec.readImportWithReport(
                from: roundtripURL)
            XCTAssertEqual(rtReport.failedRecords, 0, "\(rtReport)")
            let rtLeader = rtResult.entities.first { $0.leaderData != nil }
            XCTAssertNotNil(rtLeader, "leader must survive ODA DWG->DWG")
            XCTAssertEqual(rtLeader?.leaderData?.value.text, "NOTE")
        }
    }

    @MainActor
    func testWriteBlockContentLeaderRoundtrip() throws {
        let doc = CADDocument()
        let layer0 = Layer(name: "0")
        let block = CADBlock(name: "TAGBLK", geometry: [
            .circle(center: Vector3(x: 0, y: 0, z: 0), radius: 1.5)])
        doc.importLayersBlocksEntities(layers: [layer0], blocks: [block], entities: [])
        let style = CADLeaderStyle(name: "Standard", textHeight: 2.5)
        let leaderData = CADLeaderData(
            styleName: "Standard",
            branches: [CADLeaderBranch(vertices: [
                Vector3(x: 0, y: 0, z: 0), Vector3(x: 5, y: -5, z: 0),
                Vector3(x: 9, y: -5, z: 0)])],
            contentType: .block, blockName: "TAGBLK",
            contentPosition: Vector3(x: 11, y: -5, z: 0),
            isLegacyLeader: true,
            styleOverrides: style)
        let geometry = CADLeaderGeometry.build(
            data: leaderData, style: style,
            blockResolver: { name in name == "TAGBLK" ? block : nil })
        let leader = CADEntity(
            layerID: layer0.handle, localGeometry: geometry,
            leaderData: CADLeaderDataBox(leaderData))
        doc.importLayersBlocksEntities(layers: [], blocks: [], entities: [leader])

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DWGWriterTests-blkleader-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("blkleader-native.dwg")
        try NativeDWGCodec.writeViews(
            [DrawingView(name: "Model", kind: .model, document: doc)], to: url)
        let keep = FileManager.default.temporaryDirectory
            .appendingPathComponent("blkleader-native-keep.dwg")
        try? FileManager.default.removeItem(at: keep)
        try? FileManager.default.copyItem(at: url, to: keep)

        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        XCTAssertEqual(report.failedRecords, 0, "\(report)")
        let readLeader = result.entities.first { $0.leaderData != nil }?.leaderData?.value
        let data = try XCTUnwrap(readLeader, "\(report)")
        XCTAssertEqual(data.contentType, .block)
        XCTAssertEqual(data.blockName, "TAGBLK")
        XCTAssertEqual(data.contentPosition, Vector3(x: 11, y: -5, z: 0))
        XCTAssertFalse(
            result.entities.contains { $0.blockID != nil },
            "annotation insert must be fused into the leader")

        if ODADWGConverter.isAvailable {
            let dxfURL = dir.appendingPathComponent("blkleader-oda.dxf")
            try ODADWGConverter.convertSync(input: url, output: dxfURL, toFormat: "DXF")
            let dxf = try String(contentsOf: dxfURL, encoding: .utf8)
            XCTAssertTrue(dxf.contains("LEADER"), "ODA DXF should contain the leader")
            XCTAssertTrue(dxf.contains("INSERT"), "ODA DXF should contain the block annotation")

            let roundtripURL = dir.appendingPathComponent("blkleader-oda-rt.dwg")
            try ODADWGConverter.convertSync(
                input: url, output: roundtripURL, toFormat: "DWG")
            let (rtResult, rtReport) = try NativeDWGCodec.readImportWithReport(
                from: roundtripURL)
            XCTAssertEqual(rtReport.failedRecords, 0, "\(rtReport)")
            let rtLeader = rtResult.entities.first { $0.leaderData != nil }?.leaderData?.value
            XCTAssertEqual(rtLeader?.contentType, .block,
                           "block leader must survive ODA DWG->DWG")
            XCTAssertEqual(rtLeader?.blockName, "TAGBLK")
        }
    }

    @MainActor
    func testWriteMultiLeaderRoundtrip() throws {
        let doc = CADDocument()
        let layer0 = Layer(name: "0")
        doc.importLayersBlocksEntities(layers: [layer0], blocks: [], entities: [])
        let style = CADLeaderStyle(name: "Standard", textHeight: 2.5)
        let leaderData = CADLeaderData(
            styleName: "Standard",
            branches: [
                CADLeaderBranch(vertices: [
                    Vector3(x: 0, y: 0, z: 0), Vector3(x: 5, y: -5, z: 0),
                    Vector3(x: 9, y: -5, z: 0)]),
                CADLeaderBranch(vertices: [
                    Vector3(x: 0, y: -10, z: 0), Vector3(x: 5, y: -8, z: 0),
                    Vector3(x: 9, y: -5, z: 0)]),
            ],
            contentType: .mtext, text: "MLT NOTE",
            contentPosition: Vector3(x: 10, y: -5, z: 0),
            styleOverrides: style)
        let geometry = CADLeaderGeometry.build(
            data: leaderData, style: style, blockResolver: { _ in nil })
        let leader = CADEntity(
            layerID: layer0.handle, localGeometry: geometry,
            leaderData: CADLeaderDataBox(leaderData))
        doc.importLayersBlocksEntities(layers: [], blocks: [], entities: [leader])

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DWGWriterTests-wml-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("mleader-native.dwg")
        try NativeDWGCodec.writeViews(
            [DrawingView(name: "Model", kind: .model, document: doc)], to: url)
        let keep = FileManager.default.temporaryDirectory
            .appendingPathComponent("mleader-native-keep.dwg")
        try? FileManager.default.removeItem(at: keep)
        try? FileManager.default.copyItem(at: url, to: keep)

        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        XCTAssertEqual(report.failedRecords, 0, "\(report)")
        let read = result.entities.first { $0.leaderData != nil }?.leaderData?.value
        let data = try XCTUnwrap(read, "\(report)")
        XCTAssertFalse(data.isLegacyLeader)
        XCTAssertEqual(data.branches.count, 2)
        XCTAssertEqual(data.branches.first?.vertices.first, Vector3(x: 0, y: 0, z: 0))
        XCTAssertTrue(data.text.contains("MLT NOTE"), "\(data.text)")

        if ODADWGConverter.isAvailable {
            let dxfURL = dir.appendingPathComponent("mleader-native-oda.dxf")
            try ODADWGConverter.convertSync(input: url, output: dxfURL, toFormat: "DXF")
            let dxf = try String(contentsOf: dxfURL, encoding: .utf8)
            XCTAssertTrue(
                dxf.contains("MULTILEADER"), "ODA DXF should contain the multileader")

            let roundtripURL = dir.appendingPathComponent("mleader-native-oda-rt.dwg")
            try ODADWGConverter.convertSync(
                input: url, output: roundtripURL, toFormat: "DWG")
            let (rtResult, rtReport) = try NativeDWGCodec.readImportWithReport(
                from: roundtripURL)
            XCTAssertEqual(rtReport.failedRecords, 0, "\(rtReport)")
            let rt = rtResult.entities.first { $0.leaderData != nil }?.leaderData?.value
            XCTAssertEqual(rt?.branches.count, 2,
                           "multileader must survive ODA DWG->DWG")
            XCTAssertTrue(rt?.text.contains("MLT NOTE") == true, "\(rt?.text ?? "")")
        }
    }

    @MainActor
    func testReadODAMultiLeader() throws {
        // Ground truth: Zephyr DXF (MULTILEADER) -> ODA DWG -> native read.
        let doc = CADDocument()
        let layer0 = Layer(name: "0")
        doc.importLayersBlocksEntities(layers: [layer0], blocks: [], entities: [])
        let style = CADLeaderStyle(name: "Standard", textHeight: 2.5)
        let leaderData = CADLeaderData(
            styleName: "Standard",
            branches: [
                CADLeaderBranch(vertices: [
                    Vector3(x: 0, y: 0, z: 0), Vector3(x: 5, y: -5, z: 0),
                    Vector3(x: 9, y: -5, z: 0)]),
                CADLeaderBranch(vertices: [
                    Vector3(x: 0, y: -10, z: 0), Vector3(x: 5, y: -8, z: 0),
                    Vector3(x: 9, y: -5, z: 0)]),
            ],
            contentType: .mtext, text: "MLT NOTE",
            contentPosition: Vector3(x: 10, y: -5, z: 0),
            styleOverrides: style)
        let geometry = CADLeaderGeometry.build(
            data: leaderData, style: style, blockResolver: { _ in nil })
        let leader = CADEntity(
            layerID: layer0.handle, localGeometry: geometry,
            leaderData: CADLeaderDataBox(leaderData))
        doc.importLayersBlocksEntities(layers: [], blocks: [], entities: [leader])

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DWGWriterTests-mleader-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dxfURL = dir.appendingPathComponent("mleader.dxf")
        try DXFWriterBridge.export(document: doc, to: dxfURL, dxfVersion: .r2018)
        let dxf = try String(contentsOf: dxfURL, encoding: .utf8)
        XCTAssertTrue(dxf.contains("MULTILEADER"), "DXF should contain the multileader")

        try XCTSkipUnless(ODADWGConverter.isAvailable, "ODA not installed")
        let dwgURL = dir.appendingPathComponent("mleader-oda.dwg")
        try ODADWGConverter.convertSync(input: dxfURL, output: dwgURL, toFormat: "DWG")
        let keep = FileManager.default.temporaryDirectory
            .appendingPathComponent("mleader-oda-keep.dwg")
        try? FileManager.default.removeItem(at: keep)
        try? FileManager.default.copyItem(at: dwgURL, to: keep)

        let (result, report) = try NativeDWGCodec.readImportWithReport(from: dwgURL)
        XCTAssertEqual(report.failedRecords, 0, "\(report)")
        let read = result.entities.first { $0.leaderData != nil }?.leaderData?.value
        let data = try XCTUnwrap(read, "\(report)")
        XCTAssertFalse(data.isLegacyLeader)
        XCTAssertEqual(data.branches.count, 2, "\(data)")
        XCTAssertTrue(data.text.contains("MLT NOTE"), "\(data.text)")
        XCTAssertEqual(data.contentType, .mtext)
    }

    @MainActor
    func testWriteInsertAttributesRoundtrip() throws {
        let doc = CADDocument()
        let layer0 = Layer(name: "0")
        let def = CADAttributeDefinition(
            tag: "PARTNO", prompt: "Part number", defaultValue: "P-000",
            position: Vector3(x: 1, y: -1, z: 0), height: 2.5)
        let block = CADBlock(
            name: "WIDGET",
            geometry: [.line(
                start: Vector3(x: 0, y: 0, z: 0), end: Vector3(x: 4, y: 0, z: 0))],
            attributeDefinitions: [def])
        doc.importLayersBlocksEntities(layers: [layer0], blocks: [block], entities: [])
        let insert = CADEntity(
            layerID: layer0.handle, blockID: block.handle,
            transform: .translated(by: Vector3(x: 10, y: -20, z: 0)),
            attributeValues: ["PARTNO": CADAttributeValue(value: "P-123\nREV-B")])
        doc.importLayersBlocksEntities(layers: [], blocks: [], entities: [insert])

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DWGWriterTests-attr-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // AC1032 (R2004+ owned-handle form) and AC1015 (first/last form).
        for version: DXFVersion in [.r2018, .r2000] {
            let url = dir.appendingPathComponent("attr-\(version).dwg")
            try NativeDWGCodec.writeViews(
                [DrawingView(name: "Model", kind: .model, document: doc)], to: url,
                dxfVersion: version)
            let keep = FileManager.default.temporaryDirectory
                .appendingPathComponent("attr-keep-\(version).dwg")
            try? FileManager.default.removeItem(at: keep)
            try? FileManager.default.copyItem(at: url, to: keep)

            let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
            XCTAssertEqual(report.failedRecords, 0, "\(version) \(report)")
            let readInsert = result.entities.first { $0.blockID != nil }
            XCTAssertEqual(
                readInsert?.attributeValues["PARTNO"]?.value, "P-123\nREV-B",
                "\(version) \(report)")
            let readBlock = result.blocks.first { $0.name == "WIDGET" }
            let readDef = try XCTUnwrap(
                readBlock?.attributeDefinitions.first, "\(version) \(report)")
            XCTAssertEqual(readDef.tag, "PARTNO")
            XCTAssertEqual(readDef.prompt, "Part number")
            XCTAssertEqual(readDef.defaultValue, "P-000")
            XCTAssertEqual(readDef.position, Vector3(x: 1, y: -1, z: 0))

            if ODADWGConverter.isAvailable {
                let dxfURL = dir.appendingPathComponent("attr-\(version)-oda.dxf")
                try ODADWGConverter.convertSync(input: url, output: dxfURL, toFormat: "DXF")
                let dxf = try String(contentsOf: dxfURL, encoding: .utf8)
                XCTAssertTrue(dxf.contains("ATTRIB"), "\(version) ODA DXF should contain ATTRIB")
                XCTAssertTrue(dxf.contains("P-123"), "\(version) ODA DXF should contain the value")

                let roundtripURL = dir.appendingPathComponent("attr-\(version)-oda-rt.dwg")
                try ODADWGConverter.convertSync(
                    input: url, output: roundtripURL, toFormat: "DWG")
                let (rtResult, rtReport) = try NativeDWGCodec.readImportWithReport(
                    from: roundtripURL)
                XCTAssertEqual(rtReport.failedRecords, 0, "\(version) \(rtReport)")
                let rtInsert = rtResult.entities.first { $0.blockID != nil }
                XCTAssertEqual(
                    rtInsert?.attributeValues["PARTNO"]?.value, "P-123\nREV-B",
                    "\(version) attribute must survive ODA DWG->DWG")
            }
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

    @MainActor
    func testTextLayoutXDataRoundtrip() throws {
        // The native reader must emit the exact text layout key set
        // the DXF importer emits (renderer contract): always-present
        // width/oblique with override flags, alignH/V, and for MTEXT
        // the direction/line-spacing keys. Regression: missing
        // dxf.alignV made the renderer fall back to baseline, and
        // dxf.textObliqueAngle (wrong key) silently dropped oblique.
        let doc = CADDocument()
        let layer0 = Layer(name: "0")
        doc.importLayersBlocksEntities(layers: [layer0], blocks: [], entities: [])
        doc.textStyles["Standard"] = CADTextStyle(name: "Standard", fontFile: "simplex.shx")

        var oblique = CADEntity(layerID: layer0.handle, localGeometry: [
            .text(position: .zero, text: "OBLIQUE", height: 2.5, rotation: 0,
                  style: "Standard", alignH: 1, alignV: 2, mtextWidth: nil)])
        oblique.transform = .translated(by: Vector3(x: 10, y: -20, z: 0))
        oblique.xdata["dxf.textEntityType"] = .string("TEXT")
        oblique.xdata["dxf.textWidthScale"] = .double(0.8)
        oblique.xdata["dxf.textOblique"] = .double(15)
        oblique.xdata["dxf.textGenerationFlags"] = .int(2)

        var plain = CADEntity(layerID: layer0.handle, localGeometry: [
            .text(position: .zero, text: "PLAIN", height: 2.5, rotation: 0,
                  style: "Standard", alignH: 0, alignV: 1, mtextWidth: nil)])
        plain.transform = .translated(by: Vector3(x: 40, y: -20, z: 0))
        plain.xdata["dxf.textEntityType"] = .string("TEXT")

        var mtext = CADEntity(layerID: layer0.handle, localGeometry: [
            .text(position: .zero, text: "E-01", height: 0.6, rotation: 0,
                  style: "Standard", alignH: 0, alignV: 2, mtextWidth: nil)])
        mtext.transform = .translated(by: Vector3(x: 100, y: -200, z: 0))
        mtext.xdata["dxf.textEntityType"] = .string("MTEXT")
        mtext.xdata["dxf.mtextRaw"] = .string(
            "\\pi-0.63499;{\\fArial Narrow|b0|i0|c0|p34;\\C7;E-01}")
        mtext.xdata["dxf.mtextWidth"] = .double(0)
        mtext.xdata["dxf.mtextDirection"] = .int(5)
        mtext.xdata["dxf.mtextLineSpacing"] = .double(1.5)
        mtext.xdata["dxf.mtextLineSpacingStyle"] = .int(2)

        doc.importLayersBlocksEntities(
            layers: [], blocks: [], entities: [oblique, plain, mtext])

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DWGWriterTests-textparity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("textparity.dwg")
        try NativeDWGCodec.writeViews(
            [DrawingView(name: "Model", kind: .model, document: doc)], to: url)

        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        XCTAssertEqual(report.failedRecords, 0, "\(report)")
        func textEntity(at anchor: Vector3) throws -> CADEntity {
            try XCTUnwrap(result.entities.first {
                $0.transform.transformPoint(.zero) == anchor
            }, "no text entity anchored at \(anchor)")
        }

        let readOblique = try textEntity(at: Vector3(x: 10, y: -20, z: 0))
        XCTAssertEqual(readOblique.xdata["dxf.text"], .string("OBLIQUE"))
        XCTAssertEqual(readOblique.xdata["dxf.alignH"], .int(1))
        XCTAssertEqual(readOblique.xdata["dxf.alignV"], .int(2))
        guard case .double(let w)? = readOblique.xdata["dxf.textWidthScale"] else {
            XCTFail("missing width scale: \(readOblique.xdata)"); return
        }
        XCTAssertEqual(w, 0.8, accuracy: 1e-9)
        XCTAssertEqual(readOblique.xdata["dxf.textWidthScaleOverride"], .int(1))
        guard case .double(let ob)? = readOblique.xdata["dxf.textOblique"] else {
            XCTFail("missing dxf.textOblique: \(readOblique.xdata)"); return
        }
        XCTAssertEqual(ob, 15, accuracy: 1e-6)
        XCTAssertEqual(readOblique.xdata["dxf.textObliqueOverride"], .int(1))
        XCTAssertEqual(readOblique.xdata["dxf.textGenerationFlags"], .int(2))
        XCTAssertNil(readOblique.xdata["dxf.textObliqueAngle"])

        // Defaults are explicit (never the style's metrics), like DXF.
        let readPlain = try textEntity(at: Vector3(x: 40, y: -20, z: 0))
        XCTAssertEqual(readPlain.xdata["dxf.textWidthScale"], .double(1.0))
        XCTAssertEqual(readPlain.xdata["dxf.textWidthScaleOverride"], .int(1))
        XCTAssertEqual(readPlain.xdata["dxf.textOblique"], .double(0))
        XCTAssertEqual(readPlain.xdata["dxf.textObliqueOverride"], .int(1))
        XCTAssertEqual(readPlain.xdata["dxf.alignV"], .int(1))

        // Zero-width MTEXT stays an MTEXT: raw string, direction, and
        // line spacing survive; alignH/V come from the attachment.
        let readMText = try textEntity(at: Vector3(x: 100, y: -200, z: 0))
        XCTAssertEqual(readMText.xdata["dxf.textEntityType"], .string("MTEXT"))
        XCTAssertEqual(readMText.xdata["dxf.text"], .string("E-01"))
        XCTAssertEqual(readMText.xdata["dxf.alignH"], .int(0))
        XCTAssertEqual(readMText.xdata["dxf.alignV"], .int(2))
        XCTAssertEqual(readMText.xdata["dxf.mtextDirection"], .int(5))
        XCTAssertEqual(readMText.xdata["dxf.mtextLineSpacing"], .double(1.5))
        XCTAssertEqual(readMText.xdata["dxf.mtextLineSpacingStyle"], .int(2))
        XCTAssertEqual(readMText.xdata["dxf.mtextRaw"], .string(
            "\\pi-0.63499;{\\fArial Narrow|b0|i0|c0|p34;\\C7;E-01}"))
        XCTAssertEqual(readMText.xdata["dxf.mtextWidth"], .double(0))
        if case .text(_, let primText, _, _, _, let ah, let av, let mw, _)? =
            readMText.localGeometry?.first {
            XCTAssertEqual(primText, "E-01", "prim text must be cleaned, never raw codes")
            XCTAssertEqual(ah, 0)
            XCTAssertEqual(av, 2)
            XCTAssertNil(mw)
        } else {
            XCTFail("expected a text prim")
        }
        // The \pi indent is in drawing units in the formatted payload.
        guard case .string(let json)? = readMText.xdata["dxf.formattedText"],
              let formatted = try? JSONDecoder().decode(
                FormattedText.self, from: Data(json.utf8)) else {
            XCTFail("missing formatted text"); return
        }
        XCTAssertEqual(
            formatted.paragraphs.first?.firstLineIndent ?? 0, -0.63499, accuracy: 1e-9)
    }

    @MainActor
    func testReadODAMTextAttachmentAndSpacing() throws {
        // Ground truth through ODA: an MTEXT authored in Zephyr,
        // exported to DXF and converted to DWG by ODA, must read back
        // with the attachment decomposed into dxf.alignH/dxf.alignV —
        // the keys the renderer anchors on.
        let doc = CADDocument()
        let layer0 = Layer(name: "0")
        doc.importLayersBlocksEntities(layers: [layer0], blocks: [], entities: [])
        var mtext = CADEntity(layerID: layer0.handle, localGeometry: [
            .text(position: Vector3(x: 50, y: -60, z: 0), text: "TITLE",
                  height: 2.5, rotation: 0, style: "Standard",
                  alignH: 1, alignV: 2, mtextWidth: nil)])
        mtext.xdata["dxf.textEntityType"] = .string("MTEXT")
        mtext.xdata["dxf.mtextWidth"] = .double(0)
        mtext.xdata["dxf.mtextLineSpacing"] = .double(1.5)
        doc.importLayersBlocksEntities(layers: [], blocks: [], entities: [mtext])

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DWGWriterTests-odamtext-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dxfURL = dir.appendingPathComponent("mt.dxf")
        try DXFWriterBridge.export(document: doc, to: dxfURL, dxfVersion: .r2018)

        try XCTSkipUnless(ODADWGConverter.isAvailable, "ODA not installed")
        let dwgURL = dir.appendingPathComponent("mt-oda.dwg")
        try ODADWGConverter.convertSync(input: dxfURL, output: dwgURL, toFormat: "DWG")

        let (result, report) = try NativeDWGCodec.readImportWithReport(from: dwgURL)
        XCTAssertEqual(report.failedRecords, 0, "\(report)")
        let entity = try XCTUnwrap(result.entities.first { entity in
            (entity.localGeometry ?? []).contains {
                if case .text = $0 { return true }
                return false
            }
        }, "\(report)")
        XCTAssertEqual(entity.xdata["dxf.textEntityType"], .string("MTEXT"))
        XCTAssertEqual(entity.xdata["dxf.text"], .string("TITLE"))
        XCTAssertEqual(entity.xdata["dxf.alignH"], .int(1))
        XCTAssertEqual(entity.xdata["dxf.alignV"], .int(2))
        guard case .double(let spacing)? = entity.xdata["dxf.mtextLineSpacing"] else {
            XCTFail("missing line spacing: \(entity.xdata)"); return
        }
        XCTAssertEqual(spacing, 1.5, accuracy: 1e-9)
        XCTAssertNotNil(entity.xdata["dxf.mtextDirection"])
    }
}
