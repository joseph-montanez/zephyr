import Foundation

// =========================================================================
// MARK: - DWGCompressAC18
//
// LZ77 compressor for AC18 (R2004+) section pages; inverse of
// DWGDecompressAC18. Ported from acadrust src/io/dwg/compression.rs
// (MPL-2.0; see NativeDWGCodec.swift for the provenance chain), based
// on the ACadSharp `DwgLZ77AC18Compressor` (MIT).
// =========================================================================

public final class DWGCompressAC18 {
    private var block: [Int32] = [Int32](repeating: -1, count: 0x8000)

    public init() {}

    private func restartBlock() {
        for i in block.indices { block[i] = -1 }
    }

    public func compress(source: [UInt8], offset: Int = 0, totalSize: Int) -> [UInt8] {
        restartBlock()
        var dest: [UInt8] = []
        dest.reserveCapacity(totalSize)
        let initialOffset = offset
        let totalOffset = initialOffset + totalSize
        var currOffset = initialOffset
        var currPosition = initialOffset + 4
        var compressionOffset = 0
        var matchPos = 0

        while currPosition < totalOffset - 0x13 {
            let (found, chunkOffset, chunkMatchPos) = compressChunk(
                source, initialOffset, totalOffset, currPosition)
            if !found {
                currPosition += 1
                continue
            }
            let mask = currPosition - currOffset
            if compressionOffset != 0 {
                Self.applyMask(&dest, matchPos, compressionOffset, mask)
            }
            Self.writeLiteralLength(&dest, source, currOffset, mask)
            currPosition += chunkOffset
            currOffset = currPosition
            compressionOffset = chunkOffset
            matchPos = chunkMatchPos
        }

        let literalLength = totalOffset - currOffset
        if compressionOffset != 0 {
            Self.applyMask(&dest, matchPos, compressionOffset, literalLength)
        }
        Self.writeLiteralLength(&dest, source, currOffset, literalLength)
        dest.append(contentsOf: [0x11, 0x00, 0x00])
        return dest
    }

    private static func writeLen(_ dest: inout [UInt8], _ lenIn: Int) {
        var len = lenIn
        while len > 0xFF {
            len -= 0xFF
            dest.append(0)
        }
        dest.append(UInt8(len))
    }

    private static func writeOpcode(
        _ dest: inout [UInt8], _ opcode: UInt8,
        _ compressionOffset: Int, _ threshold: Int
    ) {
        if compressionOffset <= threshold {
            dest.append(opcode | UInt8(compressionOffset - 2))
        } else {
            dest.append(opcode)
            writeLen(&dest, compressionOffset - threshold)
        }
    }

    private static func writeLiteralLength(
        _ dest: inout [UInt8], _ source: [UInt8], _ start: Int, _ length: Int
    ) {
        if length == 0 { return }
        if length > 3 {
            writeOpcode(&dest, 0, length - 1, 0x11)
        }
        for i in 0..<length { dest.append(source[start + i]) }
    }

    private static func applyMask(
        _ dest: inout [UInt8], _ matchPositionIn: Int,
        _ compressionOffset: Int, _ mask: Int
    ) {
        var matchPosition = matchPositionIn
        let curr: UInt8
        let next: UInt8
        if compressionOffset >= 0x0F || matchPosition > 0x400 {
            if matchPosition <= 0x4000 {
                matchPosition -= 1
                writeOpcode(&dest, 0x20, compressionOffset, 0x21)
            } else {
                matchPosition -= 0x4000
                writeOpcode(
                    &dest, 0x10 | UInt8((matchPosition >> 11) & 8),
                    compressionOffset, 0x09)
            }
            var c = UInt8(((matchPosition & 0xFF) << 2) & 0xFF)
            next = UInt8((matchPosition >> 6) & 0xFF)
            if mask < 4 { c |= UInt8(mask) }
            curr = c
        } else {
            matchPosition -= 1
            var c = UInt8(((compressionOffset + 1) << 4) & 0xFF)
                | UInt8((matchPosition & 0x03) << 2)
            next = UInt8((matchPosition >> 2) & 0xFF)
            if mask < 4 { c |= UInt8(mask) }
            curr = c
        }
        dest.append(curr)
        dest.append(next)
    }

    private func compressChunk(
        _ source: [UInt8], _ initialOffset: Int,
        _ totalOffset: Int, _ currPosition: Int
    ) -> (found: Bool, matchLength: Int, matchDistance: Int) {
        let v1 = Int32(source[currPosition + 3]) << 6
        let v2 = v1 ^ Int32(source[currPosition + 2])
        let v3 = (v2 << 5) ^ Int32(source[currPosition + 1])
        let v4 = (v3 << 5) ^ Int32(source[currPosition])
        var valueIndex = Int((v4 &+ (v4 >> 5)) & 0x7FFF)
        var value = block[valueIndex]
        var matchPos = value >= 0 ? currPosition &- Int(value) : Int.max

        if value >= Int32(initialOffset), matchPos <= 0xBFFF {
            if matchPos > 0x400, source[currPosition + 3] != source[Int(value) + 3] {
                valueIndex = (valueIndex & 0x7FF) ^ 0b100000000011111
                value = block[valueIndex]
                matchPos = value >= 0 ? currPosition &- Int(value) : Int.max
                if value < Int32(initialOffset) || matchPos > 0xBFFF
                    || (matchPos > 0x400 && source[currPosition + 3] != source[Int(value) + 3]) {
                    block[valueIndex] = Int32(currPosition)
                    return (false, 0, 0)
                }
            }
            let v = Int(value)
            if source[currPosition] == source[v],
               source[currPosition + 1] == source[v + 1],
               source[currPosition + 2] == source[v + 2] {
                var offset = 3
                var index = v + 3
                var currOff = currPosition + 3
                while currOff < totalOffset, source[index] == source[currOff] {
                    offset += 1
                    index += 1
                    currOff += 1
                }
                block[valueIndex] = Int32(currPosition)
                return (offset >= 3, offset, matchPos)
            }
        }
        block[valueIndex] = Int32(currPosition)
        return (false, 0, 0)
    }
}
