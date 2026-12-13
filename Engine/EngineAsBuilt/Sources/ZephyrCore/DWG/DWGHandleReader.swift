import Foundation

// =========================================================================
// MARK: - DWGHandleReader
//
// Reads the AcDb:Handles section into a handle -> offset map used to
// locate objects inside AcDb:AcDbObjects. Ported from acadrust
// src/io/dwg/dwg_stream_readers/handle_reader.rs (MPL-2.0; see
// NativeDWGCodec.swift for the full provenance chain).
//
// Layout: chunks of at most 2048 bytes; each is a big-endian RS size
// (including the 2 size bytes, excluding the trailing CRC-16), then
// delta-encoded MC handle / SMC offset pairs, then the CRC.
// =========================================================================

public enum DWGHandleReader {

    public static func readHandles(data: [UInt8]) throws -> [UInt64: Int64] {
        var map: [UInt64: Int64] = [:]
        var pos = 0
        while pos + 2 <= data.count {
            let size = (Int(data[pos]) << 8) | Int(data[pos + 1])
            pos += 2
            if size <= 2 || size > 2048 { break }
            let chunkEnd = min(pos + (size - 2), data.count)
            var lastHandle: UInt64 = 0
            var lastOffset: Int64 = 0
            while pos < chunkEnd {
                let (handleDelta, n1) = try readMC(data, from: pos)
                pos += n1
                let (offsetDelta, n2) = try readSMC(data, from: pos)
                pos += n2
                lastHandle = lastHandle &+ handleDelta
                lastOffset = lastOffset &+ offsetDelta
                map[lastHandle] = lastOffset
            }
            if pos + 2 <= data.count { pos += 2 }
        }
        return map
    }

    private static func addBits(value: inout UInt64, bits: UInt64, shift: UInt32) throws {
        if shift >= 64 || (bits != 0 && bits.leadingZeroBitCount < Int(shift)) {
            throw DWGHeaderError.invalidFormat(
                "AcDb:Handles: a modular char runs past 64 bits (\(shift / 7) continuation bytes)")
        }
        value |= bits << shift
    }

    /// Unsigned modular char. Returns (value, bytesConsumed).
    static func readMC(_ data: [UInt8], from start: Int) throws -> (UInt64, Int) {
        var value: UInt64 = 0
        var shift: UInt32 = 0
        var i = start
        while i < data.count {
            let b = data[i]
            i += 1
            try addBits(value: &value, bits: UInt64(b & 0x7F), shift: shift)
            if b & 0x80 == 0 { break }
            shift += 7
        }
        return (value, i - start)
    }

    /// Signed modular char. Returns (value, bytesConsumed).
    static func readSMC(_ data: [UInt8], from start: Int) throws -> (Int64, Int) {
        var value: UInt64 = 0
        var shift: UInt32 = 0
        var i = start
        var lastByte: UInt8 = 0
        while i < data.count {
            let b = data[i]
            i += 1
            lastByte = b
            if b & 0x80 == 0 {
                try addBits(value: &value, bits: UInt64(b & 0x3F), shift: shift)
                break
            } else {
                try addBits(value: &value, bits: UInt64(b & 0x7F), shift: shift)
                shift += 7
            }
        }
        if lastByte & 0x40 != 0 {
            // Negative: magnitude 2^63 is Int64.min; larger does not fit.
            if value == UInt64(bitPattern: Int64.min) {
                return (Int64.min, i - start)
            }
            guard let magnitude = Int64(exactly: value) else {
                throw DWGHeaderError.invalidFormat(
                    "AcDb:Handles: an offset of magnitude \(value) does not fit in an i64")
            }
            return (-magnitude, i - start)
        }
        guard let signed = Int64(exactly: value) else {
            throw DWGHeaderError.invalidFormat(
                "AcDb:Handles: an offset of magnitude \(value) does not fit in an i64")
        }
        return (signed, i - start)
    }
}
