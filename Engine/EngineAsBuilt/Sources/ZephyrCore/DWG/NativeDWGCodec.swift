import Foundation

// =========================================================================
// MARK: - NativeDWGCodec
//
// Built-in pure-Swift DWG codec. Port target: acadrust
// (https://github.com/hakanaktt/acadrust, MPL-2.0) `src/io/dwg/` —
// `dwg_reader.rs`, `dwg_writer.rs`, `dwg_version.rs`, stream readers/
// writers, `file_headers/`, `r12/`, compression/CRC/Reed-Solomon — plus
// the `CadDocument` model (`src/document.rs`) and the tables/objects/
// entities subsets the mapping layer needs.
//
// Provenance chain (retain on every ported file):
//   - acadrust is MPL-2.0.
//   - acadrust's DWG reader/writer is ported from ACadSharp (MIT,
//     Copyright (c) 2021 Albert Domenech); see acadrust
//     THIRD_PARTY_NOTICES.md. The MIT notice must be retained.
//   - The ODA DWG specification is the primary layout reference where
//     the specification is incomplete or ambiguous.
//
// License gate: this repository is GPLv3. MPL-2.0 code is combinable
// with GPLv3 only under MPL section 3.3 where the file is marked
// "Incompatible With Secondary Licenses" absent; verify the exact
// acadrust file headers before copying code across. No acadrust source
// has been copied into this file — the API below is a clean-room seam
// that the port fills in tier by tier (AC24 first, then AC21/AC18/
// AC15/AC12/AC9).
// =========================================================================

/// DWG format tiers, matching acadrust `DwgVersion`.
public enum NativeDWGVersion: Sendable {
    /// R11/R12 (AC1009) pre-R13 format. Zephyr R10 (AC1006) maps here too:
    /// acadrust has no AC1006 variant and R10 predates the versioned stream
    /// writers, so it shares the pre-R13 family. Revisit if R10 needs byte
    /// fidelity rather than best-effort decode.
    case ac9
    /// R13/R14 baseline.
    case ac12
    /// R2000 — optimized thickness/extrusion.
    case ac15
    /// R2004 — true color, transparency, page-based file format.
    case ac18
    /// R2007 — Unicode text, RS-encoded pages, LZ77 AC21 compression, CRC-64.
    case ac21
    /// R2010/R2013/R2018 — compact object type encoding.
    case ac24

    public init(dxfVersion: DXFVersion) throws {
        switch dxfVersion {
        case .r10, .r12: self = .ac9
        case .r13, .r14: self = .ac12
        case .r2000: self = .ac15
        case .r2004: self = .ac18
        case .r2007: self = .ac21
        case .r2010, .r2013, .r2018: self = .ac24
        case .unknown: throw NativeDWGError.unsupportedVersion("Unknown")
        }
    }
}

public enum NativeDWGError: Error, LocalizedError {
    case notImplemented(String)
    case unsupportedVersion(String)
    case corrupt(String)

    public var errorDescription: String? {
        switch self {
        case .notImplemented(let what):
            return "\(what) is not implemented in the native DWG codec yet; switch DWG backend to ODA."
        case .unsupportedVersion(let v):
            return "Unsupported DWG version: \(v)"
        case .corrupt(let detail):
            return "Native DWG decode failed: \(detail)"
        }
    }
}

/// Landed so far (all oracle-verified against acadrust):
/// containers AC15/AC18/AC21 (headers, page/section maps, checksums,
/// LZ77 + Reed-Solomon), section extraction, Handles, bit reader,
/// Classes, merged/object framing, common entity data, layer/block/
/// style/dimstyle tables, and decode of point/line/circle/arc/ellipse/
/// ray/xline/solid/3dface/spline/text/mtext/lwpolyline/polyline2d/3d/
/// vertex/insert/attrib/dimensions/hatch into DXFImportResult.
/// Writer: bit writer, merged/object writers, section writers and
/// AC1015 + AC1018 file writers (layers, blocks, inserts, dimensions'
/// scaffold, point/line/circle/arc/ellipse/spline/text/mtext/solid/
/// 3dface/ray/xline/lwpolyline/polyline2d/3d) verified by Swift +
/// acadrust + ODA read-back. Next: AC1024+/AC21 writers, R11/R12
/// container, remaining read types. Until parity lands, ODA remains
/// the default backend.
public enum NativeDWGCodec {
    /// Extract one decompressed section's bytes by name.
    public static func section(url: URL, name: String) throws -> [UInt8] {
        let data = try Data(contentsOf: url)
        let bytes = [UInt8](data)
        let info = try DWGFileHeader.parseHeaderInfo(bytes: bytes)
        return try DWGSectionReader.extract(bytes: bytes, info: info, name: name).data
    }

    /// Parse the DWG container (header + section layout) without
    /// decoding entities. Verified field-by-field against acadrust's
    /// `DwgReader::read_file_header` via the dwgoracle dumps.
    public static func probe(url: URL) throws -> DWGFileHeaderInfo {
        let data = try Data(contentsOf: url)
        return try DWGFileHeader.parseHeaderInfo(bytes: [UInt8](data))
    }

    /// Decode a DWG file into Zephyr's import result. Unsupported
    /// containers (R11/R12, R2007) and undecoded record types are
    /// reported in the build report, never silently treated as empty.
    public static func readImportWithReport(
        from url: URL
    ) throws -> (result: DXFImportResult, report: DWGBuildReport) {
        let data = try Data(contentsOf: url)
        let bytes = [UInt8](data)
        // Pre-R13 (AC1009/AC1006) uses the byte-aligned R12 codec, which
        // predates the section/object-stream model of DWGDocumentBuilder.
        if bytes.count >= 6 {
            let magic = String(decoding: bytes[..<6], as: UTF8.self)
            if magic == "AC1009" || magic == "AD1009" || magic == "AC1006" {
                do {
                    return try DWGR12Reader.readImportWithReport(bytes: bytes)
                } catch let error as DWGHeaderError {
                    throw NativeDWGError.corrupt(error.localizedDescription)
                }
            }
        }
        do {
            return try DWGDocumentBuilder.build(bytes: bytes)
        } catch DWGHeaderError.unsupportedTier(let tier) {
            throw NativeDWGError.notImplemented("Native DWG read (\(url.lastPathComponent)): \(tier)")
        } catch let error as DWGHeaderError {
            throw NativeDWGError.corrupt(error.localizedDescription)
        }
    }

    public static func readImport(from url: URL) throws -> DXFImportResult {
        try readImportWithReport(from: url).result
    }

    /// Write drawing views as a DWG file at the requested version:
    /// R12 uses the byte-aligned AC1009 codec, R2007 the AC1021
    /// Reed–Solomon container, R2010+ the AC24 stream layout in the
    /// AC18 paged container, and R2000/R2004 their native containers.
    /// Unsupported content throws `notImplemented` instead of silently
    /// dropping it.
    public static func writeViews(
        _ views: [DrawingView], to url: URL,
        dxfVersion: DXFVersion = .defaultExport,
        sheetSetHint: DXFSheetSetHint? = nil,
        tileMode: Int = 1,
        psltscale: Int = 1,
        namedSetups: [CADNamedPageSetup] = []
    ) throws {
        // Each request maps to its native container; R2000 and earlier
        // (except R12, handled above) use AC1015.
        if dxfVersion == .r12 {
            let bytes = try DWGR12Writer.write(views: views)
            try Data(bytes).write(to: url, options: [.atomic])
            return
        }
        if dxfVersion == .r10 {
            throw NativeDWGError.notImplemented("Native DWG write of R10 (AC1006)")
        }
        let target: DWGWriteTarget
        switch dxfVersion {
        case .r2004:
            target = .ac1018
        case .r2007:
            target = .ac1021
        case .r2010:
            target = .ac1024
        case .r2013:
            target = .ac1027
        case .r2018:
            target = .ac1032
        default:
            target = .ac1015
        }
        let bytes = try DWGFileWriter.write(
            views: views, target: target,
            namedSetups: namedSetups, tileMode: tileMode)
        try Data(bytes).write(to: url, options: [.atomic])
    }
}
