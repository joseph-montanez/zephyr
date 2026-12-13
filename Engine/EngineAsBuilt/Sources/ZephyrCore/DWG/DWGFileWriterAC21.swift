import Foundation

// =========================================================================
// MARK: - AC21 (R2007) file assembly
//
// RS-encoded paged container with stored (uncompressed) data pages:
// system/data pages carry real Reed-Solomon parity, system pages use
// the correction-factor repetition scheme, and the file-header page
// carries the CRC random check data. Ported from acadrust
// file_header_ac21.rs (MPL-2.0; see NativeDWGCodec.swift).
// LZ77 AC21 compression is not used yet (stored pages only).
// =========================================================================

/// Pseudo-random CRC encoder (spec §5.11) with seed 0.
final class DWGCrcRandomEncoder {
    private var table: [UInt32]
    private var index: Int = 0
    private var padding: [UInt32]

    init(seed: UInt64) {
        table = [UInt32](repeating: 0, count: 0x270)
        table[0] = UInt32(truncatingIfNeeded: seed) &* 0x343FD &+ 0x269EC3
        table[1] = UInt32(truncatingIfNeeded: seed >> 32) &* 0x343FD &+ 0x269EC3
        var value = table[1]
        for i in 2..<0x270 {
            value = ((value >> 30) ^ value) &* 0x6C078965 &+ UInt32(i)
            table[i] = value
        }
        padding = [UInt32](repeating: 0, count: 0x80)
        for i in 0..<0x80 {
            updateIndex()
            padding[i] = table[index]
            index += 1
        }
    }

    private func updateIndex() {
        if index >= 0x270 {
            for i in 0..<0x270 {
                let y = (table[i] & 0x8000_0000) | (table[(i + 1) % 0x270] & 0x7FFF_FFFF)
                table[i] = table[(i + 0x18D) % 0x270] ^ (y >> 1)
                if y & 1 != 0 { table[i] ^= 0x9908_B0DF }
            }
            index = 0
        }
    }

    func nextU64() -> UInt64 {
        index += 2
        updateIndex()
        return UInt64(table[index]) | (UInt64(table[index + 1]) << 32)
    }

    func encode(_ value: UInt32) -> UInt64 {
        let random = nextU64()
        var lo = UInt32(truncatingIfNeeded: random) & 0xDF7DF7DF
        var hi = UInt32(truncatingIfNeeded: random >> 32) & 0xF7DF7DF7
        if value & 0x200 != 0 { lo |= 0x20 }
        if value & 0x100 != 0 { lo |= 0x800 }
        if value & 0x80 != 0 { lo |= 0x20000 }
        if value & 0x40 != 0 { lo |= 0x800000 }
        if value & 0x20 != 0 { lo |= 0x20000000 }
        if value & 0x10 != 0 { hi |= 0x08 }
        if value & 0x8 != 0 { hi |= 0x200 }
        if value & 0x4 != 0 { hi |= 0x8000 }
        if value & 0x2 != 0 { hi |= 0x200000 }
        if value & 0x1 != 0 { hi |= 0x8000000 }
        return UInt64(lo) | (UInt64(hi) << 32)
    }

    func encodeCrcSeed(_ seed: UInt64) -> UInt64 { encode(UInt32(truncatingIfNeeded: seed)) }

    func fillRandom(_ buffer: inout [UInt8], range: Range<Int>) {
        var bufIdx = range.lowerBound
        var padIdx = 0
        func nextPad() -> UInt32 {
            if padIdx < padding.count {
                defer { padIdx += 1 }
                return padding[padIdx]
            }
            index += 1
            updateIndex()
            return table[index]
        }
        while bufIdx + 4 <= range.upperBound {
            let v = nextPad()
            buffer.replaceSubrange(bufIdx..<(bufIdx + 4),
                                   with: withUnsafeBytes(of: v.littleEndian) { Array($0) })
            bufIdx += 4
        }
        if bufIdx < range.upperBound {
            let v = nextPad()
            let bytes = withUnsafeBytes(of: v.littleEndian) { Array($0) }
            for j in 0..<(range.upperBound - bufIdx) {
                buffer[bufIdx + j] = bytes[j]
            }
        }
    }
}

enum DWGFileWriterAC21 {
    private static let reservedSize = 0x480
    private static let alignSize = 0x20

    private struct PageRecord {
        var id: Int64
        var size: Int64
        var offset: UInt64
    }

    private struct SectionPage {
        var dataOffset: UInt64
        var pageSize: UInt64
        var pageId: Int64
        var uncompressedSize: UInt64
        var compressedSize: UInt64
        var checksum: UInt64
        var crc: UInt64
    }

    private struct SectionInfo {
        var name: String
        var hashCode: UInt32
        var encoding: UInt64
        var maxPageSize: UInt64
        var dataSize: UInt64
        var pages: [SectionPage] = []
    }

    private static let sectionOrder = [
        "AcDb:Security", "AcDb:FileDepList", "AcDb:VBAProject", "AcDb:AppInfo",
        "AcDb:Preview", "AcDb:SummaryInfo", "AcDb:RevHistory", "AcDb:AcDbObjects",
        "AcDb:ObjFreeSpace", "AcDb:Template", "AcDb:Handles", "AcDb:Classes",
        "AcDb:AuxHeader", "AcDb:Header",
    ]

    private static func hashCode(_ name: String) -> UInt32 {
        switch name {
        case "AcDb:Header": return 0x32B803D9
        case "AcDb:Classes": return 0x3F54045F
        case "AcDb:Handles": return 0x3F6E0450
        case "AcDb:AcDbObjects": return 0x674C05A9
        case "AcDb:ObjFreeSpace": return 0x77E2061F
        case "AcDb:Template": return 0x4A1404CE
        case "AcDb:AuxHeader": return 0x54F0050A
        case "AcDb:RevHistory": return 0x60A205B3
        case "AcDb:SummaryInfo": return 0x717A060F
        case "AcDb:Preview": return 0x40AA0473
        case "AcDb:AppInfo": return 0x3FA0043E
        case "AcDb:FileDepList": return 0x6C4205CA
        case "AcDb:Security": return 0x4A0204EA
        case "AcDb:VBAProject": return 0x586E0544
        default: return 0
        }
    }

    private static func specPageSize(_ name: String) -> UInt64 {
        switch name {
        case "AcDb:Header", "AcDb:AuxHeader": return 0x800
        case "AcDb:Template", "AcDb:Preview": return 0x400
        case "AcDb:RevHistory": return 0x1000
        case "AcDb:SummaryInfo": return 0x80
        case "AcDb:AppInfo": return 0x300
        case "AcDb:FileDepList": return 0x100
        default: return 0xF800
        }
    }

    private static func align32(_ size: Int) -> Int {
        (size + alignSize - 1) & ~(alignSize - 1)
    }

    private static func systemPageSize(dataSize: UInt64) -> Int {
        let aligned = (dataSize + 7) & ~7
        let filePageSize = (aligned * 2 + 239 - 1) / 239 * 255
        if filePageSize < 0x400 { return 0x400 }
        return align32(Int(filePageSize))
    }

    /// Section encoding per acadrust `ac21_section_info::encoding`:
    /// 4 = LZ77 + interleaved RS(255,251), 1 = stored + trailing parity.
    private static func sectionEncoding(_ name: String) -> UInt64 {
        switch name {
        case "AcDb:Header", "AcDb:Classes", "AcDb:Handles", "AcDb:AcDbObjects",
             "AcDb:ObjFreeSpace", "AcDb:Template", "AcDb:AuxHeader", "AcDb:RevHistory":
            return 4
        default:
            return 1
        }
    }

    /// Encoding-4 data page: LZ stream inside interleaved RS(255,251)
    /// codewords (acadrust `rs_encode_data_page_interleaved`). Like
    /// acadrust, falls back to the raw chunk when compression does not
    /// shrink it, so compressed_size never exceeds uncompressed size.
    private static func encodeCompressedDataPage(
        _ data: ArraySlice<UInt8>
    ) -> (bytes: [UInt8], compressedData: [UInt8]) {
        let raw = Array(data)
        let compressed = DWGCompressAC21.compress(raw)
        let pageData = compressed.count < raw.count ? compressed : raw
        let totalSize = (pageData.count + 7) & ~7
        let factor = max(1, (totalSize + DWGReedSolomon.dataK - 1) / DWGReedSolomon.dataK)
        var padded = [UInt8](repeating: 0, count: factor * DWGReedSolomon.dataK)
        padded.replaceSubrange(0..<pageData.count, with: pageData)
        let encoded = DWGReedSolomon.encode(
            data: padded, factor: factor,
            blockSize: DWGReedSolomon.dataK, primPoly: DWGReedSolomon.dataPrimPoly)
        return (encoded, pageData)
    }

    private static func encodeStoredDataPage(_ data: ArraySlice<UInt8>) -> [UInt8] {
        let alignedSize = (data.count + 7) & ~7
        let factor = (alignedSize + DWGReedSolomon.dataK - 1) / DWGReedSolomon.dataK
        var padded = [UInt8](repeating: 0, count: factor * DWGReedSolomon.dataK)
        padded.replaceSubrange(0..<data.count, with: data)
        DWGCrcRandomEncoder(seed: 0).fillRandom(&padded, range: alignedSize..<padded.count)
        let encoded = DWGReedSolomon.encode(
            data: padded, factor: factor,
            blockSize: DWGReedSolomon.dataK, primPoly: DWGReedSolomon.dataPrimPoly)
        var output = Array(padded[..<alignedSize])
        for block in 0..<factor {
            for symbol in DWGReedSolomon.dataK..<DWGReedSolomon.rsN {
                output.append(encoded[symbol * factor + block])
            }
        }
        return output
    }

    private struct SystemEncoded {
        var bytes: [UInt8]
        var compressedSize: UInt64
        var uncompressedSize: UInt64
        var crcCompressed: UInt64
        var crcUncompressed: UInt64
        var correctionFactor: UInt64
    }

    private static func encodeSystemPage(data: [UInt8], targetPageSize: Int) -> SystemEncoded {
        let compressed = DWGCompressAC21.compress(data)
        // acadrust: store raw (compressed_size == size) when LZ doesn't win.
        let compressedData = compressed.count < data.count ? compressed : data
        let crcUncompressed = DWGChecksum.dwgAC21MirroredCrc64(
            seed: 0, dataLength: UInt32(data.count), data: data)
        let crcCompressed = DWGChecksum.dwgAC21MirroredCrc64(
            seed: 0, dataLength: UInt32(compressedData.count), data: compressedData)
        let alignedComp = (compressedData.count + 7) & ~7
        let correctionFactor: UInt64
        if alignedComp == 0 {
            correctionFactor = 1
        } else {
            let maxBlocks = targetPageSize / 255
            correctionFactor = UInt64(max(2, maxBlocks * DWGReedSolomon.systemK / alignedComp))
        }
        let totalSize = alignedComp * Int(correctionFactor)
        let factor = (totalSize + DWGReedSolomon.systemK - 1) / DWGReedSolomon.systemK
        var padded = [UInt8](repeating: 0, count: factor * DWGReedSolomon.systemK)
        if alignedComp > 0 {
            var offset = 0
            while offset < totalSize {
                let copyLen = min(compressedData.count, totalSize - offset)
                padded.replaceSubrange(
                    offset..<(offset + copyLen), with: compressedData.prefix(copyLen))
                offset += alignedComp
            }
        }
        let encoded = DWGReedSolomon.encode(
            data: padded, factor: factor,
            blockSize: DWGReedSolomon.systemK, primPoly: DWGReedSolomon.systemPrimPoly)
        return SystemEncoded(
            bytes: encoded,
            compressedSize: UInt64(compressedData.count),
            uncompressedSize: UInt64(data.count),
            crcCompressed: crcCompressed,
            crcUncompressed: crcUncompressed,
            correctionFactor: correctionFactor)
    }

    // MARK: - Assembly

    public static func assemble(
        versionRaw: String, sections: [(name: String, data: [UInt8])]
    ) -> [UInt8] {
        func le64(_ v: UInt64) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }
        func leI64(_ v: Int64) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }
        func le32(_ v: Int32) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }
        func leU32(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }

        var out = [UInt8](repeating: 0, count: reservedSize)
        var pageRecords: [PageRecord] = []
        var nextPageId: Int64 = 1
        var infos: [SectionInfo] = []

        for section in sections {
            let pageSize = specPageSize(section.name)
            let encoding = sectionEncoding(section.name)
            var info = SectionInfo(
                name: section.name, hashCode: hashCode(section.name),
                encoding: encoding, maxPageSize: pageSize,
                dataSize: UInt64(section.data.count))
            let chunkSize = Int(pageSize)
            var index = 0
            while index * chunkSize < section.data.count {
                let offset = index * chunkSize
                let chunk = section.data[offset..<min(offset + chunkSize, section.data.count)]
                let isLast = offset + chunk.count == section.data.count
                if isLast, offset > 0, chunk.count < chunkSize, chunk.allSatisfy({ $0 == 0 }) {
                    index += 1
                    continue
                }
                let bytes = Array(chunk)
                let encoded: [UInt8]
                let pageCompressedSize: UInt64
                let crcData: [UInt8]
                if encoding == 4 {
                    let page = encodeCompressedDataPage(chunk)
                    encoded = page.bytes
                    pageCompressedSize = UInt64(page.compressedData.count)
                    crcData = page.compressedData
                } else {
                    encoded = encodeStoredDataPage(chunk)
                    pageCompressedSize = UInt64(chunk.count)
                    crcData = bytes
                }
                let aligned = align32(encoded.count)
                let start = out.count
                out.append(contentsOf: encoded)
                out.append(contentsOf: [UInt8](repeating: 0, count: aligned - encoded.count))
                info.pages.append(SectionPage(
                    dataOffset: UInt64(offset), pageSize: UInt64(chunkSize),
                    pageId: nextPageId,
                    uncompressedSize: UInt64(chunk.count),
                    compressedSize: pageCompressedSize,
                    checksum: UInt64(DWGChecksum.dwgAC21PageChecksum(seed: 0, data: bytes)),
                    crc: DWGChecksum.dwgAC21MirroredCrc64(
                        seed: 0, dataLength: UInt32(crcData.count), data: crcData)))
                pageRecords.append(PageRecord(
                    id: nextPageId, size: Int64(aligned), offset: UInt64(start)))
                nextPageId += 1
                index += 1
            }
            infos.append(info)
        }

        // Section map stream (spec order)
        var sectionMap: [UInt8] = []
        let sortedInfos = infos.sorted {
            (sectionOrder.firstIndex(of: $0.name) ?? Int.max)
                < (sectionOrder.firstIndex(of: $1.name) ?? Int.max)
        }
        for info in sortedInfos {
            sectionMap.append(contentsOf: le64(info.dataSize))
            sectionMap.append(contentsOf: le64(info.maxPageSize))
            sectionMap.append(contentsOf: le64(0)) // encryption
            sectionMap.append(contentsOf: le64(UInt64(info.hashCode)))
            let units = Array(info.name.utf16)
            sectionMap.append(contentsOf: le64(units.isEmpty ? 0 : UInt64((units.count + 1) * 2)))
            sectionMap.append(contentsOf: le64(0))
            sectionMap.append(contentsOf: le64(info.encoding))
            sectionMap.append(contentsOf: le64(UInt64(info.pages.count)))
            if !units.isEmpty {
                for unit in units {
                    sectionMap.append(contentsOf: withUnsafeBytes(of: unit.littleEndian) { Array($0) })
                }
                sectionMap.append(contentsOf: [0, 0])
            }
            for page in info.pages {
                sectionMap.append(contentsOf: le64(page.dataOffset))
                sectionMap.append(contentsOf: le64(page.pageSize))
                sectionMap.append(contentsOf: le64(UInt64(bitPattern: page.pageId)))
                sectionMap.append(contentsOf: le64(page.uncompressedSize))
                sectionMap.append(contentsOf: le64(page.compressedSize))
                sectionMap.append(contentsOf: le64(page.checksum))
                sectionMap.append(contentsOf: le64(page.crc))
            }
        }

        func writeSystemPageHere(
            data: [UInt8], pageId: Int64, targetSize: Int?
        ) -> (result: SystemEncoded, pageId: Int64) {
            let target = targetSize ?? systemPageSize(dataSize: UInt64(data.count))
            let encoded = encodeSystemPage(data: data, targetPageSize: target)
            let pageSize = max(align32(encoded.bytes.count), target)
            let start = out.count
            out.append(contentsOf: encoded.bytes)
            out.append(contentsOf: [UInt8](repeating: 0, count: pageSize - encoded.bytes.count))
            pageRecords.append(PageRecord(id: pageId, size: Int64(pageSize), offset: UInt64(start)))
            return (encoded, pageId)
        }

        let sectionMapId = nextPageId; nextPageId += 1
        let sectionMapResult = writeSystemPageHere(data: sectionMap, pageId: sectionMapId, targetSize: nil)
        let sectionMap2Id = nextPageId; nextPageId += 1
        let sectionMap2Result = writeSystemPageHere(data: sectionMap, pageId: sectionMap2Id, targetSize: nil)

        let pageMapId = nextPageId; nextPageId += 1
        let pageMap2Id = nextPageId; nextPageId += 1
        let pmTarget = systemPageSize(dataSize: UInt64((pageRecords.count + 3) * 16))
        var pageMapData: [UInt8] = []
        for record in pageRecords {
            pageMapData.append(contentsOf: leI64(record.size))
            pageMapData.append(contentsOf: leI64(record.id))
        }
        pageMapData.append(contentsOf: leI64(Int64(pmTarget)))
        pageMapData.append(contentsOf: leI64(pageMapId))
        pageMapData.append(contentsOf: leI64(Int64(pmTarget)))
        pageMapData.append(contentsOf: leI64(pageMap2Id))
        pageMapData.append(contentsOf: leI64(0))
        pageMapData.append(contentsOf: leI64(0))
        let pmAbs = out.count
        let pageMapResult = writeSystemPageHere(data: pageMapData, pageId: pageMapId, targetSize: pmTarget)
        let pmAbs2 = out.count
        _ = writeSystemPageHere(data: pageMapData, pageId: pageMap2Id, targetSize: pmTarget)

        // Metadata (34 u64 fields)
        let header2Abs = out.count
        let fileSize = header2Abs + 0x400
        let rng = DWGCrcRandomEncoder(seed: 0)
        let sectionsSeed = rng.encodeCrcSeed(0)
        let pagesSeed = rng.encodeCrcSeed(0)
        let checkRandom1 = rng.nextU64()
        let checkRandom2 = rng.nextU64()
        let checkEncodedSeed = rng.encodeCrcSeed(0)
        func encodeValue(_ value: UInt64, _ control: UInt64) -> UInt64 {
            let shift = control & 0x1F
            return shift != 0 ? (value << shift) | (value >> (64 - shift)) : value
        }
        var normalBuf = [UInt64](repeating: 0, count: 8)
        normalBuf[0] = encodeValue(checkRandom1, checkRandom2)
        normalBuf[1] = encodeValue(normalBuf[0], normalBuf[0])
        normalBuf[2] = encodeValue(checkRandom2, normalBuf[1])
        normalBuf[3] = encodeValue(normalBuf[2], normalBuf[2])
        normalBuf[4] = encodeValue(checkRandom1, normalBuf[3])
        normalBuf[5] = encodeValue(normalBuf[4], normalBuf[4])
        normalBuf[6] = encodeValue(normalBuf[5], normalBuf[5])
        normalBuf[7] = encodeValue(normalBuf[6], normalBuf[6])
        var normalBytes: [UInt8] = []
        for v in normalBuf { normalBytes.append(contentsOf: le64(v)) }
        let checkNormal = DWGChecksum.dwgAC21CheckDataNormalCrc64(
            random2: checkRandom2, data: normalBytes)
        var mirrorBuf = [UInt64](repeating: 0, count: 8)
        mirrorBuf[0] = encodeValue(checkRandom1, checkRandom2)
        mirrorBuf[1] = encodeValue(checkNormal, mirrorBuf[0])
        mirrorBuf[2] = encodeValue(checkRandom2, mirrorBuf[1])
        mirrorBuf[3] = encodeValue(checkNormal, mirrorBuf[2])
        mirrorBuf[4] = encodeValue(checkRandom1, mirrorBuf[3])
        mirrorBuf[5] = encodeValue(checkNormal, mirrorBuf[4])
        mirrorBuf[6] = encodeValue(checkRandom2, mirrorBuf[5])
        mirrorBuf[7] = encodeValue(mirrorBuf[6], mirrorBuf[6])
        var mirrorBytes: [UInt8] = []
        for v in mirrorBuf { mirrorBytes.append(contentsOf: le64(v)) }
        let checkMirrored = DWGChecksum.dwgAC21CheckDataMirroredCrc64(
            random1: checkRandom1, data: mirrorBytes)
        var checkData: [UInt8] = []
        checkData.append(contentsOf: le64(checkNormal))
        checkData.append(contentsOf: le64(checkMirrored))
        checkData.append(contentsOf: le64(checkRandom1))
        checkData.append(contentsOf: le64(checkRandom2))
        checkData.append(contentsOf: le64(checkEncodedSeed))
        let crcSeedEncoded = rng.encodeCrcSeed(0)

        var fields = [UInt64](repeating: 0, count: 34)
        fields[0] = 0x70 // header size
        fields[1] = UInt64(fileSize)
        fields[2] = pageMapResult.result.crcCompressed
        fields[3] = pageMapResult.result.correctionFactor
        fields[4] = pagesSeed
        fields[5] = UInt64(pmAbs2 - reservedSize)
        fields[6] = UInt64(bitPattern: pageMap2Id)
        fields[7] = UInt64(pmAbs - reservedSize)
        fields[8] = UInt64(bitPattern: pageMapId)
        fields[9] = UInt64(header2Abs - reservedSize)
        fields[10] = pageMapResult.result.compressedSize
        fields[11] = pageMapResult.result.uncompressedSize
        fields[12] = UInt64(pageRecords.count)
        fields[13] = UInt64(nextPageId - 1)
        fields[14] = 0x20
        fields[15] = 0x40
        fields[16] = pageMapResult.result.crcUncompressed
        fields[17] = 0xF800
        fields[18] = 4
        fields[19] = 1
        fields[20] = UInt64(infos.count + 1)
        fields[21] = sectionMapResult.result.crcUncompressed
        fields[22] = sectionMapResult.result.compressedSize
        fields[23] = UInt64(bitPattern: sectionMap2Id)
        fields[24] = UInt64(bitPattern: sectionMapId)
        fields[25] = sectionMapResult.result.uncompressedSize
        fields[26] = sectionMapResult.result.crcCompressed
        fields[27] = sectionMapResult.result.correctionFactor
        fields[28] = sectionsSeed
        fields[29] = 0x60100
        fields[30] = 0 // crc seed
        fields[31] = crcSeedEncoded
        fields[32] = 0 // random seed
        var metaBytes: [UInt8] = []
        for f in fields { metaBytes.append(contentsOf: le64(f)) }
        let headerCrc = DWGChecksum.dwgAC21HeaderCrc64(metadata: metaBytes)
        metaBytes.replaceSubrange(0x108..<0x110, with: le64(headerCrc))

        // File header page: RS-encoded metadata. Negative ComprLen when
        // stored raw (literal stream would be larger), like acadrust.
        let compressedMeta = DWGCompressAC21.compress(metaBytes)
        let useCompressed = compressedMeta.count < metaBytes.count
        let comprData = useCompressed ? compressedMeta : metaBytes
        let comprLen = useCompressed ? Int32(comprData.count) : -Int32(metaBytes.count)
        let comprCrc = DWGChecksum.dwgAC21NormalCrc64(
            seed: 0, dataLength: UInt32(comprData.count), data: comprData)
        let checkSeq1 = rng.nextU64()
        let checkSeq2 = encodeValue(checkSeq1, checkSeq1)
        var seqBytes: [UInt8] = []
        seqBytes.append(contentsOf: le64(checkSeq1))
        seqBytes.append(contentsOf: le64(checkSeq2))
        let checkSeqCrc = DWGChecksum.dwgAC21NormalCrc64Seed1(
            seed: 0, dataLength: 16, data: seqBytes)
        var block: [UInt8] = []
        block.append(contentsOf: le64(checkSeqCrc))
        block.append(contentsOf: le64(checkSeq1))
        block.append(contentsOf: le64(comprCrc))
        block.append(contentsOf: le32(comprLen))
        block.append(contentsOf: le32(0))
        block.append(contentsOf: comprData)
        let paddedBlockSize = (block.count + 7) & ~7
        if block.count < paddedBlockSize {
            var pad = [UInt8](repeating: 0, count: paddedBlockSize - block.count)
            rng.fillRandom(&pad, range: 0..<pad.count)
            block.append(contentsOf: pad)
        }
        var preRs = [UInt8](repeating: 0, count: 3 * DWGReedSolomon.systemK)
        var offset = 0
        while offset + block.count <= preRs.count {
            preRs.replaceSubrange(offset..<(offset + block.count), with: block)
            offset += block.count
        }
        if offset < preRs.count {
            rng.fillRandom(&preRs, range: offset..<preRs.count)
        }
        let rsEncoded = DWGReedSolomon.encode(
            data: preRs, factor: 3, blockSize: DWGReedSolomon.systemK,
            primPoly: DWGReedSolomon.systemPrimPoly)
        var headerPage = [UInt8](repeating: 0, count: 0x400)
        for (i, b) in rsEncoded.prefix(0x3D8).enumerated() { headerPage[i] = b }
        if rsEncoded.count < 0x3D8 {
            rng.fillRandom(&headerPage, range: rsEncoded.count..<0x3D8)
        }
        for (i, b) in checkData.enumerated() { headerPage[0x3D8 + i] = b }
        out.replaceSubrange(0x80..<(0x80 + 0x400), with: headerPage)
        out.append(contentsOf: headerPage)

        // Metadata block at 0x00
        var meta = [UInt8](repeating: 0, count: 0x80)
        meta.replaceSubrange(0..<6, with: Array(versionRaw.utf8))
        meta[0x0B] = 0x19
        meta[0x0C] = 0x03
        func putU32(_ at: Int, _ v: UInt32) {
            meta.replaceSubrange(at..<(at + 4), with: leU32(v))
        }
        func sectionFirstPageOffset(_ name: String) -> UInt32 {
            guard let info = infos.first(where: { $0.name == name }),
                  let page = info.pages.first,
                  let record = pageRecords.first(where: { $0.id == page.pageId })
            else { return 0 }
            return UInt32(record.offset)
        }
        putU32(0x0D, sectionFirstPageOffset("AcDb:Preview"))
        meta[0x11] = 0x1B
        meta[0x12] = 0x19
        meta.replaceSubrange(0x13..<0x15, with: withUnsafeBytes(of: UInt16(30).littleEndian) { Array($0) })
        putU32(0x20, sectionFirstPageOffset("AcDb:SummaryInfo"))
        putU32(0x28, 0x80)
        putU32(0x2C, sectionFirstPageOffset("AcDb:AppInfo"))
        out.replaceSubrange(0..<0x80, with: meta)
        return out
    }
}
