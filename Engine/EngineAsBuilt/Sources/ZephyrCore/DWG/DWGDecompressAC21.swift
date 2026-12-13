import Foundation

// =========================================================================
// MARK: - DWGDecompressAC21
//
// LZ77 decompressor for DWG AC1021 (R2007) pages, including the
// reference byte-reordering literal copies. Ported from acadrust
// src/io/dwg/decompressor_ac21.rs (MPL-2.0; see NativeDWGCodec.swift
// for the full provenance chain), based on the ACadSharp
// `DwgLZ77AC21Decompressor` (MIT).
// =========================================================================

public enum DWGDecompressAC21 {

    /// Decompress `length` compressed bytes starting at `initialOffset`
    /// into a new buffer of `outputSize` bytes.
    public static func decompress(
        source: [UInt8], initialOffset: Int, length: Int, outputSize: Int
    ) -> [UInt8] {
        // Upstream pads small outputs; a 64-byte cushion covers the same
        // chunk-copy overshoot the padded page buffers guard against.
        var buffer = [UInt8](repeating: 0, count: outputSize + 64)
        decompressInner(
            source: source, initialOffset: initialOffset,
            length: length, buffer: &buffer)
        return Array(buffer.prefix(outputSize))
    }

    private static func decompressInner(
        source: [UInt8], initialOffset: Int, length: Int, buffer: inout [UInt8]
    ) {
        guard !source.isEmpty, initialOffset < source.count, length > 0, !buffer.isEmpty else { return }
        var sourceOffset: UInt32 = 0
        var matchLength: UInt32 = 0
        var sourceIndex = UInt32(initialOffset)
        var opCode = UInt32(source[Int(sourceIndex)])
        var destIndex: UInt32 = 0
        let endIndex = min(sourceIndex &+ UInt32(length), UInt32(source.count))
        sourceIndex += 1
        if sourceIndex >= endIndex { return }

        if opCode & 0xF0 == 0x20 {
            if sourceIndex + 3 > endIndex { return }
            sourceIndex += 3
            matchLength = UInt32(source[Int(sourceIndex) - 1]) & 0x07
        }

        while sourceIndex < endIndex, Int(destIndex) < buffer.count {
            if matchLength == 0 {
                readLiteralLength(source, &sourceIndex, &opCode, &matchLength)
            }
            copyLiteral(source, &sourceIndex, &buffer, &destIndex, matchLength)
            if sourceIndex >= endIndex || Int(destIndex) >= buffer.count { break }
            destIndex = copyDecompressedChunks(
                source, endIndex, &buffer, destIndex,
                &sourceIndex, &matchLength, &opCode, &sourceOffset)
        }
    }

    private static func nextByte(_ buffer: [UInt8], _ sourceIndex: inout UInt32) -> UInt32 {
        let idx = Int(sourceIndex)
        if idx < buffer.count {
            sourceIndex += 1
            return UInt32(buffer[idx])
        }
        return 0
    }

    private static func readLiteralLength(
        _ buffer: [UInt8], _ sourceIndex: inout UInt32,
        _ opCode: inout UInt32, _ length: inout UInt32
    ) {
        length = opCode + 8
        if length == 0x17 {
            var n = nextByte(buffer, &sourceIndex)
            length = length &+ n
            if n == 0xFF {
                while true {
                    let lo = nextByte(buffer, &sourceIndex)
                    let hi = nextByte(buffer, &sourceIndex)
                    n = lo | (hi << 8)
                    length = length &+ n
                    if n != 0xFFFF || Int(sourceIndex) >= buffer.count { break }
                }
            }
        }
    }

    private static func readInstructions(
        _ buffer: [UInt8], _ sourceIndex: inout UInt32,
        _ opCode: inout UInt32, _ length: inout UInt32, _ sourceOffset: inout UInt32
    ) {
        switch opCode >> 4 {
        case 0:
            length = (opCode & 0x0F) + 0x13
            sourceOffset = nextByte(buffer, &sourceIndex)
            opCode = nextByte(buffer, &sourceIndex)
            length = (opCode >> 3 & 0x10) + length
            sourceOffset = ((opCode & 0x78) << 5) + 1 + sourceOffset
        case 1:
            length = (opCode & 0x0F) + 3
            sourceOffset = nextByte(buffer, &sourceIndex)
            opCode = nextByte(buffer, &sourceIndex)
            sourceOffset = ((opCode & 0xF8) << 5) + 1 + sourceOffset
        case 2:
            let b0 = nextByte(buffer, &sourceIndex)
            let b1 = nextByte(buffer, &sourceIndex)
            sourceOffset = (b1 << 8 & 0xFF00) | b0
            length = opCode & 7
            if opCode & 8 == 0 {
                opCode = nextByte(buffer, &sourceIndex)
                length = (opCode & 0xF8) + length
            } else {
                sourceOffset += 1
                let b2 = nextByte(buffer, &sourceIndex)
                length = (b2 << 3) + length
                opCode = nextByte(buffer, &sourceIndex)
                length = ((opCode & 0xF8) << 8) + length + 0x100
            }
        default:
            length = opCode >> 4
            sourceOffset = opCode & 0x0F
            opCode = nextByte(buffer, &sourceIndex)
            sourceOffset = ((opCode & 0xF8) << 1) + sourceOffset + 1
        }
    }

    private static func copyBackReference(
        _ dst: inout [UInt8], _ dstIndex: UInt32, _ length: UInt32, _ srcOffset: UInt32
    ) {
        if srcOffset > dstIndex || length == 0 { return }
        var from = dstIndex - srcOffset
        guard let maxIndex = from.checkedAdding(length) else { return }
        var di = dstIndex
        while from < maxIndex {
            if Int(di) >= dst.count || Int(from) >= dst.count { break }
            dst[Int(di)] = dst[Int(from)]
            di += 1
            from += 1
        }
    }

    private static func copyDecompressedChunks(
        _ src: [UInt8], _ endIndex: UInt32, _ dst: inout [UInt8],
        _ destIndexIn: UInt32, _ sourceIndex: inout UInt32,
        _ matchLength: inout UInt32, _ opCode: inout UInt32,
        _ sourceOffset: inout UInt32
    ) -> UInt32 {
        var destIndex = destIndexIn
        matchLength = 0
        opCode = nextByte(src, &sourceIndex)
        readInstructions(src, &sourceIndex, &opCode, &matchLength, &sourceOffset)
        while true {
            copyBackReference(&dst, destIndex, matchLength, sourceOffset)
            destIndex = destIndex &+ matchLength
            matchLength = opCode & 0x07
            if matchLength != 0 || sourceIndex >= endIndex { break }
            opCode = nextByte(src, &sourceIndex)
            if opCode >> 4 == 0 { break }
            if opCode >> 4 == 15 { opCode &= 15 }
            readInstructions(src, &sourceIndex, &opCode, &matchLength, &sourceOffset)
        }
        return destIndex
    }

    // MARK: - Reordering literal copies

    private static func put(_ dst: inout [UInt8], _ di: Int, _ src: [UInt8], _ si: Int) {
        if di >= 0, di < dst.count, si >= 0, si < src.count { dst[di] = src[si] }
    }
    private static func copy1b(_ src: [UInt8], _ si: Int, _ dst: inout [UInt8], _ di: Int) {
        put(&dst, di, src, si)
    }
    private static func copy2b(_ src: [UInt8], _ si: Int, _ dst: inout [UInt8], _ di: Int) {
        put(&dst, di, src, si + 1)
        put(&dst, di + 1, src, si)
    }
    private static func copy3b(_ src: [UInt8], _ si: Int, _ dst: inout [UInt8], _ di: Int) {
        put(&dst, di, src, si + 2)
        put(&dst, di + 1, src, si + 1)
        put(&dst, di + 2, src, si)
    }
    private static func copy4b(_ src: [UInt8], _ si: Int, _ dst: inout [UInt8], _ di: Int) {
        for i in 0..<4 { put(&dst, di + i, src, si + i) }
    }
    private static func copy8b(_ src: [UInt8], _ si: Int, _ dst: inout [UInt8], _ di: Int) {
        copy4b(src, si, &dst, di)
        copy4b(src, si + 4, &dst, di + 4)
    }
    private static func copy16b(_ src: [UInt8], _ si: Int, _ dst: inout [UInt8], _ di: Int) {
        copy8b(src, si + 8, &dst, di)
        copy8b(src, si, &dst, di + 8)
    }

    private static func copyLiteral(
        _ src: [UInt8], _ srcIndex: inout UInt32,
        _ dst: inout [UInt8], _ dstIndex: inout UInt32, _ length: UInt32
    ) {
        let availSrc = UInt32(max(0, src.count - Int(srcIndex)))
        let availDst = UInt32(max(0, dst.count - Int(dstIndex)))
        var remaining = min(length, min(availSrc, availDst))
        while remaining >= 32 {
            let si = Int(srcIndex)
            let di = Int(dstIndex)
            copy4b(src, si + 24, &dst, di)
            copy4b(src, si + 28, &dst, di + 4)
            copy4b(src, si + 16, &dst, di + 8)
            copy4b(src, si + 20, &dst, di + 12)
            copy4b(src, si + 8, &dst, di + 16)
            copy4b(src, si + 12, &dst, di + 20)
            copy4b(src, si, &dst, di + 24)
            copy4b(src, si + 4, &dst, di + 28)
            srcIndex += 32
            dstIndex += 32
            remaining -= 32
        }
        if remaining > 0 {
            copyNReordered(src, Int(srcIndex), &dst, Int(dstIndex), Int(remaining))
            srcIndex += remaining
            dstIndex += remaining
        }
    }

    private static func copyNReordered(
        _ src: [UInt8], _ si: Int, _ dst: inout [UInt8], _ di: Int, _ length: Int
    ) {
        switch length {
        case 0: break
        case 1: copy1b(src, si, &dst, di)
        case 2: copy2b(src, si, &dst, di)
        case 3: copy3b(src, si, &dst, di)
        case 4: copy4b(src, si, &dst, di)
        case 5:
            copy1b(src, si + 4, &dst, di); copy4b(src, si, &dst, di + 1)
        case 6:
            copy1b(src, si + 5, &dst, di); copy4b(src, si + 1, &dst, di + 1); copy1b(src, si, &dst, di + 5)
        case 7:
            copy2b(src, si + 5, &dst, di); copy4b(src, si + 1, &dst, di + 2); copy1b(src, si, &dst, di + 6)
        case 8: copy8b(src, si, &dst, di)
        case 9:
            copy1b(src, si + 8, &dst, di); copy8b(src, si, &dst, di + 1)
        case 10:
            copy1b(src, si + 9, &dst, di); copy8b(src, si + 1, &dst, di + 1); copy1b(src, si, &dst, di + 9)
        case 11:
            copy2b(src, si + 9, &dst, di); copy8b(src, si + 1, &dst, di + 2); copy1b(src, si, &dst, di + 10)
        case 12:
            copy4b(src, si + 8, &dst, di); copy8b(src, si, &dst, di + 4)
        case 13:
            copy1b(src, si + 12, &dst, di); copy4b(src, si + 8, &dst, di + 1); copy8b(src, si, &dst, di + 5)
        case 14:
            copy1b(src, si + 13, &dst, di); copy4b(src, si + 9, &dst, di + 1)
            copy8b(src, si + 1, &dst, di + 5); copy1b(src, si, &dst, di + 13)
        case 15:
            copy2b(src, si + 13, &dst, di); copy4b(src, si + 9, &dst, di + 2)
            copy8b(src, si + 1, &dst, di + 6); copy1b(src, si, &dst, di + 14)
        case 16: copy16b(src, si, &dst, di)
        case 17:
            copy8b(src, si + 9, &dst, di); copy1b(src, si + 8, &dst, di + 8); copy8b(src, si, &dst, di + 9)
        case 18:
            copy1b(src, si + 17, &dst, di); copy16b(src, si + 1, &dst, di + 1); copy1b(src, si, &dst, di + 17)
        case 19:
            copy3b(src, si + 16, &dst, di); copy16b(src, si, &dst, di + 3)
        case 20:
            copy4b(src, si + 16, &dst, di); copy8b(src, si + 8, &dst, di + 4); copy8b(src, si, &dst, di + 12)
        case 21:
            copy1b(src, si + 20, &dst, di); copy4b(src, si + 16, &dst, di + 1)
            copy8b(src, si + 8, &dst, di + 5); copy8b(src, si, &dst, di + 13)
        case 22:
            copy2b(src, si + 20, &dst, di); copy4b(src, si + 16, &dst, di + 2)
            copy8b(src, si + 8, &dst, di + 6); copy8b(src, si, &dst, di + 14)
        case 23:
            copy3b(src, si + 20, &dst, di); copy4b(src, si + 16, &dst, di + 3)
            copy8b(src, si + 8, &dst, di + 7); copy8b(src, si, &dst, di + 15)
        case 24:
            copy8b(src, si + 16, &dst, di); copy16b(src, si, &dst, di + 8)
        case 25:
            copy8b(src, si + 17, &dst, di); copy1b(src, si + 16, &dst, di + 8); copy16b(src, si, &dst, di + 9)
        case 26:
            copy1b(src, si + 25, &dst, di); copy8b(src, si + 17, &dst, di + 1)
            copy1b(src, si + 16, &dst, di + 9); copy16b(src, si, &dst, di + 10)
        case 27:
            copy2b(src, si + 25, &dst, di); copy8b(src, si + 17, &dst, di + 2)
            copy1b(src, si + 16, &dst, di + 10); copy16b(src, si, &dst, di + 11)
        case 28:
            copy4b(src, si + 24, &dst, di); copy8b(src, si + 16, &dst, di + 4)
            copy8b(src, si + 8, &dst, di + 12); copy8b(src, si, &dst, di + 20)
        case 29:
            copy1b(src, si + 28, &dst, di); copy4b(src, si + 24, &dst, di + 1)
            copy8b(src, si + 16, &dst, di + 5); copy8b(src, si + 8, &dst, di + 13)
            copy8b(src, si, &dst, di + 21)
        case 30:
            copy2b(src, si + 28, &dst, di); copy4b(src, si + 24, &dst, di + 2)
            copy8b(src, si + 16, &dst, di + 6); copy8b(src, si + 8, &dst, di + 14)
            copy8b(src, si, &dst, di + 22)
        case 31:
            copy1b(src, si + 30, &dst, di); copy4b(src, si + 26, &dst, di + 1)
            copy8b(src, si + 18, &dst, di + 5); copy8b(src, si + 10, &dst, di + 13)
            copy8b(src, si + 2, &dst, di + 21); copy2b(src, si, &dst, di + 29)
        default:
            break
        }
    }
}

private extension UInt32 {
    func checkedAdding(_ other: UInt32) -> UInt32? {
        let (sum, overflow) = addingReportingOverflow(other)
        return overflow ? nil : sum
    }
}
