import XCTest
import Foundation
@testable import ZephyrCore

/// Regression: native DWG legacy leaders must not grow a landing/dogleg
/// segment that the file does not store. Zephyr's DWG builder built
/// CADLeaderStyle with its defaults (landing on, dogleg length 8.0), so
/// CADLeaderGeometry appended an 8.0-unit horizontal line at every
/// leader's last vertex. In block SC1 of the Vivienda file (17 leaders,
/// DXF 75 hookline flag = 0, annotation type none) those fabricated
/// lines shot across the whole sheet, while the ODA DWG->DXF import of
/// the same file rendered the leaders as stored. Ground truth below
/// (hookline handle set, SC1 extents) comes from that ODA DXF.
final class DWGLeaderDoglegTests: XCTestCase {

    private let dwgPath =
        #"C:\Users\xingo\Downloads\houses_a_floor_dwg_plan_for_autocad_65814\Vivienda Unifamiliar 2.dwg"#

    private func loadBytes() throws -> [UInt8] {
        guard FileManager.default.fileExists(atPath: dwgPath) else {
            throw XCTSkip("missing \(dwgPath)")
        }
        return [UInt8](try Data(contentsOf: URL(fileURLWithPath: dwgPath)))
    }

    /// The derived DXF 75 hookline flag must match the ODA DXF export
    /// handle-by-handle: exactly 8 of the file's 109 leaders have a
    /// hookline (MTEXT-annotated, last segment > 15 degrees from
    /// horizontal; one sits at 15.003 degrees).
    func testDerivedHooklineMatchesODA() throws {
        let bytes = try loadBytes()
        let info = try DWGFileHeader.parseHeaderInfo(bytes: bytes)
        let objectsData = try DWGSectionReader.extract(
            bytes: bytes, info: info, name: "AcDb:AcDbObjects").data
        let handlesData = try DWGSectionReader.extract(
            bytes: bytes, info: info, name: "AcDb:Handles").data
        let handleMap = try DWGHandleReader.readHandles(data: handlesData)
        let baseOffset: Int64 = info.sectionLocators.isEmpty ? 0 : info.objectsBaseOffset
        let reader = DWGObjectReader(
            data: objectsData, tier: info.tier,
            dxfVersionRaw: info.versionString,
            handleMap: handleMap, objectsBaseOffset: baseOffset)

        var hooklineHandles: Set<UInt64> = []
        var totalLeaders = 0
        var sc1Leaders = 0
        for (handle, offset) in reader.handlesByOffset() {
            guard let record = try? reader.readRecordAt(offset: offset),
                  record.typeCode == DWGObjectType.leader else { continue }
            let merged = record.reader
            _ = reader.readCommonEntityData(reader: merged, typeCode: record.typeCode)
            let d = DWGEntityDecoders.readLeader(
                merged, r13_14Only: info.tier == .ac12,
                r2010Plus: reader.r2010Plus)
            if merged.hasError { continue }
            totalLeaders += 1
            if d.hooklineOn { hooklineHandles.insert(handle) }
            // SC1 leaders in DWG coords: x in 0..<9, y in -5.3..<0.
            if let last = d.vertices.last,
               (0..<9).contains(last.x), (-5.3..<0).contains(last.y) {
                sc1Leaders += 1
                XCTAssertFalse(d.hooklineOn,
                               "SC1 leader \(String(handle, radix: 16)) has DXF 75 = 0")
                XCTAssertEqual(d.annotationType, 3)
            }
        }
        XCTAssertEqual(totalLeaders, 109)
        XCTAssertEqual(sc1Leaders, 17)
        // ODA DXF leaders with group 75 = 1.
        XCTAssertEqual(hooklineHandles, [
            0x37DE5, 0x37E45, 0x78FE5, 0x7901D,
            0x7DC38, 0x8129C, 0x8129E, 0x812FC,
        ])
    }
    /// Built SC1 block geometry must stay within the stored extents
    /// (ODA DXF block content max X = 8.8319). Before the fix the
    /// fabricated doglegs pushed it to 16.228.
    func testSC1BlockHasNoFabricatedDoglegs() throws {
        guard FileManager.default.fileExists(atPath: dwgPath) else {
            throw XCTSkip("missing \(dwgPath)")
        }
        let (result, _) = try NativeDWGCodec.readImportWithReport(
            from: URL(fileURLWithPath: dwgPath))
        let sc1 = try XCTUnwrap(
            result.blocks.first { $0.name == "SC1" }, "SC1 block")
        for prim in sc1.geometry {
            if case .line(let s, let e, _) = prim {
                XCTAssertGreaterThan(
                    abs(s.distance(to: e) - 8.0), 1e-6,
                    "fabricated 8.0 dogleg (\(s.x),\(s.y))->(\(e.x),\(e.y))")
            }
        }
        XCTAssertLessThan(sc1.localBoundingBox.max.x, 9.5,
                          "SC1 max X \(sc1.localBoundingBox.max.x)")
    }

    /// Synthetic round-trip: a text leader ending in a horizontal
    /// shoulder derives hookline off, and the native reader must not
    /// synthesize the CADLeaderStyle default 8.0 dogleg beyond the
    /// last vertex.
    @MainActor
    func testWrittenLeaderWithoutHookReadsBackWithoutDogleg() throws {
        let maxX = try roundtripLeaderMaxX(
            vertices: [Vector3(x: 0, y: 0, z: 0),
                       Vector3(x: 5, y: -5, z: 0),
                       Vector3(x: 9, y: -5, z: 0)],
            textWidth: nil)
        XCTAssertEqual(maxX, 9, accuracy: 1e-6,
                       "geometry must end at the last stored vertex")
    }

    /// A text leader whose last segment is steeper than 15 degrees
    /// derives hookline on; pre-R2010 textWidth round-trips, so the
    /// reader draws that length beyond the last vertex along the
    /// last-segment direction (mirroring the DXF importer).
    @MainActor
    func testWrittenLeaderWithHookReadsBackWithStoredHook() throws {
        let maxX = try roundtripLeaderMaxX(
            vertices: [Vector3(x: 0, y: 0, z: 0),
                       Vector3(x: 5, y: -5, z: 0)],
            textWidth: 2.0)
        XCTAssertEqual(maxX, 5 + 2.0 / sqrt(2.0), accuracy: 1e-6)
    }

    @MainActor
    private func roundtripLeaderMaxX(
        vertices: [Vector3], textWidth: Double?
    ) throws -> Double {
        let doc = CADDocument()
        let layer0 = Layer(name: "0")
        doc.importLayersBlocksEntities(layers: [layer0], blocks: [], entities: [])
        let style = CADLeaderStyle(
            name: "Standard",
            landingEnabled: false, doglegEnabled: false,
            doglegLength: 0, textHeight: 2.5)
        let leaderData = CADLeaderData(
            styleName: "Standard",
            branches: [CADLeaderBranch(vertices: vertices)],
            contentType: .mtext, text: "NOTE",
            contentPosition: vertices.last ?? .zero,
            textWidth: textWidth,
            isLegacyLeader: true,
            styleOverrides: style)
        let geometry = CADLeaderGeometry.build(
            data: leaderData, style: style, blockResolver: { _ in nil })
        let leader = CADEntity(
            layerID: layer0.handle, localGeometry: geometry,
            leaderData: CADLeaderDataBox(leaderData))
        doc.importLayersBlocksEntities(layers: [], blocks: [], entities: [leader])

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DWGLeaderDoglegTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("leader.dwg")
        // R2004 container: leader text height/width are stored fields
        // (dropped from the record in R2010+).
        try NativeDWGCodec.writeViews(
            [DrawingView(name: "Model", kind: .model, document: doc)],
            to: url, dxfVersion: .r2004)
        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        XCTAssertEqual(report.failedRecords, 0, "\(report)")
        let readLeader = try XCTUnwrap(
            result.entities.first { $0.leaderData != nil }, "\(report)")
        var maxX = -Double.infinity
        for prim in readLeader.localGeometry ?? [] {
            if case .line(let s, let e, _) = prim {
                maxX = max(maxX, s.x, e.x)
            }
        }
        return maxX
    }
}
