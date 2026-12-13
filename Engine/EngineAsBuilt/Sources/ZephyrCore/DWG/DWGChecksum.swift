import Foundation

// =========================================================================
// MARK: - DWGChecksum
//
// Ported from acadrust (MPL-2.0; see NativeDWGCodec.swift for the full
// provenance chain):
//   src/io/dwg/checksum.rs  — magic_sequence, apply_magic_sequence,
//     adler32_checksum
//   src/io/dwg/dwg_reader.rs — system_page_checksum
//   src/io/dwg/crc.rs — crc16 (CRC-16/Modbus table, generated here at
//     runtime from the reflected polynomial 0xA001 rather than copying
//     the 256-entry table; verified by the AC15 header-CRC checks in
//     DWGNativeHeaderTests)
// ACadSharp (MIT) remains the attributed origin of the reader/writer
// code this derives from; see acadrust THIRD_PARTY_NOTICES.md.
// =========================================================================

public enum DWGChecksum {

    /// 256-byte pseudo-random sequence (MSVC-rand LCG). XOR mask for the
    /// 0x6C-byte AC18 inner file header.
    public static func magicSequence() -> [UInt8] {
        var seq = [UInt8](repeating: 0, count: 256)
        var seed: UInt32 = 1
        for i in 0..<256 {
            seed = seed &* 0x343FD &+ 0x269EC3
            seq[i] = UInt8(truncatingIfNeeded: seed &>> 16)
        }
        return seq
    }

    public static func applyMagicSequence(_ buffer: inout [UInt8]) {
        let seq = magicSequence()
        for i in buffer.indices {
            buffer[i] ^= seq[i % 256]
        }
    }

    /// XOR mask for a buffer: `0x4164536B ^ streamPosition` as a repeating
    /// 4-byte LE pattern (AC18 data-page headers). Buffer length must be a
    /// multiple of 4. Ported from acadrust checksum.rs `apply_mask`.
    public static func applyMask(_ buffer: inout [UInt8], streamPosition: UInt64) {
        let maskValue = UInt32(0x4164536B) ^ UInt32(truncatingIfNeeded: streamPosition)
        var i = 0
        while i + 4 <= buffer.count {
            buffer[i] ^= UInt8(truncatingIfNeeded: maskValue)
            buffer[i + 1] ^= UInt8(truncatingIfNeeded: maskValue >> 8)
            buffer[i + 2] ^= UInt8(truncatingIfNeeded: maskValue >> 16)
            buffer[i + 3] ^= UInt8(truncatingIfNeeded: maskValue >> 24)
            i += 4
        }
    }

    /// Adler-32 variant used for DWG page checksums. Processes 5552-byte
    /// chunks to match the reference calculator.
    public static func adler32(seed: UInt32, data: [UInt8]) -> UInt32 {
        var sum1 = seed & 0xFFFF
        var sum2 = seed >> 16
        var offset = 0
        while offset < data.count {
            let end = min(offset + 5552, data.count)
            for b in data[offset..<end] {
                sum1 += UInt32(b)
                sum2 += sum1
            }
            sum1 %= 0xFFF1
            sum2 %= 0xFFF1
            offset = end
        }
        return (sum2 << 16) | sum1
    }

    private static let crc32Table: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var crc = UInt32(i)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1
            }
            table[i] = crc
        }
        return table
    }()

    /// Standard CRC-32 (inner AC18 file header).
    public static func crc32(data: [UInt8]) -> UInt32 {
        var crc: UInt32 = ~0
        for byte in data {
            crc = (crc >> 8) ^ crc32Table[Int((crc ^ UInt32(byte)) & 0xFF)]
        }
        return ~crc
    }

    /// Padding bytes after a compressed AC18 page payload.
    public static func compressionPadding(length: Int) -> Int {
        0x1F - (length + 0x1F) % 0x20
    }

    private static let crc16Table: [UInt16] = {
        var table = [UInt16](repeating: 0, count: 256)
        for i in 0..<256 {
            var crc = UInt16(i)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xA001 : crc >> 1
            }
            table[i] = crc
        }
        return table
    }()

    public static let crc16Seed: UInt16 = 0xC0C1

    public static func crc16(seed: UInt16, data: [UInt8]) -> UInt16 {
        var crc = seed
        for byte in data {
            let index = Int(byte ^ UInt8(truncatingIfNeeded: crc))
            crc = (crc >> 8) ^ crc16Table[index]
        }
        return crc
    }

    // MARK: - CRC-64 (AC21) — ported from acadrust crc.rs

    public static let crc64Poly: UInt64 = 0x95AC9329AC4BC9B5
    public static let crc64PolyNormal: UInt64 = 0x42F0E1EBA9EA3693

    private static let crc64Table: [UInt64] = {
        var table = [UInt64](repeating: 0, count: 256)
        for i in 0..<256 {
            var crc = UInt64(i)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ crc64Poly : crc >> 1
            }
            table[i] = crc
        }
        return table
    }()

    private static let crc64TableNormal: [UInt64] = {
        var table = [UInt64](repeating: 0, count: 256)
        for i in 0..<256 {
            var crc = UInt64(i) << 56
            for _ in 0..<8 {
                crc = (crc & (1 << 63)) != 0 ? (crc << 1) ^ crc64PolyNormal : crc << 1
            }
            table[i] = crc
        }
        return table
    }()

    public static func crc64WithSeed(_ seed: UInt64, _ data: [UInt8]) -> UInt64 {
        data.reduce(seed) { crc, byte in
            (crc >> 8) ^ crc64Table[Int((crc ^ UInt64(byte)) & 0xFF)]
        }
    }

    public static func crc64Normal(_ seed: UInt64, _ data: [UInt8]) -> UInt64 {
        data.reduce(seed) { crc, byte in
            crc64TableNormal[Int((UInt64(byte) ^ (crc >> 56)) & 0xFF)] ^ (crc << 8)
        }
    }

    public static func updateSeed2(_ initialSeed: UInt64, _ dataLength: UInt32) -> UInt64 {
        let len = UInt64(dataLength)
        var seed = (initialSeed &+ len) &* 0x343FD &+ 0x269EC3
        seed = seed &* 0x1_000343FD &+ (len &+ 0x269EC3)
        return ~seed
    }

    public static func updateSeed1(_ initialSeed: UInt64, _ dataLength: UInt32) -> UInt64 {
        let len = UInt64(dataLength)
        var seed = (initialSeed &+ len) &* 0x343FD &+ 0x269EC3
        seed |= seed &* (0x343FD << 32) &+ (0x269EC3 << 32)
        return ~seed
    }

    public static func reorderForCrc(_ data: [UInt8]) -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(data.count)
        let fullBlocks = data.count / 8
        for b in 0..<fullBlocks {
            let base = b * 8
            for idx in [6, 7, 4, 5, 2, 3, 0, 1] { result.append(data[base + idx]) }
        }
        let base = fullBlocks * 8
        switch data.count % 8 {
        case 0: break
        case 1, 2, 3:
            for i in 0..<(data.count % 8) { result.append(data[base + i]) }
        case 4:
            for idx in [2, 3, 0, 1] { result.append(data[base + idx]) }
        case 5:
            for idx in [2, 3, 0, 1, 4] { result.append(data[base + idx]) }
        case 6:
            for idx in [2, 3, 0, 1, 4, 5] { result.append(data[base + idx]) }
        case 7:
            for idx in [2, 3, 0, 1, 4, 5, 6] { result.append(data[base + idx]) }
        default: break
        }
        return result
    }

    public static func dwgAC21NormalCrc64(
        seed: UInt64, dataLength: UInt32, data: [UInt8]
    ) -> UInt64 {
        ~crc64Normal(updateSeed2(seed, dataLength), reorderForCrc(data))
    }

    public static func dwgAC21MirroredCrc64(
        seed: UInt64, dataLength: UInt32, data: [UInt8]
    ) -> UInt64 {
        crc64WithSeed(updateSeed1(seed, dataLength), reorderForCrc(data))
    }

    public static func dwgAC21NormalCrc64Seed1(
        seed: UInt64, dataLength: UInt32, data: [UInt8]
    ) -> UInt64 {
        ~crc64Normal(updateSeed1(seed, dataLength), reorderForCrc(data))
    }

    public static func dwgAC21CheckDataNormalCrc64(random2: UInt64, data: [UInt8]) -> UInt64 {
        ~crc64Normal(~random2, reorderForCrc(data))
    }

    public static func dwgAC21CheckDataMirroredCrc64(random1: UInt64, data: [UInt8]) -> UInt64 {
        crc64WithSeed(~random1, reorderForCrc(data))
    }

    public static func dwgAC21HeaderCrc64(metadata: [UInt8]) -> UInt64 {
        var buf = [UInt8](repeating: 0, count: 0x110)
        buf.replaceSubrange(0..<0x110, with: metadata.prefix(0x110))
        for i in 0x108..<0x110 { buf[i] = 0 }
        return ~crc64Normal(updateSeed2(0, 0x110), reorderForCrc(buf))
    }

    /// Modified Adler-32 page checksum (spec §5.4.1).
    public static func dwgAC21PageChecksum(seed: UInt32, data: [UInt8]) -> UInt32 {
        let seed64 = (UInt64(seed) &+ UInt64(data.count)) &* 0x343FD &+ 0x269EC3
        var sum1 = UInt32(seed64 & 0xFFFF)
        var sum2 = UInt32((seed64 >> 16) & 0xFFFF)
        let modulus: UInt32 = 0xFFF1
        var offset = 0
        while offset < data.count {
            let chunkEnd = min(offset + 0x15B0, data.count)
            func feed(_ b: UInt8) {
                sum1 += UInt32(b)
                sum2 += sum1
            }
            var i = offset
            while i + 8 <= chunkEnd {
                for idx in [6, 7, 4, 5, 2, 3, 0, 1] { feed(data[i + idx]) }
                i += 8
            }
            let remaining = chunkEnd - i
            if remaining >= 4 {
                for idx in [2, 3, 0, 1] { feed(data[i + idx]) }
                for j in 4..<remaining { feed(data[i + j]) }
            } else {
                for j in 0..<remaining { feed(data[i + j]) }
            }
            sum1 %= modulus
            sum2 %= modulus
            offset = chunkEnd
        }
        return (sum2 << 16) | (sum1 & 0xFFFF)
    }

    /// Checksum of an AC18 system page (page map, section map): Adler-32
    /// of its 20-byte header with the checksum field zeroed, then of data.
    /// `header` is (sectionType, decompSize, compSize, compression); the
    /// fifth slot (bytes 16-19, the stored checksum field) stays zero.
    public static func systemPageChecksum(header: (Int32, Int32, Int32, Int32), data: [UInt8]) -> UInt32 {
        var bytes = [UInt8]()
        bytes.reserveCapacity(20)
        for v in [header.0, header.1, header.2, header.3] {
            let u = UInt32(bitPattern: v)
            bytes.append(UInt8(truncatingIfNeeded: u))
            bytes.append(UInt8(truncatingIfNeeded: u >> 8))
            bytes.append(UInt8(truncatingIfNeeded: u >> 16))
            bytes.append(UInt8(truncatingIfNeeded: u >> 24))
        }
        bytes.append(contentsOf: [0, 0, 0, 0])
        return adler32(seed: adler32(seed: 0, data: bytes), data: data)
    }
}
