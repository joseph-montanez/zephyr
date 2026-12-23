import Foundation

// =========================================================================
// MARK: - DXFExporter
//
// Exports a Zephyr CAD document to AutoCAD DXF format (AC1032 / R2018).
// Produces a fully-structured DXF with subclass markers, handles, owner
// pointers, BLOCKS, and OBJECTS sections that AutoCAD can parse correctly.

public enum DXFExporter {

    // MARK: - Public API

    /// Export the document to a DXF file.
    public static func export(
        document: CADDocument,
        to url: URL,
        dxfVersion: DXFVersion = .defaultExport,
        sheetSetHint: DXFSheetSetHint? = nil
    ) throws {
        try DXFWriterBridge.export(document: document, to: url, dxfVersion: dxfVersion, sheetSetHint: sheetSetHint)
    }

    public static func export(
        views: [DrawingView],
        to url: URL,
        dxfVersion: DXFVersion = .defaultExport,
        sheetSetHint: DXFSheetSetHint? = nil,
        tileMode: Int = 1,
        psltscale: Int = 1,
        namedSetups: [CADNamedPageSetup] = []
    ) throws {
        try DXFWriterBridge.export(views: views, to: url, dxfVersion: dxfVersion, tileMode: tileMode,
                                   psltscale: psltscale, namedSetups: namedSetups, sheetSetHint: sheetSetHint)
    }

    /// Background-save: export from a snapshot with progress and cancellation.
    public static func export(snapshot: CADDocumentSnapshot, to url: URL,
                               dxfVersion: DXFVersion = .defaultExport,
        sheetSetHint: DXFSheetSetHint? = nil,
                               progress: ((Float) -> Void)? = nil) throws {
        try Task.checkCancellation()
        progress?(0.5)
        let tempDoc = CADDocument()
        tempDoc.restore(from: snapshot)
        try DXFWriterBridge.export(document: tempDoc, to: url, dxfVersion: dxfVersion, sheetSetHint: sheetSetHint)
        progress?(1.0)
    }

    /// Rebuild live drawing views from background-save snapshots.
    /// Shared by the DXF exporter and the native DWG snapshot writer.
    static func viewsFromSnapshots(
        _ snapshots: [SaveDocumentSnapshot],
        onView: ((Int, Int) -> Void)? = nil
    ) throws -> [DrawingView] {
        try Task.checkCancellation()
        guard !snapshots.isEmpty else {
            throw DXFWriter.WriterError.invalidEntity("Cannot export a DXF without a drawing view")
        }
        var views: [DrawingView] = []
        views.reserveCapacity(snapshots.count)
        for (index, snapshot) in snapshots.enumerated() {
            try Task.checkCancellation()
            let document = CADDocument()
            document.restore(from: snapshot.docSnapshot)
            document.imageStore = snapshot.imageAssets
            views.append(DrawingView(
                name: snapshot.viewName,
                kind: snapshot.viewKind,
                document: document,
                cameraState: snapshot.cameraState))
            onView?(index + 1, snapshots.count)
        }
        return views
    }

    public static func export(snapshots: [SaveDocumentSnapshot], to url: URL,
                               dxfVersion: DXFVersion = .defaultExport,
        sheetSetHint: DXFSheetSetHint? = nil,
                              tileMode: Int = 1,
                              psltscale: Int = 1,
                              progress: ((Float) -> Void)? = nil,
                              namedSetups: [CADNamedPageSetup] = []) throws {
        let views = try viewsFromSnapshots(snapshots) { done, total in
            progress?(0.1 + 0.4 * Float(done) / Float(total))
        }
        try DXFWriterBridge.export(views: views, to: url, dxfVersion: dxfVersion, tileMode: tileMode,
                                   psltscale: psltscale, namedSetups: namedSetups, sheetSetHint: sheetSetHint)
        progress?(1.0)
    }

    private static func estimateDXFSize(snapshot: CADDocumentSnapshot) -> Int {
        return 2000 + snapshot.entities.count * 200 + snapshot.blocks.count * 150
    }

    private static func atomicWrite(data: Data, to targetURL: URL) throws {
        let tmpURL = targetURL
            .deletingLastPathComponent()
            .appendingPathComponent(".\(targetURL.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: tmpURL) }
        try data.write(to: tmpURL, options: .atomic)
#if os(Windows)
        if FileManager.default.fileExists(atPath: targetURL.path) {
            try FileManager.default.removeItem(at: targetURL)
        }
        try FileManager.default.moveItem(at: tmpURL, to: targetURL)
#else
        if FileManager.default.fileExists(atPath: targetURL.path) {
            _ = try FileManager.default.replaceItemAt(targetURL, withItemAt: tmpURL)
        } else {
            try FileManager.default.moveItem(at: tmpURL, to: targetURL)
        }
#endif
    }

    // MARK: - ExportContext (handle tracking)

    /// Tracks pre-assigned handles and generates sequential entity handles.
    private final class ExportContext {
        let document: CADDocument

        // Pre-assigned fixed handles for infrastructure objects
        static let handleBlockRecordTable   = "1"
        static let handleLayerTable         = "2"
        static let handleStyleTable         = "3"
        static let handleLtypeTable         = "5"
        static let handleViewTable          = "6"
        static let handleUcsTable           = "7"
        static let handleVportTable         = "8"
        static let handleAppidTable         = "9"
        static let handleDimstyleTable      = "A"
        static let handleDictionary         = "C"
        static let handleAcadGroupDict      = "D"
        static let handlePlotSettings       = "E"

        // Records
        static let handleLayer0             = "10"
        static let handleLtypeByBlock       = "11"
        static let handleLtypeByLayer       = "12"
        static let handleLtypeContinuous    = "13"
        static let handleVportActive        = "14"
        static let handleAppidAcad          = "15"
        static let handleStyleStandard      = "16"
        static let handleDimstyleStandard   = "17"
        static let handleBlockRecModel      = "18"
        static let handleBlockRecPaper      = "19"

        // Blocks
        static let handleBlockModel         = "20"
        static let handleEndblkModel        = "21"
        static let handleBlockPaper         = "22"
        static let handleEndblkPaper        = "23"

        // PlotStyleName object for layer 0
        static let handlePlotStyleName      = "F"

        // First entity handle
        private static let firstEntityHandle = 0x24

        private var _nextEntityHandle: Int = firstEntityHandle

        var nextEntityHandleValue: Int { _nextEntityHandle }

        /// Maps layer UUID → hex handle string
        var layerHandles: [UUID: String] = [:]

        init(document: CADDocument) {
            self.document = document
            // Assign handles to user layers starting from 0x30
            var nextLayerHandle = 0x30
            for layer in document.allLayers where layer.name.lowercased() != "0" {
                layerHandles[layer.handle] = String(format: "%X", nextLayerHandle)
                nextLayerHandle += 1
            }
        }

        func nextHandle() -> String {
            let h = String(format: "%X", _nextEntityHandle)
            _nextEntityHandle += 1
            return h
        }

        func layerHandle(for id: UUID) -> String {
            layerHandles[id] ?? ExportContext.handleLayer0
        }
    }

    // MARK: - HEADER Section

    private static func writeHeader(_ ctx: ExportContext, into output: inout String) {
        let doc = ctx.document

        // Compute extents from entity world bounding boxes
        var minX = 0.0, minY = 0.0, maxX = 0.0, maxY = 0.0
        var hasExtents = false
        for entity in doc.allEntities {
            guard let bb = entity.worldBoundingBox else { continue }
            if !hasExtents {
                minX = bb.min.x; maxX = bb.max.x; minY = bb.min.y; maxY = bb.max.y
                hasExtents = true
            } else {
                minX = min(minX, bb.min.x); maxX = max(maxX, bb.max.x)
                minY = min(minY, bb.min.y); maxY = max(maxY, bb.max.y)
            }
        }

        output += "  0\r\nSECTION\r\n"
        output += "  2\r\nHEADER\r\n"
        output += "  9\r\n$ACADVER\r\n"
        output += "  1\r\nAC1032\r\n"
        output += "  9\r\n$DWGCODEPAGE\r\n"
        output += "  3\r\nANSI_1252\r\n"
        output += "  9\r\n$INSBASE\r\n"
        output += " 10\r\n0.0\r\n 20\r\n0.0\r\n 30\r\n0.0\r\n"
        output += "  9\r\n$EXTMIN\r\n"
        output += " 10\r\n\(dxfDouble(minX))\r\n 20\r\n\(dxfDouble(-maxY))\r\n 30\r\n0.0\r\n"
        output += "  9\r\n$EXTMAX\r\n"
        output += " 10\r\n\(dxfDouble(maxX))\r\n 20\r\n\(dxfDouble(-minY))\r\n 30\r\n0.0\r\n"
        output += "  9\r\n$LIMMIN\r\n"
        output += " 10\r\n0.0\r\n 20\r\n0.0\r\n"
        output += "  9\r\n$LIMMAX\r\n"
        output += " 10\r\n420.0\r\n 20\r\n297.0\r\n"
        output += "  9\r\n$LUNITS\r\n"
        output += " 70\r\n2\r\n"
        output += "  9\r\n$LUPREC\r\n"
        output += " 70\r\n4\r\n"
        output += "  9\r\n$AUNITS\r\n"
        output += " 70\r\n0\r\n"
        output += "  9\r\n$AUPREC\r\n"
        output += " 70\r\n2\r\n"
        output += "  9\r\n$INSUNITS\r\n"
        output += " 70\r\n\(doc.unit.dxfINSUNITS)\r\n"
        output += "  9\r\n$MEASUREMENT\r\n"
        let isMetric = doc.unit == .millimeter || doc.unit == .centimeter || doc.unit == .meter
        output += " 70\r\n\(isMetric ? 1 : 0)\r\n"
        output += "  9\r\n$CELWEIGHT\r\n"
        output += "370\r\n-1\r\n"
        output += "  9\r\n$ENDCAPS\r\n"
        output += "280\r\n0\r\n"
        output += "  9\r\n$JOINSTYLE\r\n"
        output += "280\r\n0\r\n"
        output += "  9\r\n$LWDISPLAY\r\n"
        output += "290\r\n0\r\n"
        output += "  9\r\n$CLAYER\r\n"
        output += "  8\r\n0\r\n"
        output += "  9\r\n$CELTYPE\r\n"
        output += "  6\r\nByLayer\r\n"
        output += "  9\r\n$CECOLOR\r\n"
        output += " 62\r\n256\r\n"
        output += "  9\r\n$CELTSCALE\r\n"
        output += " 40\r\n1.0\r\n"
        output += "  9\r\n$LTSCALE\r\n"
        output += " 40\r\n1.0\r\n"
        output += "  9\r\n$TEXTSIZE\r\n"
        output += " 40\r\n2.5\r\n"
        output += "  9\r\n$TEXTSTYLE\r\n"
        output += "  7\r\nStandard\r\n"
        output += "  9\r\n$DIMSCALE\r\n"
        output += " 40\r\n1.0\r\n"
        output += "  9\r\n$DIMASZ\r\n"
        output += " 40\r\n2.5\r\n"
        output += "  9\r\n$DIMEXO\r\n"
        output += " 40\r\n0.625\r\n"
        output += "  9\r\n$DIMEXE\r\n"
        output += " 40\r\n1.25\r\n"
        output += "  9\r\n$DIMTXT\r\n"
        output += " 40\r\n2.5\r\n"
        output += "  9\r\n$DIMTAD\r\n"
        output += " 70\r\n1\r\n"
        output += "  9\r\n$DIMZIN\r\n"
        output += " 70\r\n8\r\n"
        output += "  9\r\n$DIMTOFL\r\n"
        output += " 70\r\n1\r\n"
        output += "  9\r\n$DIMLUNIT\r\n"
        output += " 70\r\n2\r\n"
        output += "  9\r\n$DIMLWD\r\n"
        output += " 70\r\n-2\r\n"
        output += "  9\r\n$DIMLWE\r\n"
        output += " 70\r\n-2\r\n"
        output += "  9\r\n$DIMASSOC\r\n"
        output += "280\r\n1\r\n"
        output += "  9\r\n$PSTYLEMODE\r\n"
        output += "290\r\n1\r\n"
        output += "  9\r\n$HANDSEED\r\n"
        output += "  5\r\n\(String(format: "%X", ctx.nextEntityHandleValue + 100))\r\n"
        output += "  9\r\n$TILEMODE\r\n"
        output += " 70\r\n1\r\n"
        output += "  9\r\n$PLINEGEN\r\n"
        output += " 70\r\n0\r\n"
        output += "  0\r\nENDSEC\r\n"
    }

    // MARK: - CLASSES Section

    private static func writeClasses(into output: inout String) {
        output += "  0\r\nSECTION\r\n"
        output += "  2\r\nCLASSES\r\n"
        output += "  0\r\nENDSEC\r\n"
    }

    // MARK: - TABLES Section

    private static func writeTables(_ ctx: ExportContext, into output: inout String) {
        output += "  0\r\nSECTION\r\n"
        output += "  2\r\nTABLES\r\n"

        writeVportTable(into: &output)
        writeLtypeTable(into: &output)
        writeLayerTable(ctx, into: &output)
        writeStyleTable(into: &output)
        writeViewTable(into: &output)
        writeUcsTable(into: &output)
        writeAppidTable(into: &output)
        writeDimstyleTable(into: &output)
        writeBlockRecordTable(into: &output)

        output += "  0\r\nENDSEC\r\n"
    }

    private static func writeVportTable(into output: inout String) {
        output += "  0\r\nTABLE\r\n"
        output += "  2\r\nVPORT\r\n"
        output += "  5\r\n\(ExportContext.handleVportTable)\r\n"
        output += "330\r\n0\r\n"
        output += "100\r\nAcDbSymbolTable\r\n"
        output += " 70\r\n1\r\n"
        output += "  0\r\nVPORT\r\n"
        output += "  5\r\n\(ExportContext.handleVportActive)\r\n"
        output += "330\r\n\(ExportContext.handleVportTable)\r\n"
        output += "100\r\nAcDbSymbolTableRecord\r\n"
        output += "100\r\nAcDbViewportTableRecord\r\n"
        output += "  2\r\n*ACTIVE\r\n"
        output += " 70\r\n0\r\n"
        output += " 10\r\n0.0\r\n 20\r\n0.0\r\n"
        output += " 11\r\n1.0\r\n 21\r\n1.0\r\n"
        output += " 12\r\n286.0\r\n 22\r\n211.0\r\n"
        output += " 13\r\n0.0\r\n 23\r\n0.0\r\n"
        output += " 14\r\n10.0\r\n 24\r\n10.0\r\n"
        output += " 15\r\n10.0\r\n 25\r\n10.0\r\n"
        output += " 16\r\n0.0\r\n 26\r\n0.0\r\n 36\r\n1.0\r\n"
        output += " 17\r\n0.0\r\n 27\r\n0.0\r\n 37\r\n0.0\r\n"
        output += " 40\r\n297.0\r\n"
        output += " 41\r\n1.5\r\n"
        output += " 42\r\n50.0\r\n"
        output += " 43\r\n0.0\r\n 44\r\n0.0\r\n"
        output += " 50\r\n0.0\r\n 51\r\n0.0\r\n"
        output += " 71\r\n0\r\n 72\r\n100\r\n 73\r\n1\r\n 74\r\n3\r\n 75\r\n0\r\n 76\r\n1\r\n 77\r\n0\r\n 78\r\n0\r\n"
        output += "281\r\n0\r\n 65\r\n1\r\n"
        output += "110\r\n0.0\r\n120\r\n0.0\r\n130\r\n0.0\r\n"
        output += "111\r\n1.0\r\n121\r\n0.0\r\n131\r\n0.0\r\n"
        output += "112\r\n0.0\r\n122\r\n1.0\r\n132\r\n0.0\r\n"
        output += " 79\r\n0\r\n146\r\n0\r\n"
        output += "348\r\n\(ExportContext.handleVportActive)\r\n"
        output += " 60\r\n7\r\n 61\r\n5\r\n292\r\n1\r\n282\r\n1\r\n141\r\n0.0\r\n142\r\n0.0\r\n 63\r\n250\r\n421\r\n3358443\r\n"
        output += "  0\r\nENDTAB\r\n"
    }

    private static func writeLtypeTable(into output: inout String) {
        output += "  0\r\nTABLE\r\n"
        output += "  2\r\nLTYPE\r\n"
        output += "  5\r\n\(ExportContext.handleLtypeTable)\r\n"
        output += "330\r\n0\r\n"
        output += "100\r\nAcDbSymbolTable\r\n"
        output += " 70\r\n3\r\n"

        for (name, handle, desc) in [("ByBlock", ExportContext.handleLtypeByBlock, ""),
                                      ("ByLayer", ExportContext.handleLtypeByLayer, ""),
                                      ("Continuous", ExportContext.handleLtypeContinuous, "Solid line")] {
            output += "  0\r\nLTYPE\r\n"
            output += "  5\r\n\(handle)\r\n"
            output += "330\r\n\(ExportContext.handleLtypeTable)\r\n"
            output += "100\r\nAcDbSymbolTableRecord\r\n"
            output += "100\r\nAcDbLinetypeTableRecord\r\n"
            output += "  2\r\n\(name)\r\n"
            output += " 70\r\n0\r\n"
            output += "  3\r\n\(desc)\r\n"
            output += " 72\r\n65\r\n"
            output += " 73\r\n0\r\n"
            output += " 40\r\n0.0\r\n"
        }

        output += "  0\r\nENDTAB\r\n"
    }

    private static func writeLayerTable(_ ctx: ExportContext, into output: inout String) {
        output += "  0\r\nTABLE\r\n"
        output += "  2\r\nLAYER\r\n"
        output += "  5\r\n\(ExportContext.handleLayerTable)\r\n"
        output += "330\r\n0\r\n"
        output += "100\r\nAcDbSymbolTable\r\n"
        output += " 70\r\n\(ctx.document.allLayers.count)\r\n"

        // Layer "0" is always present
        let layer0 = ctx.document.allLayers.first(where: { $0.name == "0" })
            ?? Layer(name: "0")
        writeLayerRecord(name: "0", handle: ExportContext.handleLayer0,
                         color: layer0.color, lw: layer0.lineWeight,
                         opacity: layer0.opacity, into: &output)

        // User layers
        for layer in ctx.document.allLayers where layer.name.lowercased() != "0" {
            writeLayerRecord(name: layer.name, handle: ctx.layerHandle(for: layer.handle),
                             color: layer.color, lw: layer.lineWeight,
                             opacity: layer.opacity, into: &output)
        }

        output += "  0\r\nENDTAB\r\n"
    }

    private static func writeLayerRecord(name: String, handle: String,
                                          color: ColorRGBA, lw: Double,
                                          opacity: Double, into output: inout String) {
        output += "  0\r\nLAYER\r\n"
        output += "  5\r\n\(handle)\r\n"
        output += "330\r\n\(ExportContext.handleLayerTable)\r\n"
        output += "100\r\nAcDbSymbolTableRecord\r\n"
        output += "100\r\nAcDbLayerTableRecord\r\n"
        output += "  2\r\n\(dxfEscape(name))\r\n"
        output += " 70\r\n0\r\n"
        output += " 62\r\n\(rgbaToACI(color))\r\n"
        if let tc = rgbaToTrueColor(color) {
            output += "420\r\n\(tc)\r\n"
        }
        output += "  6\r\nCONTINUOUS\r\n"
        output += "370\r\n\(lineWeightToDXF(lw))\r\n"
        output += "390\r\n\(ExportContext.handlePlotStyleName)\r\n"
        if opacity < 1.0 {
            output += "440\r\n\(opacityToDXF(opacity))\r\n"
        }
    }

    private static func writeStyleTable(into output: inout String) {
        output += "  0\r\nTABLE\r\n"
        output += "  2\r\nSTYLE\r\n"
        output += "  5\r\n\(ExportContext.handleStyleTable)\r\n"
        output += "330\r\n0\r\n"
        output += "100\r\nAcDbSymbolTable\r\n"
        output += " 70\r\n1\r\n"
        output += "  0\r\nSTYLE\r\n"
        output += "  5\r\n\(ExportContext.handleStyleStandard)\r\n"
        output += "330\r\n\(ExportContext.handleStyleTable)\r\n"
        output += "100\r\nAcDbSymbolTableRecord\r\n"
        output += "100\r\nAcDbTextStyleTableRecord\r\n"
        output += "  2\r\nStandard\r\n"
        output += " 70\r\n0\r\n"
        output += " 40\r\n0.0\r\n"
        output += " 41\r\n1.0\r\n"
        output += " 50\r\n0.0\r\n"
        output += " 71\r\n0\r\n"
        output += " 42\r\n2.5\r\n"
        output += "  3\r\ntxt\r\n"
        output += "  4\r\n\r\n"
        output += "  0\r\nENDTAB\r\n"
    }

    private static func writeViewTable(into output: inout String) {
        output += "  0\r\nTABLE\r\n"
        output += "  2\r\nVIEW\r\n"
        output += "  5\r\n\(ExportContext.handleViewTable)\r\n"
        output += "330\r\n0\r\n"
        output += "100\r\nAcDbSymbolTable\r\n"
        output += " 70\r\n0\r\n"
        output += "  0\r\nENDTAB\r\n"
    }

    private static func writeUcsTable(into output: inout String) {
        output += "  0\r\nTABLE\r\n"
        output += "  2\r\nUCS\r\n"
        output += "  5\r\n\(ExportContext.handleUcsTable)\r\n"
        output += "330\r\n0\r\n"
        output += "100\r\nAcDbSymbolTable\r\n"
        output += " 70\r\n0\r\n"
        output += "  0\r\nENDTAB\r\n"
    }

    private static func writeAppidTable(into output: inout String) {
        output += "  0\r\nTABLE\r\n"
        output += "  2\r\nAPPID\r\n"
        output += "  5\r\n\(ExportContext.handleAppidTable)\r\n"
        output += "330\r\n0\r\n"
        output += "100\r\nAcDbSymbolTable\r\n"
        output += " 70\r\n1\r\n"
        output += "  0\r\nAPPID\r\n"
        output += "  5\r\n\(ExportContext.handleAppidAcad)\r\n"
        output += "330\r\n\(ExportContext.handleAppidTable)\r\n"
        output += "100\r\nAcDbSymbolTableRecord\r\n"
        output += "100\r\nAcDbRegAppTableRecord\r\n"
        output += "  2\r\nACAD\r\n"
        output += " 70\r\n0\r\n"
        output += "  0\r\nENDTAB\r\n"
    }

    private static func writeDimstyleTable(into output: inout String) {
        output += "  0\r\nTABLE\r\n"
        output += "  2\r\nDIMSTYLE\r\n"
        output += "  5\r\n\(ExportContext.handleDimstyleTable)\r\n"
        output += "330\r\n0\r\n"
        output += "100\r\nAcDbSymbolTable\r\n"
        output += "100\r\nAcDbDimStyleTable\r\n"
        output += " 70\r\n1\r\n"
        output += " 71\r\n1\r\n"
        output += "  0\r\nDIMSTYLE\r\n"
        output += "105\r\n\(ExportContext.handleDimstyleStandard)\r\n"
        output += "330\r\n\(ExportContext.handleDimstyleTable)\r\n"
        output += "100\r\nAcDbSymbolTableRecord\r\n"
        output += "100\r\nAcDbDimStyleTableRecord\r\n"
        output += "  2\r\nStandard\r\n"
        output += " 70\r\n0\r\n"
        output += " 40\r\n1.0\r\n 41\r\n2.5\r\n 42\r\n0.625\r\n 43\r\n3.75\r\n 44\r\n1.25\r\n"
        output += " 73\r\n0\r\n 74\r\n0\r\n 77\r\n1\r\n 78\r\n8\r\n"
        output += "140\r\n2.5\r\n141\r\n2.5\r\n143\r\n25.4\r\n"
        output += "147\r\n0.625\r\n"
        output += "170\r\n0\r\n171\r\n2\r\n172\r\n0\r\n173\r\n0\r\n174\r\n0\r\n175\r\n0\r\n176\r\n0\r\n177\r\n0\r\n178\r\n0\r\n179\r\n0\r\n"
        output += "271\r\n2\r\n272\r\n2\r\n273\r\n2\r\n274\r\n2\r\n"
        output += "275\r\n0\r\n276\r\n0\r\n277\r\n2\r\n278\r\n0\r\n279\r\n0\r\n"
        output += "280\r\n0\r\n281\r\n0\r\n282\r\n0\r\n283\r\n1\r\n284\r\n0\r\n285\r\n0\r\n286\r\n0\r\n288\r\n0\r\n289\r\n3\r\n"
        output += "340\r\n\(ExportContext.handleStyleStandard)\r\n"
        output += "  0\r\nENDTAB\r\n"
    }

    private static func writeBlockRecordTable(into output: inout String) {
        output += "  0\r\nTABLE\r\n"
        output += "  2\r\nBLOCK_RECORD\r\n"
        output += "  5\r\n\(ExportContext.handleBlockRecordTable)\r\n"
        output += "330\r\n0\r\n"
        output += "100\r\nAcDbSymbolTable\r\n"
        output += " 70\r\n2\r\n"

        for (name, handle) in [("*Model_Space", ExportContext.handleBlockRecModel),
                                ("*Paper_Space", ExportContext.handleBlockRecPaper)] {
            output += "  0\r\nBLOCK_RECORD\r\n"
            output += "  5\r\n\(handle)\r\n"
            output += "330\r\n\(ExportContext.handleBlockRecordTable)\r\n"
            output += "100\r\nAcDbSymbolTableRecord\r\n"
            output += "100\r\nAcDbBlockTableRecord\r\n"
            output += "  2\r\n\(name)\r\n"
            output += " 70\r\n0\r\n"
            output += "280\r\n1\r\n"
            output += "281\r\n0\r\n"
        }

        output += "  0\r\nENDTAB\r\n"
    }

    // MARK: - BLOCKS Section

    private static func writeBlocks(_ ctx: ExportContext, into output: inout String) {
        output += "  0\r\nSECTION\r\n"
        output += "  2\r\nBLOCKS\r\n"

        // *Model_Space
        output += "  0\r\nBLOCK\r\n"
        output += "  5\r\n\(ExportContext.handleBlockModel)\r\n"
        output += "330\r\n\(ExportContext.handleBlockRecModel)\r\n"
        output += "100\r\nAcDbEntity\r\n"
        output += "  8\r\n0\r\n"
        output += "100\r\nAcDbBlockBegin\r\n"
        output += "  2\r\n*Model_Space\r\n"
        output += " 70\r\n0\r\n"
        output += " 10\r\n0.0\r\n 20\r\n0.0\r\n 30\r\n0.0\r\n"
        output += "  3\r\n*Model_Space\r\n"
        output += "  1\r\n\r\n"
        output += "  0\r\nENDBLK\r\n"
        output += "  5\r\n\(ExportContext.handleEndblkModel)\r\n"
        output += "330\r\n\(ExportContext.handleBlockRecModel)\r\n"
        output += "100\r\nAcDbEntity\r\n"
        output += "  8\r\n0\r\n"
        output += "100\r\nAcDbBlockEnd\r\n"

        // *Paper_Space
        output += "  0\r\nBLOCK\r\n"
        output += "  5\r\n\(ExportContext.handleBlockPaper)\r\n"
        output += "330\r\n\(ExportContext.handleBlockRecPaper)\r\n"
        output += "100\r\nAcDbEntity\r\n"
        output += "  8\r\n0\r\n"
        output += "100\r\nAcDbBlockBegin\r\n"
        output += "  2\r\n*Paper_Space\r\n"
        output += " 70\r\n0\r\n"
        output += " 10\r\n0.0\r\n 20\r\n0.0\r\n 30\r\n0.0\r\n"
        output += "  3\r\n*Paper_Space\r\n"
        output += "  1\r\n\r\n"
        output += "  0\r\nENDBLK\r\n"
        output += "  5\r\n\(ExportContext.handleEndblkPaper)\r\n"
        output += "330\r\n\(ExportContext.handleBlockRecPaper)\r\n"
        output += "100\r\nAcDbEntity\r\n"
        output += "  8\r\n0\r\n"
        output += "100\r\nAcDbBlockEnd\r\n"

        // User blocks
        for block in ctx.document.allBlocks {
            let bh = ctx.nextHandle()
            let eh = ctx.nextHandle()
            output += "  0\r\nBLOCK\r\n"
            output += "  5\r\n\(bh)\r\n"
            output += "330\r\n\(ExportContext.handleBlockRecModel)\r\n"
            output += "100\r\nAcDbEntity\r\n"
            output += "  8\r\n0\r\n"
            output += "100\r\nAcDbBlockBegin\r\n"
            output += "  2\r\n\(dxfEscape(block.name))\r\n"
            output += " 70\r\n0\r\n"
            output += " 10\r\n0.0\r\n 20\r\n0.0\r\n 30\r\n0.0\r\n"
            output += "  3\r\n\(dxfEscape(block.name))\r\n"
            output += "  1\r\n\r\n"
            for (index, prim) in block.geometry.enumerated() {
                let xd = block.primitiveXData[index] ?? [:]
                if case .string(let t) = xd["dxf.attributeType"], t.caseInsensitiveCompare("ATTDEF") == .orderedSame {
                    let fl: Int = { if case .int(let v) = xd["dxf.attributeFlags"] { return v }; return 0 }()
                    if (fl & 2) == 0 { continue }
                }
                writePrimitive(prim, ctx: ctx, layerName: "0", into: &output)
            }
            for def in block.attributeDefinitions {
                writeAttributeDefinition(def, ctx: ctx, into: &output)
            }
            output += "  0\r\nENDBLK\r\n"
            output += "  5\r\n\(eh)\r\n"
            output += "330\r\n\(bh)\r\n"
            output += "100\r\nAcDbEntity\r\n"
            output += "  8\r\n0\r\n"
            output += "100\r\nAcDbBlockEnd\r\n"
        }

        output += "  0\r\nENDSEC\r\n"
    }

    // MARK: - ENTITIES Section

    private static func writeEntities(_ ctx: ExportContext, into output: inout String) {
        output += "  0\r\nSECTION\r\n"
        output += "  2\r\nENTITIES\r\n"

        for entity in ctx.document.allEntities {
            writeEntity(entity, ctx: ctx, into: &output)
        }

        output += "  0\r\nENDSEC\r\n"
    }

    private static func writeEntity(_ entity: CADEntity, ctx: ExportContext,
                                    into output: inout String) {
        let layerName = ctx.document.layer(for: entity.layerID)?.name ?? "0"
        let handle = ctx.nextHandle()

        // Dimension entities
        if entity.dimensionMetadata != nil {
            writeDimension(entity: entity, handle: handle, layerName: layerName, into: &output)
            return
        }

        // Block instances (INSERT)
        if let blockID = entity.blockID, let block = ctx.document.block(for: blockID) {
            writeInsert(entity: entity, handle: handle, block: block, blockName: block.name,
                        layerName: layerName, ctx: ctx, into: &output)
            return
        }

        // Multilines export through the DXFWriterBridge path, which
        // rebuilds MLINE entities from centerline xdata.

        // Raw geometry
        guard let geometry = entity.localGeometry, !geometry.isEmpty else { return }

        // Text with xdata: special round-trip handling
        if let _ = entity.xdata["dxf.text"],
           let prim = geometry.first,
           case .text(let pos, _, let height, let rotation, let style, let alignH, let alignV, let mtextWidth, let color) = prim {
            let formattedJSON: String? = entity.xdata["dxf.formattedText"].flatMap {
                if case .string(let s) = $0 { return s }; return nil
            }
            let rawMText: String? = entity.xdata["dxf.mtextRaw"].flatMap {
                if case .string(let s) = $0 { return s }; return nil
            }
            let plainText: String? = entity.xdata["dxf.text"].flatMap {
                if case .string(let s) = $0 { return s }; return nil
            }
            let wrote = resolveTextForExport(
                formattedJSON: formattedJSON, rawMText: rawMText,
                plainText: plainText,
                position: pos, height: height, rotation: rotation,
                style: style, alignH: alignH, alignV: alignV,
                mtextWidth: mtextWidth, color: color,
                transform: entity.transform, handle: handle,
                layerName: layerName, ctx: ctx, into: &output
            )
            if !wrote {
                writePrimitive(prim, ctx: ctx, transform: entity.transform,
                               layerName: layerName, xdata: entity.xdata, into: &output)
            }
            return
        }

        for primitive in geometry {
            if case .table(let data, let origin, _) = primitive {
                let exploded = DataTableTessellator.explodeForDXF(
                    data: data,
                    origin: origin,
                    transform: entity.transform)
                for visualPrimitive in exploded {
                    writePrimitive(
                        visualPrimitive,
                        ctx: ctx,
                        layerName: layerName,
                        into: &output)
                }
            } else {
                writePrimitive(primitive, ctx: ctx, transform: entity.transform,
                               layerName: layerName, xdata: entity.xdata, into: &output)
            }
        }
    }

    // MARK: - DIMENSION Entity

    private static func writeDimension(entity: CADEntity, handle: String,
                                        layerName: String, into output: inout String) {
        guard let box = entity.dimensionMetadata else { return }
        let dim = box.value

        output += "  0\r\nDIMENSION\r\n"
        output += "  5\r\n\(handle)\r\n"
        output += "100\r\nAcDbEntity\r\n"
        output += "  8\r\n\(dxfEscape(layerName))\r\n"
        output += "100\r\nAcDbDimension\r\n"

        if entity.blockID != nil {
            output += "  2\r\n*D\(handle)\r\n"
        }
        output += "  3\r\n\(dxfEscape(dim.styleName))\r\n"
        output += " 70\r\n\(dim.type.rawValue + 32 + dim.flags)\r\n"

        let p1 = dim.defPoint
        output += " 10\r\n\(dxfDouble(p1.x))\r\n 20\r\n\(dxfDouble(-p1.y))\r\n 30\r\n\(dxfDouble(p1.z))\r\n"

        let p2 = dim.defPoint2
        output += " 13\r\n\(dxfDouble(p2.x))\r\n 23\r\n\(dxfDouble(-p2.y))\r\n 33\r\n\(dxfDouble(p2.z))\r\n"

        if let p3 = dim.defPoint3 {
            output += " 14\r\n\(dxfDouble(p3.x))\r\n 24\r\n\(dxfDouble(-p3.y))\r\n 34\r\n\(dxfDouble(p3.z))\r\n"
        }

        let tp = dim.textMidpoint
        output += " 11\r\n\(dxfDouble(tp.x))\r\n 21\r\n\(dxfDouble(-tp.y))\r\n 31\r\n\(dxfDouble(tp.z))\r\n"
        output += " 42\r\n\(dxfDouble(dim.measurement))\r\n"

        if let override = dim.textOverride {
            output += "  1\r\n\(dxfEscape(override))\r\n"
        }
        if dim.rotationAngle != 0 {
            output += " 50\r\n\(dxfDouble(-dim.rotationAngle * 180.0 / .pi))\r\n"
        }
        if let textRotation = dim.textRotationAngle {
            output += " 53\r\n\(dxfDouble(-textRotation * 180.0 / .pi))\r\n"
        }
    }

    // MARK: - INSERT Entity

    private static func writeInsert(entity: CADEntity, handle: String,
                                     block: CADBlock, blockName: String, layerName: String,
                                     ctx: ExportContext,
                                     into output: inout String) {
        output += "  0\r\nINSERT\r\n"
        output += "  5\r\n\(handle)\r\n"
        output += "100\r\nAcDbEntity\r\n"
        output += "  8\r\n\(dxfEscape(layerName))\r\n"
        output += "100\r\nAcDbBlockReference\r\n"
        output += "  2\r\n\(dxfEscape(blockName))\r\n"

        let pos = entity.transform.position
        output += " 10\r\n\(dxfDouble(pos.x))\r\n"
        output += " 20\r\n\(dxfDouble(-pos.y))\r\n"
        output += " 30\r\n\(dxfDouble(pos.z))\r\n"

        let scale = entity.transform.scale
        if scale.x != 1.0 { output += " 41\r\n\(dxfDouble(scale.x))\r\n" }
        if scale.y != 1.0 { output += " 42\r\n\(dxfDouble(scale.y))\r\n" }
        if scale.z != 1.0 { output += " 43\r\n\(dxfDouble(scale.z))\r\n" }

        let rotDeg = entity.transform.rotation * 180.0 / .pi
        if rotDeg != 0.0 { output += " 50\r\n\(dxfDouble(-rotDeg))\r\n" }

        // ATTRIBs follow in definition order, then orphaned values by tag.
        // The 66 flag mirrors the importer's `attributesFollow` gate.
        let definedKeys = Set(block.attributeDefinitions.map(\.key))
        var ordered: [(tag: String, value: CADAttributeValue, def: CADAttributeDefinition?)] = []
        ordered.reserveCapacity(entity.attributeValues.count)
        for def in block.attributeDefinitions {
            guard let value = entity.attributeValues[def.key] else { continue }
            ordered.append((tag: def.tag, value: value, def: def))
        }
        for key in entity.attributeValues.keys.sorted() where !definedKeys.contains(key) {
            guard let value = entity.attributeValues[key] else { continue }
            ordered.append((tag: key, value: value, def: nil))
        }
        if !ordered.isEmpty {
            output += " 66\r\n1\r\n"
            for item in ordered {
                writeAttribute(item.tag, value: item.value, definition: item.def,
                               entity: entity, ctx: ctx, into: &output)
            }
            output += "  0\r\nSEQEND\r\n"
            output += "  5\r\n\(ctx.nextHandle())\r\n"
            output += "100\r\nAcDbEntity\r\n"
            output += "  8\r\n\(dxfEscape(layerName))\r\n"
        }
    }

    // MARK: - ATTDEF / ATTRIB Entities

    /// Writes a block-owned attribute definition (block space, Y-flipped
    /// like all other block members).
    private static func writeAttributeDefinition(
        _ def: CADAttributeDefinition, ctx: ExportContext, into output: inout String
    ) {
        writeEntityHeader(
            entityType: "ATTDEF", subclass: "AcDbAttributeDefinition",
            handle: ctx.nextHandle(),
            layerName: dxfEscape(def.layerName ?? "0"), into: &output)
        output += " 10\r\n\(dxfDouble(def.position.x))\r\n"
        output += " 20\r\n\(dxfDouble(-def.position.y))\r\n"
        output += " 30\r\n\(dxfDouble(def.position.z))\r\n"
        output += " 40\r\n\(dxfDouble(def.height))\r\n"
        output += "  1\r\n\(dxfEscape(def.defaultValue))\r\n"
        let rotDeg = def.rotation * 180.0 / .pi
        if rotDeg != 0.0 { output += " 50\r\n\(dxfDouble(-rotDeg))\r\n" }
        if let s = def.style { output += "  7\r\n\(dxfEscape(s))\r\n" }
        if def.alignH != 0 || def.alignV != 0 {
            output += " 72\r\n\(def.alignH)\r\n"
            output += " 74\r\n\(def.alignV)\r\n"
            output += " 11\r\n\(dxfDouble(def.position.x))\r\n"
            output += " 21\r\n\(dxfDouble(-def.position.y))\r\n"
            output += " 31\r\n\(dxfDouble(def.position.z))\r\n"
        }
        output += "  2\r\n\(dxfEscape(def.tag))\r\n"
        if !def.prompt.isEmpty { output += "  3\r\n\(dxfEscape(def.prompt))\r\n" }
        output += " 70\r\n\(def.flags)\r\n"
        output += " 71\r\n\(def.generationFlags)\r\n"
    }

    /// Writes one per-INSERT attribute value in world space. Placement is
    /// the definition's block-space placement carried through the insert
    /// transform (mirroring the importer's inverse computation so a
    /// no-edit round-trip is exact).
    private static func writeAttribute(
        _ tag: String, value: CADAttributeValue,
        definition: CADAttributeDefinition?,
        entity: CADEntity, ctx: ExportContext,
        into output: inout String
    ) {
        let blockPos = value.position ?? definition?.position ?? .zero
        let worldPos = entity.transform.transformPoint(blockPos)
        let scale = entity.transform.scale
        let heightScale = max(abs(scale.x), abs(scale.y), 1e-12)
        let blockHeight = value.height ?? definition?.height ?? 2.5
        let worldRotation = entity.transform.rotation
            + (value.rotation ?? definition?.rotation ?? 0)
        writeEntityHeader(
            entityType: "ATTRIB", subclass: "AcDbAttribute",
            handle: ctx.nextHandle(),
            layerName: dxfEscape(definition?.layerName ?? "0"), into: &output)
        output += " 10\r\n\(dxfDouble(worldPos.x))\r\n"
        output += " 20\r\n\(dxfDouble(-worldPos.y))\r\n"
        output += " 30\r\n\(dxfDouble(worldPos.z))\r\n"
        output += " 40\r\n\(dxfDouble(blockHeight * heightScale))\r\n"
        output += "  1\r\n\(dxfEscape(value.value))\r\n"
        let rotDeg = worldRotation * 180.0 / .pi
        if rotDeg != 0.0 { output += " 50\r\n\(dxfDouble(-rotDeg))\r\n" }
        let style = definition?.style
        if let s = style { output += "  7\r\n\(dxfEscape(s))\r\n" }
        let alignH = definition?.alignH ?? 0
        let alignV = definition?.alignV ?? 0
        if alignH != 0 || alignV != 0 {
            output += " 72\r\n\(alignH)\r\n"
            output += " 74\r\n\(alignV)\r\n"
            output += " 11\r\n\(dxfDouble(worldPos.x))\r\n"
            output += " 21\r\n\(dxfDouble(-worldPos.y))\r\n"
            output += " 31\r\n\(dxfDouble(worldPos.z))\r\n"
        }
        output += "  2\r\n\(dxfEscape(tag))\r\n"
        output += " 70\r\n\(definition?.flags ?? 0)\r\n"
        output += " 71\r\n\(value.generationFlags ?? definition?.generationFlags ?? 0)\r\n"
    }

    // MARK: - Entity header helper

    /// Writes the common entity header (handle, subclass, layer, etc.)
    /// Omits group 330 (owner) as AutoCAD 2007+ opens fine without it on entities.
    private static func writeEntityHeader(entityType: String, subclass: String,
                                           handle: String, layerName: String,
                                           into output: inout String) {
        output += "  0\r\n\(entityType)\r\n"
        output += "  5\r\n\(handle)\r\n"
        output += "100\r\nAcDbEntity\r\n"
        output += "  8\r\n\(layerName)\r\n"
        output += "  6\r\nByLayer\r\n"
        output += " 62\r\n256\r\n"
        output += "370\r\n-1\r\n"
        output += "100\r\n\(subclass)\r\n"
    }

    /// Writes the common entity header with color override.
    /// Omits group 330 (owner).
    private static func writeEntityHeaderWithColor(entityType: String, subclass: String,
                                                    handle: String, layerName: String,
                                                    color: ColorRGBA?,
                                                    into output: inout String) {
        output += "  0\r\n\(entityType)\r\n"
        output += "  5\r\n\(handle)\r\n"
        output += "100\r\nAcDbEntity\r\n"
        output += "  8\r\n\(layerName)\r\n"
        output += "  6\r\nByLayer\r\n"

        if let c = color, c.a > 0 {
            output += " 62\r\n\(rgbaToACI(c))\r\n"
            if let tc = rgbaToTrueColor(c) {
                output += "420\r\n\(tc)\r\n"
            }
        } else {
            output += " 62\r\n256\r\n"
        }

        output += "370\r\n-1\r\n"
        output += "100\r\n\(subclass)\r\n"
    }

    // MARK: - HATCH helpers

    private static func writeHatchPolylineLoop(
        points: [Vector3],
        isOuter: Bool,
        into output: inout String
    ) {
        let loopType = (isOuter ? 1 : 0) | 2
        output += " 92\r\n\(loopType)\r\n"
        output += " 72\r\n0\r\n"
        output += " 73\r\n1\r\n"
        output += " 93\r\n\(points.count)\r\n"
        for point in points {
            output += " 10\r\n\(dxfDouble(point.x))\r\n"
            output += " 20\r\n\(dxfDouble(-point.y))\r\n"
        }
        output += " 97\r\n0\r\n"
    }

    private static func writeHatchPolylineLoop(
        path: CADPolyline,
        transform: Transform3D,
        isOuter: Bool,
        into output: inout String
    ) {
        let loopType = (path.hatchLoopType ?? (isOuter ? 1 : 0)) | 2
        let hasBulge = path.vertices.contains { abs($0.bulge) > 1e-12 }
        output += " 92\r\n\(loopType)\r\n"
        output += " 72\r\n\(hasBulge ? 1 : 0)\r\n"
        output += " 73\r\n\(path.isClosed ? 1 : 0)\r\n"
        output += " 93\r\n\(path.vertices.count)\r\n"
        for vertex in path.vertices {
            let point = transform.transformPoint(vertex.position)
            output += " 10\r\n\(dxfDouble(point.x))\r\n"
            output += " 20\r\n\(dxfDouble(-point.y))\r\n"
            if hasBulge {
                output += " 42\r\n\(dxfDouble(-vertex.bulge))\r\n"
            }
        }
        output += " 97\r\n0\r\n"
    }

    private static func writeHatchPatternData(
        pattern: String,
        scale: Double,
        angle: Double,
        into output: inout String
    ) {
        let patternName = pattern.isEmpty ? "SOLID" : pattern
        let isSolid = patternName.uppercased() == "SOLID"
        let definition = DXFHatchGenerator.patternDefinition(for: patternName)

        output += " 75\r\n0\r\n"
        let patternType: Int
        switch definition?.kind {
        case .userDefined: patternType = 0
        case .custom: patternType = 2
        default: patternType = 1
        }
        output += " 76\r\n\(patternType)\r\n"

        guard !isSolid else { return }
        let safeScale = scale > 0.0 ? scale : 1.0
        output += " 52\r\n\(dxfDouble(-angle * 180.0 / .pi))\r\n"
        output += " 41\r\n\(dxfDouble(safeScale))\r\n"
        output += " 77\r\n0\r\n"

        let lines = definition?.lines ?? []
        output += " 78\r\n\(lines.count)\r\n"
        for line in lines {
            let lineAngle = angle + line.angleDegrees * .pi / 180.0
            let cosA = cos(lineAngle)
            let sinA = sin(lineAngle)

            func toDXFPatternSpace(_ value: Vector3) -> Vector3 {
                let x = value.x * safeScale
                let y = value.y * safeScale
                let cadX = x * cosA - y * sinA
                let cadY = x * sinA + y * cosA
                return Vector3(x: cadX, y: -cadY, z: value.z * safeScale)
            }

            let base = toDXFPatternSpace(line.base)
            let offset = toDXFPatternSpace(line.offset)
            output += " 53\r\n\(dxfDouble(-lineAngle * 180.0 / .pi))\r\n"
            output += " 43\r\n\(dxfDouble(base.x))\r\n"
            output += " 44\r\n\(dxfDouble(base.y))\r\n"
            output += " 45\r\n\(dxfDouble(offset.x))\r\n"
            output += " 46\r\n\(dxfDouble(offset.y))\r\n"
            output += " 79\r\n\(line.dashes.count)\r\n"
            for dash in line.dashes {
                output += " 49\r\n\(dxfDouble(dash * safeScale))\r\n"
            }
        }
    }

    private static func writeHatchBackgroundColor(
        _ color: ColorRGBA?,
        into output: inout String
    ) {
        guard let color else { return }
        output += " 63\r\n\(rgbaToACI(color))\r\n"
    }

    private static func writeGradientData(
        name: String,
        angle: Double,
        color1: ColorRGBA,
        color2: ColorRGBA,
        into output: inout String
    ) {
        output += "450\r\n1\r\n"
        output += "451\r\n0\r\n"
        output += "460\r\n\(dxfDouble(-angle))\r\n"
        output += "461\r\n0.0\r\n"
        output += "452\r\n0\r\n"
        output += "462\r\n0.0\r\n"
        output += "453\r\n2\r\n"

        for (position, color) in [(0.0, color1), (1.0, color2)] {
            output += "463\r\n\(dxfDouble(position))\r\n"
            output += " 63\r\n\(rgbaToACI(color))\r\n"
            if let trueColor = rgbaToTrueColor(color) {
                output += "421\r\n\(trueColor)\r\n"
            }
        }
        output += "470\r\n\(name.isEmpty ? "LINEAR" : name)\r\n"
    }

    // MARK: - Primitive Writers

    private static func writePrimitive(_ p: CADPrimitive, ctx: ExportContext,
                                       transform: Transform3D? = nil,
                                       layerName: String = "0",
                                       xdata: [String: XDataValue] = [:],
                                       into output: inout String) {
        let t = transform ?? .identity
        let layer = layerName
        let handle = ctx.nextHandle()

        let primColor: ColorRGBA?
        switch p {
        case .point(_, let c): primColor = c
        case .line(_, _, let c): primColor = c
        case .rect(_, _, let c): primColor = c
        case .fillRect(_, _, let c): primColor = c
        case .polygon(_, let c): primColor = c
        case .polyline(_, let c): primColor = c
        case .fillPolygon(_, let c): primColor = c
        case .fillComplexPolygon(_, _, let c): primColor = c
        case .gradient(_, _, _, _, _, _): primColor = nil
        case .circle(_, _, let c): primColor = c
        case .arc(_, _, _, _, let c): primColor = c
        case .spline(_, _, _, _, let c): primColor = c
        case .penStroke(_, _, let c): primColor = c
        case .text(_, _, _, _, _, _, _, _, let c): primColor = c
        case .ellipse(_, _, _, let c): primColor = c
        case .hatch(_, _, _, _, let c, _): primColor = c
        case .hatchPath(_, _, _, _, _, let c, _): primColor = c
        case .ray(_, _, let c): primColor = c
        case .xline(_, _, let c): primColor = c
        case .image(_, _, _, _, _, let c): primColor = c
        case .table(_, _, let c): primColor = c
        }

        // Skip fully transparent primitives
        if let c = primColor, c.a == 0 { return }

        switch p {
        case .point(let pos, _):
            let wp = t.transformPoint(pos)
            writeEntityHeaderWithColor(entityType: "POINT", subclass: "AcDbPoint",
                                        handle: handle, layerName: layer, color: primColor,
                                        into: &output)
            output += " 10\r\n\(dxfDouble(wp.x))\r\n"
            output += " 20\r\n\(dxfDouble(-wp.y))\r\n"
            output += " 30\r\n\(dxfDouble(wp.z))\r\n"

        case .line(let start, let end, _):
            let ws = t.transformPoint(start)
            let we = t.transformPoint(end)
            writeEntityHeaderWithColor(entityType: "LINE", subclass: "AcDbLine",
                                        handle: handle, layerName: layer, color: primColor,
                                        into: &output)
            output += " 10\r\n\(dxfDouble(ws.x))\r\n"
            output += " 20\r\n\(dxfDouble(-ws.y))\r\n"
            output += " 30\r\n\(dxfDouble(ws.z))\r\n"
            output += " 11\r\n\(dxfDouble(we.x))\r\n"
            output += " 21\r\n\(dxfDouble(-we.y))\r\n"
            output += " 31\r\n\(dxfDouble(we.z))\r\n"

        case .rect(let origin, let size, _):
            let o = t.transformPoint(origin)
            let sx = size.x * t.scale.x
            let sy = size.y * t.scale.y

            let cx = o.x + sx * 0.5
            let cy = o.y + sy * 0.5
            let cr = cos(t.rotation)
            let sr = sin(t.rotation)

            let rverts: [(Double, Double)] = [
                (o.x, o.y),
                (o.x + sx, o.y),
                (o.x + sx, o.y + sy),
                (o.x, o.y + sy),
            ].map { (vx, vy) in
                let rx = vx - cx, ry = vy - cy
                return (cx + rx * cr - ry * sr, cy + rx * sr + ry * cr)
            }

            writeEntityHeaderWithColor(entityType: "LWPOLYLINE", subclass: "AcDbPolyline",
                                        handle: handle, layerName: layer, color: primColor,
                                        into: &output)
            output += " 90\r\n4\r\n"
            output += " 70\r\n1\r\n"
            output += " 43\r\n0.0\r\n"
            for (vx, vy) in rverts {
                output += " 10\r\n\(dxfDouble(vx))\r\n"
                output += " 20\r\n\(dxfDouble(-vy))\r\n"
            }

        case .fillRect(let origin, let size, _):
            let o = t.transformPoint(origin)
            let sx = size.x * t.scale.x
            let sy = size.y * t.scale.y

            let cx = o.x + sx * 0.5
            let cy = o.y + sy * 0.5
            let cr = cos(t.rotation)
            let sr = sin(t.rotation)

            let rverts: [(Double, Double)] = [
                (o.x, o.y),
                (o.x + sx, o.y),
                (o.x + sx, o.y + sy),
                (o.x, o.y + sy),
            ].map { (vx, vy) in
                let rx = vx - cx, ry = vy - cy
                return (cx + rx * cr - ry * sr, cy + rx * sr + ry * cr)
            }

            writeEntityHeaderWithColor(entityType: "SOLID", subclass: "AcDbTrace",
                                        handle: handle, layerName: layer, color: primColor,
                                        into: &output)
            output += " 10\r\n\(dxfDouble(rverts[0].0))\r\n"
            output += " 20\r\n\(dxfDouble(-rverts[0].1))\r\n"
            output += " 30\r\n0.0\r\n"
            output += " 11\r\n\(dxfDouble(rverts[1].0))\r\n"
            output += " 21\r\n\(dxfDouble(-rverts[1].1))\r\n"
            output += " 31\r\n0.0\r\n"
            output += " 12\r\n\(dxfDouble(rverts[2].0))\r\n"
            output += " 22\r\n\(dxfDouble(-rverts[2].1))\r\n"
            output += " 32\r\n0.0\r\n"
            output += " 13\r\n\(dxfDouble(rverts[3].0))\r\n"
            output += " 23\r\n\(dxfDouble(-rverts[3].1))\r\n"
            output += " 33\r\n0.0\r\n"

        case .polygon(let points, _):
            let wp = points.map { t.transformPoint($0) }
            let closed = points.count > 2
            writeEntityHeaderWithColor(entityType: "LWPOLYLINE", subclass: "AcDbPolyline",
                                        handle: handle, layerName: layer, color: primColor,
                                        into: &output)
            output += " 90\r\n\(wp.count)\r\n"
            output += " 70\r\n\(closed ? 1 : 0)\r\n"
            output += " 43\r\n0.0\r\n"
            for pt in wp {
                output += " 10\r\n\(dxfDouble(pt.x))\r\n"
                output += " 20\r\n\(dxfDouble(-pt.y))\r\n"
            }

        case .polyline(let path, _):
            let nonUniformScale = abs(abs(t.scale.x) - abs(t.scale.y)) > 1e-9
            let exportPath: CADPolyline
            if path.hasBulges && nonUniformScale {
                var points = path.tessellatedPoints().map { t.transformPoint($0) }
                if path.isClosed, points.count > 1 { points.removeLast() }
                exportPath = CADPolyline(
                    points: points, isClosed: path.isClosed,
                    lineTypeGenerationEnabled: path.lineTypeGenerationEnabled)
            } else {
                exportPath = path.transformed(by: t)
            }
            guard exportPath.vertices.count >= 2 else { break }

            writeEntityHeaderWithColor(entityType: "LWPOLYLINE", subclass: "AcDbPolyline",
                                        handle: handle, layerName: layer, color: primColor,
                                        into: &output)
            output += " 90\r\n\(exportPath.vertices.count)\r\n"
            let flags = (exportPath.isClosed ? 1 : 0)
                | (exportPath.lineTypeGenerationEnabled ? 128 : 0)
            output += " 70\r\n\(flags)\r\n"
            output += " 43\r\n0.0\r\n"
            for vertex in exportPath.vertices {
                output += " 10\r\n\(dxfDouble(vertex.position.x))\r\n"
                output += " 20\r\n\(dxfDouble(-vertex.position.y))\r\n"
                if vertex.startWidth != 0 {
                    output += " 40\r\n\(dxfDouble(vertex.startWidth))\r\n"
                }
                if vertex.endWidth != 0 {
                    output += " 41\r\n\(dxfDouble(vertex.endWidth))\r\n"
                }
                if vertex.bulge != 0 {
                    output += " 42\r\n\(dxfDouble(-vertex.bulge))\r\n"
                }
            }

        case .fillPolygon(let points, _):
            let wp = points.map { t.transformPoint($0) }
            guard wp.count >= 3 else { break }
            let p3 = wp[2]
            let p4 = wp.count >= 4 ? wp[3] : p3
            writeEntityHeaderWithColor(entityType: "SOLID", subclass: "AcDbTrace",
                                        handle: handle, layerName: layer, color: primColor,
                                        into: &output)
            output += " 10\r\n\(dxfDouble(wp[0].x))\r\n"
            output += " 20\r\n\(dxfDouble(-wp[0].y))\r\n"
            output += " 30\r\n0.0\r\n"
            output += " 11\r\n\(dxfDouble(wp[1].x))\r\n"
            output += " 21\r\n\(dxfDouble(-wp[1].y))\r\n"
            output += " 31\r\n0.0\r\n"
            output += " 12\r\n\(dxfDouble(p3.x))\r\n"
            output += " 22\r\n\(dxfDouble(-p3.y))\r\n"
            output += " 32\r\n0.0\r\n"
            output += " 13\r\n\(dxfDouble(p4.x))\r\n"
            output += " 23\r\n\(dxfDouble(-p4.y))\r\n"
            output += " 33\r\n0.0\r\n"

        case .fillComplexPolygon(let outer, let holes, _):
            let worldOuter = outer.map { t.transformPoint($0) }
            guard worldOuter.count >= 3 else { break }
            let worldHoles = holes
                .map { $0.map { t.transformPoint($0) } }
                .filter { $0.count >= 3 }
            writeEntityHeaderWithColor(entityType: "HATCH", subclass: "AcDbHatch",
                                        handle: handle, layerName: layer, color: primColor,
                                        into: &output)
            output += " 10\r\n0.0\r\n 20\r\n0.0\r\n 30\r\n0.0\r\n"
            output += "210\r\n0.0\r\n220\r\n0.0\r\n230\r\n1.0\r\n"
            output += "  2\r\nSOLID\r\n"
            output += " 70\r\n1\r\n"
            output += " 71\r\n0\r\n"
            output += " 91\r\n\(1 + worldHoles.count)\r\n"
            writeHatchPolylineLoop(points: worldOuter, isOuter: true, into: &output)
            for hole in worldHoles {
                writeHatchPolylineLoop(points: hole, isOuter: false, into: &output)
            }
            writeHatchPatternData(pattern: "SOLID", scale: 1.0, angle: 0.0, into: &output)
            output += " 98\r\n0\r\n"

        case .gradient(let outer, let holes, let name, let angle, let color1, let color2):
            let worldOuter = outer.map { t.transformPoint($0) }
            guard worldOuter.count >= 3 else { break }
            let worldHoles = holes
                .map { $0.map { t.transformPoint($0) } }
                .filter { $0.count >= 3 }
            writeEntityHeaderWithColor(entityType: "HATCH", subclass: "AcDbHatch",
                                        handle: handle, layerName: layer, color: color1,
                                        into: &output)
            output += " 10\r\n0.0\r\n 20\r\n0.0\r\n 30\r\n0.0\r\n"
            output += "210\r\n0.0\r\n220\r\n0.0\r\n230\r\n1.0\r\n"
            output += "  2\r\nSOLID\r\n"
            output += " 70\r\n1\r\n"
            output += " 71\r\n0\r\n"
            output += " 91\r\n\(1 + worldHoles.count)\r\n"
            writeHatchPolylineLoop(points: worldOuter, isOuter: true, into: &output)
            for hole in worldHoles {
                writeHatchPolylineLoop(points: hole, isOuter: false, into: &output)
            }
            writeHatchPatternData(pattern: "SOLID", scale: 1.0, angle: 0.0, into: &output)
            output += " 98\r\n0\r\n"
            writeGradientData(
                name: name, angle: angle, color1: color1, color2: color2, into: &output)

        case .circle(let center, let radius, _):
            let wc = t.transformPoint(center)
            let scaledRadius = radius * max(t.scale.x, t.scale.y)
            writeEntityHeaderWithColor(entityType: "CIRCLE", subclass: "AcDbCircle",
                                        handle: handle, layerName: layer, color: primColor,
                                        into: &output)
            output += " 10\r\n\(dxfDouble(wc.x))\r\n"
            output += " 20\r\n\(dxfDouble(-wc.y))\r\n"
            output += " 30\r\n\(dxfDouble(wc.z))\r\n"
            output += " 40\r\n\(dxfDouble(scaledRadius))\r\n"

        case .arc(let center, let radius, let startAngle, let endAngle, _):
            let wc = t.transformPoint(center)
            let scaledRadius = radius * max(t.scale.x, t.scale.y)
            writeEntityHeaderWithColor(entityType: "ARC", subclass: "AcDbArc",
                                        handle: handle, layerName: layer, color: primColor,
                                        into: &output)
            output += " 10\r\n\(dxfDouble(wc.x))\r\n"
            output += " 20\r\n\(dxfDouble(-wc.y))\r\n"
            output += " 30\r\n\(dxfDouble(wc.z))\r\n"
            output += " 40\r\n\(dxfDouble(scaledRadius))\r\n"
            output += " 50\r\n\(dxfDouble(-endAngle * 180.0 / .pi))\r\n"
            output += " 51\r\n\(dxfDouble(-startAngle * 180.0 / .pi))\r\n"

        case .spline(let controlPoints, let knots, let degree, let weights, _):
            let nCtrl = controlPoints.count
            let nKnots = knots.count
            writeEntityHeaderWithColor(entityType: "SPLINE", subclass: "AcDbSpline",
                                        handle: handle, layerName: layer, color: primColor,
                                        into: &output)
            output += " 70\r\n\(degree == 3 ? 8 : 4)\r\n"
            output += " 71\r\n\(degree)\r\n"
            output += " 72\r\n\(nKnots)\r\n"
            output += " 73\r\n\(nCtrl)\r\n"
            output += " 74\r\n0\r\n"
            for k in knots {
                output += " 40\r\n\(dxfDouble(k))\r\n"
            }
            for cp in controlPoints {
                let wp = t.transformPoint(cp)
                output += " 10\r\n\(dxfDouble(wp.x))\r\n"
                output += " 20\r\n\(dxfDouble(-wp.y))\r\n"
                output += " 30\r\n\(dxfDouble(wp.z))\r\n"
            }
            if let w = weights {
                for weight in w {
                    output += " 41\r\n\(dxfDouble(weight))\r\n"
                }
            }

        case .penStroke(let vertices, let baseLineWeight, _):
            guard let outline = PenStrokeDXFOutlineBuilder.outline(
                vertices: vertices,
                baseLineWeight: baseLineWeight,
                xdata: xdata,
                transform: t,
                unitScaleFromMM: ctx.document.unit.scaleFromMM),
                outline.count >= 3 else { break }

            // A pen stroke is a filled brush footprint, not a stroked DXF centerline.
            // Export a single non-associative SOLID HATCH whose internal polyline
            // boundary is the pressure/tilt-aware outline. No separate visible
            // LWPOLYLINE is emitted, so the DXF contains one filled vector entity.
            writeEntityHeaderWithColor(entityType: "HATCH", subclass: "AcDbHatch",
                                        handle: handle, layerName: layer, color: primColor,
                                        into: &output)
            output += " 10\r\n0.0\r\n 20\r\n0.0\r\n 30\r\n0.0\r\n"
            output += "210\r\n0.0\r\n220\r\n0.0\r\n230\r\n1.0\r\n"
            output += "  2\r\nSOLID\r\n"
            output += " 70\r\n1\r\n"
            output += " 71\r\n0\r\n"
            output += " 91\r\n1\r\n"
            writeHatchPolylineLoop(points: outline, isOuter: true, into: &output)
            writeHatchPatternData(pattern: "SOLID", scale: 1.0, angle: 0.0, into: &output)
            output += " 98\r\n0\r\n"

        case .text(let pos, let text, let height, let rotation, let style, let alignH, let alignV, let mtextWidth, _):
            let wp = t.transformPoint(pos)
            let rotDeg = (rotation + t.rotation) * 180.0 / .pi
            let isMText = mtextWidth != nil || text.contains("\\P") || text.contains("\n")
            if isMText {
                writeEntityHeaderWithColor(entityType: "MTEXT", subclass: "AcDbMText",
                                            handle: handle, layerName: layer, color: primColor,
                                            into: &output)
                output += " 10\r\n\(dxfDouble(wp.x))\r\n"
                output += " 20\r\n\(dxfDouble(-wp.y))\r\n"
                output += " 30\r\n\(dxfDouble(wp.z))\r\n"
                output += " 40\r\n\(dxfDouble(height))\r\n"
                if let mw = mtextWidth {
                    output += " 41\r\n\(dxfDouble(mw))\r\n"
                }
                output += " 50\r\n\(dxfDouble(-rotDeg))\r\n"
                output += "  1\r\n\(dxfEscape(text))\r\n"
                if let s = style { output += "  7\r\n\(dxfEscape(s))\r\n" }
            } else {
                writeEntityHeaderWithColor(entityType: "TEXT", subclass: "AcDbText",
                                            handle: handle, layerName: layer, color: primColor,
                                            into: &output)
                output += " 10\r\n\(dxfDouble(wp.x))\r\n"
                output += " 20\r\n\(dxfDouble(-wp.y))\r\n"
                output += " 30\r\n\(dxfDouble(wp.z))\r\n"
                output += " 40\r\n\(dxfDouble(height))\r\n"
                output += "  1\r\n\(dxfEscape(text))\r\n"
                if rotDeg != 0.0 { output += " 50\r\n\(dxfDouble(-rotDeg))\r\n" }
                if let s = style { output += "  7\r\n\(dxfEscape(s))\r\n" }
                if alignH != 0 || alignV != 0 {
                    output += " 72\r\n\(alignH)\r\n"
                    output += " 73\r\n\(alignV)\r\n"
                    output += " 11\r\n\(dxfDouble(wp.x))\r\n"
                    output += " 21\r\n\(dxfDouble(-wp.y))\r\n"
                    output += " 31\r\n\(dxfDouble(wp.z))\r\n"
                }
            }

        case .ellipse(let center, let majorAxis, let minorRatio, _):
            let wc = t.transformPoint(center)
            let majorEnd = t.transformPoint(Vector3(x: center.x + majorAxis.x, y: center.y + majorAxis.y, z: center.z))
            writeEntityHeaderWithColor(entityType: "ELLIPSE", subclass: "AcDbEllipse",
                                        handle: handle, layerName: layer, color: primColor,
                                        into: &output)
            output += " 10\r\n\(dxfDouble(wc.x))\r\n"
            output += " 20\r\n\(dxfDouble(-wc.y))\r\n"
            output += " 30\r\n\(dxfDouble(wc.z))\r\n"
            output += " 11\r\n\(dxfDouble(majorEnd.x - wc.x))\r\n"
            output += " 21\r\n\(dxfDouble(-(majorEnd.y - wc.y)))\r\n"
            output += " 31\r\n\(dxfDouble(majorEnd.z - wc.z))\r\n"
            output += " 40\r\n\(dxfDouble(minorRatio))\r\n"
            output += " 41\r\n0.0\r\n"
            output += " 42\r\n\(dxfDouble(2.0 * .pi))\r\n"

        case .hatch(let boundary, let pattern, let hatchScale, let hatchAngle, _, let backgroundColor):
            let worldBoundary = boundary.map { t.transformPoint($0) }
            guard worldBoundary.count >= 3 else { break }
            let patternName = pattern.isEmpty ? "SOLID" : pattern
            let isSolid = patternName.uppercased() == "SOLID"
            writeEntityHeaderWithColor(entityType: "HATCH", subclass: "AcDbHatch",
                                        handle: handle, layerName: layer, color: primColor,
                                        into: &output)
            output += " 10\r\n0.0\r\n 20\r\n0.0\r\n 30\r\n0.0\r\n"
            output += "210\r\n0.0\r\n220\r\n0.0\r\n230\r\n1.0\r\n"
            output += "  2\r\n\(dxfEscape(patternName))\r\n"
            output += " 70\r\n\(isSolid ? 1 : 0)\r\n"
            output += " 71\r\n0\r\n"
            output += " 91\r\n1\r\n"
            writeHatchPolylineLoop(points: worldBoundary, isOuter: true, into: &output)
            writeHatchPatternData(
                pattern: patternName, scale: hatchScale, angle: hatchAngle, into: &output)
            writeHatchBackgroundColor(backgroundColor, into: &output)
            output += " 98\r\n0\r\n"

        case .hatchPath(let boundaryPath, let holePaths, let pattern, let hatchScale, let hatchAngle, _, let backgroundColor):
            guard boundaryPath.vertices.count >= 3 else { break }
            let validHoles = holePaths.filter { $0.vertices.count >= 3 }
            let patternName = pattern.isEmpty ? "SOLID" : pattern
            let isSolid = patternName.uppercased() == "SOLID"
            writeEntityHeaderWithColor(entityType: "HATCH", subclass: "AcDbHatch",
                                        handle: handle, layerName: layer, color: primColor,
                                        into: &output)
            output += " 10\r\n0.0\r\n 20\r\n0.0\r\n 30\r\n0.0\r\n"
            output += "210\r\n0.0\r\n220\r\n0.0\r\n230\r\n1.0\r\n"
            output += "  2\r\n\(dxfEscape(patternName))\r\n"
            output += " 70\r\n\(isSolid ? 1 : 0)\r\n"
            output += " 71\r\n0\r\n"
            output += " 91\r\n\(1 + validHoles.count)\r\n"
            writeHatchPolylineLoop(
                path: boundaryPath, transform: t, isOuter: true, into: &output)
            for hole in validHoles {
                writeHatchPolylineLoop(
                    path: hole, transform: t, isOuter: false, into: &output)
            }
            writeHatchPatternData(
                pattern: patternName, scale: hatchScale, angle: hatchAngle, into: &output)
            writeHatchBackgroundColor(backgroundColor, into: &output)
            output += " 98\r\n0\r\n"

        case .ray(let start, let direction, _):
            let ws = t.transformPoint(start)
            let wd = t.transformPoint(Vector3(x: start.x + direction.x, y: start.y + direction.y, z: start.z))
            writeEntityHeaderWithColor(entityType: "XLINE", subclass: "AcDbXline",
                                        handle: handle, layerName: layer, color: primColor,
                                        into: &output)
            output += " 10\r\n\(dxfDouble(ws.x))\r\n"
            output += " 20\r\n\(dxfDouble(-ws.y))\r\n"
            output += " 30\r\n\(dxfDouble(ws.z))\r\n"
            output += " 11\r\n\(dxfDouble(wd.x))\r\n"
            output += " 21\r\n\(dxfDouble(-wd.y))\r\n"
            output += " 31\r\n\(dxfDouble(wd.z))\r\n"

        case .xline(let point, let direction, _):
            let ws = t.transformPoint(point)
            let wd = t.transformPoint(Vector3(x: point.x + direction.x, y: point.y + direction.y, z: point.z))
            writeEntityHeaderWithColor(entityType: "XLINE", subclass: "AcDbXline",
                                        handle: handle, layerName: layer, color: primColor,
                                        into: &output)
            output += " 10\r\n\(dxfDouble(ws.x))\r\n"
            output += " 20\r\n\(dxfDouble(-ws.y))\r\n"
            output += " 30\r\n\(dxfDouble(ws.z))\r\n"
            output += " 11\r\n\(dxfDouble(wd.x))\r\n"
            output += " 21\r\n\(dxfDouble(-wd.y))\r\n"
            output += " 31\r\n\(dxfDouble(wd.z))\r\n"

        case .image:
            break
        case .table: break
        }
    }

    // MARK: - Text Export Resolution

    private static func resolveTextForExport(
        formattedJSON: String?, rawMText: String?, plainText: String?,
        position: Vector3, height: Double, rotation: Double,
        style: String?, alignH: Int, alignV: Int,
        mtextWidth: Double?, color: ColorRGBA?,
        transform: Transform3D, handle: String, layerName: String,
        ctx: ExportContext, into output: inout String
    ) -> Bool {
        let wp = transform.transformPoint(position)
        let rotDeg = (rotation + transform.rotation) * 180.0 / .pi
        let layer = layerName

        // Case 1: Raw MTEXT preserved (unedited)
        if let raw = rawMText, formattedJSON == nil, !raw.isEmpty {
            writeEntityHeaderWithColor(entityType: "MTEXT", subclass: "AcDbMText",
                                        handle: handle, layerName: layer, color: color,
                                        into: &output)
            output += " 10\r\n\(dxfDouble(wp.x))\r\n"
            output += " 20\r\n\(dxfDouble(-wp.y))\r\n"
            output += " 30\r\n\(dxfDouble(wp.z))\r\n"
            output += " 40\r\n\(dxfDouble(height))\r\n"
            if let mw = mtextWidth, mw > 0 { output += " 41\r\n\(dxfDouble(mw))\r\n" }
            output += " 50\r\n\(dxfDouble(-rotDeg))\r\n"
            output += "  1\r\n\(raw)\r\n"
            if let s = style { output += "  7\r\n\(dxfEscape(s))\r\n" }
            return true
        }

        // Case 2: Structured formatted text
        if let jsonStr = formattedJSON,
           let jsonData = jsonStr.data(using: .utf8),
           let formatted = try? JSONDecoder().decode(FormattedText.self, from: jsonData) {
            let mtextStr = MTEXTFormatter.serialize(formatted)
            writeEntityHeaderWithColor(entityType: "MTEXT", subclass: "AcDbMText",
                                        handle: handle, layerName: layer, color: color,
                                        into: &output)
            output += " 10\r\n\(dxfDouble(wp.x))\r\n"
            output += " 20\r\n\(dxfDouble(-wp.y))\r\n"
            output += " 30\r\n\(dxfDouble(wp.z))\r\n"
            output += " 40\r\n\(dxfDouble(height))\r\n"
            if let mw = mtextWidth, mw > 0 { output += " 41\r\n\(dxfDouble(mw))\r\n" }
            output += " 50\r\n\(dxfDouble(-rotDeg))\r\n"
            output += "  1\r\n\(mtextStr)\r\n"
            if let s = style { output += "  7\r\n\(dxfEscape(s))\r\n" }
            return true
        }

        // Case 3: Plain TEXT fallback
        if let text = plainText, !text.isEmpty {
            let isMText = mtextWidth != nil || text.contains("\\P") || text.contains("\n")
            if isMText {
                writeEntityHeaderWithColor(entityType: "MTEXT", subclass: "AcDbMText",
                                            handle: handle, layerName: layer, color: color,
                                            into: &output)
                output += " 10\r\n\(dxfDouble(wp.x))\r\n"
                output += " 20\r\n\(dxfDouble(-wp.y))\r\n"
                output += " 30\r\n\(dxfDouble(wp.z))\r\n"
                output += " 40\r\n\(dxfDouble(height))\r\n"
                if let mw = mtextWidth { output += " 41\r\n\(dxfDouble(mw))\r\n" }
                output += " 50\r\n\(dxfDouble(-rotDeg))\r\n"
                output += "  1\r\n\(dxfEscape(text))\r\n"
                if let s = style { output += "  7\r\n\(dxfEscape(s))\r\n" }
            } else {
                writeEntityHeaderWithColor(entityType: "TEXT", subclass: "AcDbText",
                                            handle: handle, layerName: layer, color: color,
                                            into: &output)
                output += " 10\r\n\(dxfDouble(wp.x))\r\n"
                output += " 20\r\n\(dxfDouble(-wp.y))\r\n"
                output += " 30\r\n\(dxfDouble(wp.z))\r\n"
                output += " 40\r\n\(dxfDouble(height))\r\n"
                output += "  1\r\n\(dxfEscape(text))\r\n"
                if rotDeg != 0.0 { output += " 50\r\n\(dxfDouble(-rotDeg))\r\n" }
                if let s = style { output += "  7\r\n\(dxfEscape(s))\r\n" }
                if alignH != 0 || alignV != 0 {
                    output += " 72\r\n\(alignH)\r\n"
                    output += " 73\r\n\(alignV)\r\n"
                    output += " 11\r\n\(dxfDouble(wp.x))\r\n"
                    output += " 21\r\n\(dxfDouble(-wp.y))\r\n"
                    output += " 31\r\n\(dxfDouble(wp.z))\r\n"
                }
            }
            return true
        }

        return false
    }

    // MARK: - OBJECTS Section

    private static func writeObjects(_ ctx: ExportContext, into output: inout String) {
        output += "  0\r\nSECTION\r\n"
        output += "  2\r\nOBJECTS\r\n"

        // Main dictionary — only ACAD_GROUP (matches LibreCAD output)
        output += "  0\r\nDICTIONARY\r\n"
        output += "  5\r\n\(ExportContext.handleDictionary)\r\n"
        output += "330\r\n0\r\n"
        output += "100\r\nAcDbDictionary\r\n"
        output += "281\r\n1\r\n"
        output += "  3\r\nACAD_GROUP\r\n"
        output += "350\r\n\(ExportContext.handleAcadGroupDict)\r\n"

        // ACAD_GROUP dictionary (empty — no groups in the document)
        output += "  0\r\nDICTIONARY\r\n"
        output += "  5\r\n\(ExportContext.handleAcadGroupDict)\r\n"
        output += "330\r\n\(ExportContext.handleDictionary)\r\n"
        output += "100\r\nAcDbDictionary\r\n"
        output += "281\r\n1\r\n"

        // PLOTSETTINGS — legacy single-document path (modern exports route
        // through DXFWriterBridge/DXFWriter). Emit the document's real plot
        // settings when present so this path never silently zeroes them.
        let lps = ctx.document.plotSettings
        output += "  0\r\nPLOTSETTINGS\r\n"
        output += "  5\r\n\(ExportContext.handlePlotSettings)\r\n"
        output += "100\r\nAcDbPlotSettings\r\n"
        output += "  1\r\n\(lps?.pageSetupName ?? "")\r\n"
        output += "  2\r\n\(lps?.plotConfigName ?? "")\r\n"
        output += "  4\r\n\(lps?.canonicalMediaName ?? "")\r\n"
        output += "  6\r\n\(lps?.plotViewName ?? "")\r\n"
        output += "  7\r\n\(lps?.styleSheet ?? "")\r\n"
        output += " 40\r\n\(dxfDouble(lps?.marginLM ?? 0))\r\n 41\r\n\(dxfDouble(lps?.marginBM ?? 0))\r\n 42\r\n\(dxfDouble(lps?.marginRM ?? 0))\r\n 43\r\n\(dxfDouble(lps?.marginTM ?? 0))\r\n"
        output += " 44\r\n\(dxfDouble(lps?.paperWidthMM ?? 0))\r\n 45\r\n\(dxfDouble(lps?.paperHeightMM ?? 0))\r\n"
        output += " 70\r\n\(lps?.plotFlags ?? 0)\r\n 72\r\n\(lps?.plotPaperUnits ?? 0)\r\n 73\r\n\(lps?.plotRotation ?? 0)\r\n 74\r\n\(lps?.plotType ?? 5)\r\n"
        output += " 75\r\n\(lps?.standardScaleType ?? 0)\r\n"
        output += " 76\r\n\(lps?.shadePlotMode ?? 0)\r\n 77\r\n\(lps?.shadePlotResolution ?? 2)\r\n 78\r\n\(lps?.shadePlotCustomDPI ?? 300)\r\n"

        output += "  0\r\nENDSEC\r\n"
    }

    // MARK: - EOF

    private static func writeEOF(into output: inout String) {
        output += "  0\r\nEOF\r\n"
    }

    // MARK: - Helpers

    private static func dxfDouble(_ value: Double) -> String {
        let str = String(format: "%.6f", value)
        var result = str
        while result.hasSuffix("0") { result.removeLast() }
        if result.hasSuffix(".") { result.removeLast() }
        return result.isEmpty ? "0" : result
    }

    private static func dxfEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "\r", with: "")
         .replacingOccurrences(of: "\n", with: "\\P")
    }

    private static func rgbaToACI(_ color: ColorRGBA) -> Int {
        let (r, g, b) = (color.r, color.g, color.b)
        switch (r, g, b) {
        case (255, 0,   0):   return 1
        case (255, 255, 0):   return 2
        case (0,   255, 0):   return 3
        case (0,   255, 255): return 4
        case (0,   0,   255): return 5
        case (255, 0,   255): return 6
        case (255, 255, 255): return 7
        case (0,   0,   0):   return 250
        default:              return 256
        }
    }

    private static func rgbaToTrueColor(_ color: ColorRGBA) -> Int? {
        let (r, g, b) = (color.r, color.g, color.b)
        switch (r, g, b) {
        case (255, 0, 0), (255, 255, 0), (0, 255, 0), (0, 255, 255),
             (0, 0, 255), (255, 0, 255), (255, 255, 255), (0, 0, 0):
            return nil
        default:
            return (Int(r) << 16) | (Int(g) << 8) | Int(b)
        }
    }

    private static func lineWeightToDXF(_ lw: Double) -> Int {
        if lw <= 0 { return -3 }
        return Int(lw * 100.0)
    }

    private static func opacityToDXF(_ opacity: Double) -> Int {
        Int(DXFColorTable.opacityToTransparency(opacity, omitOpaque: false))
    }
}

// =========================================================================
// MARK: - DXFExportError
// =========================================================================

public enum DXFExportError: Error {
    case writeFailed(String)
}


