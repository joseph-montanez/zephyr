import Foundation

// =========================================================================
// MARK: - DWGFileIO
//
// Single funnel for every DWG read/write path (TabManager sync/async
// open and save, DrawingFileInsert, XrefLoader via loadImportedFile,
// BlockLibraryService, CADDocument.importDWG, plot/publish/WBLOCK).
// Dispatches on DWGBackend: ODA FileConverter CLI today, the built-in
// NativeDWGCodec once its version tiers land. Call sites never touch
// ODADWGConverter directly.
// =========================================================================

public enum DWGFileIO {

    /// Whether a DWG read/write can proceed at all. Native needs no
    /// external tool; ODA needs a locatable converter binary.
    public static var isAvailable: Bool {
        DWGBackend.useNative ? true : ODADWGConverter.isAvailable
    }

    private static var backendTag: String {
        DWGBackend.useNative ? "native" : "ODA"
    }

    // MARK: - Read: DWG -> DXFImportResult

    public static func syncReadImport(url: URL) throws -> DXFImportResult {
        if DWGBackend.useNative {
            return try NativeDWGCodec.readImport(from: url)
        }
        guard ODADWGConverter.isAvailable else {
            throw ODADWGConvertError.converterNotFound
        }
        let tmpDXF = FileManager.default.temporaryDirectory
            .appendingPathComponent("dwg-read-\(UUID().uuidString).dxf")
        defer { try? FileManager.default.removeItem(at: tmpDXF) }
        try ODADWGConverter.convertSync(input: url, output: tmpDXF, toFormat: "DXF")
        print("[DWGFileIO] DWG converted to DXF via ODA, importing...")
        return try DXFImporter.importDXFViews(filePath: tmpDXF.path)
    }

    public static func syncReadImportFile(path: String) throws -> DXFImportResult {
        guard FileManager.default.fileExists(atPath: path) else {
            throw DrawingFileInsert.InsertError.fileNotFound(path)
        }
        return try syncReadImport(url: URL(fileURLWithPath: path))
    }

    public static func asyncReadImport(url: URL) async throws -> DXFImportResult {
        if DWGBackend.useNative {
            return try NativeDWGCodec.readImport(from: url)
        }
        guard ODADWGConverter.isAvailable else {
            throw ODADWGConvertError.converterNotFound
        }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("dwg-import-\(UUID().uuidString).dxf")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try await ODADWGConverter.convert(input: url, output: tmp, toFormat: "DXF")
        print("[DWGFileIO] DWG converted to DXF via ODA, importing...")
        return try DXFImporter.importDXFViews(filePath: tmp.path)
    }

    // MARK: - Raw DXF consumers (plot setups, publish inspect, library cache)

    /// Convert DWG to a DXF file on disk. ODA only: the native codec
    /// decodes DWG directly, so native callers use the read-import
    /// entry points instead.
    public static func syncConvertDWGToDXF(input: URL, output: URL) throws {
        if DWGBackend.useNative {
            throw NativeDWGError.notImplemented(
                "Native DWG-to-DXF materialization (\(input.lastPathComponent))")
        }
        try ODADWGConverter.convertSync(input: input, output: output, toFormat: "DXF")
    }

    public static func asyncConvertDWGToDXF(input: URL, output: URL) async throws {
        if DWGBackend.useNative {
            throw NativeDWGError.notImplemented(
                "Native DWG-to-DXF materialization (\(input.lastPathComponent))")
        }
        try await ODADWGConverter.convert(input: input, output: output, toFormat: "DXF")
    }

    /// Run `body` with a temp DXF converted from `url` (ODA backends).
    /// Native backends cannot materialize DXF yet, so this throws
    /// `notImplemented` — migrate such callers to `syncReadImport`.
    public static func withSyncDXF<T>(fromDWG url: URL, body: (URL) throws -> T) throws -> T {
        if DWGBackend.useNative {
            throw NativeDWGError.notImplemented(
                "Native raw-DXF access (\(url.lastPathComponent))")
        }
        guard ODADWGConverter.isAvailable else {
            throw ODADWGConvertError.converterNotFound
        }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("dwg-raw-\(UUID().uuidString).dxf")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try ODADWGConverter.convertSync(input: url, output: tmp, toFormat: "DXF")
        return try body(tmp)
    }

    // MARK: - Write: views/snapshots -> DWG

    public static func syncWriteDWGViews(
        views: [DrawingView],
        to url: URL,
        dxfVersion: DXFVersion = .defaultExport,
        sheetSetHint: DXFSheetSetHint? = nil,
        tileMode: Int = 1,
        psltscale: Int = 1,
        namedSetups: [CADNamedPageSetup] = []
    ) throws {
        if DWGBackend.useNative {
            try NativeDWGCodec.writeViews(
                views, to: url, dxfVersion: dxfVersion,
                sheetSetHint: sheetSetHint, tileMode: tileMode,
                psltscale: psltscale, namedSetups: namedSetups)
            return
        }
        guard ODADWGConverter.isAvailable else {
            throw ODADWGConvertError.converterNotFound
        }
        let tempDXF = FileManager.default.temporaryDirectory
            .appendingPathComponent("dwg-export-\(UUID().uuidString).dxf")
        defer { try? FileManager.default.removeItem(at: tempDXF) }
        try DXFExporter.export(
            views: views, to: tempDXF, dxfVersion: dxfVersion,
            sheetSetHint: sheetSetHint, tileMode: tileMode,
            psltscale: psltscale, namedSetups: namedSetups)
        try ODADWGConverter.convertSync(
            odaVersion: ODADWGConverter.odaVersion(for: dxfVersion),
            input: tempDXF, output: url, toFormat: "DWG")
    }

    public static func asyncWriteDWGSnapshots(
        snapshots: [SaveDocumentSnapshot],
        to url: URL,
        dxfVersion: DXFVersion = .defaultExport,
        sheetSetHint: DXFSheetSetHint? = nil,
        tileMode: Int = 1,
        psltscale: Int = 1,
        progress: ((Float) -> Void)? = nil,
        namedSetups: [CADNamedPageSetup] = []
    ) async throws {
        if DWGBackend.useNative {
            throw NativeDWGError.notImplemented(
                "Native DWG background write (\(url.lastPathComponent))")
        }
        guard ODADWGConverter.isAvailable else {
            throw ODADWGConvertError.converterNotFound
        }
        let tempDXF = FileManager.default.temporaryDirectory
            .appendingPathComponent("dwg-async-\(UUID().uuidString).dxf")
        defer { try? FileManager.default.removeItem(at: tempDXF) }
        try DXFExporter.export(
            snapshots: snapshots, to: tempDXF,
            dxfVersion: dxfVersion, sheetSetHint: sheetSetHint,
            tileMode: tileMode, psltscale: psltscale,
            progress: progress, namedSetups: namedSetups)
        progress?(0.9)
        try await ODADWGConverter.convert(
            odaVersion: ODADWGConverter.odaVersion(for: dxfVersion),
            input: tempDXF, output: url, toFormat: "DWG")
        progress?(1.0)
    }
}
