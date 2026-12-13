import Foundation

// =========================================================================
// MARK: - DWGFileHeader
//
// Native DWG container parser: version sniffing plus the R13-R2000
// linear (AC15) and R2004/R2010/R2013/R2018 paged (AC18) file headers,
// page map, and section map. Ported from acadrust
// src/io/dwg/dwg_reader.rs read_file_header / read_file_metadata /
// read_file_header_ac15 / read_file_header_ac18 / read_page_map_ac18 /
// read_section_map_ac18 (MPL-2.0; see NativeDWGCodec.swift for the full
// provenance chain).
//
// R2007 (AC21, Reed-Solomon pages) and pre-R13 (R11/R12) containers are
// identified by tier but not walked yet — see DWGHeaderError.unsupportedTier.
// Entity/object decode is the next layer up (NativeDWGCodec.readImport).
// =========================================================================

public enum DWGHeaderError: Error, LocalizedError {
    case truncated(String)
    case unsupportedVersion(String)
    case unsupportedTier(String)
    case invalidFormat(String)
    case sectionMapMissing(Int)

    public var errorDescription: String? {
        switch self {
        case .truncated(let what): return "Truncated DWG file while reading \(what)"
        case .unsupportedVersion(let v): return "Unsupported DWG version: \(v)"
        case .unsupportedTier(let t): return "DWG tier not ported yet: \(t)"
        case .invalidFormat(let m): return "Invalid DWG file header: \(m)"
        case .sectionMapMissing(let id): return "AC18 section map page \(id) not in page records"
        }
    }
}

/// Version tiers, matching acadrust DwgVersion.
public enum DWGFileTier: String, Sendable {
    case ac9, ac12, ac15, ac18, ac21, ac24

    public static func from(versionString s: String) -> DWGFileTier? {
        switch s {
        case "AC1009", "AD1009": return .ac9
        case "AC1012", "AC1014", "AD1012", "AD1014": return .ac12
        case "AC1015", "AD1015": return .ac15
        case "AC1018", "AD1018": return .ac18
        case "AC1021", "AD1021": return .ac21
        case "AC1024", "AC1027", "AC1032", "AD1024", "AD1027", "AD1032": return .ac24
        default: return nil
        }
    }

    /// Container layout family this tier decodes with.
    public var headerFamily: String {
        switch self {
        case .ac9: return "pre-R13"
        case .ac12, .ac15: return "AC15-linear"
        case .ac18, .ac24: return "AC18-paged"
        case .ac21: return "AC21-paged"
        }
    }
}

public struct DWGSectionPage: Sendable {
    public var pageNumber: Int64
    /// Offset of this page's data within the decompressed section.
    public var offset: UInt64
    public var compressedSize: UInt64
    /// Max decompressed page size declared by the section descriptor.
    public var decompressedSize: UInt64
}

public struct DWGSectionDescriptor: Sendable {
    public var name: String
    /// Total section data size (field 0; despite the name, extraction
    /// allocates this many decompressed bytes — see DWGSectionReader).
    public var compressedSize: UInt64
    /// Max decompressed page size (field 2), not a section total.
    public var decompressedSize: UInt64
    public var encrypted: UInt64
    public var encoding: UInt64
    public var pageCount: UInt64
    public var pages: [DWGSectionPage] = []
}

public struct DWGFileHeaderInfo: Sendable {
    public var versionString: String
    public var tier: DWGFileTier
    public var maintenanceVersion: UInt8
    public var previewAddress: Int32
    public var dwgVersionByte: UInt8
    public var appReleaseVersion: UInt8
    public var codePage: UInt16
    public var securityType: Int32
    public var summaryInfoAddress: Int32
    public var vbaProjectAddress: Int32
    /// AC18 section descriptors in file order.
    public var sections: [DWGSectionDescriptor]
    /// AC18 page map: page id -> (fileOffset, pageSize).
    public var pageRecords: [Int32: (offset: Int64, size: Int64)] = [:]
    /// AC15 section locator records: name -> (fileOffset, size).
    public var sectionLocators: [String: (offset: Int64, size: Int64)]
    /// AC15 absolute base of the inferred AcDbObjects region.
    public var objectsBaseOffset: Int64
    /// AC15 header CRC-16 verified (nil when the record count is out of range).
    public var headerCRCValid: Bool?
    /// Non-fatal integrity notes (page checksum mismatches), mirroring
    /// acadrust's checksum-mismatch diagnostics.
    public var warnings: [String]
}

private struct DWGCursor {
    var bytes: [UInt8]
    var position: Int

    init(_ bytes: [UInt8], position: Int = 0) {
        self.bytes = bytes
        self.position = position
    }

    mutating func read(_ count: Int, what: String) throws -> [UInt8] {
        guard position >= 0, count >= 0, position + count <= bytes.count else {
            throw DWGHeaderError.truncated(what)
        }
        let out = Array(bytes[position..<(position + count)])
        position += count
        return out
    }

    mutating func u8(_ what: String) throws -> UInt8 { try read(1, what: what)[0] }

    mutating func u16le(_ what: String) throws -> UInt16 {
        let b = try read(2, what: what)
        return UInt16(b[0]) | (UInt16(b[1]) << 8)
    }

    mutating func i16le(_ what: String) throws -> Int16 {
        Int16(bitPattern: try u16le(what))
    }

    mutating func u32le(_ what: String) throws -> UInt32 {
        let b = try read(4, what: what)
        return UInt32(b[0]) | (UInt32(b[1]) << 8) | (UInt32(b[2]) << 16) | (UInt32(b[3]) << 24)
    }

    mutating func i32le(_ what: String) throws -> Int32 {
        Int32(bitPattern: try u32le(what))
    }

    mutating func u64le(_ what: String) throws -> UInt64 {
        let b = try read(8, what: what)
        var v: UInt64 = 0
        for i in 0..<8 { v |= UInt64(b[i]) << (8 * i) }
        return v
    }

    mutating func i64le(_ what: String) throws -> Int64 {
        Int64(bitPattern: try u64le(what))
    }

    mutating func skip(_ count: Int, what: String) throws {
        _ = try read(count, what: what)
    }
}

public enum DWGFileHeader {
    private static let maxSystemPageSize = 16 * 1024 * 1024
    private static let maxCompSize: Int32 = 10_000_000

    public static func parseHeaderInfo(bytes: [UInt8]) throws -> DWGFileHeaderInfo {
        guard bytes.count >= 6 else {
            throw DWGHeaderError.truncated("version string")
        }
        let versionString = String(bytes: bytes.prefix(6), encoding: .utf8)
            ?? bytes.prefix(6).map { String(format: "%02X", $0) }.joined()
        guard let tier = DWGFileTier.from(versionString: versionString) else {
            throw DWGHeaderError.unsupportedVersion(versionString)
        }
        switch tier {
        case .ac18, .ac24:
            return try parseAC18(bytes: bytes, versionString: versionString, tier: tier)
        case .ac12, .ac15:
            return try parseAC15(bytes: bytes, versionString: versionString, tier: tier)
        case .ac9:
            throw DWGHeaderError.unsupportedTier("R11/R12 pre-R13 container (\(versionString))")
        case .ac21:
            return try parseAC21(bytes: bytes, versionString: versionString, tier: tier)
        }
    }

    // MARK: - Shared metadata (bytes 6-0x7F, AC18/AC21)

    private static func parseMetadata(_ cursor: inout DWGCursor, info: inout DWGFileHeaderInfo) throws {
        try cursor.skip(5, what: "metadata padding")
        info.maintenanceVersion = try cursor.u8("maintenance version")
        try cursor.skip(1, what: "metadata gap")
        info.previewAddress = try cursor.i32le("preview address")
        info.dwgVersionByte = try cursor.u8("dwg version byte")
        info.appReleaseVersion = try cursor.u8("app release version")
        info.codePage = try cursor.u16le("code page")
        try cursor.skip(3, what: "metadata gap")
        info.securityType = try cursor.i32le("security type")
        try cursor.skip(4, what: "metadata unknown")
        info.summaryInfoAddress = try cursor.i32le("summary info address")
        info.vbaProjectAddress = try cursor.i32le("vba project address")
        try cursor.skip(8, what: "metadata unknown")
        try cursor.skip(80, what: "metadata padding")
    }

    // MARK: - AC21 pages (shared with DWGSectionReader)

    static let ac21FileHeaderSize = 0x480

    static func ac21PageLayout(
        compressedSize: UInt64, correctionFactor: UInt64, blockSize: Int
    ) throws -> (totalSize: Int, factor: Int, readLength: Int) {
        let aligned = (compressedSize &+ 7) & 0xFFFF_FFF8
        let total = aligned &* correctionFactor
        guard total > 0, total <= 100_000_000 else {
            throw DWGHeaderError.invalidFormat(
                "AC21 page buffer size \(total) (compressed=\(compressedSize), factor=\(correctionFactor))")
        }
        let totalSize = Int(total)
        let factor = (totalSize + blockSize - 1) / blockSize
        return (totalSize, factor, factor * 255)
    }

    static func decodeAC21PageData(
        encoded: [UInt8], totalSize: Int, factor: Int, blockSize: Int,
        compressedSize: UInt64, uncompressedSize: UInt64
    ) -> [UInt8] {
        var compressedData = [UInt8](repeating: 0, count: totalSize)
        DWGReedSolomon.decode(encoded: encoded, buffer: &compressedData, factor: factor, blockSize: blockSize)
        if compressedSize == uncompressedSize {
            return Array(compressedData.prefix(Int(uncompressedSize)))
        }
        return DWGDecompressAC21.decompress(
            source: compressedData, initialOffset: 0,
            length: Int(compressedSize), outputSize: Int(uncompressedSize))
    }

    /// Read and decode one AC21 page at `pageOffset` relative to 0x480.
    static func ac21PageBuffer(
        bytes: [UInt8], pageOffsetRelative: UInt64,
        compressedSize: UInt64, uncompressedSize: UInt64,
        correctionFactor: UInt64, blockSize: Int
    ) throws -> [UInt8] {
        let (totalSize, factor, readLength) = try ac21PageLayout(
            compressedSize: compressedSize,
            correctionFactor: correctionFactor, blockSize: blockSize)
        guard compressedSize <= UInt64(maxSystemPageSize) || blockSize == 251 else {
            throw DWGHeaderError.invalidFormat("AC21 page compressed size \(compressedSize)")
        }
        let start64 = UInt64(ac21FileHeaderSize) &+ pageOffsetRelative
        guard start64 <= UInt64(bytes.count) else {
            throw DWGHeaderError.truncated("AC21 page at \(pageOffsetRelative)")
        }
        let start = Int(start64)
        var encoded = [UInt8](repeating: 0, count: readLength)
        let available = min(readLength, bytes.count - start)
        encoded.replaceSubrange(0..<available, with: bytes[start..<(start + available)])
        return decodeAC21PageData(
            encoded: encoded, totalSize: totalSize, factor: factor,
            blockSize: blockSize, compressedSize: compressedSize,
            uncompressedSize: uncompressedSize)
    }

    // MARK: - AC21 paged header

    private static func parseAC21(bytes: [UInt8], versionString: String, tier: DWGFileTier) throws -> DWGFileHeaderInfo {
        var info = baseInfo(versionString: versionString, tier: tier)
        var cursor = DWGCursor(bytes, position: 6)
        try parseMetadata(&cursor, info: &info)
        guard bytes.count >= 0x80 + 0x400 else {
            throw DWGHeaderError.truncated("AC21 RS-encoded header")
        }
        let encodedHeader = Array(bytes[0x80..<(0x80 + 0x400)])
        var decoded = [UInt8](repeating: 0, count: 3 * 239)
        DWGReedSolomon.decode(encoded: encodedHeader, buffer: &decoded, factor: 3, blockSize: 239)
        var head = DWGCursor(decoded)
        _ = try head.i64le("AC21 header CRC")
        _ = try head.i64le("AC21 unknown key")
        _ = try head.i64le("AC21 compressed data CRC")
        let comprLen = try head.i32le("AC21 compressed length")
        _ = try head.i32le("AC21 length2")

        var metadataBuffer = [UInt8](repeating: 0, count: 0x110)
        if comprLen < 0 {
            let copyLen = min(Int(comprLen.magnitude), 0x110, max(0, decoded.count - 32))
            metadataBuffer.replaceSubrange(0..<copyLen, with: decoded[32..<(32 + copyLen)])
        } else {
            metadataBuffer = DWGDecompressAC21.decompress(
                source: decoded, initialOffset: 32,
                length: Int(comprLen), outputSize: 0x110)
        }
        var fields = DWGCursor(metadataBuffer)
        var m = [UInt64]()
        for _ in 0..<34 { m.append(try fields.u64le("AC21 metadata field")) }
        // Field indices per Dwg21CompressedMetadata::from_bytes order.
        let pagesMapCorrection = m[3]
        let pagesMapOffset = m[7]
        let pagesMapCompressed = m[10]
        let pagesMapUncompressed = m[11]
        let sectionsMapCompressed = m[22]
        let sectionsMapId = m[24]
        let sectionsMapUncompressed = m[25]
        let sectionsMapCorrection = m[27]

        guard pagesMapCompressed >= 1, pagesMapCompressed <= UInt64(maxSystemPageSize),
              pagesMapUncompressed >= 1, pagesMapUncompressed <= UInt64(maxSystemPageSize) else {
            throw DWGHeaderError.invalidFormat("AC21 page map sizes")
        }
        let pageBuffer = try ac21PageBuffer(
            bytes: bytes, pageOffsetRelative: pagesMapOffset,
            compressedSize: pagesMapCompressed,
            uncompressedSize: pagesMapUncompressed,
            correctionFactor: pagesMapCorrection, blockSize: 0xEF)
        var pageCursor = DWGCursor(pageBuffer)
        var pageOffset: Int64 = 0
        while pageCursor.position + 16 <= pageBuffer.count {
            let size = try pageCursor.i64le("AC21 page size")
            let id = try pageCursor.i64le("AC21 page id")
            if size == 0 && id == 0 { break }
            info.pageRecords[Int32(truncatingIfNeeded: id.magnitude)] = (pageOffset, size)
            pageOffset += size
        }

        guard sectionsMapCompressed >= 1, sectionsMapCompressed <= UInt64(maxSystemPageSize),
              sectionsMapUncompressed >= 1, sectionsMapUncompressed <= UInt64(maxSystemPageSize) else {
            throw DWGHeaderError.invalidFormat("AC21 section map sizes")
        }
        let sectionMapId = Int32(truncatingIfNeeded: sectionsMapId)
        guard let seeker = info.pageRecords[sectionMapId]?.offset else {
            throw DWGHeaderError.sectionMapMissing(Int(sectionMapId))
        }
        let sectionBuffer = try ac21PageBuffer(
            bytes: bytes, pageOffsetRelative: UInt64(bitPattern: seeker),
            compressedSize: sectionsMapCompressed,
            uncompressedSize: sectionsMapUncompressed,
            correctionFactor: sectionsMapCorrection, blockSize: 239)
        var sectionCursor = DWGCursor(sectionBuffer)
        while sectionBuffer.count - sectionCursor.position >= 64 {
            let dataSize = try sectionCursor.u64le("AC21 section size")
            let maxSize = try sectionCursor.u64le("AC21 section max size")
            let encrypted = try sectionCursor.u64le("AC21 section encrypted")
            _ = try sectionCursor.u64le("AC21 section hash")
            let nameLength = try sectionCursor.i64le("AC21 section name length")
            _ = try sectionCursor.u64le("AC21 section unknown")
            let encoding = try sectionCursor.u64le("AC21 section encoding")
            let pageCount = try sectionCursor.u64le("AC21 section page count")
            guard pageCount <= 100_000 else {
                throw DWGHeaderError.invalidFormat("AC21 section page count \(pageCount)")
            }
            var name = ""
            if nameLength > 0 {
                let byteLen = Int(nameLength)
                guard sectionCursor.position + byteLen <= sectionBuffer.count else { break }
                let nameBytes = try sectionCursor.read(byteLen, what: "AC21 section name")
                var units: [UInt16] = []
                var i = 0
                while i + 1 < nameBytes.count {
                    units.append(UInt16(nameBytes[i]) | (UInt16(nameBytes[i + 1]) << 8))
                    i += 2
                }
                name = String(decoding: units, as: UTF16.self)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
            }
            var pages: [DWGSectionPage] = []
            var complete = true
            for _ in 0..<pageCount {
                guard sectionBuffer.count - sectionCursor.position >= 56 else {
                    complete = false
                    break
                }
                let pageOffsetInSection = try sectionCursor.u64le("AC21 page offset")
                _ = try sectionCursor.i64le("AC21 page size")
                let pageNumber = try sectionCursor.i64le("AC21 page number")
                let pageDecompressed = try sectionCursor.u64le("AC21 page decompressed size")
                let pageCompressed = try sectionCursor.u64le("AC21 page compressed size")
                _ = try sectionCursor.u64le("AC21 page checksum")
                _ = try sectionCursor.u64le("AC21 page CRC")
                pages.append(DWGSectionPage(
                    pageNumber: pageNumber, offset: pageOffsetInSection,
                    compressedSize: pageCompressed,
                    decompressedSize: pageDecompressed))
            }
            if !complete { break }
            if nameLength > 0 {
                info.sections.append(DWGSectionDescriptor(
                    name: name, compressedSize: dataSize,
                    decompressedSize: maxSize, encrypted: encrypted,
                    encoding: encoding, pageCount: pageCount, pages: pages))
            }
        }
        return info
    }

    private static func baseInfo(versionString: String, tier: DWGFileTier) -> DWGFileHeaderInfo {
        DWGFileHeaderInfo(
            versionString: versionString, tier: tier,
            maintenanceVersion: 0, previewAddress: 0,
            dwgVersionByte: 0, appReleaseVersion: 0,
            codePage: 0, securityType: 0,
            summaryInfoAddress: 0, vbaProjectAddress: 0,
            sections: [], sectionLocators: [:],
            objectsBaseOffset: 0, headerCRCValid: nil, warnings: [])
    }

    // MARK: - AC15 linear header

    private static func parseAC15(bytes: [UInt8], versionString: String, tier: DWGFileTier) throws -> DWGFileHeaderInfo {
        var info = baseInfo(versionString: versionString, tier: tier)
        var cursor = DWGCursor(bytes, position: 6)
        try cursor.skip(5, what: "AC15 padding")
        info.maintenanceVersion = try cursor.u8("AC15 maintenance version")
        try cursor.skip(1, what: "AC15 unknown")
        info.previewAddress = try cursor.i32le("AC15 preview seeker")
        try cursor.skip(2, what: "AC15 magic bytes")
        info.codePage = try cursor.u16le("AC15 code page")
        let recordCount = try cursor.i32le("AC15 record count")

        var classesEnd: Int64 = 0
        var handlesSeeker: Int64 = 0
        var auxHeaderEnd: Int64 = 0
        for _ in 0..<max(0, min(recordCount, 6)) {
            let number = try cursor.u8("AC15 locator number")
            let seeker = Int64(try cursor.i32le("AC15 locator seeker"))
            let size = Int64(try cursor.i32le("AC15 locator size"))
            let name: String
            switch number {
            case 0: name = "AcDb:Header"
            case 1: name = "AcDb:Classes"
            case 2: name = "AcDb:Handles"
            case 3: name = "AcDb:ObjFreeSpace"
            case 4: name = "AcDb:Template"
            case 5: name = "AcDb:AuxHeader"
            default: name = "Unknown"
            }
            info.sectionLocators[name] = (seeker, size)
            if number == 1 { classesEnd = seeker + size }
            if number == 2 { handlesSeeker = seeker }
            if number == 5 { auxHeaderEnd = seeker + size }
        }

        if (0...6).contains(recordCount) {
            let crcAt = cursor.position
            let stored = try cursor.u16le("AC15 header CRC")
            let computed = DWGChecksum.crc16(seed: DWGChecksum.crc16Seed, data: Array(bytes.prefix(crcAt)))
            info.headerCRCValid = (stored == computed)
            if stored != computed {
                info.warnings.append(
                    "AC15 file header: CRC mismatch (stored \(stored), computed \(computed))")
            }
        }

        let objectsStart: Int64
        let objectsSize: Int64
        if classesEnd > 0, handlesSeeker > classesEnd {
            objectsStart = classesEnd
            objectsSize = handlesSeeker - classesEnd
        } else {
            var auxEnd = auxHeaderEnd
            if auxEnd == 0 {
                var offset: Int64 = 0x61
                for name in ["AcDb:Header", "AcDb:Classes", "AcDb:ObjFreeSpace",
                             "AcDb:Template", "AcDb:AuxHeader"] {
                    if let loc = info.sectionLocators[name] { offset += loc.size }
                }
                auxEnd = offset
            }
            objectsStart = auxEnd
            objectsSize = handlesSeeker - auxEnd
        }
        if objectsSize > 0 {
            info.sectionLocators["AcDb:AcDbObjects"] = (objectsStart, objectsSize)
            info.objectsBaseOffset = objectsStart
        }
        return info
    }

    // MARK: - AC18 paged header

    private static func parseAC18(bytes: [UInt8], versionString: String, tier: DWGFileTier) throws -> DWGFileHeaderInfo {
        var info = baseInfo(versionString: versionString, tier: tier)
        var cursor = DWGCursor(bytes, position: 6)
        try parseMetadata(&cursor, info: &info)

        guard bytes.count >= 0x80 + 0x6C else {
            throw DWGHeaderError.truncated("AC18 inner file header")
        }
        var inner = Array(bytes[0x80..<(0x80 + 0x6C)])
        DWGChecksum.applyMagicSequence(&inner)
        guard inner.count >= 12, Array(inner.prefix(12)) == Array("AcFssFcAJMB\0".utf8) else {
            throw DWGHeaderError.invalidFormat("AC18 inner file header identifier")
        }
        var header = DWGCursor(inner, position: 0x28)
        _ = try header.i32le("last page id")
        _ = try header.u64le("last section address")
        _ = try header.u64le("second header address")
        _ = try header.u32le("gap amount")
        _ = try header.u32le("section amount")
        header.position = 0x50
        _ = try header.u32le("section page map id")
        let pageMapAddressStored = try header.u64le("page map address")
        let sectionMapId = try header.u32le("section map id")
        let pageMapAddress = pageMapAddressStored &+ 0x100

        var pageRecords = [Int32: (offset: Int64, size: Int64)]()
        try readPageMap(bytes: bytes, address: pageMapAddress, pageRecords: &pageRecords, warnings: &info.warnings)
        info.pageRecords = pageRecords
        try readSectionMap(bytes: bytes, sectionMapId: Int32(bitPattern: sectionMapId),
                           pageRecords: pageRecords, info: &info)
        return info
    }

    private static func readSystemPage(
        bytes: [UInt8], address: UInt64, what: String, warnings: inout [String]
    ) throws -> [UInt8] {
        guard address >= 0, address <= UInt64(bytes.count), bytes.count - Int(address) >= 20 else {
            throw DWGHeaderError.truncated("\(what) header")
        }
        var cursor = DWGCursor(bytes, position: Int(address))
        let sectionType = try cursor.i32le("\(what) section type")
        let decompSizeRaw = try cursor.i32le("\(what) decompressed size")
        let compSize = try cursor.i32le("\(what) compressed size")
        let compression = try cursor.i32le("\(what) compression")
        let storedChecksum = try cursor.u32le("\(what) checksum")
        guard compSize > 0, compSize <= maxCompSize else {
            throw DWGHeaderError.invalidFormat("\(what) compressed size \(compSize)")
        }
        guard decompSizeRaw >= 1, decompSizeRaw <= maxSystemPageSize else {
            throw DWGHeaderError.invalidFormat("\(what) decompressed size \(decompSizeRaw)")
        }
        let dataStart = Int(address) + 20
        guard dataStart + Int(compSize) <= bytes.count else {
            throw DWGHeaderError.truncated("\(what) data")
        }
        let compressed = Array(bytes[dataStart..<(dataStart + Int(compSize))])
        let computed = DWGChecksum.systemPageChecksum(
            header: (sectionType, decompSizeRaw, compSize, compression), data: compressed)
        if storedChecksum != computed {
            warnings.append(
                "\(what): page checksum mismatch (stored \(storedChecksum), computed \(computed))")
        }
        if compression == 2 {
            return DWGDecompressAC18.decompress(compressed, decompressedSize: Int(decompSizeRaw))
        }
        return compressed
    }

    private static func readPageMap(
        bytes: [UInt8], address: UInt64,
        pageRecords: inout [Int32: (offset: Int64, size: Int64)],
        warnings: inout [String]
    ) throws {
        let decompressed = try readSystemPage(bytes: bytes, address: address, what: "AC18 page map", warnings: &warnings)
        var cursor = DWGCursor(decompressed)
        var fileOffset: Int64 = 0x100
        while cursor.position + 8 <= decompressed.count {
            let pageNumber = try cursor.i32le("page number")
            let pageSize = try cursor.i32le("page size")
            if pageSize <= 0 { continue }
            if pageNumber > 0 {
                pageRecords[pageNumber] = (fileOffset, Int64(pageSize))
            }
            fileOffset += Int64(pageSize)
        }
    }

    private static func readSectionMap(
        bytes: [UInt8], sectionMapId: Int32,
        pageRecords: [Int32: (offset: Int64, size: Int64)],
        info: inout DWGFileHeaderInfo
    ) throws {
        guard let (pageOffset, _) = pageRecords[sectionMapId] else {
            throw DWGHeaderError.sectionMapMissing(Int(sectionMapId))
        }
        let decompressed = try readSystemPage(
            bytes: bytes, address: UInt64(pageOffset),
            what: "AC18 section map", warnings: &info.warnings)
        var cursor = DWGCursor(decompressed)
        let numDescriptions = try cursor.i32le("section count")
        guard numDescriptions >= 0, numDescriptions <= 10_000 else {
            throw DWGHeaderError.invalidFormat("section count \(numDescriptions)")
        }
        _ = try cursor.i32le("section header marker")
        _ = try cursor.i32le("section header max decomp")
        _ = try cursor.i32le("section header unknown")
        _ = try cursor.i32le("section header repeat")
        for _ in 0..<numDescriptions {
            let dataSize = try cursor.u64le("section size")
            let pageCount = try cursor.i32le("section page count")
            let maxDecompPageSize = try cursor.i32le("section max page size")
            _ = try cursor.i32le("section unknown")
            let compressedCode = try cursor.i32le("section encoding")
            _ = try cursor.i32le("section id")
            let encrypted = try cursor.i32le("section encrypted")
            let nameBuf = try cursor.read(64, what: "section name")
            let name: String = {
                let end = nameBuf.firstIndex(of: 0) ?? nameBuf.count
                return String(bytes: nameBuf.prefix(end), encoding: .utf8) ?? ""
            }()
            guard pageCount >= 0, pageCount <= 100_000 else {
                throw DWGHeaderError.invalidFormat("page count \(pageCount) in \(name)")
            }
            var pages: [DWGSectionPage] = []
            pages.reserveCapacity(min(Int(pageCount), 1024))
            for _ in 0..<pageCount {
                let pageNumber = try cursor.i32le("page number")
                let pageCompressedSize = try cursor.i32le("page compressed size")
                let pageOffsetInSection = try cursor.u64le("page offset in section")
                pages.append(DWGSectionPage(
                    pageNumber: Int64(pageNumber),
                    offset: pageOffsetInSection,
                    compressedSize: UInt64(bitPattern: Int64(pageCompressedSize)),
                    decompressedSize: UInt64(bitPattern: Int64(maxDecompPageSize))))
            }
            guard !name.isEmpty else { continue }
            info.sections.append(DWGSectionDescriptor(
                name: name, compressedSize: dataSize,
                decompressedSize: UInt64(max(0, maxDecompPageSize)),
                encrypted: UInt64(bitPattern: Int64(encrypted)),
                encoding: UInt64(bitPattern: Int64(compressedCode)),
                pageCount: UInt64(pageCount),
                pages: pages))
        }
    }
}
