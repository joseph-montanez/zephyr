import XCTest
import Foundation
@testable import ZephyrCore

/// Native R11/R12 (AC1009) decode vs dwgoracle (acadrust r12 reader):
/// the golden holds exactly two LINEs, (0,0,0)-(10,5,0) and
/// (1,2,0)-(3,4,0) in DWG coordinates (stored Y-negated on import).
final class DWGR12ReaderTests: XCTestCase {

    private func goldenURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Tools/bench/golden", isDirectory: true)
            .appendingPathComponent(name)
    }

    func testAC1009TwoLines() throws {
        let url = goldenURL("twolines-AC1009.dwg")
        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        XCTAssertEqual(report.failedRecords, 0, "\(report)")
        XCTAssertEqual(report.decodedEntities, 2, "\(report)")
        var lines: [(Vector3, Vector3)] = []
        for entity in result.entities {
            for prim in entity.localGeometry ?? [] {
                if case .line(let s, let e, _) = prim { lines.append((s, e)) }
            }
        }
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines.contains {
            $0.0 == Vector3(x: 0, y: 0, z: 0) && $0.1 == Vector3(x: 10, y: -5, z: 0)
        })
        XCTAssertTrue(lines.contains {
            $0.0 == Vector3(x: 1, y: -2, z: 0) && $0.1 == Vector3(x: 3, y: -4, z: 0)
        })
        XCTAssertTrue(result.layers.contains(where: { $0.name == "0" }))
    }

    func testAC1009Entities() throws {
        // acadrust oracle reads this file as Line=1, Polyline2D=2,
        // Solid=1, Text=2 (LwPolyline/Spline/MText downgraded at write).
        let url = goldenURL("entities-AC1009.dwg")
        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        XCTAssertEqual(report.failedRecords, 0, "\(report)")
        XCTAssertEqual(report.decodedEntities, 6, "\(report)")
        var lines = 0, polylines = 0, fills = 0, texts: [String] = []
        for entity in result.entities {
            for prim in entity.localGeometry ?? [] {
                switch prim {
                case .line: lines += 1
                case .polyline: polylines += 1
                case .fillPolygon: fills += 1
                case .text(_, let value, _, _, _, _, _, _, _): texts.append(value)
                default: break
                }
            }
        }
        XCTAssertEqual(lines, 1)
        XCTAssertEqual(polylines, 2)
        XCTAssertEqual(fills, 1)
        XCTAssertEqual(texts.sorted(), ["Hello", "Multi"])
    }

    @MainActor
    func testAC1009WriteRoundtrip() throws {
        let doc = CADDocument()
        let layer = Layer(name: "Walls", color: ColorRGBA(r: 255, g: 0, b: 0, a: 255))
        doc.importLayersBlocksEntities(layers: [layer], blocks: [], entities: [])
        let line = CADEntity(
            layerID: layer.handle,
            localGeometry: [.line(
                start: Vector3(x: 0, y: 0, z: 0), end: Vector3(x: 10, y: -5, z: 0))])
        let circle = CADEntity(
            layerID: layer.handle,
            localGeometry: [.circle(center: Vector3(x: 3, y: -4, z: 0), radius: 2.5)])
        doc.importLayersBlocksEntities(layers: [], blocks: [], entities: [line, circle])

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DWGR12WriterTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("native12.dwg")
        try NativeDWGCodec.writeViews(
            [DrawingView(name: "Model", kind: .model, document: doc)], to: url,
            dxfVersion: .r12)
        let keep = FileManager.default.temporaryDirectory
            .appendingPathComponent("native12-keep.dwg")
        try? FileManager.default.removeItem(at: keep)
        try? FileManager.default.copyItem(at: url, to: keep)

        let data = try Data(contentsOf: url)
        XCTAssertEqual(String(data: data.prefix(6), encoding: .utf8), "AC1009")
        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        XCTAssertEqual(report.failedRecords, 0, "\(report)")
        XCTAssertEqual(report.decodedEntities, 2, "\(report)")
        var sawLine = false, sawCircle = false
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
                default: break
                }
            }
        }
        XCTAssertTrue(sawLine)
        XCTAssertTrue(sawCircle)

        if ODADWGConverter.isAvailable {
            let dxfURL = dir.appendingPathComponent("native12-oda.dxf")
            try ODADWGConverter.convertSync(input: url, output: dxfURL, toFormat: "DXF")
            let dxf = try String(contentsOf: dxfURL, encoding: .utf8)
            XCTAssertTrue(dxf.contains("LINE"), "ODA DXF (AC1009) should contain the line")
            XCTAssertTrue(dxf.contains("CIRCLE"), "ODA DXF (AC1009) should contain the circle")
        }
    }

    @MainActor
    func testAC1009WritePolylineTextInsert() throws {
        let doc = CADDocument()
        let layer0 = Layer(name: "0")
        let block = CADBlock(name: "BLK1", geometry: [
            .line(start: Vector3(x: 0, y: 0, z: 0), end: Vector3(x: 2, y: 0, z: 0))])
        doc.importLayersBlocksEntities(layers: [layer0], blocks: [block], entities: [])
        let polyline = CADEntity(
            layerID: layer0.handle,
            localGeometry: [.polyline(path: CADPolyline(
                points: [Vector3(x: 0, y: 0, z: 0), Vector3(x: 4, y: 0, z: 0),
                         Vector3(x: 4, y: -3, z: 0)], isClosed: true))])
        let text = CADEntity(
            layerID: layer0.handle,
            localGeometry: [.text(
                position: Vector3(x: 1, y: -1, z: 0), text: "R12", height: 2.5,
                rotation: 0, style: "Standard", alignH: 0, alignV: 0, mtextWidth: nil)])
        let insert = CADEntity(
            layerID: layer0.handle, blockID: block.handle,
            transform: .translated(by: Vector3(x: 5, y: -6, z: 0)))
        doc.importLayersBlocksEntities(
            layers: [], blocks: [], entities: [polyline, text, insert])

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DWGR12WriterRich-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("native12-rich.dwg")
        try NativeDWGCodec.writeViews(
            [DrawingView(name: "Model", kind: .model, document: doc)], to: url,
            dxfVersion: .r12)
        let keep = FileManager.default.temporaryDirectory
            .appendingPathComponent("native12-rich-keep.dwg")
        try? FileManager.default.removeItem(at: keep)
        try? FileManager.default.copyItem(at: url, to: keep)

        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        XCTAssertEqual(report.failedRecords, 0, "\(report)")
        var sawPolyline = false, sawText = false, sawInsert = false
        for entity in result.entities {
            if entity.blockID != nil { sawInsert = true }
            for prim in entity.localGeometry ?? [] {
                switch prim {
                case .polyline(let path, _):
                    sawPolyline = true
                    XCTAssertEqual(path.vertices.count, 3)
                    XCTAssertTrue(path.isClosed)
                case .text(_, let value, _, _, _, _, _, _, _):
                    if value == "R12" { sawText = true }
                default: break
                }
            }
        }
        XCTAssertTrue(sawPolyline, "\(report)")
        XCTAssertTrue(sawText, "\(report)")
        XCTAssertTrue(sawInsert, "\(report)")
        XCTAssertTrue(result.blocks.contains(where: { $0.name == "BLK1" }))

        if ODADWGConverter.isAvailable {
            let dxfURL = dir.appendingPathComponent("native12-rich-oda.dxf")
            try ODADWGConverter.convertSync(input: url, output: dxfURL, toFormat: "DXF")
            let dxf = try String(contentsOf: dxfURL, encoding: .utf8)
            XCTAssertTrue(dxf.contains("POLYLINE"), "ODA DXF should contain the polyline")
            XCTAssertTrue(dxf.contains("INSERT"), "ODA DXF should contain the insert")
        }
    }

    @MainActor
    func testAC1009WriteLeaderBakesGeometry() throws {
        // R12 predates LEADER: the leader's rendered geometry is baked
        // into plain records instead of throwing.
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
            .appendingPathComponent("DWGR12Leader-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("leader12.dwg")
        try NativeDWGCodec.writeViews(
            [DrawingView(name: "Model", kind: .model, document: doc)], to: url,
            dxfVersion: .r12)

        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        XCTAssertEqual(report.failedRecords, 0, "\(report)")
        var sawLine = false, sawText = false
        for entity in result.entities {
            for prim in entity.localGeometry ?? [] {
                switch prim {
                case .line: sawLine = true
                case .text(_, let value, _, _, _, _, _, _, _):
                    if value == "NOTE" { sawText = true }
                default: break
                }
            }
        }
        XCTAssertTrue(sawLine, "\(report)")
        XCTAssertTrue(sawText, "\(report)")

        if ODADWGConverter.isAvailable {
            let dxfURL = dir.appendingPathComponent("leader12-oda.dxf")
            try ODADWGConverter.convertSync(input: url, output: dxfURL, toFormat: "DXF")
            let dxf = try String(contentsOf: dxfURL, encoding: .utf8)
            XCTAssertTrue(dxf.contains("LINE"), "ODA DXF should contain baked leader lines")
            XCTAssertTrue(dxf.contains("NOTE"), "ODA DXF should contain the leader text")
        }
    }
}
