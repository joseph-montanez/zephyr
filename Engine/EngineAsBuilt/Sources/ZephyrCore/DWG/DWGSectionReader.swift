import Foundation

// =========================================================================
// MARK: - DWGSectionReader
//
// Extracts decompressed section bytes (AcDb:Header, AcDb:Classes,
// AcDb:Handles, AcDb:AcDbObjects, ...) from a DWG file given its parsed
// header. Ported from acadrust src/io/dwg/dwg_reader.rs
// `get_section_buffer` / `get_section_buffer_ac18` (MPL-2.0; see
// NativeDWGCodec.swift for the full provenance chain).
//
// AC15 sections are stored uncompressed at locator offsets. AC18
// sections are page-based: each page has a 32-byte XOR-masked header,
// Adler header/data checksums, and LZ77 data when encoding == 2.
// Encrypted sections (RC4) are rejected until security.rs is ported.
// =========================================================================

public enum DWGSectionReader {

    private static let maxSectionSize = 1024 * 1024 * 1024
    private static let maxDataPageSize = 4 * 1024 * 1024
    private static let maxPageCompressed: Int32 = 10_000_000

    public static func extract(
        bytes: [UInt8], info: DWGFileHeaderInfo, name: String
    ) throws -> (data: [UInt8], warnings: [String]) {
        switch info.tier {
        case .ac21:
            return (try extractAC21(bytes: bytes, info: info, name: name), [])
        case .ac12, .ac15:
            return (try extractAC15(bytes: bytes, info: info, name: name), [])
        case .ac18, .ac24:
            return try extractAC18(bytes: bytes, info: info, name: name)
        case .ac9:
            throw DWGHeaderError.unsupportedTier("R11/R12 pre-R13 container")
        }
    }

    // MARK: - AC21 (RS-encoded pages)

    private static func extractAC21(
        bytes: [UInt8], info: DWGFileHeaderInfo, name: String
    ) throws -> [UInt8] {
        guard let section = info.sections.first(where: { $0.name == name }) else {
            throw DWGHeaderError.invalidFormat("Section '\(name)' not found in AC21 file")
        }
        guard section.encrypted == 0 else {
            throw DWGHeaderError.invalidFormat(
                "Section '\(name)' is encrypted; native decryption is not ported yet")
        }
        guard section.compressedSize <= UInt64(maxSectionSize) else {
            throw DWGHeaderError.invalidFormat(
                "AC21 section '\(name)' size \(section.compressedSize) exceeds the section limit")
        }
        let totalSize = Int(section.compressedSize)
        var result: [UInt8] = []
        for page in section.pages {
            let pageNumber = Int32(truncatingIfNeeded: page.pageNumber)
            guard let record = info.pageRecords[pageNumber] else {
                throw DWGHeaderError.invalidFormat(
                    "AC21 page \(pageNumber) not found in page map for section '\(name)'")
            }
            guard record.offset >= 0 else {
                throw DWGHeaderError.invalidFormat(
                    "AC21 page \(pageNumber) has a negative offset \(record.offset)")
            }
            guard page.decompressedSize <= UInt64(maxDataPageSize),
                  page.compressedSize <= UInt64(maxDataPageSize) else {
                throw DWGHeaderError.invalidFormat(
                    "AC21 page \(pageNumber) size exceeds the page limit")
            }
            if section.encoding == 1 {
                let start64 = UInt64(DWGFileHeader.ac21FileHeaderSize) + UInt64(record.offset)
                let len = Int(page.decompressedSize)
                guard start64 <= UInt64(bytes.count),
                      len <= bytes.count - Int(start64) else {
                    throw DWGHeaderError.truncated("AC21 stored page \(pageNumber)")
                }
                result.append(contentsOf: bytes[Int(start64)..<(Int(start64) + len)])
            } else {
                let pageData = try DWGFileHeader.ac21PageBuffer(
                    bytes: bytes, pageOffsetRelative: UInt64(record.offset),
                    compressedSize: page.compressedSize,
                    uncompressedSize: page.decompressedSize,
                    correctionFactor: 1, blockSize: 251)
                result.append(contentsOf: pageData)
            }
        }
        return Array(result.prefix(totalSize))
    }

    // MARK: - AC15 (direct slice)

    private static func extractAC15(
        bytes: [UInt8], info: DWGFileHeaderInfo, name: String
    ) throws -> [UInt8] {
        guard let loc = info.sectionLocators[name] else {
            throw DWGHeaderError.invalidFormat("Section '\(name)' not found in AC15 locator records")
        }
        guard loc.offset >= 0, loc.size > 0 else {
            throw DWGHeaderError.invalidFormat(
                "Section '\(name)' has invalid locator offset/size (\(loc.offset), \(loc.size))")
        }
        guard loc.offset <= Int64(bytes.count),
              loc.size <= Int64(bytes.count) - loc.offset else {
            throw DWGHeaderError.truncated("AC15 section '\(name)'")
        }
        return Array(bytes[Int(loc.offset)..<Int(loc.offset + loc.size)])
    }

    // MARK: - AC18 (paged)

    private static func extractAC18(
        bytes: [UInt8], info: DWGFileHeaderInfo, name: String
    ) throws -> (data: [UInt8], warnings: [String]) {
        guard let section = info.sections.first(where: { $0.name == name }) else {
            throw DWGHeaderError.invalidFormat("Section '\(name)' not found in AC18 file")
        }
        guard section.encrypted == 0 else {
            throw DWGHeaderError.invalidFormat(
                "Section '\(name)' is encrypted; native decryption is not ported yet")
        }
        var warnings: [String] = []

        // The compressed_size field holds the total uncompressed size.
        guard section.compressedSize <= UInt64(maxSectionSize) else {
            throw DWGHeaderError.invalidFormat(
                "AC18 section '\(name)' size \(section.compressedSize) exceeds the section limit")
        }
        let totalSize = Int(section.compressedSize)
        let isCompressed = section.encoding == 2
        guard section.decompressedSize <= UInt64(maxDataPageSize) else {
            throw DWGHeaderError.invalidFormat(
                "AC18 section '\(name)' page size \(section.decompressedSize) exceeds the page limit")
        }
        let maxPageSize = Int(section.decompressedSize)

        let furthestPageEnd = section.pages.map {
            Int(clamping: $0.offset) &+ maxPageSize
        }.max() ?? 0
        let pageCapacity = max(section.pages.count &* maxPageSize, furthestPageEnd)
        if totalSize > pageCapacity {
            let hardLimit = pageCapacity &* 2
            guard pageCapacity != 0, totalSize <= hardLimit else {
                throw DWGHeaderError.invalidFormat(
                    "AC18 section '\(name)' size \(totalSize) exceeds its \(section.pages.count) page(s) of \(maxPageSize) bytes")
            }
            warnings.append(
                "AC18 section '\(name)' declared size \(totalSize) is slightly larger than its page capacity; retaining the bounded section")
        }

        var result = [UInt8](repeating: 0, count: totalSize)
        for page in section.pages {
            let pageNumber = Int32(truncatingIfNeeded: page.pageNumber)
            guard let record = info.pageRecords[pageNumber] else {
                throw DWGHeaderError.invalidFormat(
                    "AC18 page \(pageNumber) not found in page records for section '\(name)'")
            }
            let fileOffset = record.offset
            guard fileOffset >= 0 else {
                throw DWGHeaderError.invalidFormat(
                    "AC18 page \(pageNumber) has a negative file offset \(fileOffset)")
            }
            let base = Int(fileOffset)
            guard base + 32 <= bytes.count else {
                throw DWGHeaderError.truncated("AC18 section '\(name)' page \(pageNumber) header")
            }
            var header = Array(bytes[base..<(base + 32)])
            DWGChecksum.applyMask(&header, streamPosition: UInt64(fileOffset))
            let dataCompressedSize = i32le(header, 8)
            let dataOffset = i64le(header, 16)
            guard dataCompressedSize > 0, dataCompressedSize <= maxPageCompressed else {
                throw DWGHeaderError.invalidFormat(
                    "AC18 page \(pageNumber) invalid compressed size \(dataCompressedSize)")
            }
            guard dataOffset >= 0 else {
                throw DWGHeaderError.invalidFormat(
                    "AC18 page \(pageNumber) negative destination offset \(dataOffset)")
            }
            let dataStart = base + 32
            let compLen = Int(dataCompressedSize)
            guard dataStart + compLen <= bytes.count else {
                throw DWGHeaderError.truncated("AC18 section '\(name)' page \(pageNumber) data")
            }
            let compressed = Array(bytes[dataStart..<(dataStart + compLen)])

            let storedHeader = u32le(header, 0x18)
            let storedData = u32le(header, 0x1C)
            let computedData = DWGChecksum.adler32(seed: 0, data: compressed)
            var zeroed = header
            for i in 0x18..<0x1C { zeroed[i] = 0 }
            let computedHeader = DWGChecksum.adler32(seed: storedData, data: zeroed)
            if storedHeader != computedHeader {
                warnings.append(
                    "AC18 section '\(name)' page \(pageNumber): header checksum mismatch (stored \(storedHeader), computed \(computedHeader))")
            }
            if storedData != computedData {
                warnings.append(
                    "AC18 section '\(name)' page \(pageNumber): data checksum mismatch (stored \(storedData), computed \(computedData))")
            }

            let decompressed = isCompressed
                ? DWGDecompressAC18.decompress(compressed, decompressedSize: maxPageSize)
                : compressed
            let dst = Int(dataOffset)
            if dst < totalSize {
                let copyLen = min(decompressed.count, totalSize - dst)
                result.replaceSubrange(dst..<(dst + copyLen), with: decompressed.prefix(copyLen))
            }
        }
        return (result, warnings)
    }

    // MARK: - LE helpers

    private static func u32le(_ b: [UInt8], _ at: Int) -> UInt32 {
        UInt32(b[at]) | (UInt32(b[at + 1]) << 8) | (UInt32(b[at + 2]) << 16) | (UInt32(b[at + 3]) << 24)
    }
    private static func i32le(_ b: [UInt8], _ at: Int) -> Int32 { Int32(bitPattern: u32le(b, at)) }
    private static func i64le(_ b: [UInt8], _ at: Int) -> Int64 {
        var v: UInt64 = 0
        for i in 0..<8 { v |= UInt64(b[at + i]) << (8 * i) }
        return Int64(bitPattern: v)
    }
}
