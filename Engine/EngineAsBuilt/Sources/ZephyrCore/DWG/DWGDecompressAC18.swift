import Foundation

// =========================================================================
// MARK: - DWGDecompressAC18
//
// Ported from acadrust src/io/dwg/decompressor_ac18.rs (MPL-2.0; see
// NativeDWGCodec.swift for the full provenance chain). LZ77
// decompressor for the DWG AC18 (R2004+) system/data pages.
//
// Stream layout: initial literal run, then short (0x40-0xFF),
// medium (0x20-0x3F), long (0x10, 0x12-0x1F) matches with 0-3 trailing
// literals, literal runs (0x00-0x0F), terminator 0x11.
// =========================================================================

public enum DWGDecompressAC18 {

    public static func decompress(_ source: [UInt8], decompressedSize: Int) -> [UInt8] {
        var output = [UInt8]()
        guard !source.isEmpty, decompressedSize > 0 else { return output }
        output.reserveCapacity(min(decompressedSize, 4 * 1024 * 1024))
        var si = 0

        // Initial literal run.
        let first = source[si]
        si += 1
        let litCount: Int
        if first == 0x00 {
            litCount = readExtLength(source, si: &si) + 0x0F + 3
        } else if first < 0x10 {
            litCount = Int(first) + 3
        } else {
            si -= 1
            litCount = 0
        }
        copyLiterals(source, si: &si, output: &output, count: litCount, maxSize: decompressedSize)

        while si < source.count, output.count < decompressedSize {
            let opcode = source[si]
            si += 1
            if opcode >= 0x40 {
                let length = Int(opcode >> 4) - 1
                guard si < source.count else { break }
                let b1 = Int(source[si])
                si += 1
                let offset = ((Int(opcode) & 0x0C) >> 2 | (b1 << 2)) + 1
                let trailing = Int(opcode & 0x03)
                copyMatch(output: &output, offset: offset, length: length, maxSize: decompressedSize)
                copyLiterals(source, si: &si, output: &output, count: trailing, maxSize: decompressedSize)
            } else if opcode >= 0x21 {
                let length = Int(opcode & 0x1F) + 2
                guard si + 1 < source.count else { break }
                let b1 = Int(source[si])
                si += 1
                let b2 = Int(source[si])
                si += 1
                let offset = ((b1 >> 2) | (b2 << 6)) + 1
                let trailing = b1 & 0x03
                copyMatch(output: &output, offset: offset, length: length, maxSize: decompressedSize)
                copyLiterals(source, si: &si, output: &output, count: trailing, maxSize: decompressedSize)
            } else if opcode == 0x20 {
                let length = readExtLength(source, si: &si) + 0x21
                guard si + 1 < source.count else { break }
                let b1 = Int(source[si])
                si += 1
                let b2 = Int(source[si])
                si += 1
                let offset = ((b1 >> 2) | (b2 << 6)) + 1
                let trailing = b1 & 0x03
                copyMatch(output: &output, offset: offset, length: length, maxSize: decompressedSize)
                copyLiterals(source, si: &si, output: &output, count: trailing, maxSize: decompressedSize)
            } else if opcode == 0x11 {
                break
            } else if opcode >= 0x10 {
                let lenBits = Int(opcode & 0x07)
                let length: Int
                if lenBits == 0 {
                    length = readExtLength(source, si: &si) + 0x09
                } else {
                    length = lenBits + 2
                }
                guard si + 1 < source.count else { break }
                let b1 = Int(source[si])
                si += 1
                let b2 = Int(source[si])
                si += 1
                let offset = ((b1 >> 2) | (b2 << 6) | ((Int(opcode) & 0x08) << 11)) + 0x4000
                let trailing = b1 & 0x03
                copyMatch(output: &output, offset: offset, length: length, maxSize: decompressedSize)
                copyLiterals(source, si: &si, output: &output, count: trailing, maxSize: decompressedSize)
            } else {
                let count: Int
                if opcode == 0x00 {
                    count = readExtLength(source, si: &si) + 0x0F + 3
                } else {
                    count = Int(opcode) + 3
                }
                copyLiterals(source, si: &si, output: &output, count: count, maxSize: decompressedSize)
            }
        }

        if output.count > decompressedSize {
            output.removeSubrange(decompressedSize..<output.count)
        }
        return output
    }

    private static func readExtLength(_ source: [UInt8], si: inout Int) -> Int {
        var total = 0
        while si < source.count {
            let b = source[si]
            si += 1
            if b == 0 {
                total += 0xFF
            } else {
                total += Int(b)
                break
            }
        }
        return total
    }

    private static func copyLiterals(
        _ source: [UInt8], si: inout Int,
        output: inout [UInt8], count: Int, maxSize: Int
    ) {
        let n = min(count, min(source.count - si, maxSize - output.count))
        guard n > 0 else { return }
        output.append(contentsOf: source[si..<(si + n)])
        si += n
    }

    private static func copyMatch(output: inout [UInt8], offset: Int, length: Int, maxSize: Int) {
        let n = min(length, maxSize - output.count)
        guard n > 0 else { return }
        var from = output.count - min(offset, output.count)
        if from == output.count {
            output.append(contentsOf: [UInt8](repeating: 0, count: n))
            return
        }
        var left = n
        while left > 0 {
            let take = min(left, output.count - from)
            let chunk = Array(output[from..<(from + take)])
            output.append(contentsOf: chunk)
            from += take
            left -= take
        }
    }
}
