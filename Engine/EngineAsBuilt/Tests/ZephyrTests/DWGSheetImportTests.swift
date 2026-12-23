import XCTest
import Foundation
@testable import ZephyrCore

/// Paper-space (sheet) import census for the native DWG reader.
/// The external-sample test uses the C:/dev/tmp_dwg/in.dwg slot
/// (skip-if-absent, same pattern as testRealWorldSupportedCounts)
/// holding "Drive Roller Assembly Sample.dwg" (AC1027).
final class DWGSheetImportTests: XCTestCase {

    static func primKind(_ prim: CADPrimitive) -> String {
        switch prim {
        case .point: return "point"
        case .line: return "line"
        case .circle: return "circle"
        case .arc: return "arc"
        case .ellipse: return "ellipse"
        case .polyline: return "polyline"
        case .polygon: return "polygon"
        case .fillPolygon: return "fillPolygon"
        case .spline: return "spline"
        case .text: return "text"
        case .hatchPath: return "hatchPath"
        case .ray: return "ray"
        case .xline: return "xline"
        case .table: return "table"
        default: return "other"
        }
    }

    static func census(_ result: DXFImportResult) -> String {
        var lines: [String] = []
        lines.append("layers=\(result.layers.count) blocks=\(result.blocks.count)")
        for block in result.blocks {
            var kinds: [String: Int] = [:]
            for prim in block.geometry { kinds[primKind(prim), default: 0] += 1 }
            lines.append("block \(block.name): prims=\(block.geometry.count) \(kinds)")
        }
        for view in result.views {
            var kinds: [String: Int] = [:]
            var inserts = 0, dims = 0, leaders = 0, prims = 0
            for entity in view.entities {
                if entity.blockID != nil { inserts += 1 }
                if entity.dimensionMetadata != nil { dims += 1 }
                if entity.leaderData != nil { leaders += 1 }
                for prim in entity.localGeometry ?? [] {
                    prims += 1
                    kinds[primKind(prim), default: 0] += 1
                }
            }
            lines.append(
                "view \(view.name) kind=\(view.kind) entities=\(view.entities.count) "
                + "inserts=\(inserts) dims=\(dims) leaders=\(leaders) prims=\(prims) \(kinds) "
                + "bg=\(String(describing: view.backgroundColor)) "
                + "layout=\(view.layoutSettings != nil) plot=\(view.plotSettings != nil) "
                + "storedVP=\(view.storedViewportDefinitions.count) "
                + "vpOverrides=\(view.viewportOverrides.count)")
            for vp in view.storedViewportDefinitions {
                lines.append("  vp \(vp.detailDescription) stable=\(vp.stableID)")
            }
            if let ps = view.plotSettings {
                lines.append("  plot paper=\(ps.paperWidthMM)x\(ps.paperHeightMM)mm type=\(ps.plotType)")
            }
        }
        return lines.joined(separator: "\n")
    }

    func testNativeSampleSheetCensus() throws {
        let url = URL(fileURLWithPath: "C:/dev/tmp_dwg/in.dwg")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("external sample C:/dev/tmp_dwg/in.dwg not present")
        }
        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        print("=== NATIVE report ===")
        print("decodedEntities=\(report.decodedEntities) layers=\(report.decodedLayers) "
            + "blocks=\(report.decodedBlocks) failed=\(report.failedRecords) "
            + "handleMismatches=\(report.handleMismatches) invisible=\(report.invisibleEntities)")
        print("skippedByType=\(report.skippedByType.sorted { $0.key < $1.key })")
        print("=== NATIVE census ===")
        print(Self.census(result))
        print("linetypePatterns=\(result.linetypePatterns.sorted { $0.key < $1.key })")
        print("layerLineTypes=\(result.layers.map { "\($0.name)=\($0.lineType)" })")

        // ODA-side census when a converted DXF has been staged.
        let dxfURL = URL(fileURLWithPath: "C:/dev/tmp_dwg/in.dxf")
        var oracleISOCount: Int? = nil
        if FileManager.default.fileExists(atPath: dxfURL.path) {
            let oda = try DXFImporter.importDXFViews(filePath: dxfURL.path)
            print("=== ODA(DXF) census ===")
            print(Self.census(oda))
            oracleISOCount = oda.entities.count {
                if case .string(let s)? = $0.xdata["dxf.lineType"] {
                    return s.hasPrefix("ACAD_ISO")
                }
                return false
            }
        } else {
            print("=== ODA(DXF) census skipped: C:/dev/tmp_dwg/in.dxf absent ===")
        }

        // ODA oracle (in.dxf via ODAFileConverter, same census):
        // Model 2438 entities A3 plot type 0; Layout1/Layout2 each
        // carry the synthetic fit-projection (2438) on white A3
        // type 5, because the file has no VIEWPORT entities and no
        // paper-space geometry.
        XCTAssertEqual(report.failedRecords, 0, "report: \(report)")
        // Sample header vars (ODA DXF HEADER section).
        XCTAssertEqual(result.pstyleMode, 1)
        XCTAssertEqual(result.paperSpaceLinetypeScale, 1)
        XCTAssertEqual(result.insUnits, 4)
        XCTAssertEqual(result.insBase, .zero)
        XCTAssertEqual(result.views.map(\.name), ["Model", "Layout1", "Layout2"])
        let model = result.views[0]
        XCTAssertEqual(model.entities.count, 2438)
        XCTAssertEqual(model.plotSettings?.paperWidthMM, 420)
        XCTAssertEqual(model.plotSettings?.paperHeightMM, 297)
        XCTAssertEqual(model.plotSettings?.plotType, 0)
        for sheet in result.views.dropFirst() {
            XCTAssertEqual(sheet.kind, .sheet, sheet.name)
            XCTAssertEqual(sheet.entities.count, 2438, sheet.name)
            XCTAssertEqual(sheet.backgroundColor, .white, sheet.name)
            XCTAssertEqual(sheet.plotSettings?.paperWidthMM, 420, sheet.name)
            XCTAssertEqual(sheet.plotSettings?.paperHeightMM, 297, sheet.name)
            XCTAssertEqual(sheet.plotSettings?.plotType, 5, sheet.name)
            XCTAssertTrue(
                sheet.entities.allSatisfy {
                    $0.xdata["dxf.viewport.synthetic"] == .bool(true)
                },
                "\(sheet.name) must be the synthetic fit-projection")
        }
        // Linetypes (ODA DXF LTYPE table, code-49 dash lengths).
        XCTAssertEqual(result.linetypePatterns["ACAD_ISO04W100"], [24, -3, 0, -3])
        XCTAssertEqual(result.linetypePatterns["ACAD_ISO08W100"], [24, -3, 6, -3])
        XCTAssertEqual(result.linetypePatterns["ACAD_ISO09W100"], [24, -3, 6, -3, 6, -3])
        // Per-entity ISO linetype stamps must match the DXF path.
        let nativeISOCount = result.entities.count {
            if case .string(let s)? = $0.xdata["dxf.lineType"] {
                return s.hasPrefix("ACAD_ISO")
            }
            return false
        }
        XCTAssertGreaterThan(nativeISOCount, 0)
        if let oracleISOCount {
            XCTAssertEqual(nativeISOCount, oracleISOCount)
        }
    }

    /// Header-vars fixture: sample DXF with $LTSCALE=2.5,
    /// $PSLTSCALE=0, $PSTYLEMODE=0, $INSUNITS=5, $INSBASE=(7,8,9),
    /// $EXTMIN=(-10,-20,0), $EXTMAX=(3000,400,0), converted by ODA.
    func testNativeHeaderVarsAC1027() throws {
        try checkHeaderVars(path: "C:/dev/tmp_dwg/hdr.dwg")
    }

    func testNativeHeaderVarsAC1018() throws {
        try checkHeaderVars(path: "C:/dev/tmp_dwg/hdr18.dwg")
    }

    private func checkHeaderVars(path: String) throws {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("header fixture \(path) not present")
        }
        let data = try Data(contentsOf: url)
        let bytes = [UInt8](data)
        let info = try DWGFileHeader.parseHeaderInfo(bytes: bytes)
        let section = try DWGSectionReader.extract(
            bytes: bytes, info: info, name: "AcDb:Header").data
        _ = section.count
        let vars = try XCTUnwrap(DWGHeaderReader.read(
            sectionData: section, tier: info.tier,
            dxfVersionRaw: info.versionString,
            maintenanceVersion: info.maintenanceVersion), "header section must parse")
        print("HDR \(path): ltscale=\(vars.linetypeScale) psltscale=\(vars.psltscale) "
            + "insunits=\(vars.insertionUnits) insbase=\(vars.insBase) "
            + "ext=(\(vars.extMin)..\(vars.extMax)) flags=\(vars.flags) "
            + "cepsn=\(vars.cepsnType) pstyle=\(vars.pstyleMode)")
        XCTAssertEqual(vars.linetypeScale, 2.5, accuracy: 1e-12)
        XCTAssertFalse(vars.psltscale)
        XCTAssertEqual(vars.insertionUnits, 5)
        XCTAssertEqual(vars.insBase, Vector3(x: 7, y: 8, z: 9))
        XCTAssertEqual(vars.extMin, Vector3(x: -10, y: -20, z: 0))
        XCTAssertEqual(vars.extMax, Vector3(x: 3000, y: 400, z: 0))
        XCTAssertEqual(vars.pstyleMode, 0)

        // Import-result plumbing (Y-flipped insBase, scales).
        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        XCTAssertEqual(report.failedRecords, 0, "report: \(report)")
        XCTAssertEqual(result.paperSpaceLinetypeScale, 0)
        XCTAssertEqual(result.pstyleMode, 0)
        XCTAssertEqual(result.insUnits, 5)
        XCTAssertEqual(result.insBase, Vector3(x: 7, y: -8, z: 9))
        let isoScales = result.entities.compactMap { e -> Double? in
            guard case .string(let s)? = e.xdata["dxf.lineType"],
                  s.hasPrefix("ACAD_ISO"),
                  case .double(let v)? = e.xdata["dxf.lineTypeScale"] else { return nil }
            return v
        }
        XCTAssertFalse(isoScales.isEmpty)
        XCTAssertTrue(isoScales.allSatisfy { abs($0 - 2.5) < 1e-9 },
                      "entity linetype scales must include $LTSCALE: \(isoScales.prefix(3))")
    }

    /// DIMSTYLE fixture: sample DXF "Standard" style with injected
    /// DIMSCALE=2, DIMASZ=3.5, DIMEXO=0.7, DIMDLI=8, DIMEXE=0.9,
    /// DIMTXT=4.5, DIMLFAC=2, DIMGAP=1.25, DIMSE1=1, DIMZIN=8,
    /// DIMADEC=1, DIMDEC=3, DIMAUNIT=2, DIMLUNIT=1, DIMSD1=1,
    /// DIMPOST="PRE<>SUF", converted by ODA to AC1027 DWG.
    func testNativeDimStyleDecode() throws {
        let url = URL(fileURLWithPath: "C:/dev/tmp_dwg/dim.dwg")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("dimstyle fixture not present")
        }
        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        XCTAssertEqual(report.failedRecords, 0, "report: \(report)")
        let style = try XCTUnwrap(
            result.dimensionStyles["Standard"]
                ?? result.dimensionStyles.first(where: {
                    $0.key.caseInsensitiveCompare("Standard") == .orderedSame
                })?.value,
            "styles: \(result.dimensionStyles.keys)")
        XCTAssertEqual(style.overallScale, 2.0, accuracy: 1e-12)
        XCTAssertEqual(style.arrowSize, 3.5, accuracy: 1e-12)
        XCTAssertEqual(style.textHeight, 4.5, accuracy: 1e-12)
        XCTAssertEqual(style.textOffset, 1.25, accuracy: 1e-12)
        XCTAssertEqual(style.extensionLineOffset, 0.7, accuracy: 1e-12)
        XCTAssertEqual(style.extensionLineExtend, 0.9, accuracy: 1e-12)
        XCTAssertEqual(style.dimLineOffset, 8.0, accuracy: 1e-12)
        XCTAssertEqual(style.linearScaleFactor ?? -1, 2.0, accuracy: 1e-12)
        XCTAssertEqual(style.zeroSuppression, 8)
        XCTAssertTrue(style.suppressFirstExtension)
        XCTAssertTrue(style.suppressFirstDimLine)
        XCTAssertEqual(style.unitsPrecision, 3)
        XCTAssertEqual(style.anglePrecision, 1)
        XCTAssertEqual(style.unitsFormat, DimUnitsFormat(rawValue: 1))
        XCTAssertEqual(style.angleFormat, DimAngleFormat(rawValue: 2))
        XCTAssertEqual(style.dimensionPrefix, "PRE")
        XCTAssertEqual(style.dimensionSuffix, "SUF")
    }

    /// Xref fixture: sample DXF plus attach xref "XREF-A"
    /// (C:\Refs\A.dwg, with a model INSERT) and overlay "XREF-B"
    /// (Refs\B.dwg), converted by ODA to AC1027 DWG.
    func testNativeXrefDescriptors() throws {
        let url = URL(fileURLWithPath: "C:/dev/tmp_dwg/xref.dwg")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("xref fixture not present")
        }
        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        XCTAssertEqual(report.failedRecords, 0, "report: \(report)")
        let byName = Dictionary(
            uniqueKeysWithValues: result.pendingXrefs.map { ($0.blockName, $0) })
        XCTAssertEqual(byName["XREF-A"]?.savedPath, "C:\\Refs\\A.dwg")
        XCTAssertEqual(byName["XREF-A"]?.isOverlay, false)
        XCTAssertEqual(byName["XREF-B"]?.savedPath, "Refs\\B.dwg")
        XCTAssertEqual(byName["XREF-B"]?.isOverlay, true)
        let blockA = try XCTUnwrap(result.blocks.first { $0.name == "XREF-A" })
        XCTAssertTrue(blockA.isXref)
        XCTAssertTrue(blockA.geometry.isEmpty)
        XCTAssertEqual(blockA.xrefDescriptor?.savedPath, "C:\\Refs\\A.dwg")
        // The model INSERT of XREF-A resolves to the descriptor block.
        XCTAssertTrue(result.entities.contains { $0.blockID == blockA.handle },
                      "xref INSERT must reference the descriptor block")
    }

    /// Named page setup fixture: sample DXF plus standalone
    /// PLOTSETTINGS "MySetup" (A4 210x297, margins 5, Test.pc3)
    /// in ACAD_PLOTSETTINGS, converted by ODA to AC1027 DWG.
    func testNativeNamedPageSetup() throws {
        let url = URL(fileURLWithPath: "C:/dev/tmp_dwg/ps.dwg")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("ps fixture not present")
        }
        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        XCTAssertEqual(report.failedRecords, 0, "report: \(report)")
        let setup = try XCTUnwrap(
            result.namedPageSetups.first { $0.name == "MySetup" },
            "setups: \(result.namedPageSetups.map(\.name))")
        XCTAssertEqual(setup.settings.paperWidthMM, 210)
        XCTAssertEqual(setup.settings.paperHeightMM, 297)
        XCTAssertEqual(setup.settings.marginLM, 5)
        XCTAssertEqual(setup.settings.plotConfigName, "Test.pc3")
        XCTAssertEqual(setup.settings.plotType, 5)
        XCTAssertFalse(setup.isModelType)
    }

    /// Full native round trip: read the viewport fixture, write it
    /// back natively (AC1027 + AC1018), re-read, and require the
    /// sheet census to survive (layouts, viewports, projections,
    /// overrides, linetypes, header scales). Written files land in
    /// C:/dev/tmp_dwg/rt-<target>.dwg for ODA inspection.
    func testNativeSheetRoundTripAC1027() throws {
        try checkSheetRoundTrip(version: .r2013)
    }

    func testNativeSheetRoundTripAC1018() throws {
        try checkSheetRoundTrip(version: .r2004)
    }

    private func checkSheetRoundTrip(version: DXFVersion) throws {
        let url = URL(fileURLWithPath: "C:/dev/tmp_dwg/vp.dwg")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("vp fixture not present")
        }
        let (source, _) = try NativeDWGCodec.readImportWithReport(from: url)
        let views = DrawingViewFactory.makeDrawingViews(
            from: source, sourceFileName: "vp.dwg")
        let outURL = URL(fileURLWithPath: "C:/dev/tmp_dwg/rt-\(version).dwg")
        var setupSettings = CADPlotSettings()
        setupSettings.paperWidthMM = 210
        setupSettings.paperHeightMM = 297
        setupSettings.plotPaperUnits = 1
        setupSettings.plotType = 5
        try NativeDWGCodec.writeViews(
            views, to: outURL, dxfVersion: version,
            namedSetups: [CADNamedPageSetup(
                name: "MySetup", settings: setupSettings, isModelType: false)])
        let (roundTripped, report) = try NativeDWGCodec.readImportWithReport(from: outURL)
        print("RT \(version) report failed=\(report.failedRecords) skipped=\(report.skippedByType.sorted { $0.key < $1.key })")
        print(Self.census(roundTripped))
        XCTAssertEqual(report.failedRecords, 0, "report: \(report)")
        XCTAssertEqual(roundTripped.views.map(\.name), source.views.map(\.name))
        for (index, (after, before)) in zip(roundTripped.views, source.views).enumerated() {
            XCTAssertEqual(
                after.entities.count,
                before.entities.count, after.name)
            XCTAssertEqual(
                after.storedViewportDefinitions.map(\.detailDescription),
                before.storedViewportDefinitions.map(\.detailDescription),
                after.name)
            XCTAssertEqual(
                after.viewportOverrides.values.reduce(0) { $0 + $1.count },
                before.viewportOverrides.values.reduce(0) { $0 + $1.count },
                after.name)
            XCTAssertEqual(after.plotSettings?.paperWidthMM,
                           before.plotSettings?.paperWidthMM, after.name)
            XCTAssertEqual(after.plotSettings?.plotType,
                           before.plotSettings?.plotType, after.name)
        }
        XCTAssertEqual(roundTripped.linetypePatterns, source.linetypePatterns)
        XCTAssertEqual(roundTripped.paperSpaceLinetypeScale,
                       source.paperSpaceLinetypeScale)
        XCTAssertEqual(roundTripped.pstyleMode, source.pstyleMode)
        XCTAssertEqual(roundTripped.insUnits, source.insUnits)
        let setup = try XCTUnwrap(
            roundTripped.namedPageSetups.first { $0.name == "MySetup" },
            "setups: \(roundTripped.namedPageSetups.map(\.name))")
        XCTAssertEqual(setup.settings.paperWidthMM, 210)
        XCTAssertEqual(setup.settings.paperHeightMM, 297)
    }

    /// Minimal native-written DWGs (model line + sheet with a
    /// floating viewport; with and without a dashed linetype),
    /// written to C:/dev/tmp_dwg/min-<version>-<tag>.dwg and
    /// self-read. The same files are what ODA read-back verified.
    func testWriteMinimalForODA() throws {
        for withPattern in [false, true] {
            for version in [DXFVersion.r2004, DXFVersion.r2013] {
                let doc = CADDocument()
                if withPattern {
                    doc.linetypePatterns["ACAD_ISO04W100"] = [24, -3, 0, -3]
                }
                let layer = Layer(
                    name: "ISO", color: .white,
                    lineType: withPattern ? "ACAD_ISO04W100" : "CONTINUOUS")
                doc.addLayer(layer)
                doc.addEntity(CADEntity(
                    layerID: layer.handle,
                    localGeometry: [.line(
                        start: Vector3(x: 0, y: 0, z: 0),
                        end: Vector3(x: 10, y: 0, z: 0))]))
                let view = DrawingView(
                    name: "Model", kind: .model, document: doc)
                // Sheet with paper line + one floating viewport.
                let sheetDoc = CADDocument()
                var sheetSettings = CADPlotSettings()
                sheetSettings.paperWidthMM = 420
                sheetSettings.paperHeightMM = 297
                sheetSettings.plotPaperUnits = 1
                sheetSettings.plotType = 5
                sheetDoc.plotSettings = sheetSettings
                let sheetLayer = Layer(name: "0", color: .white)
                sheetDoc.addLayer(sheetLayer)
                sheetDoc.addEntity(CADEntity(
                    layerID: sheetLayer.handle,
                    localGeometry: [.line(
                        start: Vector3(x: 10, y: -10, z: 0),
                        end: Vector3(x: 50, y: -10, z: 0))]))
                sheetDoc.storedViewportDefinitions = [
                    DXFImporter.SheetViewport(
                        paperCenterX: 100, paperCenterY: 150,
                        paperWidth: 120, paperHeight: 90,
                        status: 2, id: 2,
                        viewCenterX: 11, viewCenterY: 22,
                        viewTargetX: 33, viewTargetY: 44,
                        viewHeight: 55, twistAngle: 30 * .pi / 180,
                        layerName: "0", stableID: "testvp")
                ]
                let sheet = DrawingView(
                    name: "Layout1", kind: .sheet, document: sheetDoc)
                let tag = withPattern ? "pat" : "plain"
                let out = URL(fileURLWithPath: "C:/dev/tmp_dwg/min-\(version)-\(tag).dwg")
                try NativeDWGCodec.writeViews([view, sheet], to: out, dxfVersion: version)
                // Self read-back must at least not fail.
                let (_, report) = try NativeDWGCodec.readImportWithReport(from: out)
                XCTAssertEqual(report.failedRecords, 0, "\(out.lastPathComponent): \(report)")
            }
        }
    }

    func testLayoutEntryMapping() {
        var layout = DWGLayoutData()
        layout.name = "Layout1"
        layout.tabOrder = 2
        layout.blockRecordHandle = 0x6C
        layout.paperWidth = 420
        layout.paperHeight = 297
        layout.marginL = 1; layout.marginB = 2; layout.marginR = 3; layout.marginT = 4
        layout.plotFlags = 688 + 1024 // model-type bit masked like DXFReader
        layout.plotType = 5
        layout.plotPaperUnits = 1
        layout.standardScaleType = 16
        layout.minimumLimits = Vector3(x: 0, y: 0, z: 0)
        layout.maximumLimits = Vector3(x: 12, y: 9, z: 0)
        let entry = DWGDocumentBuilder.layoutEntry(from: layout)
        XCTAssertEqual(entry.name, "Layout1")
        XCTAssertEqual(entry.tabOrder, 2)
        XCTAssertEqual(entry.blockRecordHandle, 0x6C)
        XCTAssertEqual(entry.plotFlags, 688)
        let settings = CADPlotSettings(layout: entry)
        XCTAssertEqual(settings.paperWidthMM, 420)
        XCTAssertEqual(settings.paperHeightMM, 297)
        XCTAssertEqual(settings.marginLM, 1)
        XCTAssertEqual(settings.marginTM, 4)
        XCTAssertEqual(settings.plotType, 5)
        XCTAssertNotNil(settings.layoutSettings)
    }

    /// Floating-viewport fixture: the sample DWG plus injected
    /// paper line, system viewport (id 1), floating viewport A
    /// (id 2, twist 30, Hatch layer frozen) and OFF viewport B,
    /// converted DXF->DWG by ODA (ACAD2013 -> vp.dwg, ACAD2004 ->
    /// vp18.dwg). Oracle: ODA's DXF export of vp.dwg (vp-oda.dxf)
    /// through DXFImporter — native must match its Layout1 sheet.
    func testNativeViewportFixtureAC1027() throws {
        try checkViewportFixture(
            dwgPath: "C:/dev/tmp_dwg/vp.dwg", dxfPath: "C:/dev/tmp_dwg/vp-oda.dxf")
    }

    func testNativeViewportFixtureAC1018() throws {
        try checkViewportFixture(
            dwgPath: "C:/dev/tmp_dwg/vp18.dwg", dxfPath: "C:/dev/tmp_dwg/vp-oda.dxf")
    }

    private func checkViewportFixture(dwgPath: String, dxfPath: String) throws {
        let dwgURL = URL(fileURLWithPath: dwgPath)
        guard FileManager.default.fileExists(atPath: dwgURL.path),
              FileManager.default.fileExists(atPath: dxfPath) else {
            throw XCTSkip("viewport fixture \(dwgPath) / \(dxfPath) not present")
        }
        let (native, report) = try NativeDWGCodec.readImportWithReport(from: dwgURL)
        let oracle = try DXFImporter.importDXFViews(filePath: dxfPath)
        print("=== VP NATIVE (\(dwgPath)) report failed=\(report.failedRecords) skipped=\(report.skippedByType.sorted { $0.key < $1.key }) ===")
        print(Self.census(native))
        print("=== VP ORACLE (DXF) ===")
        print(Self.census(oracle))

        XCTAssertEqual(report.failedRecords, 0, "report: \(report)")
        let nativeSheet = try XCTUnwrap(native.views.first { $0.name == "Layout1" })
        let oracleSheet = try XCTUnwrap(oracle.views.first { $0.name == "Layout1" })
        XCTAssertEqual(
            nativeSheet.storedViewportDefinitions.map(\.detailDescription),
            oracleSheet.storedViewportDefinitions.map(\.detailDescription),
            "stored viewport definitions must match the DXF path")
        XCTAssertEqual(nativeSheet.entities.count, oracleSheet.entities.count,
                       "Layout1 entity count (paper + projected)")
        XCTAssertEqual(
            nativeSheet.viewportOverrides.values.reduce(0) { $0 + $1.count },
            oracleSheet.viewportOverrides.values.reduce(0) { $0 + $1.count },
            "frozen-layer override entries")
        XCTAssertFalse(
            nativeSheet.entities.contains {
                $0.xdata["dxf.viewport.synthetic"] == .bool(true)
            },
            "drafted sheet must not use the synthetic projection")
        XCTAssertTrue(
            nativeSheet.entities.contains {
                $0.xdata["dxf.viewport.projected"] == .bool(true)
            },
            "floating viewport must project model geometry")
    }

    /// Locked-viewport fixture: minimal drawing whose floating
    /// viewport carries ZEPHYR_VP xdata (VPLOCKED:1 +
    /// VPSTABLEID:locked-vp-1), converted DXF->DWG by ODA
    /// (ACAD2013/ACAD2004). Native read must surface the lock and
    /// stable id from EED, and a native write/read round trip
    /// must preserve both. Written files land in
    /// C:/dev/tmp_dwg/vplock-rt-<version>.dwg for ODA inspection.
    func testNativeLockedViewportAC1027() throws {
        try checkLockedViewport(
            fixture: "C:/dev/tmp_dwg/vplock-ACAD2013.dwg", version: .r2013)
    }

    func testNativeLockedViewportAC1018() throws {
        try checkLockedViewport(
            fixture: "C:/dev/tmp_dwg/vplock-ACAD2004.dwg", version: .r2004)
    }

    private func checkLockedViewport(fixture: String, version: DXFVersion) throws {
        let url = URL(fileURLWithPath: fixture)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("vplock fixture \(fixture) not present")
        }
        func lockedViewport(
            in result: DXFImportResult
        ) throws -> DXFImporter.SheetViewport {
            let sheet = try XCTUnwrap(
                result.views.first { $0.name == "Layout1" },
                "views: \(result.views.map(\.name))")
            return try XCTUnwrap(
                sheet.storedViewportDefinitions.first { $0.id == 2 },
                "stored: \(sheet.storedViewportDefinitions.map(\.detailDescription))")
        }
        let (source, report) = try NativeDWGCodec.readImportWithReport(from: url)
        XCTAssertEqual(report.failedRecords, 0, "report: \(report)")
        let floating = try lockedViewport(in: source)
        XCTAssertTrue(floating.isLocked, "VPLOCKED:1 must surface as isLocked")
        XCTAssertEqual(floating.stableID, "locked-vp-1")

        let views = DrawingViewFactory.makeDrawingViews(
            from: source, sourceFileName: url.lastPathComponent)
        let outURL = URL(
            fileURLWithPath: "C:/dev/tmp_dwg/vplock-rt-\(version).dwg")
        try NativeDWGCodec.writeViews(views, to: outURL, dxfVersion: version)
        let (roundTripped, rtReport) =
            try NativeDWGCodec.readImportWithReport(from: outURL)
        XCTAssertEqual(rtReport.failedRecords, 0, "report: \(rtReport)")
        let after = try lockedViewport(in: roundTripped)
        XCTAssertTrue(after.isLocked, "lock must survive native round trip")
        XCTAssertEqual(after.stableID, "locked-vp-1")
    }

    /// Sample BOM table round trip: native write must preserve
    /// cell text and geometry through read-back at both modern
    /// and legacy targets.
    func testNativeWriteRoundTripsSampleTable() throws {
        let url = URL(fileURLWithPath: "C:/dev/tmp_dwg/vp.dwg")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("vp fixture not present")
        }
        let (source, _) = try NativeDWGCodec.readImportWithReport(from: url)
        func tableTexts(in result: DXFImportResult) -> [String] {
            result.views.flatMap { view in
                view.entities.compactMap { entity in
                    (entity.localGeometry ?? []).compactMap { prim -> String? in
                        guard case .table(let data, _, _) = prim else { return nil }
                        return data.rows.flatMap { $0.cells.map {
                            $0.cachedDisplayText ?? $0.formulaExpression ?? ""
                        } }.joined(separator: "|")
                    }.first
                }
            }
        }
        let before = tableTexts(in: source)
        try XCTSkipIf(before.isEmpty, "fixture carries no table entities")
        let views = DrawingViewFactory.makeDrawingViews(
            from: source, sourceFileName: "vp.dwg")
        for version: DXFVersion in [.r2013, .r2004] {
            let out = URL(fileURLWithPath: "C:/dev/tmp_dwg/vp-table-rt-\(version).dwg")
            try? FileManager.default.removeItem(at: out)
            try NativeDWGCodec.writeViews(views, to: out, dxfVersion: version)
            let (roundTripped, report) = try NativeDWGCodec.readImportWithReport(from: out)
            XCTAssertEqual(report.failedRecords, 0, "report \(version): \(report)")
            XCTAssertEqual(tableTexts(in: roundTripped), before, "version \(version)")
        }
    }

    /// Synthetic feature table: formula fallback, block content,
    /// per-cell borders/overrides and breaks round-trip natively
    /// at both generations (ODA acceptance checked on the
    /// artifact files this test leaves in C:/dev/tmp_dwg/).
    func testNativeWriteRoundTripsFeatureTable() throws {
        let doc = CADDocument()
        doc.addBlock(CADBlock(
            name: "WIDGET",
            geometry: [.line(
                start: Vector3(x: 0, y: 0, z: 0),
                end: Vector3(x: 1, y: 1, z: 0))],
            attributeDefinitions: [CADAttributeDefinition(tag: "TAG1")]))
        func cell(
            _ text: String, columnID: UUID,
            formula: String? = nil, borders: [DataTableBorderEdge]? = nil,
            block: DataTableBlockReference? = nil,
            height: Double? = nil
        ) -> DataTableCell {
            DataTableCell(
                columnID: columnID, value: .string(text),
                formulaExpression: formula,
                cachedDisplayText: formula != nil ? text : nil,
                borders: borders, blockContent: block,
                isFieldContent: formula != nil, textHeight: height)
        }
        let c0 = UUID(), c1 = UUID()
        let borderEdges = DataTableBorderEdge(
            edge: 1, borderType: 1, lineWeight: -2,
            visible: true, doubleSpacing: 0.045)
        let rows = [
            DataTableRow(cells: [
                cell("=SUM(A2:A3)", columnID: c0, formula: "=SUM(A2:A3)"),
                cell("plain", columnID: c1, borders: [borderEdges], height: 2.5),
            ]),
            DataTableRow(cells: [
                cell("", columnID: c0, block: DataTableBlockReference(
                    blockName: "WIDGET", scale: 1,
                    attributeValues: ["TAG1": "hello"])),
                cell("tail", columnID: c1),
            ]),
        ]
        let breaks = DataTableBreakSettings(
            enabled: true, options: 1, flowDirection: 1, spacing: 5,
            segments: [DataTableBreakSegmentData(
                position: Vector3(x: 1, y: 2, z: 0),
                height: 7, startRow: 0, endRow: 1)])
        let data = DataTableData(
            columns: [
                DataTableColumn(id: c0, name: "A", width: 10),
                DataTableColumn(id: c1, name: "B", width: 12),
            ],
            rows: rows, rowHeights: [3, 4],
            textHeight: 1.5, tableStyleName: "Feature",
            breakSettings: breaks)
        for version: DXFVersion in [.r2013, .r2004] {
            // Pre-R2010 cannot represent breaks (loud-throw path is
            // covered separately); exercise the rest on legacy.
            var versionData = data
            if version == .r2004 { versionData.breakSettings = nil }
            let versionDoc = CADDocument()
            versionDoc.addEntity(CADEntity(
                layerID: versionDoc.allLayers.first?.handle ?? UUID(),
                localGeometry: [.table(
                    data: versionData, origin: .zero, color: nil)]))
            for block in doc.allBlocks { versionDoc.addBlock(block) }
            let versionView = DrawingView(
                name: "Model", kind: .model, document: versionDoc)
            let out = URL(fileURLWithPath: "C:/dev/tmp_dwg/feat-table-rt-\(version).dwg")
            try? FileManager.default.removeItem(at: out)
            try NativeDWGCodec.writeViews([versionView], to: out, dxfVersion: version)
            let (back, report) = try NativeDWGCodec.readImportWithReport(from: out)
            XCTAssertEqual(report.failedRecords, 0, "report \(version): \(report)")
            let tables = back.views.flatMap { $0.entities }.compactMap { e -> DataTableData? in
                guard let prims = e.localGeometry else { return nil }
                for prim in prims {
                    if case .table(let d, _, _) = prim { return d }
                }
                return nil
            }
            let table = try XCTUnwrap(tables.first, "version \(version)")
            XCTAssertEqual(table.columns.count, 2)
            XCTAssertEqual(table.rows.count, 2)
            let f00 = table.rows[0].cells[0]
            XCTAssertEqual(f00.formulaExpression, "=SUM(A2:A3)")
            XCTAssertEqual(f00.cachedDisplayText, "=SUM(A2:A3)")
            let b01 = table.rows[0].cells[1]
            XCTAssertEqual(b01.textHeight, 2.5)
            if version == .r2013 {
                XCTAssertEqual(b01.borders?.count, 1)
                XCTAssertEqual(b01.borders?.first?.edge, 1)
            }
            let k10 = table.rows[1].cells[0]
            XCTAssertEqual(k10.blockContent?.blockName, "WIDGET")
            XCTAssertEqual(k10.blockContent?.scale, 1)
            XCTAssertEqual(k10.blockContent?.attributeValues["TAG1"], "hello")
            if version == .r2013 {
                let breaks = try XCTUnwrap(table.breakSettings, "version \(version)")
                XCTAssertEqual(breaks.options, 1)
                XCTAssertEqual(breaks.flowDirection, 1)
                XCTAssertEqual(breaks.segments.count, 1)
                XCTAssertEqual(breaks.segments.first?.height, 7)
            }
        }
    }

    /// Pre-R2010 targets cannot represent table breaks: loud error.
    func testNativeWriteRejectsLegacyBreaksLoudly() throws {
        let c0 = UUID()
        let data = DataTableData(
            columns: [DataTableColumn(id: c0, name: "A", width: 10)],
            rows: [DataTableRow(cells: [
                DataTableCell(columnID: c0, value: .string("x"))])],
            rowHeights: [3],
            breakSettings: DataTableBreakSettings(
                enabled: true, options: 1, flowDirection: 1, spacing: 5))
        let doc = CADDocument()
        doc.addEntity(CADEntity(
            layerID: doc.allLayers.first?.handle ?? UUID(),
            localGeometry: [.table(data: data, origin: .zero, color: nil)]))
        let view = DrawingView(name: "Model", kind: .model, document: doc)
        let out = URL(fileURLWithPath: "C:/dev/tmp_dwg/feat-table-break-r2004.dwg")
        try? FileManager.default.removeItem(at: out)
        XCTAssertThrowsError(
            try NativeDWGCodec.writeViews([view], to: out, dxfVersion: .r2004)
        ) { error in
            guard case NativeDWGError.notImplemented(let what) = error else {
                return XCTFail("expected notImplemented, got \(error)")
            }
            XCTAssertTrue(what.contains("break"), "error should name the gap: \(what)")
        }
    }

    /// Excel data-linked tables stay a loud explicit rejection.
    func testNativeWriteRejectsLinkedTablesLoudly() throws {
        let column = DataTableColumn(id: UUID(), name: "C", width: 5)
        let cell = DataTableCell(columnID: column.id, value: .string("x"))
        var data = DataTableData(columns: [column], rows: [DataTableRow(cells: [cell])])
        data.hasLinkedData = true
        data.rowHeights = [2]
        let entity = CADEntity(
            layerID: UUID(),
            localGeometry: [.table(data: data, origin: .zero, color: nil)])
        let doc = CADDocument()
        doc.addEntity(entity)
        let view = DrawingView(
            name: "Model", kind: .model, document: doc)
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("linked-table-\(UUID().uuidString).dwg")
        defer { try? FileManager.default.removeItem(at: out) }
        XCTAssertThrowsError(
            try NativeDWGCodec.writeViews([view], to: out, dxfVersion: .r2013)
        ) { error in
            guard case NativeDWGError.notImplemented(let what) = error else {
                return XCTFail("expected notImplemented, got \(error)")
            }
            XCTAssertTrue(what.contains("Excel"), "error should name the gap: \(what)")
        }
    }

    /// Native DWGFileIO materialization (no ODA): DWG -> DXF on disk
    /// through the native codec + DXF writer, keeping named page
    /// setups readable through DXFReader (the PlotCliCommands path).
    func testNativeConvertDWGToDXFKeepsNamedSetups() throws {
        let url = URL(fileURLWithPath: "C:/dev/tmp_dwg/ps.dwg")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("ps fixture not present")
        }
        let saved = UserDefaults.standard.string(forKey: "Zephyr.DWGBackend")
        defer {
            if let saved {
                UserDefaults.standard.set(saved, forKey: "Zephyr.DWGBackend")
            } else {
                UserDefaults.standard.removeObject(forKey: "Zephyr.DWGBackend")
            }
        }
        DWGBackend.current = .native
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("ps-materialized-\(UUID().uuidString).dxf")
        defer { try? FileManager.default.removeItem(at: out) }
        try DWGFileIO.syncConvertDWGToDXF(input: url, output: out)
        let reader = try DXFReader().readFile(at: out.path)
        let setup = try XCTUnwrap(
            reader.plotSettingsEntries.first { $0.name == "MySetup" },
            "entries: \(reader.plotSettingsEntries.map(\.name))")
        XCTAssertEqual(setup.settings.paperWidthMM, 210)
        XCTAssertEqual(setup.settings.paperHeightMM, 297)
        let names = try DWGFileIO.withSyncDXF(fromDWG: url) { tmp in
            try DXFReader().readFile(at: tmp.path).plotSettingsEntries.map(\.name)
        }
        XCTAssertTrue(names.contains("MySetup"), "withSyncDXF entries: \(names)")
    }

    /// Native background save (no ODA): snapshots of the viewport
    /// fixture written via DWGFileIO.asyncWriteDWGSnapshots must
    /// re-read with the same sheet census.
    func testNativeAsyncSnapshotWrite() async throws {
        let url = URL(fileURLWithPath: "C:/dev/tmp_dwg/vp.dwg")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("vp fixture not present")
        }
        let saved = UserDefaults.standard.string(forKey: "Zephyr.DWGBackend")
        defer {
            if let saved {
                UserDefaults.standard.set(saved, forKey: "Zephyr.DWGBackend")
            } else {
                UserDefaults.standard.removeObject(forKey: "Zephyr.DWGBackend")
            }
        }
        DWGBackend.current = .native
        let (source, _) = try NativeDWGCodec.readImportWithReport(from: url)
        let views = DrawingViewFactory.makeDrawingViews(
            from: source, sourceFileName: "vp.dwg")
        let snapshots = views.map { view in
            view.document.buildSaveSnapshot(
                viewName: view.name, viewKind: view.kind,
                cameraState: view.cameraState)
        }
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("vp-snapshot-\(UUID().uuidString).dwg")
        defer { try? FileManager.default.removeItem(at: out) }
        try await DWGFileIO.asyncWriteDWGSnapshots(
            snapshots: snapshots, to: out, dxfVersion: .r2013)
        let (roundTripped, report) = try NativeDWGCodec.readImportWithReport(from: out)
        XCTAssertEqual(report.failedRecords, 0, "report: \(report)")
        XCTAssertEqual(roundTripped.views.map(\.name), source.views.map(\.name))
        for (index, (after, before)) in zip(roundTripped.views, source.views).enumerated() {
            XCTAssertEqual(
                after.entities.count,
                before.entities.count, after.name)
            XCTAssertEqual(
                after.storedViewportDefinitions.map(\.detailDescription),
                before.storedViewportDefinitions.map(\.detailDescription),
                after.name)
        }
    }
}
