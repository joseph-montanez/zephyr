import Foundation

public struct DXFSortEntsTable: Sendable {
    public var handle: UInt32
    public var ownerHandle: UInt32
    public var sortHandlesByEntity: [UInt32: UInt32]

    public init(
        handle: UInt32,
        ownerHandle: UInt32,
        sortHandlesByEntity: [UInt32: UInt32]
    ) {
        self.handle = handle
        self.ownerHandle = ownerHandle
        self.sortHandlesByEntity = sortHandlesByEntity
    }
}

/// Pure Swift DXF file reader.
/// Parses ASCII DXF pair-based format and builds libdxfrw-compatible entity tree.
/// How `DXFReader` turns the file's bytes into group-code/value pairs.
///
/// The byte scanner and the historical decode-then-split parser are kept side by side so their output
/// can be compared on real drawings (`ZephyrBench dxf-digest --compare`). The default is `automatic`.
public enum DXFPairParsingMode: Sendable {
    /// Byte scanner for pure-ASCII files, byte-preserving tokenization with per-value
    /// decoding for anything containing non-ASCII bytes.
    case automatic
    /// Force the byte scanner (same fallback as `automatic`).
    case byteScanner
    /// Force the historical `String` + `components(separatedBy:)` parser.
    case legacyStrings
}

public class DXFReader {

    public enum ReaderError: Swift.Error {
        case fileNotFound(String)
        case invalidFormat(String)
        case parseError(String)
        case unsupportedFormat(String)
    }

    private struct TableStyleInfo {
        var horizontalMargin: Double
        var verticalMargin: Double
        /// Group-170 cell alignments of the style's three repeated
        /// row-style blocks, which appear in data/title/header order.
        var dataAlignmentCode: Int?
        var titleAlignmentCode: Int?
        var headerAlignmentCode: Int?
        /// Group 280/281: title / column-heading row suppressed.
        var suppressTitle: Bool = false
        var suppressHeader: Bool = false
    }

    /// Maps an ACAD_TABLE group-170 alignment code (1...9, laid out as
    /// TL TC TR / ML MC MR / BL BC BR) to horizontal/vertical alignment.
    private static func tableAlignment(
        fromCode code: Int
    ) -> (horizontal: DataTableCellAlignment, vertical: DataTableCellVerticalAlignment) {
        let horizontal: DataTableCellAlignment
        switch (code - 1) % 3 {
        case 1: horizontal = .center
        case 2: horizontal = .right
        default: horizontal = .left
        }

        let vertical: DataTableCellVerticalAlignment
        switch code {
        case 1...3: vertical = .top
        case 7...9: vertical = .bottom
        default: vertical = .middle
        }
        return (horizontal, vertical)
    }

    public var versionRaw: String = ""

    // MARK: - Output

    public var version: DXFVersion = .unknown
    public var header: DXFHeaderData = DXFHeaderData()
    public var layers: [DXFLayerEntry] = []
    public var ltypes: [DXFLTypeEntry] = []
    public var dimstyles: [DXFDimstyleEntry] = []
    public var textstyles: [DXFStyleEntry] = []
    public var vports: [DXFVportEntry] = []
    /// Named VIEW table records (Sheet Views listing). Read-only metadata;
    /// round-trip stays on the preserved raw records.
    public var views: [DXFViewEntry] = []
    public var appids: [DXFAppIdEntry] = []
    public var blockRecords: [DXFBlockRecordEntry] = []
    public var imagedefs: [DXFImageDefEntry] = []
    public var layouts: [DXFLayoutEntry] = []
    /// Standalone PLOTSETTINGS (named page setups, owner = ACAD_PLOTSETTINGS).
    public var plotSettingsEntries: [DXFPlotSettingsEntry] = []
    public var sortEntsTables: [DXFSortEntsTable] = []
    public var mleaderStyles: [DXFMLeaderStyleEntry] = []
    public var mlineStyles: [DXFMlineStyleEntry] = []
    public var rawClasses: [DXFRawRecord] = []
    public var rawTables: [DXFRawRecord] = []
    public var rawObjects: [DXFRawRecord] = []
    public var rawNativeEntities: [DXFPreservedEntity] = []
    public var rawACDSData: [DataTableRawDXFGroup] = []
    public var blocks: [DXFBlockEntity] = []
    public var entities: [DXFEntity] = []
    /// SPATIAL_FILTER objects keyed by handle (XCLIP definitions).
    public var spatialFilters: [UInt32: DXFSpatialFilterEntry] = [:]
    /// PDFDEFINITION objects keyed by handle (PDF underlay definitions).
    public var pdfDefinitions: [UInt32: DXFPdfDefinitionEntry] = [:]
    /// Every parsed DICTIONARY: dictionary handle → (entry name → target handle).
    public var objectDictionaryEntries: [UInt32: [String: UInt32]] = [:]
    /// Raw XRECORD group pairs keyed by handle (roundtrip clip data).
    public var xrecordGroups: [UInt32: [(code: Int, value: String)]] = [:]

    // MARK: - Internal

    private var pairs: [(code: Int, value: String)] = []

    /// Number of group-code/value pairs parsed from the file. Exposed for diagnostics and the
    /// perf/digest harness; the storage itself stays private.
    public var pairCount: Int { pairs.count }

    /// Order-sensitive fingerprint of every parsed pair (code + value).
    ///
    /// Exists so the two pair parsers (byte scanner and legacy decode-then-split) can be proven
    /// equivalent on real drawings: `ZephyrBench dxf-compare <file>` compares these fingerprints.
    public func pairsFingerprint() -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        func mix(_ byte: UInt8) {
            hash ^= UInt64(byte)
            hash = hash &* 0x1000_0000_01b3
        }
        for pair in pairs {
            var code = UInt64(bitPattern: Int64(pair.code))
            for _ in 0..<8 { mix(UInt8(truncatingIfNeeded: code)); code >>= 8 }
            mix(0x1F)
            for byte in pair.value.utf8 { mix(byte) }
            mix(0x1E)
        }
        return String(hash, radix: 16)
    }
    private var pos: Int = 0
    private var tableStylesByHandle: [UInt32: TableStyleInfo] = [:]
    /// Dictionary entry name per object handle (definition naming).
    public private(set) var objectDictionaryNameByHandle: [UInt32: String] = [:]
    public var textCodec = DXFTextCodec()

    public init() {}

    /// Parse DXF file at path
    public func readFile(at path: String, mode: DXFPairParsingMode = .automatic) throws -> DXFReader {
        guard let data = FileManager.default.contents(atPath: path) else {
            throw ReaderError.fileNotFound("File not found: \(path)")
        }
        // Check binary
        if data.count >= 22,
           let sig = String(data: data.prefix(22), encoding: .ascii),
           sig.hasPrefix("AutoCAD Binary DXF") {
            throw ReaderError.unsupportedFormat("Binary DXF not supported. Use ASCII.")
        }
        return try readData(data, mode: mode)
    }

    /// Parse DXF from string content
    public func readString(_ content: String) throws -> DXFReader {
        try readData(Data(content.utf8))
    }

    /// Parse DXF from raw bytes — the entry point both `readFile` and `readString` funnel through.
    ///
    /// Pure-ASCII files never materialise a whole-file `String`: the group codes and values
    /// are scanned straight out of the byte buffer. Files containing non-ASCII bytes are
    /// tokenized byte-preservingly, with `$ACADVER`/`$DWGCODEPAGE` sniffed first so each
    /// value is decoded once by the version-aware codec — valid UTF-8 values cannot be
    /// poisoned by one unrelated code-page byte elsewhere in the file.
    public func readData(_ data: Data, mode: DXFPairParsingMode = .automatic) throws -> DXFReader {
        DXFProfile.reset("DXFReader.readData")
        let scannedPairs = mode == .legacyStrings ? nil : parsePairsFromBytes(data)
        if let scannedPairs {
            pairs = scannedPairs
        } else if mode == .legacyStrings {
            guard let content = String(data: data, encoding: .ascii)
                    ?? String(data: data, encoding: .utf8)
                    ?? String(data: data, encoding: .isoLatin1) else {
                throw ReaderError.invalidFormat("Cannot decode DXF file as ASCII.")
            }
            pairs = try parsePairs(content)
        } else {
            pairs = parsePairsPreservingBytes(data)
        }
        DXFProfile.mark("tokenize pairs")
        pos = 0
        try parseSections()
        DXFProfile.mark("parseSections")
        resolveTableStyles()
        resolveTableObjectGraphs()
        resolveImageReferences()
        resolveUnderlayReferences()
        resolveMlineStyles()
        DXFProfile.mark("resolve styles/graphs/images")
        DXFProfile.dump("DXFReader total")
        return self
    }

    // MARK: - Pair parsing

    /// Byte-level line terminators.
    ///
    /// The previous implementation split a `String` with `components(separatedBy: .newlines)`, which
    /// treats CRLF as one separator and also splits on VT (0x0B), FF (0x0C) and NEL (0x85). The byte
    /// scanner reproduces that set; the exotic multi-byte separators (U+2028/U+2029) that a UTF-8
    /// decode would also split on are treated as data, which is what a DXF value containing them
    /// actually means.
    @inline(__always)
    private static func isLineTerminator(_ byte: UInt8) -> Bool {
        byte == 0x0A || byte == 0x0D || byte == 0x0B || byte == 0x0C || byte == 0x85
    }

    /// Horizontal padding that the old `trimmingCharacters(in: .whitespacesAndNewlines)` removed.
    /// (Unicode spaces such as NBSP are no longer trimmed — documenting the difference rather than
    /// paying for a `CharacterSet` lookup per value.)
    @inline(__always)
    private static func isValuePadding(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09
    }

    @inline(__always)
    private static func parseInt(_ bytes: Span<UInt8>, _ start: Int, _ end: Int) -> Int? {
        var index = start
        while index < end, isValuePadding(bytes[index]) { index += 1 }
        guard index < end else { return nil }
        var negative = false
        if bytes[index] == 0x2D {
            negative = true
            index += 1
        } else if bytes[index] == 0x2B {
            index += 1
        }
        guard index < end else { return nil }
        var value = 0
        while index < end {
            let digit = bytes[index]
            guard digit >= 0x30, digit <= 0x39 else { return nil }
            value = value &* 10 &+ Int(digit - 0x30)
            index += 1
        }
        return negative ? -value : value
    }

    /// Legacy path, kept verbatim for files that are not pure ASCII (see `readData`).
    private func parsePairs(_ content: String) throws -> [(code: Int, value: String)] {
        var result: [(Int, String)] = []
        var lines: [String]

        // Handle line endings
        if content.contains("\r\n") {
            lines = content.components(separatedBy: "\r\n")
        } else {
            lines = content.components(separatedBy: .newlines)
        }

        var i = 0
        while i < lines.count {
            let codeStr = lines[i].trimmingCharacters(in: .whitespacesAndNewlines)
            i += 1
            if codeStr.isEmpty { continue }
            guard let code = Int32(codeStr).flatMap({ Int($0) }) else { continue }
            guard i < lines.count else { break }
            // Groups 1/3 carry significant leading/trailing spaces (see above).
            let value: String
            if code == 1 || code == 3 {
                value = lines[i]
            } else {
                value = lines[i].trimmingCharacters(in: .whitespacesAndNewlines)
            }
            i += 1
            result.append((code, value))
        }

        return result
    }

    /// Single-pass byte scanner. Returns `nil` when the file contains non-ASCII bytes and therefore
    /// has to go through the decoding path instead.
    private func parsePairsFromBytes(_ data: Data) -> [(code: Int, value: String)]? {
        var failure = false
        var result: [(code: Int, value: String)] = []

        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let baseAddress = raw.baseAddress, raw.count > 0 else { return }
            let bytes = Span<UInt8>(
                _unsafeStart: baseAddress.assumingMemoryBound(to: UInt8.self),
                count: raw.count)

            result.reserveCapacity(raw.count / 12)

            var index = 0
            while index < bytes.count {
                // --- group code line -----------------------------------------------------------------
                let codeStart = index
                while index < bytes.count, !Self.isLineTerminator(bytes[index]) {
                    if bytes[index] >= 0x80 { failure = true }
                    index += 1
                }
                let codeEnd = index
                if index < bytes.count, bytes[index] == 0x0D,
                   index + 1 < bytes.count, bytes[index + 1] == 0x0A {
                    index += 2
                } else if index < bytes.count {
                    index += 1            // exactly one terminator: blank lines stay blank lines
                }
                if failure { return }
                if codeStart == codeEnd { continue }
                guard let code = Self.parseInt(bytes, codeStart, codeEnd) else { continue }

                // --- value line ---------------------------------------------------------------------
                guard index < bytes.count else { break }
                let valueStart = index
                while index < bytes.count, !Self.isLineTerminator(bytes[index]) {
                    if bytes[index] >= 0x80 { failure = true }
                    index += 1
                }
                let valueEnd = index
                if index < bytes.count, bytes[index] == 0x0D,
                   index + 1 < bytes.count, bytes[index + 1] == 0x0A {
                    index += 2
                } else if index < bytes.count {
                    index += 1
                }
                if failure { return }

                // Groups 1/3 carry text content whose leading/trailing spaces
                // are significant (TEXT alignment and MTEXT chunk joins depend
                // on them - e.g. Vivienda Unifamiliar 2.dwg 37BFD aligns its
                // dash via a leading space). Trim padding on every other group.
                var trimmedStart = valueStart
                var trimmedEnd = valueEnd
                if code != 1 && code != 3 {
                    while trimmedStart < trimmedEnd, Self.isValuePadding(bytes[trimmedStart]) { trimmedStart += 1 }
                    while trimmedEnd > trimmedStart, Self.isValuePadding(bytes[trimmedEnd - 1]) { trimmedEnd -= 1 }
                }

                // Short DXF values stay in small-string storage, so this is cheap; keeping the
                // `(Int, String)` shape leaves the 24 `parseX` functions untouched.
                result.append((code, String(decoding: data[trimmedStart..<trimmedEnd], as: UTF8.self)))
            }
        }

        return failure ? nil : result
    }

    /// Byte-preserving tokenization for files containing non-ASCII bytes.
    ///
    /// Splits the file into `(code, valueBytes)` on CR/LF only — treating a raw
    /// `0x85`/VT/FF byte as a terminator would split inside UTF-8 sequences — then
    /// sniffs `$ACADVER`/`$DWGCODEPAGE` (either order) and decodes each value once
    /// via the version-aware codec, so one invalid UTF-8 byte cannot corrupt every
    /// other value as whole-file decoding does.
    private func parsePairsPreservingBytes(_ data: Data) -> [(code: Int, value: String)] {
        let bytesPairs = tokenizeValueBytes(data)
        let header = sniffHeader(from: bytesPairs)
        let codec = DXFTextCodec()
        codec.setVersion(header.version)
        codec.setCodePage(header.codePage)
        textCodec.setVersion(header.version)
        textCodec.setCodePage(header.codePage)
        return bytesPairs.map { pair in
            (pair.code, codec.decodeBytes(pair.value))
        }
    }

    private func tokenizeValueBytes(_ data: Data) -> [(code: Int, value: Data)] {
        var result: [(code: Int, value: Data)] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let baseAddress = raw.baseAddress, raw.count > 0 else { return }
            let bytes = Span<UInt8>(
                _unsafeStart: baseAddress.assumingMemoryBound(to: UInt8.self),
                count: raw.count)
            result.reserveCapacity(raw.count / 12)
            var index = 0
            while index < bytes.count {
                let codeStart = index
                while index < bytes.count, bytes[index] != 0x0A, bytes[index] != 0x0D {
                    index += 1
                }
                let codeEnd = index
                if index < bytes.count, bytes[index] == 0x0D,
                   index + 1 < bytes.count, bytes[index + 1] == 0x0A {
                    index += 2
                } else if index < bytes.count {
                    index += 1
                }
                if codeStart == codeEnd { continue }
                guard let code = Self.parseInt(bytes, codeStart, codeEnd) else { continue }
                guard index < bytes.count else { break }
                let valueStart = index
                while index < bytes.count, bytes[index] != 0x0A, bytes[index] != 0x0D {
                    index += 1
                }
                let valueEnd = index
                if index < bytes.count, bytes[index] == 0x0D,
                   index + 1 < bytes.count, bytes[index + 1] == 0x0A {
                    index += 2
                } else if index < bytes.count {
                    index += 1
                }
                var trimmedStart = valueStart
                var trimmedEnd = valueEnd
                if code != 1 && code != 3 {
                    while trimmedStart < trimmedEnd, Self.isValuePadding(bytes[trimmedStart]) { trimmedStart += 1 }
                    while trimmedEnd > trimmedStart, Self.isValuePadding(bytes[trimmedEnd - 1]) { trimmedEnd -= 1 }
                }
                result.append((code, data.subdata(in: trimmedStart..<trimmedEnd)))
            }
        }
        return result
    }

    private func sniffHeader(from bytesPairs: [(code: Int, value: Data)]) -> (version: DXFVersion, codePage: String) {
        var version: DXFVersion = .r2007
        var codePageValue: String? = nil
        var pendingHeaderName: String? = nil
        for pair in bytesPairs {
            if pair.code == 9 {
                let name = String(decoding: pair.value, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                pendingHeaderName = name
                continue
            }
            guard let headerName = pendingHeaderName else { continue }
            if pair.code == 1, headerName == "$ACADVER" {
                let raw = String(decoding: pair.value, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                version = DXFVersion(rawValue: raw) ?? .unknown
            } else if pair.code == 3, headerName == "$DWGCODEPAGE" {
                codePageValue = String(decoding: pair.value, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            // $ACADVER/$DWGCODEPAGE are single-pair values; the next group-code
            // pair is a different variable, so the pending name is spent.
            pendingHeaderName = nil
        }
        let codePage = codePageValue.map { DXFTextCodec().normalizeCodePage($0) } ?? "ANSI_1252"
        return (version, codePage)
    }

    // MARK: - Section parsing

    private func parseSections() throws {
        while pos < pairs.count {
            let (code, value) = pairs[pos]
            if code == 0 {
                if value == "EOF" { return }
                if value == "SECTION" {
                    pos += 1
                    try parseSectionBody()
                } else {
                    pos += 1
                }
            } else {
                pos += 1
            }
        }
    }

    private func parseSectionBody() throws {
        guard pos < pairs.count else { return }
        let (code, name) = pairs[pos]
        guard code == 2 else { return }
        pos += 1

        switch name {
        case "HEADER":    try parseHeader()
        case "CLASSES":   try parseClasses()
        case "TABLES":    try parseTables()
        case "BLOCKS":    try parseBlocks()
        case "ENTITIES":  try parseEntities()
        case "OBJECTS":   try parseObjects()
        case "ACDSDATA":  try parseRawACDSData()
        default:          try skipToEndsec()
        }
    }

    private func skipToEndsec() throws {
        while pos < pairs.count {
            let (c, v) = pairs[pos]; pos += 1
            if c == 0 && v == "ENDSEC" { return }
        }
    }

    private func parseRawACDSData() throws {
        rawACDSData.removeAll(keepingCapacity: true)
        while pos < pairs.count {
            let (code, value) = pairs[pos]
            if code == 0 && value == "ENDSEC" {
                pos += 1
                return
            }
            rawACDSData.append(DataTableRawDXFGroup(code: code, value: value))
            pos += 1
        }
    }

    private func preservedNativeEntity(at start: Int) -> DXFPreservedEntity? {
        guard let captured = rawRecord(at: start) else { return nil }
        let ownerValue = captured.record.groups.first(where: { $0.code == 330 })?.value
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let ownerHandle = UInt32(ownerValue, radix: 16)
        let ownerBlockName = ownerHandle.flatMap { handle in
            blockRecords.first(where: { $0.handle == handle })?.name
        } ?? "*Model_Space"
        return DXFPreservedEntity(
            record: captured.record,
            ownerBlockName: ownerBlockName)
    }

    private func rawRecord(at start: Int) -> (record: DXFRawRecord, next: Int)? {
        guard start < pairs.count, pairs[start].code == 0 else { return nil }
        let type = pairs[start].value
        var index = start + 1
        var groups: [DataTableRawDXFGroup] = []
        while index < pairs.count, pairs[index].code != 0 {
            groups.append(DataTableRawDXFGroup(
                code: pairs[index].code,
                value: pairs[index].value))
            index += 1
        }
        return (DXFRawRecord(type: type, groups: groups), index)
    }

    private func parseClasses() throws {
        while pos < pairs.count {
            let (code, value) = pairs[pos]
            if code == 0 && value == "ENDSEC" {
                pos += 1
                return
            }
            if code == 0, let captured = rawRecord(at: pos) {
                rawClasses.append(captured.record)
                pos = captured.next
            } else {
                pos += 1
            }
        }
    }

    // MARK: - HEADER

    private func parseHeader() throws {
        var currentVar: String?
        while pos < pairs.count {
            let (code, value) = pairs[pos]; pos += 1
            if code == 0 && value == "ENDSEC" { return }
            if code == 9 { currentVar = value; continue }
            guard let vn = currentVar else { continue }

            // Generic capture: store ALL header vars in dictionary
            let stored: Any
            switch code {
            case 1, 2, 3, 6, 7, 8: stored = decode(value)
            case 10, 20, 30:
                // Coordinate: group 10 starts, 20/30 fill components
                if code == 10 { header.headerVars["\(vn)_x"] = d(value) }
                else if code == 20 { header.headerVars["\(vn)_y"] = d(value) }
                else if code == 30 { header.headerVars["\(vn)_z"] = d(value) }
                stored = d(value)
            case 40, 41, 42, 43, 44, 45, 46, 47, 48, 49: stored = d(value)
            case 50, 51, 52, 53, 54, 55, 56, 57, 58: stored = d(value)
            case 60, 61, 62, 63, 64, 65, 66, 67, 68, 69: stored = i(value)
            case 70, 71, 72, 73, 74, 75, 76, 77, 78, 79: stored = i(value)
            case 90, 91, 92, 93, 94, 95, 96, 97, 98, 99: stored = i(value)
            case 140, 141, 142, 143, 144, 145, 146, 147, 148, 149: stored = d(value)
            case 170, 171, 172, 173, 174, 175, 176, 177, 178, 179: stored = i(value)
            case 210: stored = d(value); header.headerVars["\(vn)_x"] = stored
            case 220: stored = d(value); header.headerVars["\(vn)_y"] = stored
            case 230: stored = d(value); header.headerVars["\(vn)_z"] = stored
            case 280, 281, 282, 283, 284, 285, 286, 287, 288, 289: stored = i(value)
            case 290, 291, 292, 293, 294, 295, 296, 297, 298, 299: stored = i(value)
            case 370, 371, 372, 373, 374, 375, 376, 377, 378, 379: stored = i(value)
            case 380, 381, 382, 383, 384, 385, 386, 387, 388, 389: stored = i(value)
            default: stored = value
            }
            header.headerVars[vn] = stored

            // Special handling for known critical vars
            switch vn {
            case "$ACADVER":      versionRaw = value; version = DXFVersion(rawValue: value) ?? .unknown; header.acadVer = value; textCodec.setVersion(version)
            case "$DWGCODEPAGE":  header.codePage = value; textCodec.setCodePage(value)
            case "$INSBASE":
                if code == 10 { header.insBase.x = d(value) }
                else if code == 20 { header.insBase.y = d(value) }
                else if code == 30 { header.insBase.z = d(value) }
            case "$EXTMIN":
                if code == 10 { header.extMin.x = d(value) }
                else if code == 20 { header.extMin.y = d(value) }
                else if code == 30 { header.extMin.z = d(value) }
            case "$EXTMAX":
                if code == 10 { header.extMax.x = d(value) }
                else if code == 20 { header.extMax.y = d(value) }
                else if code == 30 { header.extMax.z = d(value) }
            case "$CLAYER":        if code == 8 { header.currentLayer = decode(value) }
            case "$TEXTSIZE":      if code == 40 { header.textSize = d(value) }
            case "$LTSCALE":       if code == 40 { header.ltScale = d(value) }
            case "$CELTSCALE":     if code == 40 { header.celScale = d(value) }
            case "$CECOLOR":       if code == 62 { header.currentColor = i32(value) }
            case "$CELTYPE":       if code == 6 { header.currentLinetype = decode(value) }
            case "$LUNITS":        if code == 70 { header.lUnits = i(value) }
            case "$LUPREC":        if code == 70 { header.luPrec = i(value) }
            case "$INSUNITS":      if code == 70 { header.insUnits = i(value) }
            case "$MEASUREMENT":   if code == 70 { header.measurement = i(value) }
            default: break
            }
        }
    }

    // MARK: - TABLES

    private func parseTables() throws {
        while pos < pairs.count {
            let (code, value) = pairs[pos]
            if code == 0 && value == "ENDSEC" { pos += 1; return }
            guard code == 0 && value == "TABLE" else { pos += 1; continue }

            let tableStart = pos
            pos += 1
            var tableType = ""
            while pos < pairs.count {
                let (c, v) = pairs[pos]
                if c == 2 { tableType = v.uppercased() }
                if c == 0 { break }
                pos += 1
            }
            if let captured = rawRecord(at: tableStart) {
                rawTables.append(captured.record)
            }

            while pos < pairs.count {
                let (c, v) = pairs[pos]
                if c == 0 && v == "ENDSEC" { return }
                if c == 0 && v == "ENDTAB" { pos += 1; break }
                if c != 0 { pos += 1; continue }

                if let captured = rawRecord(at: pos) {
                    rawTables.append(captured.record)
                }

                switch tableType {
                case "LAYER":        tryParse { try parseLayer(at: pos) }
                case "LTYPE":        tryParse { try parseLType(at: pos) }
                case "DIMSTYLE":     tryParse { try parseDimstyle(at: pos) }
                case "STYLE":        tryParse { try parseStyle(at: pos) }
                case "VPORT":        tryParse { try parseVport(at: pos) }
                case "VIEW":         tryParse { try parseView(at: pos) }
                case "APPID":        tryParse { try parseAppId(at: pos) }
                case "BLOCK_RECORD": tryParse { try parseBlockRecord(at: pos) }
                case "IMAGEDEF":     tryParse { try parseImageDef(at: pos) }
                default:
                    if let captured = rawRecord(at: pos) {
                        pos = captured.next
                    } else {
                        pos += 1
                    }
                }
            }
        }
    }

    private func tryParse(_ closure: () throws -> Void) {
        do { try closure() } catch {}
    }

    // MARK: - Entity parsing (single method: reads from position, returns entity)

    /// Parse entity starting at given position. pos is index of the 0/EntityType pair.
    /// Returns entity or nil. Advances pos past entity properties (to next 0 pair).
    private func parseEntity(at startPos: inout Int) throws -> DXFEntity? {
        guard startPos < pairs.count else { return nil }
        let entityStart = startPos
        let (code, typeName) = pairs[startPos]
        guard code == 0 else { return nil }

        // Read all pairs until next 0. MTEXT can contain a 101/Embedded Object
        // payload with opaque group codes that look like normal MTEXT placement
        // fields; ignore that payload so later 10/20/40 codes do not overwrite
        // the real insertion point or text height.
        let __ptCollect = DXFProfile.tic()
        // One array, built in order: the entity type first, then its pairs. The previous shape built
        // `props` and then copied the whole thing into `allPairs` with an insert-at-0 shift — two
        // allocations and an O(n) memmove per entity, for 75,942 entities.
        var allPairs: [(Int, String)] = []
        allPairs.reserveCapacity(24)
        allPairs.append((0, typeName))
        let isMTEXT = (typeName == "MTEXT")   // hoisted: this was a String compare per pair
        var idx = startPos + 1
        var skippingEmbeddedMTextObject = false
        var embeddedCol70: Int? = nil
        var embeddedCol71: Int? = nil
        var embeddedCol72: Int? = nil
        while idx < pairs.count {
            let (c, v) = pairs[idx]
            if c == 0 { break }
            if isMTEXT, c == 101, v.uppercased() == "EMBEDDED OBJECT" {
                skippingEmbeddedMTextObject = true
                idx += 1
                continue
            }
            if skippingEmbeddedMTextObject {
                // Capture only the columns alignment marker; the rest of the
                // embedded payload must not overwrite placement fields.
                if c == 70, embeddedCol70 == nil { embeddedCol70 = i(v) }
                else if c == 71, embeddedCol71 == nil { embeddedCol71 = i(v) }
                else if c == 72, embeddedCol72 == nil { embeddedCol72 = i(v) }
            } else {
                allPairs.append((c, v))
            }
            idx += 1
        }
        startPos = idx  // advance to next 0
        DXFProfile.toc(__ptCollect, "    parseEntity: collect pairs")

        switch typeName {
        case "POINT":    return parsePoint(allPairs)
        case "LINE":     return parseLine(allPairs)
        case "CIRCLE":   return parseCircle(allPairs)
        case "ARC":      return parseArc(allPairs)
        case "ELLIPSE":  return parseEllipse(allPairs)
        case "LWPOLYLINE": return parseLWPolyline(allPairs)
        case "POLYLINE":
            var polylinePos = entityStart
            let polyline = try parsePolylineEntity(at: &polylinePos)
            startPos = polylinePos
            return polyline
        case "VERTEX":   return nil  // handled by POLYLINE context
        case "SEQEND":   return nil
        case "SPLINE":   return parseSpline(allPairs)
        case "TEXT":     return parseText(allPairs)
        case "MTEXT":
            let mtext = parseMText(allPairs)
            mtext.columnType = embeddedCol70 ?? 0
            mtext.columnFlow = embeddedCol71 ?? 0
            mtext.columnAlign = embeddedCol72 ?? 0
            return mtext
        case "ATTDEF":   return parseText(allPairs, entityType: .aTTDEF)
        case "ATTRIB":   return parseText(allPairs, entityType: .aTTRIB)
        case "INSERT":   return parseInsert(allPairs)
        case "SOLID":    return parseSolid(allPairs)
        case "TRACE":    return parseTrace(allPairs)
        case "3DFACE":   return parse3DFace(allPairs)
        case "HATCH":    return parseHatch(allPairs)
        case "XLINE":    return parseXLine(allPairs)
        case "RAY":      return parseRay(allPairs)
        case "REGION":   return parseRegion(allPairs)
        case "DIMENSION": return parseDimension(allPairs)
        case "LEADER":   return parseLeader(allPairs)
        case "MULTILEADER", "MLEADER": return parseMLeader(allPairs)
        case "MLINE":    return parseMline(allPairs)
        case "IMAGE":    return parseImage(allPairs)
        case "PDFUNDERLAY": return parseUnderlay(allPairs, eType: .pDFUNDERLAY)
        case "DWFUNDERLAY": return parseUnderlay(allPairs, eType: .dWFUNDERLAY)
        case "DGNUNDERLAY": return parseUnderlay(allPairs, eType: .dGNUNDERLAY)
        case "VIEWPORT": return parseViewport(allPairs)
        case "ACAD_TABLE", "TABLE": return parseTable(allPairs)
        default: return DXFEntity(eType: .uNKNOWN)
        }
    }

    private func collectInsertAttributes(_ insert: DXFInsertEntity) throws {
        let nextIsAttribute = pos < pairs.count
            && pairs[pos].0 == 0
            && pairs[pos].1.uppercased() == "ATTRIB"
        guard insert.attributesFollow || nextIsAttribute else { return }

        while pos < pairs.count {
            let (code, typeName) = pairs[pos]
            guard code == 0 else {
                pos += 1
                continue
            }

            switch typeName.uppercased() {
            case "ATTRIB":
                if let attribute = try parseEntity(at: &pos) as? DXFTextEntity {
                    insert.attributes.append(attribute)
                }
            case "SEQEND":
                _ = try parseEntity(at: &pos)
                return
            default:
                return
            }
        }
    }

    /// Parse all entities (ENTITIES section or block content)
    private func parseEntities() throws {
        while pos < pairs.count {
            let (c, v) = pairs[pos]
            if c == 0 && v == "ENDSEC" { pos += 1; return }
            if c == 0 && v == "ENDBLK" { return }
            if c == 0 {
                let preserved = v.caseInsensitiveCompare("ACAD_TABLE") == .orderedSame
                    ? preservedNativeEntity(at: pos)
                    : nil
                if let preserved { rawNativeEntities.append(preserved) }
                if let entity = try parseEntity(at: &pos) {
                    if let insert = entity as? DXFInsertEntity {
                        try collectInsertAttributes(insert)
                    }
                    entities.append(entity)
                }
            } else {
                pos += 1
            }
        }
    }

    /// Better approach: collect all entities via direct pair scanning
}

// MARK: - Static entity parsers (take all pairs including type)

// I need to provide the entity parsing logic. Let me use extension methods
// on the DXFReader class that take [(Int, String)] arrays.

// MARK: - Entity Parsers

extension DXFReader {

    func parseRegion(_ pairs: [(Int, String)]) -> DXFRegionEntity {
        let e = DXFRegionEntity()
        applyCommon(pairs, to: e)
        // AcDbModelerGeometry: group 70 is the modeler format version,
        // groups 1 and 3 carry the opaque SAT text lines in file order.
        // Kept verbatim for passthrough; never interpreted here.
        for (code, value) in pairs {
            switch code {
            case 70:
                e.acisVersion = i(value)
            case 1, 3:
                e.acisLines.append((code: code, text: value))
            default:
                break
            }
        }
        return e
    }

    func parsePoint(_ pairs: [(Int, String)]) -> DXFPointEntity {
        let e = DXFPointEntity()
        applyCommon(pairs, to: e)
        for (c, v) in pairs {
            switch c {
            case 10: e.basePoint.x = d(v)
            case 20: e.basePoint.y = d(v)
            case 30: e.basePoint.z = d(v)
            case 39: e.thickness_p = d(v)
            default: break
            }
        }
        return e
    }

    func parseLine(_ pairs: [(Int, String)]) -> DXFLineEntity {
        let e = DXFLineEntity()
        applyCommon(pairs, to: e)
        for (c, v) in pairs {
            switch c {
            case 10: e.basePoint.x = d(v)
            case 20: e.basePoint.y = d(v)
            case 30: e.basePoint.z = d(v)
            case 11: e.secPoint.x = d(v)
            case 21: e.secPoint.y = d(v)
            case 31: e.secPoint.z = d(v)
            case 39: e.thickness_p = d(v)
            default: break
            }
        }
        return e
    }

    func parseCircle(_ pairs: [(Int, String)]) -> DXFCircleEntity {
        let e = DXFCircleEntity()
        applyCommon(pairs, to: e)
        for (c, v) in pairs {
            switch c {
            case 10: e.basePoint.x = d(v)
            case 20: e.basePoint.y = d(v)
            case 30: e.basePoint.z = d(v)
            case 40: e.radius = d(v)
            case 39: e.thickness_p = d(v)
            default: break
            }
        }
        return e
    }

    func parseArc(_ pairs: [(Int, String)]) -> DXFArcEntity {
        let e = DXFArcEntity()
        applyCommon(pairs, to: e)
        for (c, v) in pairs {
            switch c {
            case 10: e.basePoint.x = d(v)
            case 20: e.basePoint.y = d(v)
            case 30: e.basePoint.z = d(v)
            case 40: e.radius = d(v)
            case 50: e.startAngle = d(v) * .pi / 180.0  // DXF stores degrees
            case 51: e.endAngle = d(v) * .pi / 180.0      // convert to radians
            case 39: e.thickness_p = d(v)
            default: break
            }
        }
        return e
    }

    func parseEllipse(_ pairs: [(Int, String)]) -> DXFEllipseEntity {
        let e = DXFEllipseEntity()
        applyCommon(pairs, to: e)
        for (c, v) in pairs {
            switch c {
            case 10: e.basePoint.x = d(v)
            case 20: e.basePoint.y = d(v)
            case 30: e.basePoint.z = d(v)
            case 11: e.secPoint.x = d(v)  // major axis endpoint offset
            case 21: e.secPoint.y = d(v)
            case 31: e.secPoint.z = d(v)
            case 40: e.ratio = d(v)
            case 41: e.startParam = d(v)  // already in radians
            case 42: e.endParam = d(v)    // already in radians
            case 73: e.isCCW = i(v)
            default: break
            }
        }
        return e
    }

    func parseLWPolyline(_ pairs: [(Int, String)]) -> DXFLWPolylineEntity {
        let __ptLw = DXFProfile.tic()
        defer { DXFProfile.toc(__ptLw, "    parseLWPolyline body") }
        let e = DXFLWPolylineEntity()
        applyCommon(pairs, to: e)

        // Vertices are assembled in a local array and handed to the entity once.
        //
        // The previous shape appended a fresh vertex on every code 10 and then located it again for
        // each of 20/40/41/42 via `e.vertices.last?.…` — four optional-chained writes through a class
        // property per vertex, plus array growth. Reserving from the number of code-10 pairs removes
        // the regrowth, and a local `current` removes the re-lookup. Measured at 3.59 us per polyline
        // over 75,939 entities (~78% of parseSections on the 23 MB reference drawing).
        var vertexCapacity = 0
        for (c, _) in pairs where c == 10 { vertexCapacity += 1 }
        var vertices: [DXFVertex2D] = []
        vertices.reserveCapacity(vertexCapacity)
        var current: DXFVertex2D?

        for (c, v) in pairs {
            switch c {
            case 38: e.elevation = d(v)
            case 39: e.thickness_p = d(v)
            case 43: e.width = d(v)
            case 70: e.flags = i(v)
            case 90: e.vertexCount = i(v)
            case 10:
                if let pending = current { vertices.append(pending) }
                // `DXFVertex2D` is a class, so the binding itself is never mutated.
                let fresh = DXFVertex2D()
                fresh.x = d(v)
                current = fresh
            case 20: current?.y = d(v)
            case 40: current?.startWidth = d(v)
            case 41: current?.endWidth = d(v)
            case 42: current?.bulge = d(v)
            case 210: e.extPoint.x = d(v)
            case 220: e.extPoint.y = d(v)
            case 230: e.extPoint.z = d(v)
            default: break
            }
        }
        if let pending = current { vertices.append(pending) }
        e.vertices = vertices
        return e
    }

    func parsePolylineHeader(_ pairs: [(Int, String)]) -> DXFPolylineEntity {
        let e = DXFPolylineEntity()
        applyCommon(pairs, to: e)
        for (c, v) in pairs {
            switch c {
            case 10: e.basePoint.x = d(v)
            case 20: e.basePoint.y = d(v)
            case 30: e.basePoint.z = d(v)
            case 40: e.defStartWidth = d(v)
            case 41: e.defEndWidth = d(v)
            case 70: e.flags = i(v)
            case 71: e.vertexCount = i(v)
            case 72: e.faceCount = i(v)
            case 73: e.smoothM = i(v)
            case 74: e.smoothN = i(v)
            case 75: e.curveType = i(v)
            default: break
            }
        }
        return e
    }


    func parsePolylineEntity(at startPos: inout Int) throws -> DXFPolylineEntity? {
        guard startPos < pairs.count, pairs[startPos].code == 0, pairs[startPos].value == "POLYLINE" else {
            return nil
        }

        var headerPairs: [(Int, String)] = [(0, "POLYLINE")]
        var idx = startPos + 1
        while idx < pairs.count {
            let (c, v) = pairs[idx]
            if c == 0 { break }
            headerPairs.append((c, v))
            idx += 1
        }

        let polyline = parsePolylineHeader(headerPairs)

        while idx < pairs.count {
            let (c, v) = pairs[idx]
            guard c == 0 else { idx += 1; continue }

            if v == "VERTEX" {
                var vertexPairs: [(Int, String)] = [(0, "VERTEX")]
                idx += 1
                while idx < pairs.count {
                    let (vc, vv) = pairs[idx]
                    if vc == 0 { break }
                    vertexPairs.append((vc, vv))
                    idx += 1
                }
                polyline.vertices.append(parseVertex(vertexPairs))
                continue
            }

            if v == "SEQEND" {
                idx += 1
                while idx < pairs.count, pairs[idx].code != 0 { idx += 1 }
                break
            }

            break
        }

        polyline.vertexCount = polyline.vertices.count
        startPos = idx
        return polyline
    }

    func parseVertex(_ pairs: [(Int, String)]) -> DXFVertexEntity {
        let e = DXFVertexEntity()
        applyCommon(pairs, to: e)
        for (c, v) in pairs {
            switch c {
            case 10: e.basePoint.x = d(v)
            case 20: e.basePoint.y = d(v)
            case 30: e.basePoint.z = d(v)
            case 40: e.startWidth = d(v)
            case 41: e.endWidth = d(v)
            case 42: e.bulge = d(v)
            case 50: e.tangentDir = d(v) * .pi / 180.0
            case 70: e.flags = i(v)
            case 71: e.vIndex1 = i(v)
            case 72: e.vIndex2 = i(v)
            case 73: e.vIndex3 = i(v)
            case 74: e.vIndex4 = i(v)
            case 91: e.identifier = i(v)
            default: break
            }
        }
        return e
    }

    func parseSpline(_ pairs: [(Int, String)]) -> DXFSplineEntity {
        let e = DXFSplineEntity()
        applyCommon(pairs, to: e)
        for (c, v) in pairs {
            switch c {
            case 10: e.controlPoints.append(Vector3(x: d(v), y: 0, z: 0))
            case 20: if !e.controlPoints.isEmpty { e.controlPoints[e.controlPoints.count-1].y = d(v) }
            case 30: if !e.controlPoints.isEmpty { e.controlPoints[e.controlPoints.count-1].z = d(v) }
            case 11: e.fitPoints.append(Vector3(x: d(v), y: 0, z: 0))
            case 21: if !e.fitPoints.isEmpty { e.fitPoints[e.fitPoints.count-1].y = d(v) }
            case 31: if !e.fitPoints.isEmpty { e.fitPoints[e.fitPoints.count-1].z = d(v) }
            case 12: e.tgStart.x = d(v)
            case 22: e.tgStart.y = d(v)
            case 32: e.tgStart.z = d(v)
            case 13: e.tgEnd.x = d(v)
            case 23: e.tgEnd.y = d(v)
            case 33: e.tgEnd.z = d(v)
            case 40: e.knots.append(d(v))
            case 41: e.weights.append(d(v))
            case 42: e.tolKnot = d(v)
            case 43: e.tolControl = d(v)
            case 44: e.tolFit = d(v)
            case 70: e.flags = i(v)
            case 71: e.degree = i(v)
            case 72: e.nKnots = i32(v)
            case 73: e.nControl = i32(v)
            case 74: e.nFit = i32(v)
            case 210: e.normalVec.x = d(v)
            case 220: e.normalVec.y = d(v)
            case 230: e.normalVec.z = d(v)
            default: break
            }
        }
        return e
    }

    func parseText(
        _ pairs: [(Int, String)],
        entityType: DXFEType = .tEXT
    ) -> DXFTextEntity {
        let e = DXFTextEntity(eType: entityType)
        let isAttribute = entityType == .aTTRIB
        let isAttributeDefinition = entityType == .aTTDEF
        e.isAttribute = isAttribute
        e.isAttributeDefinition = isAttributeDefinition
        applyCommon(pairs, to: e)
        // Some writers (ODA File Converter) repeat AcDbText placement
        // groups (71/72/11, with 72 = 0) inside the
        // AcDbAttribute/AcDbAttributeDefinition subclass of an
        // ATTDEF/ATTRIB. Those duplicates belong to a different
        // subclass record and must not clobber the justification and
        // alignment point already read from AcDbText, or centered
        // attributes collapse to left-aligned at the insertion point.
        // Writers that skip the AcDbText marker entirely (including
        // Zephyr's own) put the only placement groups after the
        // attribute marker, so suppression applies only once an
        // AcDbText subclass was actually seen.
        var sawTextSubclass = false
        var inAttributeSubclass = false
        for (c, v) in pairs {
            if c == 100 {
                let marker = v.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                if marker == "ACDBTEXT" {
                    sawTextSubclass = true
                } else if marker == "ACDBATTRIBUTE" || marker == "ACDBATTRIBUTEDEFINITION" {
                    inAttributeSubclass = true
                }
                continue
            }
            let suppressTextCodes = sawTextSubclass && inAttributeSubclass
            switch c {
            case 1 where !suppressTextCodes:
                e.text = decode(v)
            case 2 where isAttribute || isAttributeDefinition:
                e.attributeTag = decode(v)
            case 3 where isAttributeDefinition:
                e.attributePrompt = decode(v)
            case 7 where !suppressTextCodes:
                e.style = decode(v)
            case 10 where !suppressTextCodes: e.basePoint.x = d(v)
            case 20 where !suppressTextCodes: e.basePoint.y = d(v)
            case 30 where !suppressTextCodes: e.basePoint.z = d(v)
            case 11 where !suppressTextCodes: e.secPoint.x = d(v)
            case 21 where !suppressTextCodes: e.secPoint.y = d(v)
            case 31 where !suppressTextCodes: e.secPoint.z = d(v)
            case 40 where !suppressTextCodes:
                e.height = d(v)
                e.hasExplicitHeight = true
            case 41 where !suppressTextCodes:
                e.widthScale = d(v)
                e.hasExplicitWidthScale = true
            case 50 where !suppressTextCodes:
                e.angle_p = d(v)  // degrees
            case 51 where !suppressTextCodes:
                e.oblique = d(v)  // degrees
                e.hasExplicitOblique = true
            case 70 where isAttribute || isAttributeDefinition:
                e.attributeFlags = i(v)
            case 71 where !suppressTextCodes:
                e.textGen = i(v)
            case 72 where !suppressTextCodes:
                e.alignH = i(v)
            case 73 where !isAttribute && !isAttributeDefinition && !suppressTextCodes:
                e.alignV = i(v)
            case 74 where isAttribute || isAttributeDefinition:
                e.alignV = i(v)
            default: break
            }
        }
        return e
    }

    func parseMText(_ pairs: [(Int, String)]) -> DXFMTextEntity {
        let e = DXFMTextEntity()
        applyCommon(pairs, to: e)
        var explicitAngleOrder = -1
        var directionOrder = -1
        for (pairIndex, pair) in pairs.enumerated() {
            let (c, v) = pair
            switch c {
            case 1, 3: e.text += decode(v)
            case 7:   e.style = decode(v)
            case 10:  e.basePoint.x = d(v)
            case 20:  e.basePoint.y = d(v)
            case 30:  e.basePoint.z = d(v)
            case 11:
                e.secPoint.x = d(v)  // X axis direction
                directionOrder = pairIndex
            case 21:
                e.secPoint.y = d(v)
                directionOrder = pairIndex
            case 31:
                e.secPoint.z = d(v)
                directionOrder = pairIndex
            case 40:
                e.height = d(v)
                e.hasExplicitHeight = true
            case 41:
                e.widthScale = d(v)  // reference rectangle width
                e.hasExplicitWidthScale = true
            case 44:  e.interlin = d(v)    // line spacing
            case 45:  e.backgroundScale = d(v)
            case 50:
                e.angle_p = d(v)     // rotation in degrees
                explicitAngleOrder = pairIndex
            case 63:  e.backgroundColor = i(v)
            case 71:  e.textGen = i(v)     // attachment point
            case 72:  e.direction = i(v)     // drawing direction (1/3/5)
            case 73:  e.lineSpacingStyle = i(v)
            case 90:  e.backgroundFillFlags = i(v)
            case 421: e.backgroundColor24 = i(v)
            case 441: e.backgroundTransparency = i(v)
            default: break
            }
        }

        if directionOrder > explicitAngleOrder {
            let dx = e.secPoint.x
            let dy = e.secPoint.y
            if abs(dx) > 1e-12 || abs(dy) > 1e-12 {
                e.angle_p = atan2(dy, dx) * 180.0 / .pi
            }
        }

        switch e.textGen {
        case 1, 4, 7: e.alignH = 0
        case 2, 5, 8: e.alignH = 1
        case 3, 6, 9: e.alignH = 2
        default: e.alignH = 0
        }

        switch e.textGen {
        case 1...3: e.alignV = 3
        case 4...6: e.alignV = 2
        case 7...9: e.alignV = 1
        default: e.alignV = 3
        }

        return e
    }

    func parseInsert(_ pairs: [(Int, String)]) -> DXFInsertEntity {
        let e = DXFInsertEntity()
        applyCommon(pairs, to: e)
        for (c, v) in pairs {
            switch c {
            case 2:   e.name = decode(v)
            case 66:  e.attributesFollow = i(v) != 0
            case 10:  e.basePoint.x = d(v)
            case 20:  e.basePoint.y = d(v)
            case 30:  e.basePoint.z = d(v)
            case 41:  e.xScale = d(v)
            case 42:  e.yScale = d(v)
            case 43:  e.zScale = d(v)
            case 50:  e.angle = d(v) * .pi / 180.0  // degrees to radians
            case 70:  e.colCount = i(v)
            case 71:  e.rowCount = i(v)
            case 44:  e.colSpace = d(v)
            case 45:  e.rowSpace = d(v)
            default: break
            }
        }
        return e
    }

    func parseSolid(_ pairs: [(Int, String)]) -> DXFSolidEntity {
        let e = DXFSolidEntity()
        applyCommon(pairs, to: e)
        for (c, v) in pairs {
            switch c {
            case 10: e.basePoint.x = d(v)
            case 20: e.basePoint.y = d(v)
            case 30: e.basePoint.z = d(v)
            case 11: e.secPoint.x = d(v)
            case 21: e.secPoint.y = d(v)
            case 31: e.secPoint.z = d(v)
            case 12: e.thirdPoint.x = d(v)
            case 22: e.thirdPoint.y = d(v)
            case 32: e.thirdPoint.z = d(v)
            case 13: e.fourPoint.x = d(v)
            case 23: e.fourPoint.y = d(v)
            case 33: e.fourPoint.z = d(v)
            default: break
            }
        }
        return e
    }

    func parseTrace(_ pairs: [(Int, String)]) -> DXFTraceEntity {
        let e = DXFTraceEntity()
        applyCommon(pairs, to: e)
        for (c, v) in pairs {
            switch c {
            case 10: e.basePoint.x = d(v)
            case 20: e.basePoint.y = d(v)
            case 30: e.basePoint.z = d(v)
            case 11: e.secPoint.x = d(v)
            case 21: e.secPoint.y = d(v)
            case 31: e.secPoint.z = d(v)
            case 12: e.thirdPoint.x = d(v)
            case 22: e.thirdPoint.y = d(v)
            case 32: e.thirdPoint.z = d(v)
            case 13: e.fourPoint.x = d(v)
            case 23: e.fourPoint.y = d(v)
            case 33: e.fourPoint.z = d(v)
            default: break
            }
        }
        return e
    }

    func parse3DFace(_ pairs: [(Int, String)]) -> DXF3DFaceEntity {
        let e = DXF3DFaceEntity()
        applyCommon(pairs, to: e)
        for (c, v) in pairs {
            switch c {
            case 10: e.basePoint.x = d(v)
            case 20: e.basePoint.y = d(v)
            case 30: e.basePoint.z = d(v)
            case 11: e.secPoint.x = d(v)
            case 21: e.secPoint.y = d(v)
            case 31: e.secPoint.z = d(v)
            case 12: e.thirdPoint.x = d(v)
            case 22: e.thirdPoint.y = d(v)
            case 32: e.thirdPoint.z = d(v)
            case 13: e.fourPoint.x = d(v)
            case 23: e.fourPoint.y = d(v)
            case 33: e.fourPoint.z = d(v)
            case 70: e.invisibleFlag = i(v)
            default: break
            }
        }
        return e
    }

    func parseXLine(_ pairs: [(Int, String)]) -> DXFXLineEntity {
        let e = DXFXLineEntity()
        applyCommon(pairs, to: e)
        for (c, v) in pairs {
            switch c {
            case 10: e.basePoint.x = d(v)
            case 20: e.basePoint.y = d(v)
            case 30: e.basePoint.z = d(v)
            case 11: e.secPoint.x = d(v)
            case 21: e.secPoint.y = d(v)
            case 31: e.secPoint.z = d(v)
            default: break
            }
        }
        return e
    }

    func parseRay(_ pairs: [(Int, String)]) -> DXFRayEntity {
        let e = DXFRayEntity()
        applyCommon(pairs, to: e)
        for (c, v) in pairs {
            switch c {
            case 10: e.basePoint.x = d(v)
            case 20: e.basePoint.y = d(v)
            case 30: e.basePoint.z = d(v)
            case 11: e.secPoint.x = d(v)
            case 21: e.secPoint.y = d(v)
            case 31: e.secPoint.z = d(v)
            default: break
            }
        }
        return e
    }

    func parseMline(_ pairs: [(Int, String)]) -> DXFMlineEntity {
        let e = DXFMlineEntity()
        applyCommon(pairs, to: e)
        var inAppData = false
        var currentVertex: DXFMlineVertex?
        var currentElement: DXFMlineElementSegment?

        func flushElement() {
            guard let element = currentElement else { return }
            currentVertex?.elements.append(element)
            currentElement = nil
        }

        func flushVertex() {
            flushElement()
            guard let vertex = currentVertex else { return }
            e.vertices.append(vertex)
            currentVertex = nil
        }

        for (c, v) in pairs {
            if c == 1001 { break }
            if c == 102 {
                let t = v.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("{") {
                    inAppData = true
                } else if t == "}" {
                    inAppData = false
                }
                continue
            }
            if inAppData { continue }

            switch c {
            case 2:   e.styleName = decode(v)
            case 340: e.styleHandle = parseHandle(v)
            case 40:  e.scale = d(v)
            case 70:  e.justification = i(v)
            case 71:  e.flags = i(v)
            case 72:
                e.vertexCount = max(0, i(v))
                e.vertices.reserveCapacity(e.vertexCount)
            case 73:
                e.elementCount = max(0, i(v))
            case 10:  e.basePoint.x = d(v)
            case 20:  e.basePoint.y = d(v)
            case 30:  e.basePoint.z = d(v)
            case 11:
                flushVertex()
                var vertex = DXFMlineVertex(position: Vector3(x: d(v), y: 0, z: 0))
                if e.elementCount > 0 {
                    vertex.elements.reserveCapacity(e.elementCount)
                }
                currentVertex = vertex
            case 21:  currentVertex?.position.y = d(v)
            case 31:  currentVertex?.position.z = d(v)
            case 12:  currentVertex?.direction.x = d(v)
            case 22:  currentVertex?.direction.y = d(v)
            case 32:  currentVertex?.direction.z = d(v)
            case 13:  currentVertex?.miter.x = d(v)
            case 23:  currentVertex?.miter.y = d(v)
            case 33:  currentVertex?.miter.z = d(v)
            case 74:
                flushElement()
                var seg = DXFMlineElementSegment()
                seg.params.reserveCapacity(max(0, i(v)))
                currentElement = seg
            case 41:
                currentElement?.params.append(d(v))
            case 75:
                let count = max(0, i(v))
                if count > 0 {
                    currentElement?.areaFillParams.reserveCapacity(count)
                }
            case 42:
                currentElement?.areaFillParams.append(d(v))
            default:
                break
            }
        }
        flushVertex()
        if e.vertexCount == 0 {
            e.vertexCount = e.vertices.count
        }
        return e
    }

    func parseDimension(_ pairs: [(Int, String)]) -> DXFDimensionEntity {
        let e = DXFDimensionEntity()
        applyCommon(pairs, to: e)
        for (c, v) in pairs {
            switch c {
            case 1:   e.text = v
            case 2:   e.name = v
            case 3:   e.style = v
            case 10:  e.defPoint.x = d(v)
            case 20:  e.defPoint.y = d(v)
            case 30:  e.defPoint.z = d(v)
            case 11:  e.textPoint.x = d(v)
            case 21:  e.textPoint.y = d(v)
            case 31:  e.textPoint.z = d(v)
            case 12:  e.clonePoint.x = d(v)
            case 22:  e.clonePoint.y = d(v)
            case 32:  e.clonePoint.z = d(v)
            case 13:  e.def1.x = d(v)
            case 23:  e.def1.y = d(v)
            case 33:  e.def1.z = d(v)
            case 14:  e.def2.x = d(v)
            case 24:  e.def2.y = d(v)
            case 34:  e.def2.z = d(v)
            case 15:  e.circlePoint.x = d(v)
            case 25:  e.circlePoint.y = d(v)
            case 35:  e.circlePoint.z = d(v)
            case 16:  e.arcPoint.x = d(v)
            case 26:  e.arcPoint.y = d(v)
            case 36:  e.arcPoint.z = d(v)
            case 40:  e.length = d(v)
            case 41:  e.lineFactor = d(v)
            case 42:  e.measurement = d(v)
            case 50:  e.angle_p = d(v)
            case 52:  e.oblique = d(v)
            case 53:
                e.rot = d(v)
                e.hasTextRotation = true
            case 70:  e.type = i(v)
            case 71:  e.align = i(v)
            case 72:  e.lineStyle = i(v)
            case 210: e.extPoint.x = d(v)
            case 220: e.extPoint.y = d(v)
            case 230: e.extPoint.z = d(v)
            default: break
            }
        }
        return e
    }

    func parseHatch(_ pairs: [(Int, String)]) -> DXFHatchEntity {
        let e = DXFHatchEntity()
        applyCommon(pairs, to: e)
        if let start = pairs.firstIndex(where: {
            $0.0 == 100 && $0.1.caseInsensitiveCompare("AcDbHatch") == .orderedSame
        }) {
            let end = pairs[start...].firstIndex(where: { $0.0 == 1001 }) ?? pairs.endIndex
            e.rawBodyGroups = pairs[start..<end].map {
                DataTableRawDXFGroup(code: $0.0, value: $0.1)
            }
        }
        if let owner = pairs.prefix(while: { $0.0 != 91 }).first(where: { $0.0 == 330 }) {
            e.parentHandle = parseHandle(owner.1)
        }
        var currentLoop: DXFHatchLoop?
        var isPolyline: Bool = false
        var splineDegree: Int = 0
        var splineNKnots: Int = 0
        var splineNControl: Int = 0
        var splineFitCountSeen = false
        var sourceHandlesRemaining = 0
        var seedPointsRemaining = 0
        var currentSeedPointIndex: Int?
        var currentPatternLine: DXFHatchPatternLineData?

        func flushPatternLine() {
            guard let line = currentPatternLine else { return }
            if abs(line.offset.x) > 1e-12 || abs(line.offset.y) > 1e-12 || !line.dashes.isEmpty {
                e.patternLines.append(line)
            }
            currentPatternLine = nil
        }

        for (c, v) in pairs {
            switch c {
            case 2:   e.name = decode(v)
            case 41:  e.scale = d(v)
            case 52:  e.angle_p = d(v)
            case 53:
                flushPatternLine()
                currentPatternLine = DXFHatchPatternLineData(angle: d(v))
            case 43:
                currentPatternLine?.base.x = d(v)
            case 44:
                currentPatternLine?.base.y = d(v)
            case 45:
                currentPatternLine?.offset.x = d(v)
            case 46:
                currentPatternLine?.offset.y = d(v)
            case 47:
                e.pixelSize = d(v)
            case 49:
                currentPatternLine?.dashes.append(d(v))
            case 79:
                break
            case 63:
                if e.isGradient != 0 {
                    let aci = Int(i(v))
                    var gc = (position: 0.0, aci: UInt16(aci & 0xFFFF), rgb: Int32(-1))
                    if !e.gradientColors.isEmpty {
                        let last = e.gradientColors.removeLast()
                        gc.position = last.position
                        gc.aci = UInt16(aci & 0xFFFF)
                        if last.rgb >= 0 { gc.rgb = last.rgb }
                    }
                    e.gradientColors.append(gc)
                } else {
                    e.bgColor = i32(v)
                }
            case 70:  e.solid = i(v)
            case 71:  e.associative = i(v)
            case 72:  // Edge type or polyline bulge flag
                if isPolyline { break }
                let edgeType = i(v)
                splineDegree = 0
                splineNKnots = 0
                splineNControl = 0
                splineFitCountSeen = false
                sourceHandlesRemaining = 0
                switch edgeType {
                case 1: e.addLine()
                case 2: e.addArc()
                case 3: e.addEllipse()
                case 4: e.addSpline()
                default: e.clearEntities()
                }
            case 75:  e.hStyle = i(v)
            case 76:  e.hPattern = i(v)
            case 77:  e.doubleFlag = i(v)
            case 78:  e.defLines = i(v)
            case 91:  e.loopsNum = i(v)
            case 92:
                let loopType = i(v)
                isPolyline = (loopType & 2) != 0
                currentLoop = DXFHatchLoop(type: loopType)
                if let lp = currentLoop { e.loops.append(lp) }
                e.clearEntities()
                splineDegree = 0
                splineNKnots = 0
                splineNControl = 0
                splineFitCountSeen = false
                sourceHandlesRemaining = 0
                if isPolyline, let lp = currentLoop {
                    let pl = DXFLWPolylineEntity()
                    e.pline = pl
                    lp.entities.append(pl)
                }
            case 93:
                let nc = i(v)
                if isPolyline {
                    e.pline?.vertexCount = nc
                } else if let lp = currentLoop {
                    lp.numEdges = nc
                }
            case 10:
                if seedPointsRemaining > 0 {
                    e.seedPoints.append(Vector3(x: d(v), y: 0, z: 0))
                    currentSeedPointIndex = e.seedPoints.count - 1
                } else if e.spline != nil {
                    e.spline?.controlPoints.append(Vector3(x: d(v), y: 0, z: 0))
                } else if e.pt != nil {
                    e.pt?.basePoint.x = d(v)
                } else if let pline = e.pline {
                    let vertex = DXFVertex2D()
                    vertex.x = d(v)
                    e.plvert = vertex
                    pline.vertices.append(vertex)
                } else if currentLoop == nil {
                    e.basePoint.x = d(v)
                }
            case 20:
                if let index = currentSeedPointIndex,
                   index >= 0, index < e.seedPoints.count {
                    e.seedPoints[index].y = d(v)
                    currentSeedPointIndex = nil
                    seedPointsRemaining = max(0, seedPointsRemaining - 1)
                } else if e.spline != nil, !(e.spline?.controlPoints ?? []).isEmpty {
                    e.spline?.controlPoints[e.spline!.controlPoints.count - 1].y = d(v)
                } else if e.pt != nil {
                    e.pt?.basePoint.y = d(v)
                } else if e.plvert != nil {
                    e.plvert?.y = d(v)
                } else if currentLoop == nil {
                    e.basePoint.y = d(v)
                }
            case 30:
                if e.spline != nil, !(e.spline?.controlPoints ?? []).isEmpty {
                    e.spline?.controlPoints[e.spline!.controlPoints.count - 1].z = d(v)
                } else if e.pt != nil {
                    e.pt?.basePoint.z = d(v)
                } else if currentLoop == nil {
                    e.basePoint.z = d(v)
                }
            case 11:
                if e.spline != nil {
                    e.spline?.fitPoints.append(Vector3(x: d(v), y: 0, z: 0))
                } else {
                    e.line?.secPoint.x = d(v)
                    e.ellipse?.secPoint.x = d(v)
                }
            case 21:
                if e.spline != nil, !(e.spline?.fitPoints ?? []).isEmpty {
                    e.spline?.fitPoints[e.spline!.fitPoints.count - 1].y = d(v)
                } else {
                    e.line?.secPoint.y = d(v)
                    e.ellipse?.secPoint.y = d(v)
                }
            case 31:
                if e.spline != nil, !(e.spline?.fitPoints ?? []).isEmpty {
                    e.spline?.fitPoints[e.spline!.fitPoints.count - 1].z = d(v)
                } else {
                    e.line?.secPoint.z = d(v)
                    e.ellipse?.secPoint.z = d(v)
                }
            case 12: e.spline?.tgStart.x = d(v)
            case 22: e.spline?.tgStart.y = d(v)
            case 32: e.spline?.tgStart.z = d(v)
            case 13: e.spline?.tgEnd.x = d(v)
            case 23: e.spline?.tgEnd.y = d(v)
            case 33: e.spline?.tgEnd.z = d(v)
            case 40:
                if e.spline != nil { e.spline?.knots.append(d(v)) }
                else if let arc = e.arc { arc.radius = d(v) }
                else if let ellipse = e.ellipse { ellipse.ratio = d(v) }
            case 42:
                if e.spline != nil { e.spline?.weights.append(d(v)) }
                else if e.plvert != nil { e.plvert?.bulge = d(v) }
            case 50:
                e.arc?.startAngle = d(v) * .pi / 180.0
                e.ellipse?.startParam = d(v) * .pi / 180.0
            case 51:
                e.arc?.endAngle = d(v) * .pi / 180.0
                e.ellipse?.endParam = d(v) * .pi / 180.0
            case 73:
                if e.spline != nil {
                    e.spline?.flags = (e.spline?.flags ?? 0) | (i(v) != 0 ? 4 : 0)  // rational flag
                } else if let arc = e.arc {
                    arc.isCCW = i(v)
                } else if let ellipse = e.ellipse {
                    ellipse.isCCW = i(v)
                } else if isPolyline {
                    e.pline?.flags = i(v)
                }
            case 74:
                if e.spline != nil {
                    e.spline?.flags = (e.spline?.flags ?? 0) | (i(v) != 0 ? 2 : 0)  // periodic flag
                }
            case 94:
                if e.spline != nil { splineDegree = i(v); e.spline?.degree = splineDegree }
            case 95:
                if e.spline != nil { splineNKnots = i(v); e.spline?.nKnots = Int32(splineNKnots) }
            case 96:
                if e.spline != nil { splineNControl = i(v); e.spline?.nControl = Int32(splineNControl) }
            case 97:
                if e.spline != nil && !splineFitCountSeen {
                    e.spline?.nFit = i32(v)
                    splineFitCountSeen = true
                } else if let loop = currentLoop {
                    sourceHandlesRemaining = min(100_000, max(0, i(v)))
                    loop.sourceBoundaryHandles.removeAll(keepingCapacity: true)
                    loop.sourceBoundaryHandles.reserveCapacity(sourceHandlesRemaining)
                }
            case 330:
                if sourceHandlesRemaining > 0, let loop = currentLoop {
                    loop.sourceBoundaryHandles.append(parseHandle(v))
                    sourceHandlesRemaining -= 1
                }
            case 450: e.isGradient = i(v); e.gradientColors = []
            case 452: e.singleColorGrad = i(v)
            case 453: e.gradientColors.reserveCapacity(min(10_000, i(v)))
            case 460: e.gradientAngle = d(v) * 180.0 / .pi  // radians → degrees
            case 461: e.gradientShift = d(v)
            case 462: e.gradientTint = d(v)
            case 463:
                let pos = d(v)
                e.gradientColors.append((position: pos, aci: 0, rgb: -1))
            case 421:
                let rgb = Int32(i(v))
                if !e.gradientColors.isEmpty {
                    var last = e.gradientColors.removeLast()
                    last.rgb = rgb
                    e.gradientColors.append(last)
                }
            case 470: e.gradientName = decode(v)
            case 98:
                seedPointsRemaining = min(100_000, max(0, i(v)))
                currentSeedPointIndex = nil
                e.seedPoints.removeAll(keepingCapacity: true)
                e.seedPoints.reserveCapacity(seedPointsRemaining)
                e.clearEntities()
            default: break
            }
        }
        flushPatternLine()
        return e
    }

    func parseLeader(_ pairs: [(Int, String)]) -> DXFLeaderEntity {
        let e = DXFLeaderEntity()
        applyCommon(pairs, to: e)
        for (c, v) in pairs {
            switch c {
            case 3:   e.style = v
            case 10:  e.vertices.append(Vector3(x: d(v), y: 0, z: 0))
            case 20:  if !e.vertices.isEmpty { e.vertices[e.vertices.count-1].y = d(v) }
            case 30:  if !e.vertices.isEmpty { e.vertices[e.vertices.count-1].z = d(v) }
            case 40:  e.textHeight = d(v)
            case 41:  e.textWidth = d(v)
            case 71:  e.arrow = i(v)
            case 72:  e.leaderType = i(v)
            case 73:  e.flag = i(v)
            case 74:  e.hookLine = i(v)
            case 75:  e.hookFlag = i(v)
            case 76:  e.vertNum = i(v)
            case 77:  e.colorUse = i(v)
            case 210: e.extrusionPoint.x = d(v)
            case 220: e.extrusionPoint.y = d(v)
            case 230: e.extrusionPoint.z = d(v)
            case 211: e.horizDir.x = d(v)
            case 221: e.horizDir.y = d(v)
            case 231: e.horizDir.z = d(v)
            case 212: e.offsetBlock.x = d(v)
            case 222: e.offsetBlock.y = d(v)
            case 232: e.offsetBlock.z = d(v)
            case 213: e.offsetText.x = d(v)
            case 223: e.offsetText.y = d(v)
            case 233: e.offsetText.z = d(v)
            case 340: e.annotHandle = parseHandle(v)
            default: break
            }
        }
        return e
    }

    func parseMLeader(_ pairs: [(Int, String)]) -> DXFMLeaderEntity {
        let e = DXFMLeaderEntity()
        applyCommon(pairs, to: e)

        var inContext = false
        var inLeader = false
        var inLeaderLine = false
        var contextBase = Vector3.zero
        var hasContextBase = false
        var blockPosition = Vector3.zero
        var hasBlockPosition = false
        var leaderLastPoint = Vector3.zero
        var hasLeaderLastPoint = false
        var doglegDirection = Vector3.zero
        var hasDoglegDirection = false
        var branchDoglegLength: Double?
        var currentLineVertices: [Vector3] = []
        var currentLineIndex: Int?
        var currentArrowOverrideIndex: Int?
        var inMLeaderData = false
        var pendingBlockAttributeHandle: UInt32?
        var pendingBlockAttributeIndex = 0
        var pendingBlockAttributeWidth = 0.0

        func nearlySame(_ lhs: Vector3, _ rhs: Vector3) -> Bool {
            (lhs - rhs).magnitudeSquared <= 1e-18
        }

        func flushLeaderLine() {
            guard !currentLineVertices.isEmpty else { return }
            var vertices = currentLineVertices
            if hasLeaderLastPoint,
               !vertices.contains(where: { nearlySame($0, leaderLastPoint) }) {
                vertices.append(leaderLastPoint)
            }
            if vertices.count >= 2 {
                e.branches.append(DXFMLeaderBranch(
                    vertices: vertices,
                    doglegDirection: hasDoglegDirection ? doglegDirection : nil,
                    doglegLength: branchDoglegLength,
                    leaderLineIndex: currentLineIndex))
            }
            currentLineVertices.removeAll(keepingCapacity: true)
            currentLineIndex = nil
        }

        func resetLeaderNode() {
            leaderLastPoint = .zero
            hasLeaderLastPoint = false
            doglegDirection = .zero
            hasDoglegDirection = false
            branchDoglegLength = nil
        }

        for (c, raw) in pairs {
            let marker = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()

            if c == 100, marker == "ACDBMLEADER" {
                inMLeaderData = true
                continue
            }
            if c == 300, marker.contains("CONTEXT_DATA{") {
                inContext = true
                continue
            }
            if c == 302, marker.contains("LEADER{") {
                flushLeaderLine()
                resetLeaderNode()
                inLeader = true
                inLeaderLine = false
                continue
            }
            if c == 304, marker.contains("LEADER_LINE{") {
                flushLeaderLine()
                currentLineVertices.removeAll(keepingCapacity: true)
                inLeaderLine = true
                continue
            }
            if c == 305, marker == "}" {
                flushLeaderLine()
                inLeaderLine = false
                continue
            }
            if c == 303, marker == "}" {
                flushLeaderLine()
                inLeader = false
                inLeaderLine = false
                resetLeaderNode()
                continue
            }
            if c == 301, marker == "}" {
                flushLeaderLine()
                inContext = false
                inLeader = false
                inLeaderLine = false
                continue
            }

            if inLeaderLine {
                switch c {
                case 10:
                    currentLineVertices.append(Vector3(x: d(raw), y: 0, z: 0))
                case 20:
                    if !currentLineVertices.isEmpty {
                        currentLineVertices[currentLineVertices.count - 1].y = d(raw)
                    }
                case 30:
                    if !currentLineVertices.isEmpty {
                        currentLineVertices[currentLineVertices.count - 1].z = d(raw)
                    }
                case 91:
                    currentLineIndex = i(raw)
                default:
                    break
                }
                continue
            }

            if inLeader {
                switch c {
                case 10:
                    leaderLastPoint.x = d(raw)
                    hasLeaderLastPoint = true
                case 20:
                    leaderLastPoint.y = d(raw)
                    hasLeaderLastPoint = true
                case 30:
                    leaderLastPoint.z = d(raw)
                    hasLeaderLastPoint = true
                case 11:
                    doglegDirection.x = d(raw)
                    hasDoglegDirection = true
                case 21:
                    doglegDirection.y = d(raw)
                    hasDoglegDirection = true
                case 31:
                    doglegDirection.z = d(raw)
                    hasDoglegDirection = true
                case 40:
                    branchDoglegLength = d(raw)
                    e.doglegLength = d(raw)
                case 290:
                    e.landingEnabled = i(raw) != 0
                case 291:
                    e.doglegEnabled = i(raw) != 0
                default:
                    break
                }
                continue
            }

            if inContext {
                switch c {
                case 40:
                    e.contentScale = d(raw)
                    e.hasContextScale = true
                case 10:
                    contextBase.x = d(raw)
                    hasContextBase = true
                case 20:
                    contextBase.y = d(raw)
                    hasContextBase = true
                case 30:
                    contextBase.z = d(raw)
                    hasContextBase = true
                case 41:
                    e.textHeight = d(raw)
                    e.hasContextTextHeight = true
                case 42:
                    e.textRotation = d(raw)
                case 43:
                    e.textWidth = d(raw)
                case 140:
                    e.arrowSize = d(raw)
                    e.hasContextArrowSize = true
                case 145:
                    e.landingGap = d(raw)
                    e.hasContextLandingGap = true
                case 171:
                    e.textAttachment = i(raw)
                case 172:
                    e.textFlowDirection = i(raw)
                case 290:
                    if i(raw) == 0, e.text.isEmpty { e.contentType = 0 }
                case 304:
                    e.text += decode(raw)
                case 340:
                    e.textStyleHandle = parseHandle(raw)
                case 12:
                    e.textPosition.x = d(raw)
                case 22:
                    e.textPosition.y = d(raw)
                case 32:
                    e.textPosition.z = d(raw)
                case 13:
                    e.textDirection.x = d(raw)
                case 23:
                    e.textDirection.y = d(raw)
                case 33:
                    e.textDirection.z = d(raw)
                case 296:
                    if i(raw) != 0 { e.contentType = 1 }
                case 341:
                    e.blockContentHandle = parseHandle(raw)
                case 15:
                    blockPosition.x = d(raw)
                    hasBlockPosition = true
                case 25:
                    blockPosition.y = d(raw)
                    hasBlockPosition = true
                case 35:
                    blockPosition.z = d(raw)
                    hasBlockPosition = true
                case 16:
                    e.blockScale = d(raw)
                case 46:
                    e.blockRotation = d(raw)
                default:
                    break
                }
                continue
            }

            guard inMLeaderData else { continue }

            switch c {
            case 170:
                e.pathType = i(raw)
            case 172:
                e.contentType = i(raw)
            case 290:
                e.landingEnabled = i(raw) != 0
            case 291:
                e.doglegEnabled = i(raw) != 0
            case 292:
                e.textFrameEnabled = i(raw) != 0
            case 41:
                e.doglegLength = d(raw)
            case 42:
                if !e.hasContextArrowSize { e.arrowSize = d(raw) }
            case 43:
                e.blockRotation = d(raw)
            case 45:
                if !e.hasContextScale { e.contentScale = d(raw) }
            case 340:
                e.styleHandle = parseHandle(raw)
            case 342:
                e.arrowheadHandle = parseHandle(raw)
            case 343:
                if e.textStyleHandle == 0 { e.textStyleHandle = parseHandle(raw) }
            case 344:
                if e.blockContentHandle == 0 { e.blockContentHandle = parseHandle(raw) }
            case 173:
                e.leftAttachment = i(raw)
            case 95:
                e.rightAttachment = i(raw)
            case 174:
                e.textAngleType = i(raw)
            case 175:
                e.textAlignment = i(raw)
            case 294:
                e.textDirectionNegative = i(raw) != 0
            case 178:
                e.textAlignInIPE = i(raw)
            case 179:
                e.textAttachmentPoint = i(raw)
            case 271:
                e.attachmentDirection = i(raw)
            case 272:
                e.bottomAttachment = i(raw)
            case 273:
                e.topAttachment = i(raw)
            case 94:
                currentArrowOverrideIndex = i(raw)
            case 345:
                if let index = currentArrowOverrideIndex {
                    e.arrowheadOverrides[index] = parseHandle(raw)
                    currentArrowOverrideIndex = nil
                }
            case 330:
                pendingBlockAttributeHandle = parseHandle(raw)
                pendingBlockAttributeIndex = 0
                pendingBlockAttributeWidth = 0
            case 177:
                if pendingBlockAttributeHandle != nil {
                    pendingBlockAttributeIndex = i(raw)
                }
            case 44:
                if pendingBlockAttributeHandle != nil {
                    pendingBlockAttributeWidth = d(raw)
                }
            case 302:
                if let definitionHandle = pendingBlockAttributeHandle {
                    e.blockAttributes.append(DXFMLeaderBlockAttribute(
                        definitionHandle: definitionHandle,
                        index: pendingBlockAttributeIndex,
                        width: pendingBlockAttributeWidth,
                        text: decode(raw)))
                    pendingBlockAttributeHandle = nil
                    pendingBlockAttributeIndex = 0
                    pendingBlockAttributeWidth = 0
                }
            default:
                break
            }
        }

        flushLeaderLine()
        if hasContextBase { e.contentBasePosition = contextBase }
        if e.contentType == 1, hasBlockPosition { e.textPosition = blockPosition }
        for index in e.branches.indices {
            guard let leaderLineIndex = e.branches[index].leaderLineIndex,
                  let handle = e.arrowheadOverrides[leaderLineIndex] else { continue }
            e.branches[index].arrowheadHandle = handle
        }
        return e
    }

    func parseImage(_ pairs: [(Int, String)]) -> DXFImageEntity {
        let e = DXFImageEntity()
        applyCommon(pairs, to: e)
        for (c, v) in pairs {
            switch c {
            case 10: e.basePoint.x = d(v)
            case 20: e.basePoint.y = d(v)
            case 30: e.basePoint.z = d(v)
            case 11: e.secPoint.x = d(v)  // U-vector
            case 21: e.secPoint.y = d(v)
            case 31: e.secPoint.z = d(v)
            case 12: e.vVector.x = d(v)   // V-vector
            case 22: e.vVector.y = d(v)
            case 32: e.vVector.z = d(v)
            case 13: e.sizeU = d(v)
            case 23: e.sizeV = d(v)
            case 33: e.dz = d(v)
            case 280: e.clip = i(v)
            case 281: e.brightness = i(v)
            case 282: e.contrast = i(v)
            case 283: e.fade = i(v)
            case 340: e.ref = parseHandle(v)
            case 14:
                e.clipBoundary.append(Vector3(x: d(v), y: 0, z: 0))
            case 24:
                if !e.clipBoundary.isEmpty {
                    e.clipBoundary[e.clipBoundary.count - 1].y = d(v)
                }
            default: break
            }
        }
        return e
    }

    func parseUnderlay(_ pairs: [(Int, String)], eType: DXFEType) -> DXFUnderlayEntity {
        let e = DXFUnderlayEntity(eType: eType)
        applyCommon(pairs, to: e)
        for (c, v) in pairs {
            switch c {
            case 340: e.ref = parseHandle(v)
            case 10: e.basePoint.x = d(v)
            case 20: e.basePoint.y = d(v)
            case 30: e.basePoint.z = d(v)
            case 41: e.scaleX = d(v)
            case 42: e.scaleY = d(v)
            case 43: e.scaleZ = d(v)
            case 50: e.rotationDeg = d(v)
            case 280: e.flags = i(v)
            case 281: e.contrast = i(v)
            case 282: e.fade = i(v)
            case 11:
                e.boundary.append(Vector3(x: d(v), y: 0, z: 0))
            case 21:
                if !e.boundary.isEmpty {
                    e.boundary[e.boundary.count - 1].y = d(v)
                }
            default: break
            }
        }
        return e
    }

    func parseViewport(_ pairs: [(Int, String)]) -> DXFViewportEntity {
        let e = DXFViewportEntity()
        var activeVPXData: String? = nil
        let viewportXDataApp = "ZEPHYR_VP"
        applyCommon(pairs, to: e)
        for (c, v) in pairs {
            switch c {
            case 10: e.basePoint.x = d(v)
            case 20: e.basePoint.y = d(v)
            case 30: e.basePoint.z = d(v)
            case 40: e.psWidth = d(v)
            case 41: e.psHeight = d(v)
            case 12: e.centerPX = d(v)
            case 22: e.centerPY = d(v)
            case 17: e.viewTarget.x = d(v)
            case 27: e.viewTarget.y = d(v)
            case 37: e.viewTarget.z = d(v)
            case 45: e.viewHeight = d(v)
            case 51: e.twistAngle = d(v)
            case 68: e.vpStatus = i(v)
            case 69: e.vpID = i(v)
            case 90: e.vpStatusFlags = i(v)
            case 331: e.frozenLayerHandles.append(parseHandle(v))
            case 340: e.clipEntityHandle = parseHandle(v)
            case 1001:
                activeVPXData = decode(v).trimmingCharacters(in: .whitespacesAndNewlines)
            case 1000:
                guard activeVPXData?.caseInsensitiveCompare(viewportXDataApp) == .orderedSame else { break }
                let text = decode(v)
                if text.hasPrefix("VPLOCKED:") { e.displayLocked = (text.dropFirst("VPLOCKED:".count) == "1") } else if text.hasPrefix("VPSTABLEID:") {
                    e.stableID = String(text.dropFirst("VPSTABLEID:".count))
                } else if text.hasPrefix("VPOVR:") {
                    e.overrideRecords.append(String(text.dropFirst("VPOVR:".count)))
                }
            default: break
            }
        }
        return e
    }

    func parseTable(_ pairs: [(Int, String)]) -> DXFEntity {
        let table = DXFTableEntity()
        applyCommon(pairs, to: table)

        var blockName = ""
        var insertion = Vector3.zero
        var horizontal = Vector3(x: 1, y: 0, z: 0)
        var tableStyleHandle: String?
        var tableTitleSuppressed = false
        var tableHeaderSuppressed = false
        var blockRecordHandle: String?
        var tableGroups: [(Int, String)] = []
        var subclass = ""

        for (code, value) in pairs {
            if code == 100 {
                subclass = value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                continue
            }

            switch subclass {
            case "ACDBBLOCKREFERENCE":
                switch code {
                case 2:
                    if blockName.isEmpty { blockName = decode(value) }
                case 10: insertion.x = d(value)
                case 20: insertion.y = d(value)
                case 30: insertion.z = d(value)
                default: break
                }
            case "ACDBTABLE":
                tableGroups.append((code, value))
                switch code {
                case 11: horizontal.x = d(value)
                case 21: horizontal.y = d(value)
                case 31: horizontal.z = d(value)
                case 342:
                    if tableStyleHandle == nil {
                        tableStyleHandle = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                case 343:
                    if blockRecordHandle == nil {
                        blockRecordHandle = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                default: break
                }
            default:
                break
            }
        }

        var rawCellGroups: [[DataTableRawDXFGroup]] = []
        var currentCellGroups: [DataTableRawDXFGroup]? = nil
        for (code, value) in tableGroups {
            if code == 171 {
                if let currentCellGroups { rawCellGroups.append(currentCellGroups) }
                currentCellGroups = [DataTableRawDXFGroup(code: code, value: value)]
            } else if currentCellGroups != nil {
                currentCellGroups!.append(DataTableRawDXFGroup(code: code, value: value))
            }
        }
        if let currentCellGroups { rawCellGroups.append(currentCellGroups) }

        table.blockName = blockName
        table.insertion = insertion
        table.horizontal = horizontal
        for (code, value) in tableGroups {
            if code == 171 { break }
            if code == 280 { tableTitleSuppressed = i(value) != 0 }
            else if code == 281 { tableHeaderSuppressed = i(value) != 0 }
        }
        table.titleSuppressedOverride = tableTitleSuppressed
        table.headerSuppressedOverride = tableHeaderSuppressed

        var rowCount = 0
        var columnCount = 0
        var rowHeights: [Double] = []
        var columnWidths: [Double] = []
        var readingHeader = true

        var cellValues: [String] = []
        var cellRawValues: [String?] = []
        var cellAlignments: [Int?] = []
        var cellTextStyles: [String?] = []
        var cellTextHeights: [Double?] = []
        var cellColSpans: [Int] = []
        var cellRowSpans: [Int] = []
        var cellMergedFlags: [Bool] = []
        var pendingAlignment: Int?
        var pendingTextStyle: String?
        var pendingTextHeight: Double?
        // Groups 175/176: merged-cell border width/height, in cells.
        // Group 173: 1 on the virtual cells a merged anchor covers.
        var pendingColSpan = 1
        var pendingRowSpan = 1
        var pendingMerged = false
        var readingValue = false
        var rawValue: String?
        var displayValue: String?

        func finishCellValue() {
            guard readingValue else { return }
            let preferred = displayValue.flatMap { $0.isEmpty ? nil : $0 }
                ?? rawValue
                ?? ""
            cellValues.append(preferred)
            cellRawValues.append(rawValue)
            cellAlignments.append(pendingAlignment)
            cellTextStyles.append(pendingTextStyle)
            cellTextHeights.append(pendingTextHeight)
            cellColSpans.append(pendingColSpan)
            cellRowSpans.append(pendingRowSpan)
            cellMergedFlags.append(pendingMerged)
            pendingColSpan = 1
            pendingRowSpan = 1
            pendingMerged = false
            readingValue = false
            rawValue = nil
            displayValue = nil
        }

        for (code, value) in tableGroups {
            if code == 171 {
                readingHeader = false
                pendingAlignment = nil
                pendingTextStyle = nil
                pendingTextHeight = nil
                pendingColSpan = 1
                pendingRowSpan = 1
                pendingMerged = false
            }

            if code == 301,
               value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == "CELL_VALUE" {
                finishCellValue()
                readingHeader = false
                readingValue = true
                rawValue = nil
                displayValue = nil
                continue
            }

            if readingValue {
                switch code {
                case 1:
                    rawValue = decode(value)
                case 302:
                    displayValue = decode(value)
                case 304:
                    if value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == "ACVALUE_END" {
                        finishCellValue()
                    }
                default:
                    break
                }
                continue
            }

            if readingHeader {
                switch code {
                case 91:
                    if rowCount == 0 { rowCount = i(value) }
                case 92:
                    if columnCount == 0 { columnCount = i(value) }
                case 141:
                    if rowCount == 0 || rowHeights.count < rowCount {
                        rowHeights.append(d(value))
                    }
                case 142:
                    if columnCount == 0 || columnWidths.count < columnCount {
                        columnWidths.append(d(value))
                    }
                default:
                    break
                }
            }

            switch code {
            case 170:
                pendingAlignment = i(value)
            case 173:
                pendingMerged = i(value) != 0
            case 175:
                pendingColSpan = max(1, i(value))
            case 176:
                pendingRowSpan = max(1, i(value))
            case 7:
                let decoded = decode(value)
                pendingTextStyle = decoded.isEmpty ? nil : decoded
            case 140:
                let height = d(value)
                pendingTextHeight = height > 0 ? height : nil
            default:
                break
            }
        }
        finishCellValue()

        let safeRowCount = max(0, min(rowCount, 100_000))
        let safeColumnCount = max(0, min(columnCount, 256))

        guard safeRowCount > 0, safeColumnCount > 0 else {
            guard !blockName.isEmpty else { return table }
            let insert = DXFInsertEntity()
            applyCommon(pairs, to: insert)
            insert.name = blockName
            insert.basePoint = insertion
            insert.xScale = 1.0
            insert.yScale = 1.0
            insert.zScale = 1.0
            insert.colCount = 1
            insert.rowCount = 1
            insert.angle = atan2(horizontal.y, horizontal.x)
            return insert
        }

        func columnName(_ index: Int) -> String {
            var value = index + 1
            var result = ""
            while value > 0 {
                value -= 1
                result.insert(Character(UnicodeScalar(65 + value % 26)!), at: result.startIndex)
                value /= 26
            }
            return result
        }

        func alignment(
            from code: Int?
        ) -> (horizontal: DataTableCellAlignment, vertical: DataTableCellVerticalAlignment) {
            let normalized = code.flatMap { (1...9).contains($0) ? $0 : nil } ?? 4
            return Self.tableAlignment(fromCode: normalized)
        }

        let validHeights = rowHeights.prefix(safeRowCount).map { max(0.001, $0) }
        let defaultRowHeight = validHeights.first
            ?? cellTextHeights.compactMap { $0 }.first.map { max(0.001, $0 * 1.5) }
            ?? 2.0
        let normalizedHeights = Array(validHeights)
            + Array(repeating: defaultRowHeight, count: max(0, safeRowCount - validHeights.count))

        let validWidths = columnWidths.prefix(safeColumnCount).map { max(0.001, $0) }
        let defaultColumnWidth = validWidths.first ?? 5.0
        let normalizedWidths = Array(validWidths)
            + Array(repeating: defaultColumnWidth, count: max(0, safeColumnCount - validWidths.count))

        var columns: [DataTableColumn] = []
        columns.reserveCapacity(safeColumnCount)
        for column in 0..<safeColumnCount {
            let alignmentCode = stride(
                from: column,
                to: min(cellAlignments.count, safeRowCount * safeColumnCount),
                by: safeColumnCount
            ).compactMap { cellAlignments[$0] }.first
            columns.append(DataTableColumn(
                name: columnName(column),
                width: normalizedWidths[column],
                alignment: alignment(from: alignmentCode).horizontal))
        }

        // A covered cell is flagged by group 173, but also derive it
        // from each anchor's span so files that only carry 175/176
        // still render as one merged cell with no interior grid lines.
        func clampedColSpan(row: Int, column: Int) -> Int {
            let index = row * safeColumnCount + column
            let span = index < cellColSpans.count ? cellColSpans[index] : 1
            return max(1, min(span, safeColumnCount - column))
        }
        func clampedRowSpan(row: Int, column: Int) -> Int {
            let index = row * safeColumnCount + column
            let span = index < cellRowSpans.count ? cellRowSpans[index] : 1
            return max(1, min(span, safeRowCount - row))
        }
        var coveredCells = Set<Int>()
        for row in 0..<safeRowCount {
            for column in 0..<safeColumnCount {
                let colSpan = clampedColSpan(row: row, column: column)
                let rowSpan = clampedRowSpan(row: row, column: column)
                guard colSpan > 1 || rowSpan > 1 else { continue }
                for coveredRow in row..<(row + rowSpan) {
                    for coveredColumn in column..<(column + colSpan)
                    where coveredRow != row || coveredColumn != column {
                        coveredCells.insert(coveredRow * safeColumnCount + coveredColumn)
                    }
                }
            }
        }

        var rows: [DataTableRow] = []
        rows.reserveCapacity(safeRowCount)
        for row in 0..<safeRowCount {
            var cells: [DataTableCell] = []
            cells.reserveCapacity(safeColumnCount)
            for column in 0..<safeColumnCount {
                let index = row * safeColumnCount + column
                let value = index < cellValues.count ? cellValues[index] : ""
                let alignmentCode = index < cellAlignments.count ? cellAlignments[index] : nil
                let cellAlignment = alignmentCode.map { alignment(from: $0) }
                let rawValue = index < cellRawValues.count ? cellRawValues[index] : nil
                let formula = rawValue.flatMap { $0.hasPrefix("=") ? $0 : nil }
                let covered = (index < cellMergedFlags.count && cellMergedFlags[index])
                    || coveredCells.contains(index)
                cells.append(DataTableCell(
                    columnID: columns[column].id,
                    value: value.isEmpty ? .empty : .string(value),
                    formulaExpression: formula,
                    cachedDisplayText: value.isEmpty ? nil : value,
                    rowSpan: covered ? 1 : clampedRowSpan(row: row, column: column),
                    colSpan: covered ? 1 : clampedColSpan(row: row, column: column),
                    coveredByMerge: covered,
                    horizontalAlignment: cellAlignment?.horizontal,
                    verticalAlignment: cellAlignment?.vertical ?? .middle,
                    nativeDXFGroups: index < rawCellGroups.count ? rawCellGroups[index] : nil))
            }
            rows.append(DataTableRow(cells: cells))
        }

        var textHeight = cellTextHeights.compactMap { $0 }.first
            ?? max(0.1, defaultRowHeight * 0.6)
        var textStyle = cellTextStyles.compactMap { $0 }.first
        // Style-less cells (no group 140/7, as in CADdetails title blocks):
        // inherit the *T display-block MTEXT height/style instead of the
        // rowHeight * 0.6 fallback with a nil style (which the renderer
        // would clobber to Standard 2.0).
        if cellTextHeights.compactMap({ $0 }).isEmpty || textStyle == nil,
           !blockName.isEmpty,
           let displayBlock = blocks.first(where: {
               $0.name.caseInsensitiveCompare(blockName) == .orderedSame
           }) {
            var blockHeight: Double?
            var blockStyle: String?
            for entity in displayBlock.entities {
                guard let text = entity as? DXFTextEntity,
                      text.height > 1e-9 else { continue }
                if text.eType == .mTEXT {
                    blockHeight = text.height
                    if !text.style.isEmpty { blockStyle = text.style }
                    break
                }
                if blockHeight == nil {
                    blockHeight = text.height
                    if !text.style.isEmpty { blockStyle = text.style }
                }
            }
            if cellTextHeights.compactMap({ $0 }).isEmpty, let height = blockHeight {
                textHeight = height
            }
            if textStyle == nil, let style = blockStyle {
                textStyle = style
            }
        }
        let rawGroups = pairs.dropFirst().map {
            DataTableRawDXFGroup(code: $0.0, value: $0.1)
        }

        table.data = DataTableData(
            columns: columns,
            rows: rows,
            title: nil,
            rowHeights: normalizedHeights,
            defaultRowHeight: defaultRowHeight,
            defaultColumnWidth: defaultColumnWidth,
            headerRowCount: 0,
            cellMargin: 0,
            textHeight: textHeight,
            textStyleName: textStyle,
            textColor: nil,
            gridColor: nil,
            gridLineWeight: nil,
            headerFillColor: nil,
            backgroundFillColor: nil,
            cellAlignment: columns.first?.alignment ?? .left,
            nativeDXFPayload: DataTableNativeDXFPayload(
                rawGroups: rawGroups,
                blockName: blockName.isEmpty ? nil : blockName,
                tableStyleHandle: tableStyleHandle,
                blockRecordHandle: blockRecordHandle,
                isModified: false))
        return table
    }

    // MARK: - Table entry parsers

    func parseLayer(at startIdx: Int) throws {
        let entry = DXFLayerEntry()
        var groupTransparency: Int32?
        var xdataTransparency: Int32?
        var activeXDataApp: String?
        var idx = startIdx
        idx += 1
        while idx < pairs.count {
            let (c, v) = pairs[idx]; idx += 1
            if c == 0 { pos = idx - 1; break }
            switch c {
            case 2:   entry.name = decode(v)
            case 3:   entry.layerDescription = decode(v)
            case 1000:
                if activeXDataApp?.caseInsensitiveCompare("ZEPHYR_COLORBOOK") == .orderedSame {
                    entry.colorBookName = decode(v)
                } else if activeXDataApp?.caseInsensitiveCompare("ZEPHYR_LAYER") == .orderedSame {
                    let text = decode(v)
                    if text.hasPrefix("RECONCILED:") {
                        entry.isReconciled = (String(text.dropFirst("RECONCILED:".count)) != "0")
                    } else if text.hasPrefix("PLOTSTYLE:") {
                        let name = String(text.dropFirst("PLOTSTYLE:".count))
                        entry.plotStyleName = name.isEmpty ? "Normal" : name
                    }
                }
            case 5:   entry.handle = parseHandle(v)
            case 6:   entry.lineType = decode(v)
            case 62:  entry.color = i32(v)
            case 70:  entry.flags = i(v)
            case 290: entry.plotFlag = i(v) != 0
            case 370: entry.lWeight = dxfLineWeightVal(v)
            case 390: entry.plotStyleHandle = parseHandle(v)
            case 420: entry.color24 = i32(v)
            case 440: groupTransparency = i32(v)
            case 1001:
                activeXDataApp = decode(v).trimmingCharacters(in: .whitespacesAndNewlines)
            case 1071:
                if activeXDataApp?.caseInsensitiveCompare("AcCmTransparency") == .orderedSame {
                    xdataTransparency = i32(v)
                }
            default:  break
            }
        }
        entry.transparency = groupTransparency ?? xdataTransparency ?? -1
        layers.append(entry)
    }

    func parseLType(at startIdx: Int) throws {
        let entry = DXFLTypeEntry()
        var idx = startIdx
        idx += 1
        while idx < pairs.count {
            let (c, v) = pairs[idx]; idx += 1
            if c == 0 { pos = idx - 1; break }
            switch c {
            case 2:   entry.name = v
            case 3:   entry.desc = v
            case 5:   entry.handle = parseHandle(v)
            case 40:  entry.length = d(v)
            case 49:  entry.path.append(d(v))
            case 70:  entry.flags = i(v)
            case 73:  entry.size = i(v)
            default:  break
            }
        }
        ltypes.append(entry)
    }

    func parseDimstyle(at startIdx: Int) throws {
        let entry = DXFDimstyleEntry()
        var idx = startIdx
        idx += 1
        while idx < pairs.count {
            let (c, v) = pairs[idx]; idx += 1
            if c == 0 { pos = idx - 1; break }
            switch c {
            case 2:   entry.name = v
            case 3:   entry.dimpost = v
            case 4:   entry.dimapost = v
            case 5:   entry.dimblk = v
            case 6:   entry.dimblk1 = v
            case 7:   entry.dimblk2 = v
            case 40:  entry.dimscale = d(v)
            case 41:  entry.dimasz = d(v)
            case 42:  entry.dimexo = d(v)
            case 43:  entry.dimdli = d(v)
            case 44:  entry.dimexe = d(v)
            case 45:  entry.dimrnd = d(v)
            case 46:  entry.dimdle = d(v)
            case 47:  entry.dimtp = d(v)
            case 48:  entry.dimtm = d(v)
            case 49:  entry.dimfxl = d(v)
            case 70:  entry.flags = i(v)
            case 71:  entry.dimtol = i(v)
            case 72:  entry.dimlim = i(v)
            case 73:  entry.dimtih = i(v)
            case 74:  entry.dimtoh = i(v)
            case 75:  entry.dimse1 = i(v)
            case 76:  entry.dimse2 = i(v)
            case 77:  entry.dimtad = i(v)
            case 78:  entry.dimzin = i(v)
            case 79:  entry.dimazin = i(v)
            case 140: entry.dimtxt = d(v)
            case 141: entry.dimcen = d(v)
            case 142: entry.dimtsz = d(v)
            case 143: entry.dimaltf = d(v)
            case 144: entry.dimlfac = d(v)
            case 145: entry.dimtvp = d(v)
            case 146: entry.dimtfac = d(v)
            case 147: entry.dimgap = d(v)
            case 148: entry.dimaltrnd = d(v)
            case 170: entry.dimalt = i(v)
            case 171: entry.dimaltd = i(v)
            case 172: entry.dimtofl = i(v)
            case 173: entry.dimsah = i(v)
            case 174: entry.dimtix = i(v)
            case 175: entry.dimsoxd = i(v)
            case 176: entry.dimclrd = i(v)
            case 177: entry.dimclre = i(v)
            case 178: entry.dimclrt = i(v)
            case 179: entry.dimadec = i(v)
            case 271: entry.dimdec = i(v)
            case 272: entry.dimtdec = i(v)
            case 273: entry.dimaltu = i(v)
            case 274: entry.dimalttd = i(v)
            case 275: entry.dimaunit = i(v)
            case 276: entry.dimfrac = i(v)
            case 277: entry.dimlunit = i(v)
            case 278: entry.dimdsep = i(v)
            case 279: entry.dimtmove = i(v)
            case 280: entry.dimjust = i(v)
            case 281: entry.dimsd1 = i(v)
            case 282: entry.dimsd2 = i(v)
            case 283: entry.dimtolj = i(v)
            case 284: entry.dimtzin = i(v)
            case 285: entry.dimaltz = i(v)
            case 286: entry.dimaltttz = i(v)
            case 287: entry.dimfit = i(v)
            case 288: entry.dimupt = i(v)
            case 289: entry.dimatfit = i(v)
            case 290: entry.dimfxlon = i(v)
            case 340: entry.dimtxstyHandle = parseHandle(v)
            case 341: entry.dimldrblkHandle = parseHandle(v)
            case 342: entry.dimblkHandle = parseHandle(v)
            case 343: entry.dimblk1Handle = parseHandle(v)
            case 344: entry.dimblk2Handle = parseHandle(v)
            case 371: entry.dimlwd = i(v)
            case 372: entry.dimlwe = i(v)
            default:  break
            }
        }
        dimstyles.append(entry)
    }

    func parseStyle(at startIdx: Int) throws {
        let entry = DXFStyleEntry()
        var idx = startIdx
        idx += 1
        while idx < pairs.count {
            let (c, v) = pairs[idx]; idx += 1
            if c == 0 { pos = idx - 1; break }
            switch c {
            case 2:   entry.name = v
            case 3:   entry.font = v
            case 4:   entry.bigFont = v
            case 5:   entry.handle = parseHandle(v)
            case 40:  entry.height = d(v)
            case 41:  entry.width = d(v)
            case 42:  entry.lastHeight = d(v)
            case 50:  entry.oblique = d(v)
            case 70:  entry.flags = i(v)
            case 71:  entry.genFlag = i(v)
            case 1071: entry.fontFamily = i(v)
            default:  break
            }
        }
        textstyles.append(entry)
    }

    func parseVport(at startIdx: Int) throws {
        let entry = DXFVportEntry()
        var idx = startIdx
        idx += 1
        while idx < pairs.count {
            let (c, v) = pairs[idx]; idx += 1
            if c == 0 { pos = idx - 1; break }
            switch c {
            case 2:   entry.name = v
            case 5:   entry.handle = parseHandle(v)
            case 10:  entry.lowerLeft.x = d(v)
            case 20:  entry.lowerLeft.y = d(v)
            case 11:  entry.upperRight.x = d(v)
            case 21:  entry.upperRight.y = d(v)
            case 12:  entry.center.x = d(v)
            case 22:  entry.center.y = d(v)
            case 13:  entry.snapBase.x = d(v)
            case 23:  entry.snapBase.y = d(v)
            case 14:  entry.snapSpacing.x = d(v)
            case 24:  entry.snapSpacing.y = d(v)
            case 15:  entry.gridSpacing.x = d(v)
            case 25:  entry.gridSpacing.y = d(v)
            case 16:  entry.viewDir.x = d(v)
            case 26:  entry.viewDir.y = d(v)
            case 36:  entry.viewDir.z = d(v)
            case 17:  entry.viewTarget.x = d(v)
            case 27:  entry.viewTarget.y = d(v)
            case 37:  entry.viewTarget.z = d(v)
            case 40:  entry.height = d(v)
            case 41:  entry.ratio = d(v)
            case 42:  entry.lensHeight = d(v)
            case 43:  entry.frontClip = d(v)
            case 44:  entry.backClip = d(v)
            case 50:  entry.snapAngle = d(v)
            case 51:  entry.twistAngle = d(v)
            case 60:  entry.gridBehavior = i(v)
            case 70:  entry.flags = i(v)
            case 71:  entry.viewMode = i(v)
            case 72:  entry.circleZoom = i(v)
            case 73:  entry.fastZoom = i(v)
            case 74:  entry.ucsIcon = i(v)
            case 75:  entry.snap = i(v)
            case 76:  entry.grid = i(v)
            case 77:  entry.snapStyle = i(v)
            case 78:  entry.snapIsopair = i(v)
            default:  break
            }
        }
        vports.append(entry)
    }

    func parseView(at startIdx: Int) throws {
        let entry = DXFViewEntry()
        var idx = startIdx
        idx += 1
        while idx < pairs.count {
            let (c, v) = pairs[idx]; idx += 1
            if c == 0 { pos = idx - 1; break }
            switch c {
            case 2:   entry.name = decode(v)
            case 5:   if entry.handle == 0 { entry.handle = parseHandle(v) }
            case 10:  entry.center.x = d(v)
            case 20:  entry.center.y = d(v)
            case 11:  entry.direction.x = d(v)
            case 21:  entry.direction.y = d(v)
            case 31:  entry.direction.z = d(v)
            case 12:  entry.target.x = d(v)
            case 22:  entry.target.y = d(v)
            case 32:  entry.target.z = d(v)
            case 40:  entry.height = d(v)
            case 41:  entry.width = d(v)
            case 42:  entry.lensLength = d(v)
            case 43:  entry.frontClip = d(v)
            case 44:  entry.backClip = d(v)
            case 50:  entry.twist = d(v)
            case 70:  entry.flags = i(v)
            case 71:  entry.viewMode = i(v)
            default:  break
            }
        }
        views.append(entry)
    }

    func parseAppId(at startIdx: Int) throws {
        let entry = DXFAppIdEntry()
        var idx = startIdx
        idx += 1
        while idx < pairs.count {
            let (c, v) = pairs[idx]; idx += 1
            if c == 0 { pos = idx - 1; break }
            switch c {
            case 2:   entry.name = v
            case 5:   entry.handle = parseHandle(v)
            case 70:  entry.flags = i(v)
            default:  break
            }
        }
        appids.append(entry)
    }

    func parseBlockRecord(at startIdx: Int) throws {
        let entry = DXFBlockRecordEntry()
        var idx = startIdx
        idx += 1
        while idx < pairs.count {
            let (c, v) = pairs[idx]; idx += 1
            if c == 0 { pos = idx - 1; break }
            switch c {
            case 2:   entry.name = v
            case 5:   entry.handle = parseHandle(v)
            case 70:  entry.flags = i(v)
            case 10:  entry.basePoint.x = d(v)
            case 20:  entry.basePoint.y = d(v)
            case 30:  entry.basePoint.z = d(v)
            default:  break
            }
        }
        blockRecords.append(entry)
    }

    func parseImageDef(at startIdx: Int) throws {
        let entry = DXFImageDefEntry()
        var idx = startIdx
        idx += 1
        while idx < pairs.count {
            let (c, v) = pairs[idx]; idx += 1
            if c == 0 { pos = idx - 1; break }
            switch c {
            case 1:   entry.name_p = v
            case 5:   entry.handle = parseHandle(v)
            case 10:  entry.u = d(v)
            case 20:  entry.v = d(v)
            case 11:  entry.up = d(v)
            case 21:  entry.vp = d(v)
            case 70:  entry.flags = i(v)
            case 90:  entry.imgVersion = i(v)
            case 280: entry.loaded = i(v)
            case 281: entry.resolution = i(v)
            default:  break
            }
        }
        imagedefs.append(entry)
    }

    // MARK: - OBJECTS section

    private func parseObjects() throws {
        while pos < pairs.count {
            let (c, v) = pairs[pos]
            if c == 0 && v == "ENDSEC" {
                for index in mleaderStyles.indices {
                    if let dictionaryName = objectDictionaryNameByHandle[mleaderStyles[index].handle],
                       !dictionaryName.isEmpty {
                        mleaderStyles[index].name = dictionaryName
                    }
                }
                for index in mlineStyles.indices where mlineStyles[index].name.isEmpty {
                    if let dictionaryName = objectDictionaryNameByHandle[mlineStyles[index].handle],
                       !dictionaryName.isEmpty {
                        mlineStyles[index].name = dictionaryName
                    }
                }
                pos += 1
                return
            }
            if c == 0, let captured = rawRecord(at: pos) {
                rawObjects.append(captured.record)
            }
            if c == 0 && (v == "DICTIONARY" || v == "ACDBDICTIONARYWDFLT") {
                tryParse { try parseObjectDictionary(at: pos) }
            } else if c == 0 && v == "IMAGEDEF" {
                tryParse { try parseImageDef(at: pos) }
            } else if c == 0 && v == "LAYOUT" {
                tryParse { try parseLayout(at: pos) }
            } else if c == 0 && v == "PLOTSETTINGS" {
                tryParse { try parsePlotSettings(at: pos) }
            } else if c == 0 && v == "TABLESTYLE" {
                tryParse { try parseTableStyle(at: pos) }
            } else if c == 0 && v == "SORTENTSTABLE" {
                tryParse { try parseSortEntsTable(at: pos) }
            } else if c == 0 && v == "MLEADERSTYLE" {
                tryParse { try parseMLeaderStyle(at: pos) }
            } else if c == 0 && v == "MLINESTYLE" {
                tryParse { try parseMlineStyle(at: pos) }
            } else if c == 0 && v == "SPATIAL_FILTER" {
                tryParse { try parseSpatialFilter(at: pos) }
            } else if c == 0 && v == "XRECORD" {
                tryParse { try parseXRecord(at: pos) }
            } else if c == 0 && v == "PDFDEFINITION" {
                tryParse { try parsePdfDefinition(at: pos) }
            } else {
                pos += 1
            }
        }
    }

    private func parseObjectDictionary(at startIdx: Int) throws {
        var idx = startIdx + 1
        var pendingName: String?
        var dictHandle: UInt32 = 0
        while idx < pairs.count {
            let (code, value) = pairs[idx]
            if code == 0 { break }
            idx += 1
            switch code {
            case 5, 105:
                if dictHandle == 0 { dictHandle = parseHandle(value) }
            case 3:
                pendingName = decode(value)
            case 350, 360:
                if let name = pendingName {
                    let handle = parseHandle(value)
                    if handle != 0 {
                        objectDictionaryNameByHandle[handle] = name
                        if dictHandle != 0 {
                            objectDictionaryEntries[dictHandle, default: [:]][name] = handle
                        }
                    }
                    pendingName = nil
                }
            default:
                break
            }
        }
        pos = idx
    }

    // SPATIAL_FILTER (AcDbFilter + AcDbSpatialFilter): 70 point count,
    // 10/20 boundary points…, 210/220/230 normal, 11/21/31 origin,
    // 71 clip on/off, 72 front on + 40 distance, 73 back on + 41
    // distance, then 24× group 40 (inverse insert matrix + transform
    // matrix, column-major 4x3 each).
    private func parseSpatialFilter(at startIdx: Int) throws {
        var filter = DXFSpatialFilterEntry()
        var idx = startIdx + 1
        var currentPoint: Vector3?
        var matrices: [Double] = []
        var frontOn = false
        var backOn = false
        var inXDictionary = false
        while idx < pairs.count {
            let (code, value) = pairs[idx]
            if code == 0 { break }
            idx += 1
            switch code {
            case 5, 105:
                if filter.handle == 0 { filter.handle = parseHandle(value) }
            case 102:
                inXDictionary = value.contains("ACAD_XDICTIONARY")
                if value == "}" { inXDictionary = false }
            case 360:
                if inXDictionary { filter.extDictHandle = parseHandle(value) }
            case 10:
                if let p = currentPoint { filter.pointsOCS.append(p) }
                currentPoint = Vector3(x: d(value), y: 0, z: 0)
            case 20:
                currentPoint?.y = d(value)
            case 71:
                filter.enabled = i(value) != 0
            case 72:
                frontOn = i(value) != 0
            case 73:
                backOn = i(value) != 0
            case 40:
                if frontOn, filter.frontDistance == nil {
                    filter.frontDistance = d(value)
                } else {
                    matrices.append(d(value))
                }
            case 41:
                if backOn { filter.backDistance = d(value) }
            default:
                break
            }
        }
        if let p = currentPoint { filter.pointsOCS.append(p) }
        if matrices.count >= 12 {
            filter.inverseMatrix = Array(matrices.prefix(12))
            filter.transformMatrix = Array(matrices.dropFirst(12).prefix(12))
        }
        if filter.handle != 0 { spatialFilters[filter.handle] = filter }
        pos = idx
    }

    // PDFDEFINITION (AcDbPdfDefinition): 1 = filename, 2 = page name.
    private func parsePdfDefinition(at startIdx: Int) throws {
        var entry = DXFPdfDefinitionEntry()
        var idx = startIdx + 1
        while idx < pairs.count {
            let (code, value) = pairs[idx]
            if code == 0 { break }
            idx += 1
            switch code {
            case 5, 105:
                if entry.handle == 0 { entry.handle = parseHandle(value) }
            case 1:
                entry.filename = decode(value)
            case 2:
                entry.pageName = decode(value)
            default:
                break
            }
        }
        if entry.handle != 0 { pdfDefinitions[entry.handle] = entry }
        pos = idx
    }

    private func parseXRecord(at startIdx: Int) throws {
        var handle: UInt32 = 0
        var groups: [(code: Int, value: String)] = []
        var idx = startIdx + 1
        while idx < pairs.count {
            let (code, value) = pairs[idx]
            if code == 0 { break }
            idx += 1
            if (code == 5 || code == 105), handle == 0 { handle = parseHandle(value) }
            groups.append((code, value))
        }
        if handle != 0 { xrecordGroups[handle] = groups }
        pos = idx
    }

    private func parseMlineStyle(at startIdx: Int) throws {
        var idx = startIdx + 1
        var style = DXFMlineStyleEntry()
        var inStyleSubclass = false
        var currentElement: DXFMlineStyleElement?

        func flushElement() {
            guard let element = currentElement else { return }
            style.elements.append(element)
            currentElement = nil
        }

        while idx < pairs.count {
            let (code, value) = pairs[idx]
            if code == 0 { break }
            idx += 1

            if code == 5 && style.handle == 0 {
                style.handle = parseHandle(value)
                continue
            }
            if code == 100 {
                inStyleSubclass = value.caseInsensitiveCompare("AcDbMlineStyle") == .orderedSame
                continue
            }
            guard inStyleSubclass else { continue }

            switch code {
            case 2:  style.name = decode(value)
            case 70: style.flags = i(value)
            case 3:  style.desc = decode(value)
            case 51: style.startAngle = d(value)
            case 52: style.endAngle = d(value)
            case 71:
                style.elements.reserveCapacity(max(0, i(value)))
            case 49:
                flushElement()
                currentElement = DXFMlineStyleElement(offset: d(value))
            case 62:
                if currentElement != nil {
                    currentElement?.color = i32(value)
                } else {
                    style.fillColor = i32(value)
                }
            case 6:
                if currentElement != nil {
                    currentElement?.lineType = decode(value)
                }
            default:
                break
            }
        }
        flushElement()
        pos = idx
        if style.name.isEmpty { style.name = "STANDARD" }
        mlineStyles.append(style)
    }

    private func parseMLeaderStyle(at startIdx: Int) throws {
        var idx = startIdx + 1
        var style = DXFMLeaderStyleEntry()
        var inStyleSubclass = false

        while idx < pairs.count {
            let (code, value) = pairs[idx]
            if code == 0 { break }
            idx += 1

            if code == 5 {
                style.handle = parseHandle(value)
                continue
            }
            if code == 100 {
                inStyleSubclass = value.caseInsensitiveCompare("AcDbMLeaderStyle") == .orderedSame
                continue
            }
            guard inStyleSubclass else { continue }

            switch code {
            case 3: style.name = decode(value)
            case 90: style.maxLeaderPoints = max(2, i(value))
            case 170: style.contentType = i(value)
            case 173: style.pathType = i(value)
            case 42: style.landingGap = d(value)
            case 43: style.doglegLength = d(value)
            case 44: style.arrowSize = d(value)
            case 45: style.textHeight = d(value)
            case 341: style.arrowheadHandle = parseHandle(value)
            case 174: style.leftAttachment = i(value)
            case 175: style.textAngleType = i(value)
            case 176: style.textAlignment = i(value)
            case 178: style.rightAttachment = i(value)
            case 297: style.alwaysLeftJustify = i(value) != 0
            case 271: style.attachmentDirection = i(value)
            case 272: style.bottomAttachment = i(value)
            case 273: style.topAttachment = i(value)
            case 47: style.blockScale = d(value)
            case 141: style.blockRotation = d(value)
            case 290: style.landingEnabled = i(value) != 0
            case 291: style.doglegEnabled = i(value) != 0
            case 292: style.textFrameEnabled = i(value) != 0
            case 342: style.textStyleHandle = parseHandle(value)
            case 343: style.blockContentHandle = parseHandle(value)
            default: break
            }
        }
        pos = idx
        if style.name.isEmpty { style.name = "Standard" }
        if style.handle != 0 { mleaderStyles.append(style) }
    }

    private func parseSortEntsTable(at startIdx: Int) throws {
        var idx = startIdx + 1
        var objectHandle: UInt32 = 0
        var ownerHandle: UInt32 = 0
        var entityHandles: [UInt32] = []
        var sortHandles: [UInt32] = []
        var inSortEntsSubclass = false

        while idx < pairs.count {
            let (code, value) = pairs[idx]
            if code == 0 { break }
            idx += 1

            if code == 100 {
                if value.caseInsensitiveCompare("AcDbSortentsTable") == .orderedSame {
                    inSortEntsSubclass = true
                }
                continue
            }

            if !inSortEntsSubclass {
                if code == 5 && objectHandle == 0 {
                    objectHandle = parseHandle(value)
                }
                continue
            }

            switch code {
            case 330:
                if ownerHandle == 0 { ownerHandle = parseHandle(value) }
            case 331:
                entityHandles.append(parseHandle(value))
            case 5:
                sortHandles.append(parseHandle(value))
            default:
                break
            }
        }
        pos = idx

        guard ownerHandle != 0 else { return }
        var mapping: [UInt32: UInt32] = [:]
        mapping.reserveCapacity(min(entityHandles.count, sortHandles.count))
        for (entityHandle, sortHandle) in zip(entityHandles, sortHandles)
            where entityHandle != 0 {
            mapping[entityHandle] = sortHandle
        }
        guard !mapping.isEmpty else { return }
        sortEntsTables.append(DXFSortEntsTable(
            handle: objectHandle,
            ownerHandle: ownerHandle,
            sortHandlesByEntity: mapping))
    }

    private func parseTableStyle(at startIdx: Int) throws {
        var idx = startIdx + 1
        var handle: UInt32 = 0
        var horizontalMargin: Double?
        var verticalMargin: Double?
        var rowStyleAlignmentCodes: [Int] = []
        var suppressTitle = false
        var suppressHeader = false
        var inTableStyle = false

        while idx < pairs.count {
            let (code, value) = pairs[idx]
            if code == 0 { break }
            idx += 1

            if code == 5 {
                handle = parseHandle(value)
                continue
            }
            if code == 100 {
                inTableStyle = value.caseInsensitiveCompare("AcDbTableStyle") == .orderedSame
                continue
            }
            guard inTableStyle else { continue }

            switch code {
            case 40:
                if horizontalMargin == nil { horizontalMargin = max(0, d(value)) }
            case 41:
                if verticalMargin == nil { verticalMargin = max(0, d(value)) }
            case 170:
                let alignmentCode = i(value)
                if (1...9).contains(alignmentCode) {
                    rowStyleAlignmentCodes.append(alignmentCode)
                }
            case 280:
                suppressTitle = i(value) != 0
            case 281:
                suppressHeader = i(value) != 0
            default:
                break
            }
        }
        pos = idx

        guard handle != 0 else { return }
        // The row-style blocks repeat in data/title/header order.
        func alignmentCode(at index: Int) -> Int? {
            rowStyleAlignmentCodes.indices.contains(index)
                ? rowStyleAlignmentCodes[index]
                : rowStyleAlignmentCodes.first
        }
        tableStylesByHandle[handle] = TableStyleInfo(
            horizontalMargin: horizontalMargin ?? 0,
            verticalMargin: verticalMargin ?? horizontalMargin ?? 0,
            dataAlignmentCode: alignmentCode(at: 0),
            titleAlignmentCode: alignmentCode(at: 1),
            headerAlignmentCode: alignmentCode(at: 2),
            suppressTitle: suppressTitle,
            suppressHeader: suppressHeader)
    }

    private func resolveTableObjectGraphs() {
        guard !rawObjects.isEmpty else { return }

        func recordHandle(_ record: DXFRawRecord) -> UInt32? {
            for group in record.groups where group.code == 5 || group.code == 105 {
                let handle = parseHandle(group.value)
                if handle != 0 { return handle }
            }
            return nil
        }

        func referencedHandles(_ groups: [DataTableRawDXFGroup]) -> Set<UInt32> {
            var result = Set<UInt32>()
            for group in groups {
                let isHandleCode = ((320...369).contains(group.code) && group.code != 330)
                    || (390...399).contains(group.code)
                    || group.code == 480
                    || group.code == 481
                guard isHandleCode else { continue }
                let handle = parseHandle(group.value)
                if handle != 0 { result.insert(handle) }
            }
            return result
        }

        var objectsByHandle: [UInt32: DXFRawRecord] = [:]
        for record in rawObjects {
            if let handle = recordHandle(record) { objectsByHandle[handle] = record }
        }

        func attach(to entities: [DXFEntity]) {
            for entity in entities {
                if let table = entity as? DXFTableEntity,
                   var payload = table.data.nativeDXFPayload {
                    var pending = Array(referencedHandles(payload.rawGroups))
                    var visited = Set<UInt32>()
                    var records: [DXFRawRecord] = []
                    while let handle = pending.popLast() {
                        guard visited.insert(handle).inserted,
                              let record = objectsByHandle[handle] else { continue }
                        records.append(record)
                        pending.append(contentsOf: referencedHandles(record.groups))
                    }
                    var requiredClassNames = Set(records.map { $0.type.uppercased() })
                    requiredClassNames.insert("ACAD_TABLE")
                    payload.requiredClasses = rawClasses.filter { record in
                        record.groups.contains { group in
                            group.code == 1
                                && requiredClassNames.contains(
                                    group.value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())
                        }
                    }
                    payload.referencedObjects = records
                    table.data.nativeDXFPayload = payload
                }
                if let block = entity as? DXFBlockEntity { attach(to: block.entities) }
            }
        }

        attach(to: entities)
        for block in blocks { attach(to: block.entities) }
    }

    private func resolveTableStyles() {
        guard !tableStylesByHandle.isEmpty else { return }

        func applyStyleAlignment(_ style: TableStyleInfo, to table: DXFTableEntity) {
            // Row 0 is the title row and the next row the column-heading
            // row, unless the style or the table entity suppresses either; all other rows
            // take the data row style. Only cells with no explicit
            // group-170 override inherit (parseTable leaves those nil).
            let titleSuppressed = style.suppressTitle || table.titleSuppressedOverride
            let headerSuppressed = style.suppressHeader || table.headerSuppressedOverride
            let titleRow: Int? = titleSuppressed ? nil : 0
            let headerRow: Int? = headerSuppressed ? nil : (titleSuppressed ? 0 : 1)
            for rowIndex in table.data.rows.indices {
                let code: Int?
                if rowIndex == titleRow {
                    code = style.titleAlignmentCode
                } else if rowIndex == headerRow {
                    code = style.headerAlignmentCode
                } else {
                    code = style.dataAlignmentCode
                }
                guard let code, (1...9).contains(code) else { continue }
                let inherited = Self.tableAlignment(fromCode: code)
                for cellIndex in table.data.rows[rowIndex].cells.indices
                where table.data.rows[rowIndex].cells[cellIndex].horizontalAlignment == nil {
                    table.data.rows[rowIndex].cells[cellIndex].horizontalAlignment =
                        inherited.horizontal
                    table.data.rows[rowIndex].cells[cellIndex].verticalAlignment =
                        inherited.vertical
                }
            }

            // Keep column/table defaults in step where every visible
            // cell in the column now agrees on one alignment.
            for columnIndex in table.data.columns.indices {
                let alignments = Set(table.data.rows.compactMap { row -> DataTableCellAlignment? in
                    guard row.cells.indices.contains(columnIndex) else { return nil }
                    let cell = row.cells[columnIndex]
                    return cell.coveredByMerge ? nil : cell.horizontalAlignment
                })
                if alignments.count == 1, let only = alignments.first {
                    table.data.columns[columnIndex].alignment = only
                }
            }
            if let dataCode = style.dataAlignmentCode, (1...9).contains(dataCode) {
                table.data.cellAlignment = Self.tableAlignment(fromCode: dataCode).horizontal
            }
        }

        func resolve(_ list: [DXFEntity]) {
            for entity in list {
                if let table = entity as? DXFTableEntity,
                   let handleValue = table.data.nativeDXFPayload?.tableStyleHandle,
                   let style = tableStylesByHandle[parseHandle(handleValue)] {
                    table.data.horizontalTextMargin = style.horizontalMargin
                    table.data.verticalTextMargin = style.verticalMargin
                    applyStyleAlignment(style, to: table)
                }
                if let block = entity as? DXFBlockEntity {
                    resolve(block.entities)
                }
            }
        }

        resolve(entities)
        for block in blocks {
            resolve(block.entities)
        }
    }

    private func parseLayout(at startIdx: Int) throws {
        var properties: [(Int, String)] = []
        var idx = startIdx + 1
        while idx < pairs.count {
            let (code, value) = pairs[idx]
            if code == 0 { break }
            properties.append((code, value))
            idx += 1
        }
        pos = idx

        guard let subclassIndex = properties.firstIndex(where: {
            $0.0 == 100 && $0.1.caseInsensitiveCompare("AcDbLayout") == .orderedSame
        }) else { return }

        // Strict two-state split: codes 1, 70, and 76 repeat with different
        // meanings on each side of the AcDbLayout marker. Plot settings
        // come from the pre-marker half; tab identity from the post-marker.
        let plotProperties = properties[..<subclassIndex]
        let layoutProperties = properties[properties.index(after: subclassIndex)...]
        guard let name = layoutProperties.first(where: { $0.0 == 1 })?.1,
              !name.isEmpty else { return }

        let tabOrder = layoutProperties.first(where: { $0.0 == 71 })
            .map { i($0.1) } ?? Int.max
        let blockRecordHandle = layoutProperties.last(where: { $0.0 == 330 })
            .map { parseHandle($0.1) } ?? 0

        var minimumLimits = Vector3.zero
        var maximumLimits = Vector3(x: 12, y: 9, z: 0)
        for (code, value) in layoutProperties {
            switch code {
            case 10: minimumLimits.x = d(value)
            case 20: minimumLimits.y = d(value)
            case 11: maximumLimits.x = d(value)
            case 21: maximumLimits.y = d(value)
            default: break
            }
        }

        var paperName: String? = nil
        var paperWidthMM: Double? = nil
        var paperHeightMM: Double? = nil
        var marginLM: Double? = nil
        var marginBM: Double? = nil
        var marginRM: Double? = nil
        var marginTM: Double? = nil
        var plotPaperUnits: Int = 0
        var plotRotation: Int = 0
        var pageSetupName = ""
        var plotConfigName = ""
        var canonicalMediaName = ""
        var plotViewName = ""
        var styleSheet = ""
        var plotOriginXMM = 0.0
        var plotOriginYMM = 0.0
        var plotWindowMinX = 0.0
        var plotWindowMinY = 0.0
        var plotWindowMaxX = 0.0
        var plotWindowMaxY = 0.0
        var customScaleNumerator = 1.0
        var customScaleDenominator = 1.0
        var plotFlags = 0
        var plotType = 5
        var standardScaleType = 0
        var shadePlotMode = 0
        var shadePlotResolution = 2
        var shadePlotCustomDPI = 300
        var standardScaleFactor = 1.0
        var paperImageOriginX = 0.0
        var paperImageOriginY = 0.0

        for (code, value) in plotProperties {
            switch code {
            case 1: pageSetupName = value
            case 2: plotConfigName = value
            case 4:
                canonicalMediaName = value
                if !value.isEmpty { paperName = value }
            case 6: plotViewName = value
            case 7: styleSheet = value
            case 40: marginLM = d(value)
            case 41: marginBM = d(value)
            case 42: marginRM = d(value)
            case 43: marginTM = d(value)
            case 44: paperWidthMM = d(value)
            case 45: paperHeightMM = d(value)
            case 46: plotOriginXMM = d(value)
            case 47: plotOriginYMM = d(value)
            case 48: plotWindowMinX = d(value)
            case 49: plotWindowMinY = d(value)
            case 70: plotFlags = i(value) & ~1024
            case 72: plotPaperUnits = i(value)
            case 73: plotRotation = i(value)
            case 74: plotType = i(value)
            case 75: standardScaleType = i(value)
            case 76: shadePlotMode = i(value)
            case 77: shadePlotResolution = i(value)
            case 78: shadePlotCustomDPI = i(value)
            case 140: plotWindowMaxX = d(value)
            case 141: plotWindowMaxY = d(value)
            case 142: customScaleNumerator = d(value)
            case 143: customScaleDenominator = d(value)
            case 147: standardScaleFactor = d(value)
            case 148: paperImageOriginX = d(value)
            case 149: paperImageOriginY = d(value)
            default: break
            }
        }

        var layoutFlags = 0
        for (code, value) in layoutProperties {
            switch code {
            case 70: layoutFlags = i(value)
            default: break
            }
        }

        // XDATA-only plot extras (appid ZEPHYR_PLOT): 8× code-1070 ints after
        // the 1001 marker — transparency, vector/raster DPI, merge control,
        // layer-info, hyperlinks, capture-fonts, convert-to-geometry.
        var plotTransparency = false
        var pdfOptions = PDFOptions()
        let propArray = Array(properties)
        if let xIdx = propArray.firstIndex(where: {
            $0.0 == 1001 && $0.1.caseInsensitiveCompare("ZEPHYR_PLOT") == .orderedSame
        }) {
            var ints: [Int] = []
            var j = propArray.index(after: xIdx)
            while j < propArray.endIndex, propArray[j].0 == 1070, ints.count < 8 {
                ints.append(i(propArray[j].1))
                j = propArray.index(after: j)
            }
            if ints.count == 8 {
                plotTransparency = ints[0] != 0
                pdfOptions = PDFOptions(
                    vectorDPI: ints[1], rasterDPI: ints[2],
                    mergeControl: ints[3] == 1 ? .mergeLines : .overwriteLines,
                    includeLayerInfo: ints[4] != 0, includeHyperlinks: ints[5] != 0,
                    captureFonts: ints[6] != 0, convertTextToGeometry: ints[7] != 0)
            }
        }

        layouts.append(DXFLayoutEntry(
            name: name,
            tabOrder: tabOrder,
            blockRecordHandle: blockRecordHandle,
            minimumLimits: minimumLimits,
            maximumLimits: maximumLimits,
            paperName: paperName,
            paperWidthMM: paperWidthMM,
            paperHeightMM: paperHeightMM,
            marginLM: marginLM,
            marginBM: marginBM,
            marginRM: marginRM,
            marginTM: marginTM,
            plotPaperUnits: plotPaperUnits,
            plotRotation: plotRotation,
            pageSetupName: pageSetupName,
            plotConfigName: plotConfigName,
            canonicalMediaName: canonicalMediaName,
            plotViewName: plotViewName,
            styleSheet: styleSheet,
            plotOriginXMM: plotOriginXMM,
            plotOriginYMM: plotOriginYMM,
            plotWindowMinX: plotWindowMinX,
            plotWindowMinY: plotWindowMinY,
            plotWindowMaxX: plotWindowMaxX,
            plotWindowMaxY: plotWindowMaxY,
            customScaleNumerator: customScaleNumerator,
            customScaleDenominator: customScaleDenominator,
            plotFlags: plotFlags,
            plotType: plotType,
            standardScaleType: standardScaleType,
            shadePlotMode: shadePlotMode,
            shadePlotResolution: shadePlotResolution,
            shadePlotCustomDPI: shadePlotCustomDPI,
            standardScaleFactor: standardScaleFactor,
            paperImageOriginX: paperImageOriginX,
            paperImageOriginY: paperImageOriginY,
            layoutFlags: layoutFlags,
            plotTransparency: plotTransparency,
            pdfOptions: pdfOptions))
    }

    /// Standalone PLOTSETTINGS object (named page setup). Codes 1/70/76 are
    /// unambiguous here (no AcDbLayout half); bit 1024 of 70 is ModelType scope.
    private func parsePlotSettings(at startIdx: Int) throws {
        var properties: [(Int, String)] = []
        var idx = startIdx + 1
        while idx < pairs.count {
            let (code, value) = pairs[idx]
            if code == 0 { break }
            properties.append((code, value))
            idx += 1
        }
        pos = idx

        var handle: UInt32 = 0
        var ownerHandle: UInt32 = 0
        var name = ""
        var plotConfigName = ""
        var canonicalMediaName = ""
        var paperName: String? = nil
        var plotViewName = ""
        var styleSheet = ""
        var marginLM = 0.0, marginBM = 0.0, marginRM = 0.0, marginTM = 0.0
        var paperWidthMM = 0.0, paperHeightMM = 0.0
        var plotOriginXMM = 0.0, plotOriginYMM = 0.0
        var plotWindowMinX = 0.0, plotWindowMinY = 0.0
        var plotWindowMaxX = 0.0, plotWindowMaxY = 0.0
        var customScaleNumerator = 1.0, customScaleDenominator = 1.0
        var plotFlagsRaw = 0
        var plotPaperUnits = 0, plotRotation = 0
        var plotType = 5, standardScaleType = 0
        var shadePlotMode = 0, shadePlotResolution = 2, shadePlotCustomDPI = 300
        var standardScaleFactor = 1.0
        var paperImageOriginX = 0.0, paperImageOriginY = 0.0
        var plotTransparency = false
        var pdfOptions = PDFOptions()
        var xdataInts: [Int] = []
        var inPlotXData = false
        for (code, value) in properties {
            switch code {
            case 5, 105: if handle == 0 { handle = parseHandle(value) }
            case 330: if ownerHandle == 0 { ownerHandle = parseHandle(value) }
            case 1: name = value
            case 2: plotConfigName = value
            case 4:
                canonicalMediaName = value
                if !value.isEmpty { paperName = value }
            case 6: plotViewName = value
            case 7: styleSheet = value
            case 40: marginLM = d(value)
            case 41: marginBM = d(value)
            case 42: marginRM = d(value)
            case 43: marginTM = d(value)
            case 44: paperWidthMM = d(value)
            case 45: paperHeightMM = d(value)
            case 46: plotOriginXMM = d(value)
            case 47: plotOriginYMM = d(value)
            case 48: plotWindowMinX = d(value)
            case 49: plotWindowMinY = d(value)
            case 70: plotFlagsRaw = i(value)
            case 72: plotPaperUnits = i(value)
            case 73: plotRotation = i(value)
            case 74: plotType = i(value)
            case 75: standardScaleType = i(value)
            case 76: shadePlotMode = i(value)
            case 77: shadePlotResolution = i(value)
            case 78: shadePlotCustomDPI = i(value)
            case 140: plotWindowMaxX = d(value)
            case 141: plotWindowMaxY = d(value)
            case 142: customScaleNumerator = d(value)
            case 143: customScaleDenominator = d(value)
            case 147: standardScaleFactor = d(value)
            case 148: paperImageOriginX = d(value)
            case 149: paperImageOriginY = d(value)
            case 1001:
                inPlotXData = value.caseInsensitiveCompare("ZEPHYR_PLOT") == .orderedSame
                if !inPlotXData { xdataInts = [] }
            case 1070:
                if inPlotXData, xdataInts.count < 8 { xdataInts.append(i(value)) }
            default: break
            }
        }
        guard !name.isEmpty else { return }
        if xdataInts.count == 8 {
            plotTransparency = xdataInts[0] != 0
            pdfOptions = PDFOptions(
                vectorDPI: xdataInts[1], rasterDPI: xdataInts[2],
                mergeControl: xdataInts[3] == 1 ? .mergeLines : .overwriteLines,
                includeLayerInfo: xdataInts[4] != 0, includeHyperlinks: xdataInts[5] != 0,
                captureFonts: xdataInts[6] != 0, convertTextToGeometry: xdataInts[7] != 0)
        }
        let isModelType = plotFlagsRaw & 1024 != 0
        let settings = CADPlotSettings(
            paperName: paperName,
            paperWidthMM: paperWidthMM, paperHeightMM: paperHeightMM,
            marginLM: marginLM, marginBM: marginBM,
            marginRM: marginRM, marginTM: marginTM,
            plotPaperUnits: plotPaperUnits, plotRotation: plotRotation,
            pageSetupName: name,
            plotConfigName: plotConfigName,
            canonicalMediaName: canonicalMediaName,
            plotViewName: plotViewName,
            styleSheet: styleSheet,
            plotOriginXMM: plotOriginXMM, plotOriginYMM: plotOriginYMM,
            plotWindowMinX: plotWindowMinX, plotWindowMinY: plotWindowMinY,
            plotWindowMaxX: plotWindowMaxX, plotWindowMaxY: plotWindowMaxY,
            customScaleNumerator: customScaleNumerator,
            customScaleDenominator: customScaleDenominator,
            standardScaleFactor: standardScaleFactor,
            paperImageOriginX: paperImageOriginX, paperImageOriginY: paperImageOriginY,
            plotFlags: plotFlagsRaw,
            plotType: plotType,
            standardScaleType: standardScaleType,
            shadePlotMode: shadePlotMode,
            shadePlotResolution: shadePlotResolution,
            shadePlotCustomDPI: shadePlotCustomDPI,
            layoutFlags: 0,
            plotTransparency: plotTransparency,
            pdfOptions: pdfOptions)
        plotSettingsEntries.append(DXFPlotSettingsEntry(
            handle: handle, ownerHandle: ownerHandle, name: name,
            settings: settings, isModelType: isModelType))
    }

    private func resolveImageReferences() {
        guard !imagedefs.isEmpty else { return }
        var pathByHandle: [UInt32: String] = [:]
        for def in imagedefs where def.handle != 0 && !def.name_p.isEmpty {
            pathByHandle[def.handle] = def.name_p
        }
        guard !pathByHandle.isEmpty else { return }

        func resolve(_ list: [DXFEntity]) {
            for entity in list {
                if let image = entity as? DXFImageEntity, let path = pathByHandle[image.ref] {
                    image.imageFilePath = path
                }
                if let block = entity as? DXFBlockEntity { resolve(block.entities) }
            }
        }

        resolve(entities)
        for block in blocks { resolve(block.entities) }
    }

    /// Attach filename/page/dictionary-name from PDFDEFINITION objects
    /// onto their underlay instances (mirrors resolveImageReferences).
    private func resolveUnderlayReferences() {
        guard !pdfDefinitions.isEmpty else { return }
        func resolve(_ list: [DXFEntity]) {
            for entity in list {
                if let underlay = entity as? DXFUnderlayEntity,
                   let def = pdfDefinitions[underlay.ref] {
                    underlay.filePath = def.filename
                    underlay.pageName = def.pageName
                    if let dictName = objectDictionaryNameByHandle[underlay.ref],
                       !dictName.isEmpty {
                        underlay.definitionName = dictName
                    } else {
                        underlay.definitionName = (def.filename as NSString)
                            .lastPathComponent
                            .replacingOccurrences(of: "\\", with: "/")
                        underlay.definitionName = (underlay.definitionName as NSString)
                            .deletingPathExtension
                    }
                }
                if let block = entity as? DXFBlockEntity { resolve(block.entities) }
            }
        }
        resolve(entities)
        for block in blocks { resolve(block.entities) }
    }

    private func resolveMlineStyles() {
        var byHandle: [UInt32: DXFMlineStyleEntry] = [:]
        var byName: [String: DXFMlineStyleEntry] = [:]
        for style in mlineStyles {
            if style.handle != 0 {
                byHandle[style.handle] = style
            }
            let key = style.name.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if !key.isEmpty {
                byName[key] = style
            }
        }
        guard !byHandle.isEmpty || !byName.isEmpty else { return }

        func resolve(_ list: [DXFEntity]) {
            for entity in list {
                if let mline = entity as? DXFMlineEntity {
                    if mline.styleHandle != 0, let style = byHandle[mline.styleHandle] {
                        mline.resolvedStyle = style
                    } else {
                        let key = mline.styleName.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                        mline.resolvedStyle = byName[key] ?? byName["STANDARD"]
                    }
                }
                if let block = entity as? DXFBlockEntity {
                    resolve(block.entities)
                }
            }
        }

        resolve(entities)
        for block in blocks { resolve(block.entities) }
    }

    // MARK: - BLOCKS section

    private func parseBlocks() throws {
        while pos < pairs.count {
            let (c, v) = pairs[pos]
            if c == 0 && v == "ENDSEC" { pos += 1; return }

            if c == 0 && v == "BLOCK" {
                // Skip the 0/BLOCK pair - we'll handle it in parseBlock
                let blockStart = pos
                pos += 1
                if let block = try parseBlock(at: blockStart) {
                    blocks.append(block)
                }
            } else {
                pos += 1
            }
        }
    }

    private func parseBlock(at startPos: Int) throws -> DXFBlockEntity? {
        let block = DXFBlockEntity()

        // Read header properties until next 0-pair (entity type or ENDBLK)
        while pos < pairs.count {
            let (c, v) = pairs[pos]; pos += 1
            if c == 0 {
                // Back up so entity loop sees this 0-pair
                pos -= 1
                break
            }
            switch c {
            case 1:   block.xrefPath = v
            case 2:   block.name = v
            case 5:   block.handle = parseHandle(v)
            case 8:   block.layer = v
            case 10:  block.basePoint.x = d(v)
            case 20:  block.basePoint.y = d(v)
            case 30:  block.basePoint.z = d(v)
            case 70:  block.flags = i(v)
            default:  break
            }
        }

        // Parse entities inside block until ENDBLK
        while pos < pairs.count {
            let (c, v) = pairs[pos]
            if c == 0 && v == "ENDBLK" {
                pos += 1  // consume ENDBLK, done
                break
            }
            if c == 0 {
                if let entity = try parseEntity(at: &pos) {
                    if let insert = entity as? DXFInsertEntity {
                        try collectInsertAttributes(insert)
                    }
                    block.entities.append(entity)
                }
            } else {
                pos += 1
            }
        }

        return block
    }

    // MARK: - Helpers

    func applyCommon(_ pairs: [(Int, String)], to entity: DXFEntity) {
        let __ptCommon = DXFProfile.tic()
        defer { DXFProfile.toc(__ptCommon, "    applyCommon (shared attributes)") }
        var inAppData = false
        var currentAppBlock: [(code: Int, value: Any)] = []
        var groupTransparency: Int32?
        var xdataTransparency: Int32?
        var activeXDataApp: String?
        
        func flushAppBlock() {
            if !currentAppBlock.isEmpty {
                entity.appData.append(currentAppBlock)
                currentAppBlock = []
            }
        }
        
        for (c, v) in pairs {
            if c == 102 {
                let t = v.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("{") {
                    flushAppBlock()
                    inAppData = true
                    currentAppBlock = [(102, String(t.dropFirst()))]
                } else if t == "}" {
                    if inAppData {
                        currentAppBlock.append((102, "}"))
                        flushAppBlock()
                        inAppData = false
                    }
                }
                continue
            }
            if inAppData {
                currentAppBlock.append((c, v))
            }
            switch c {
            case 5:   entity.handle = parseHandle(v)
            case 6:   entity.lineType = decode(v)
            case 8:   entity.layer = decode(v)
            case 39:  entity.thickness = d(v)
            case 48:  entity.ltypeScale = d(v)
            case 60:  entity.visible = i(v) == 0
            case 62:  entity.color = i32(v)
            case 67:  entity.space = i(v)
            case 210: entity.extrusion.x = d(v); entity.haveExtrusion = true
            case 220: entity.extrusion.y = d(v)
            case 230: entity.extrusion.z = d(v)
            case 330:
                if !inAppData, entity.parentHandle == 0 {
                    entity.parentHandle = parseHandle(v)
                }
            case 370: entity.lWeight = dxfLineWeightVal(v)
            case 390: entity.plotStyleHandle = parseHandle(v)
            case 420: entity.color24 = i32(v)
            case 430: entity.colorName = decode(v)
            case 440:
                groupTransparency = i32(v)
            case 1001:
                activeXDataApp = decode(v).trimmingCharacters(in: .whitespacesAndNewlines)
                entity.extendedData.append((c, decode(v)))
            case 1000, 1002, 1003, 1004, 1005:
                entity.extendedData.append((c, decode(v)))
            case 1010, 1011, 1012, 1013:
                entity.extendedData.append((c, d(v)))
            case 1020, 1021, 1022, 1023: break
            case 1040, 1041, 1042:
                if !inAppData { entity.extendedData.append((c, d(v))) }
            case 1070:
                if !inAppData { entity.extendedData.append((c, i(v))) }
            case 1071:
                if !inAppData {
                    let value = i32(v)
                    entity.extendedData.append((c, value))
                    if activeXDataApp?.caseInsensitiveCompare("AcCmTransparency") == .orderedSame {
                        xdataTransparency = value
                    }
                }
            default:  break
            }
        }
        if inAppData { flushAppBlock() }
        entity.transparency = groupTransparency ?? xdataTransparency ?? entity.transparency
    }

    /// Decode string through text codec
    func decode(_ s: String) -> String {
        return textCodec.toUtf8(s)
    }

    func d(_ s: String) -> Double { return Double(s) ?? 0.0 }
    func i(_ s: String) -> Int { return Int(s) ?? 0 }
    func i32(_ s: String) -> Int32 { return Int32(s) ?? 0 }
    /// Handles are bare ASCII hex ("0", "1F3"), and the pair scanner has already trimmed the value.
    ///
    /// Parsing the digits directly avoids the `String` that `trimmingCharacters(in:)` allocates plus
    /// the generic radix parser, on a call that happens once per entity (code 5) and again for 330/390.
    /// Anything that is not 1-8 hex digits falls back to the original expression, so the accepted
    /// inputs and the failure result (0) are unchanged.
    func parseHandle(_ s: String) -> UInt32 {
        var value: UInt32 = 0
        var digits = 0
        for byte in s.utf8 {
            let digit: UInt32
            switch byte {
            case 0x30...0x39: digit = UInt32(byte - 0x30)
            case 0x41...0x46: digit = UInt32(byte - 0x41 + 10)
            case 0x61...0x66: digit = UInt32(byte - 0x61 + 10)
            default: return UInt32(s.trimmingCharacters(in: .whitespacesAndNewlines), radix: 16) ?? 0
            }
            digits += 1
            if digits > 8 { return UInt32(s.trimmingCharacters(in: .whitespacesAndNewlines), radix: 16) ?? 0 }
            value = value << 4 | digit
        }
        return value
    }
    func dxfLineWeightVal(_ s: String) -> DXFLineWidth { return DXFLineWidth.fromDXF(Int(s) ?? -3) }
}

// MARK: - DXF Header data container

public struct DXFHeaderData {
    public var acadVer: String = ""
    public var codePage: String = ""
    public var insBase: Vector3 = .zero
    public var extMin: Vector3 = .zero
    public var extMax: Vector3 = .zero
    public var currentLayer: String = "0"
    public var textSize: Double = 2.5
    public var ltScale: Double = 1.0
    public var celScale: Double = 1.0
    public var currentColor: Int32 = 256
    public var currentLinetype: String = "BYLAYER"
    public var currentLineWeight: Int = -1
    public var lUnits: Int = 2
    public var luPrec: Int = 4
    public var insUnits: Int = 0
    public var measurement: Int = 1
    /// Generic capture of ALL header variables (including unknowns)
    public var headerVars: [String: Any] = [:]
}