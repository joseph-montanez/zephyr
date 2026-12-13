import Foundation

// =========================================================================
// MARK: - DWGCompressAC21 (literal-only)
//
// Minimal AC1021 LZ77 encoder emitting a single literal run (no
// back-references). Valid input to DWGDecompressAC21 and to strict
// readers that require genuinely compressed system/metadata streams.
// The literal bytes are pre-permuted with the inverse of the
// decompressor's reordering copies (see DWGDecompressAC21).
// =========================================================================

public enum DWGCompressAC21 {

    /// Compress `data` as one literal run.
    public static func compressLiteral(_ data: [UInt8]) -> [UInt8] {
        guard !data.isEmpty else { return [] }
        var out: [UInt8] = []
        let length = data.count
        if length >= 23 {
            out.append(0x0F) // literal length 0x17 → extended form
            var extra = length - 23
            if extra < 0xFF {
                out.append(UInt8(extra))
            } else {
                out.append(0xFF)
                extra -= 0xFF
                while extra >= 0xFFFF {
                    out.append(contentsOf: [0xFF, 0xFF])
                    extra -= 0xFFFF
                }
                out.append(UInt8(extra & 0xFF))
                out.append(UInt8((extra >> 8) & 0xFF))
            }
        } else {
            // Minimum encodable first-run length is 8 (op + 8); pad with
            // trailing bytes the decompressor's output-size cap discards.
            out.append(UInt8(max(0, length - 8)))
        }
        let paddedLength = max(length, 8)
        var padded = data
        if padded.count < paddedLength {
            padded.append(contentsOf: [UInt8](repeating: 0, count: paddedLength - padded.count))
        }
        out.append(contentsOf: permuteForLiteralCopy(padded))
        return out
    }

    /// Apply the inverse of the decompressor's literal-copy permutation
    /// (32-byte chunks plus the reordered tail copy).
    private static func permuteForLiteralCopy(_ data: [UInt8]) -> [UInt8] {
        var result = data
        var offset = 0
        while data.count - offset >= 32 {
            let chunk = Array(data[offset..<(offset + 32)])
            // Decompressor emits groups [6,7,4,5,2,3,0,1] of its input;
            // feed it groups in inverse order.
            let groups = stride(from: 0, to: 32, by: 4).map {
                Array(chunk[$0..<($0 + 4)])
            }
            let inv = [groups[6], groups[7], groups[4], groups[5],
                       groups[2], groups[3], groups[0], groups[1]]
            for (i, group) in inv.enumerated() {
                result.replaceSubrange(
                    (offset + i * 4)..<(offset + i * 4 + 4), with: group)
            }
            offset += 32
        }
        if offset < data.count {
            let tail = Array(data[offset...])
            let indices = (0..<tail.count).map { UInt8($0) }
            var mapped = [UInt8](repeating: 0, count: tail.count)
            copyNReordered(indices, 0, &mapped, 0, tail.count)
            // mapped[outPos] = source index that lands there; invert.
            var inverse = [UInt8](repeating: 0, count: tail.count)
            for (outPos, srcIdx) in mapped.enumerated() {
                inverse[Int(srcIdx)] = tail[outPos]
            }
            result.replaceSubrange(offset..., with: inverse)
        }
        return result
    }

    // Copy helpers identical to DWGDecompressAC21 (index-vector use).
    private static func put(_ dst: inout [UInt8], _ di: Int, _ src: [UInt8], _ si: Int) {
        if di >= 0, di < dst.count, si >= 0, si < src.count { dst[di] = src[si] }
    }
    private static func copy1b(_ src: [UInt8], _ si: Int, _ dst: inout [UInt8], _ di: Int) {
        put(&dst, di, src, si)
    }
    private static func copy2b(_ src: [UInt8], _ si: Int, _ dst: inout [UInt8], _ di: Int) {
        put(&dst, di, src, si + 1); put(&dst, di + 1, src, si)
    }
    private static func copy3b(_ src: [UInt8], _ si: Int, _ dst: inout [UInt8], _ di: Int) {
        put(&dst, di, src, si + 2); put(&dst, di + 1, src, si + 1); put(&dst, di + 2, src, si)
    }
    private static func copy4b(_ src: [UInt8], _ si: Int, _ dst: inout [UInt8], _ di: Int) {
        for i in 0..<4 { put(&dst, di + i, src, si + i) }
    }
    private static func copy8b(_ src: [UInt8], _ si: Int, _ dst: inout [UInt8], _ di: Int) {
        copy4b(src, si, &dst, di); copy4b(src, si + 4, &dst, di + 4)
    }
    private static func copy16b(_ src: [UInt8], _ si: Int, _ dst: inout [UInt8], _ di: Int) {
        copy8b(src, si + 8, &dst, di); copy8b(src, si, &dst, di + 8)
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
        case 5: copy1b(src, si + 4, &dst, di); copy4b(src, si, &dst, di + 1)
        case 6: copy1b(src, si + 5, &dst, di); copy4b(src, si + 1, &dst, di + 1); copy1b(src, si, &dst, di + 5)
        case 7: copy2b(src, si + 5, &dst, di); copy4b(src, si + 1, &dst, di + 2); copy1b(src, si, &dst, di + 6)
        case 8: copy8b(src, si, &dst, di)
        case 9: copy1b(src, si + 8, &dst, di); copy8b(src, si, &dst, di + 1)
        case 10: copy1b(src, si + 9, &dst, di); copy8b(src, si + 1, &dst, di + 1); copy1b(src, si, &dst, di + 9)
        case 11: copy2b(src, si + 9, &dst, di); copy8b(src, si + 1, &dst, di + 2); copy1b(src, si, &dst, di + 10)
        case 12: copy4b(src, si + 8, &dst, di); copy8b(src, si, &dst, di + 4)
        case 13: copy1b(src, si + 12, &dst, di); copy4b(src, si + 8, &dst, di + 1); copy8b(src, si, &dst, di + 5)
        case 14:
            copy1b(src, si + 13, &dst, di); copy4b(src, si + 9, &dst, di + 1)
            copy8b(src, si + 1, &dst, di + 5); copy1b(src, si, &dst, di + 13)
        case 15:
            copy2b(src, si + 13, &dst, di); copy4b(src, si + 9, &dst, di + 2)
            copy8b(src, si + 1, &dst, di + 6); copy1b(src, si, &dst, di + 14)
        case 16: copy16b(src, si, &dst, di)
        case 17: copy8b(src, si + 9, &dst, di); copy1b(src, si + 8, &dst, di + 8); copy8b(src, si, &dst, di + 9)
        case 18: copy1b(src, si + 17, &dst, di); copy16b(src, si + 1, &dst, di + 1); copy1b(src, si, &dst, di + 17)
        case 19: copy3b(src, si + 16, &dst, di); copy16b(src, si, &dst, di + 3)
        case 20: copy4b(src, si + 16, &dst, di); copy8b(src, si + 8, &dst, di + 4); copy8b(src, si, &dst, di + 12)
        case 21:
            copy1b(src, si + 20, &dst, di); copy4b(src, si + 16, &dst, di + 1)
            copy8b(src, si + 8, &dst, di + 5); copy8b(src, si, &dst, di + 13)
        case 22:
            copy2b(src, si + 20, &dst, di); copy4b(src, si + 16, &dst, di + 2)
            copy8b(src, si + 8, &dst, di + 6); copy8b(src, si, &dst, di + 14)
        case 23:
            copy3b(src, si + 20, &dst, di); copy4b(src, si + 16, &dst, di + 3)
            copy8b(src, si + 8, &dst, di + 7); copy8b(src, si, &dst, di + 15)
        case 24: copy8b(src, si + 16, &dst, di); copy16b(src, si, &dst, di + 8)
        case 25: copy8b(src, si + 17, &dst, di); copy1b(src, si + 16, &dst, di + 8); copy16b(src, si, &dst, di + 9)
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
        default: break
        }
    }
}

// =========================================================================
// MARK: - Full AC21 LZ77 compressor
//
// Port of acadrust compressor_ac21.rs (Ac21Compressor): hash-chain match
// finder plus the four match opcode encodings, with inverse literal
// reordering identical to DWGDecompressAC21's copy semantics.
// =========================================================================

extension DWGCompressAC21 {

    /// Compress `data` with real back-reference matches.
    public static func compress(_ data: [UInt8]) -> [UInt8] {
        if data.isEmpty { return [0x00] }
        return AC21Compressor(source: data).compress()
    }

    /// reorder[n][d] = compressed index where uncompressed byte d goes,
    /// built by simulating the decompressor copy on an identity vector.
    fileprivate static func buildReorderTables() -> [[UInt8]] {
        (0..<32).map { n -> [UInt8] in
            var mapped = [UInt8](repeating: 0, count: 32)
            if n > 0 {
                let indices = (0..<n).map { UInt8($0) }
                var dst = [UInt8](repeating: 0, count: n)
                copyNReordered(indices, 0, &dst, 0, n)
                for d in 0..<n { mapped[d] = dst[d] }
            }
            return mapped
        }
    }
}

private struct AC21MatchEncoding {
    var bytes: [UInt8] = []
}

private func ac21EncodeCompact(_ length: Int, _ offset: Int, _ trailing: Int) -> AC21MatchEncoding {
    let o = offset - 1
    return AC21MatchEncoding(bytes: [
        UInt8((length << 4) | (o & 0x0F)),
        UInt8(((o >> 4) << 3) | (trailing & 0x07)),
    ])
}

private func ac21EncodeShort(_ length: Int, _ offset: Int, _ trailing: Int) -> AC21MatchEncoding {
    let o = offset - 1
    return AC21MatchEncoding(bytes: [
        UInt8(0x10 | ((length - 3) & 0x0F)),
        UInt8(o & 0xFF),
        UInt8((((o >> 8) & 0x1F) << 3) | (trailing & 0x07)),
    ])
}

private func ac21EncodeLong(_ length: Int, _ offset: Int, _ trailing: Int) -> AC21MatchEncoding {
    let o = offset - 1
    let lenBase = length - 19
    let extraBit = lenBase >= 16 ? 0x80 : 0
    return AC21MatchEncoding(bytes: [
        UInt8(lenBase & 0x0F),
        UInt8(o & 0xFF),
        UInt8(extraBit | (((o >> 8) & 0x0F) << 3) | (trailing & 0x07)),
    ])
}

private func ac21EncodeExtended(_ length: Int, _ offset: Int, _ trailing: Int) -> AC21MatchEncoding {
    AC21MatchEncoding(bytes: [
        UInt8(0x20 | (length & 0x07)),
        UInt8(offset & 0xFF),
        UInt8((offset >> 8) & 0xFF),
        UInt8((length & 0xF8) | (trailing & 0x07)),
    ])
}

private func ac21EncodeExtendedLong(_ length: Int, _ offset: Int, _ trailing: Int) -> AC21MatchEncoding {
    let o = offset - 1
    let lenAdj = length - 0x100
    return AC21MatchEncoding(bytes: [
        UInt8(0x28 | (lenAdj & 0x07)),
        UInt8(o & 0xFF),
        UInt8((o >> 8) & 0xFF),
        UInt8((lenAdj >> 3) & 0xFF),
        UInt8((((lenAdj >> 11) & 0x1F) << 3) | (trailing & 0x07)),
    ])
}

private func ac21EncodeMatch(_ length: Int, _ offset: Int, _ trailing: Int) -> AC21MatchEncoding {
    if length >= 3, length <= 14, offset >= 1, offset <= 512 {
        return ac21EncodeCompact(length, offset, trailing)
    } else if length >= 19, length <= 50, offset >= 1, offset <= 4096 {
        return ac21EncodeLong(length, offset, trailing)
    } else if length >= 3, length <= 18, offset >= 1, offset <= 8192 {
        return ac21EncodeShort(length, offset, trailing)
    } else if length <= 255, offset <= 0xFFFF {
        return ac21EncodeExtended(length, offset, trailing)
    } else if length >= 256, offset >= 1, offset <= 65536 {
        return ac21EncodeExtendedLong(length, offset, trailing)
    }
    return ac21EncodeExtendedLong(min(length, 65791), min(max(offset, 1), 65536), trailing)
}

private func ac21EncodeLiteralLength(_ dest: inout [UInt8], _ length: Int) {
    let base = length - 8
    if base < 0x0F {
        dest.append(UInt8(base))
    } else {
        dest.append(0x0F)
        var remaining = base - 0x0F
        if remaining < 0xFF {
            dest.append(UInt8(remaining))
        } else {
            dest.append(0xFF)
            remaining -= 0xFF
            while true {
                if remaining < 0xFFFF {
                    dest.append(UInt8(remaining & 0xFF))
                    dest.append(UInt8((remaining >> 8) & 0xFF))
                    break
                }
                dest.append(0xFF)
                dest.append(0xFF)
                remaining -= 0xFFFF
            }
        }
    }
}

private final class AC21Compressor {
    private static let hashSize = 1 << 15
    private static let maxOffset = 65536
    private static let minMatch = 3
    private static let maxChain = 64

    private let source: [UInt8]
    private var output: [UInt8] = []
    private var head: [Int32]
    private var prev: [Int32]
    private let reorder: [[UInt8]]

    init(source: [UInt8]) {
        self.source = source
        head = [Int32](repeating: -1, count: Self.hashSize)
        prev = [Int32](repeating: -1, count: Self.maxOffset)
        reorder = DWGCompressAC21.buildReorderTables()
        output.reserveCapacity(source.count)
    }

    private func hash3(_ pos: Int) -> Int {
        (Int(source[pos]) * 31 * 31 + Int(source[pos + 1]) * 31 + Int(source[pos + 2]))
            & (Self.hashSize - 1)
    }

    private func insertHash(_ pos: Int) {
        if pos + 2 >= source.count { return }
        let h = hash3(pos)
        prev[pos & (Self.maxOffset - 1)] = head[h]
        head[h] = Int32(pos)
    }

    private func findMatch(_ pos: Int) -> (length: Int, offset: Int) {
        if pos + 2 >= source.count { return (0, 0) }
        var chainPos = head[hash3(pos)]
        var bestLen = 0
        var bestOffset = 0
        var chainCount = 0
        let maxMatch = min(source.count - pos, 65791)
        while chainPos >= 0, chainCount < Self.maxChain {
            let candidate = Int(chainPos)
            let offset = pos - candidate
            if offset >= Self.maxOffset || offset == 0 {
                chainPos = prev[candidate & (Self.maxOffset - 1)]
                chainCount += 1
                continue
            }
            if bestLen >= Self.minMatch,
               pos + bestLen < source.count,
               source[candidate + bestLen] != source[pos + bestLen] {
                chainPos = prev[candidate & (Self.maxOffset - 1)]
                chainCount += 1
                continue
            }
            var len = 0
            while len < maxMatch, source[candidate + len] == source[pos + len] {
                len += 1
            }
            if len > bestLen {
                bestLen = len
                bestOffset = offset
                if len == maxMatch { break }
            }
            chainPos = prev[candidate & (Self.maxOffset - 1)]
            chainCount += 1
        }
        return bestLen < Self.minMatch ? (0, 0) : (bestLen, bestOffset)
    }

    private func emitLiterals(_ start: Int, _ count: Int) {
        let base = output.count
        output.append(contentsOf: [UInt8](repeating: 0, count: count))
        var offset = 0
        while offset + 32 <= count {
            let si = start + offset
            let co = base + offset
            output.replaceSubrange(co..<(co + 4), with: source[(si + 24)..<(si + 28)])
            output.replaceSubrange((co + 4)..<(co + 8), with: source[(si + 28)..<(si + 32)])
            output.replaceSubrange((co + 8)..<(co + 12), with: source[(si + 16)..<(si + 20)])
            output.replaceSubrange((co + 12)..<(co + 16), with: source[(si + 20)..<(si + 24)])
            output.replaceSubrange((co + 16)..<(co + 20), with: source[(si + 8)..<(si + 12)])
            output.replaceSubrange((co + 20)..<(co + 24), with: source[(si + 12)..<(si + 16)])
            output.replaceSubrange((co + 24)..<(co + 28), with: source[si..<(si + 4)])
            output.replaceSubrange((co + 28)..<(co + 32), with: source[(si + 4)..<(si + 8)])
            offset += 32
        }
        let remaining = count - offset
        if remaining > 0 {
            let table = reorder[remaining]
            for d in 0..<remaining {
                output[base + offset + Int(table[d])] = source[start + offset + d]
            }
        }
    }

    private func emitLongLiteralRun(_ start: Int, _ count: Int) {
        ac21EncodeLiteralLength(&output, count)
        emitLiterals(start, count)
    }

    private func emitMatchSequence(_ length: Int, _ offset: Int) {
        output.append(contentsOf: ac21EncodeMatch(length, offset, 0).bytes)
    }

    private func emitChainedMatch(_ length: Int, _ offset: Int) {
        let enc = ac21EncodeMatch(length, offset, 0)
        if enc.bytes[0] >> 4 == 0 {
            output.append(contentsOf: ac21EncodeExtended(length, offset, 0).bytes)
        } else {
            output.append(contentsOf: enc.bytes)
        }
    }

    private func patchTrailingLiteral(_ count: Int) {
        if !output.isEmpty {
            output[output.count - 1] = (output[output.count - 1] & 0xF8) | UInt8(count & 0x07)
        }
    }

    private func emitTrailingLiterals(_ start: Int, _ count: Int) {
        let base = output.count
        output.append(contentsOf: [UInt8](repeating: 0, count: count))
        let table = reorder[count]
        for d in 0..<count {
            output[base + Int(table[d])] = source[start + d]
        }
    }

    private func findFirstMatchAfterMinLiteral(_ start: Int) -> Int {
        let srcLen = source.count
        if srcLen <= 8 { return srcLen }
        for i in start..<(start + min(8, srcLen)) { insertHash(i) }
        var pos = start + 8
        while pos + 2 < srcLen {
            insertHash(pos)
            if findMatch(pos).length >= Self.minMatch { return pos }
            pos += 1
        }
        return srcLen
    }

    func compress() -> [UInt8] {
        let srcLen = source.count
        if srcLen == 0 { return [0x00] }
        if srcLen < 8 {
            ac21EncodeLiteralLength(&output, 8)
            var padded = [UInt8](repeating: 0, count: 8)
            padded.replaceSubrange(0..<srcLen, with: source)
            output.append(contentsOf: padded)
            return output
        }

        var pos = 0
        var lastWasMatch = false
        let firstLiteralEnd = findFirstMatchAfterMinLiteral(0)
        let literalCount = min(firstLiteralEnd, srcLen)
        ac21EncodeLiteralLength(&output, literalCount)
        emitLiterals(0, literalCount)
        pos = literalCount

        while pos < srcLen {
            let m = findMatch(pos)
            if m.length < Self.minMatch || pos + m.length > srcLen {
                let literalStart = pos
                insertHash(pos)
                pos += 1
                while pos < srcLen {
                    if findMatch(pos).length >= Self.minMatch, pos - literalStart >= 8 {
                        break
                    }
                    insertHash(pos)
                    pos += 1
                }
                let litLen = pos - literalStart
                if litLen >= 8 {
                    emitLongLiteralRun(literalStart, litLen)
                    lastWasMatch = false
                } else if pos >= srcLen, lastWasMatch, litLen <= 7 {
                    patchTrailingLiteral(litLen)
                    emitTrailingLiterals(literalStart, litLen)
                } else if pos >= srcLen {
                    let paddedLen = max(litLen, 8)
                    ac21EncodeLiteralLength(&output, paddedLen)
                    var padded = [UInt8](repeating: 0, count: paddedLen)
                    padded.replaceSubrange(
                        0..<litLen,
                        with: source[literalStart..<(literalStart + litLen)])
                    let base = output.count
                    output.append(contentsOf: [UInt8](repeating: 0, count: paddedLen))
                    let table = reorder[paddedLen]
                    for d in 0..<paddedLen {
                        output[base + Int(table[d])] = padded[d]
                    }
                    lastWasMatch = false
                } else {
                    fatalError("literal accumulation ended with lit_len < 8 mid-stream")
                }
                continue
            }

            emitMatchSequence(m.length, m.offset)
            lastWasMatch = true
            var end = pos + m.length
            for i in pos..<end { insertHash(i) }
            pos = end

            while true {
                if pos >= srcLen { break }
                let next = findMatch(pos)
                if next.length >= Self.minMatch {
                    emitChainedMatch(next.length, next.offset)
                    end = pos + next.length
                    for i in pos..<end { insertHash(i) }
                    pos = end
                    continue
                }
                var gap = 1
                var foundAfterGap = false
                while gap <= 7, pos + gap < srcLen {
                    let g = findMatch(pos + gap)
                    if g.length >= Self.minMatch {
                        patchTrailingLiteral(gap)
                        emitTrailingLiterals(pos, gap)
                        for i in pos..<(pos + gap) { insertHash(i) }
                        pos += gap
                        emitMatchSequence(g.length, g.offset)
                        end = pos + g.length
                        for i in pos..<end { insertHash(i) }
                        pos = end
                        foundAfterGap = true
                        break
                    }
                    gap += 1
                }
                if !foundAfterGap {
                    let remaining = srcLen - pos
                    if remaining > 0, remaining <= 7 {
                        patchTrailingLiteral(remaining)
                        emitTrailingLiterals(pos, remaining)
                        for i in pos..<srcLen { insertHash(i) }
                        pos = srcLen
                    }
                    break
                }
            }
        }
        return output
    }
}
