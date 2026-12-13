import Foundation

// =========================================================================
// MARK: - DWGBitWriter
//
// Bit-level DWG stream writer (MSB-first packing). Ported from acadrust
// src/io/dwg/dwg_stream_writers/bit_writer.rs (MPL-2.0; see
// NativeDWGCodec.swift for the full provenance chain), based on the
// ACadSharp `DwgStreamWriterBase` family (MIT).
// =========================================================================

public final class DWGBitWriter: @unchecked Sendable {
    public private(set) var buffer: [UInt8] = []
    private var writePos: Int = 0
    private var bitShift: UInt8 = 0
    private var lastByte: UInt8 = 0
    public let tier: DWGFileTier
    public let dxfVersionRaw: String
    public private(set) var savedPositionInBits: Int64 = -1

    public init(tier: DWGFileTier, dxfVersionRaw: String) {
        self.tier = tier
        self.dxfVersionRaw = dxfVersionRaw
    }

    private static let versionOrder = [
        "AC1009", "AC1012", "AC1014", "AC1015", "AC1018",
        "AC1021", "AC1024", "AC1027", "AC1032",
    ]

    public func isAtLeast(_ version: String) -> Bool {
        let normalized = dxfVersionRaw.hasPrefix("AD")
            ? "AC" + dxfVersionRaw.dropFirst(2) : dxfVersionRaw
        guard let mine = Self.versionOrder.firstIndex(of: normalized),
              let target = Self.versionOrder.firstIndex(of: version) else { return false }
        return mine >= target
    }

    private var r13_14Only: Bool { tier == .ac12 }
    private var r2004Plus: Bool { isAtLeast("AC1018") }

    public func positionInBits() -> Int64 {
        Int64(writePos) * 8 + Int64(bitShift)
    }

    public var position: Int { writePos }
    public var length: Int { buffer.count + (bitShift > 0 ? 1 : 0) }

    public func toBytesSnapshot() -> [UInt8] {
        var result = buffer
        if bitShift > 0 {
            if writePos < result.count {
                let mask = ~((UInt8(1) << (8 - bitShift)) - 1)
                result[writePos] = (lastByte & mask) | (result[writePos] & ~mask)
            } else {
                while result.count < writePos { result.append(0) }
                result.append(lastByte)
            }
        }
        return result
    }

    public func toBytes() -> [UInt8] {
        flush()
        return buffer
    }

    public func takeBytes() -> [UInt8] {
        flush()
        writePos = 0
        defer { buffer = [] }
        return buffer
    }

    public func flush() {
        if bitShift > 0 {
            if writePos < buffer.count {
                let mask = ~((UInt8(1) << (8 - bitShift)) - 1)
                buffer[writePos] = (lastByte & mask) | (buffer[writePos] & ~mask)
            } else {
                while buffer.count < writePos { buffer.append(0) }
                buffer.append(lastByte)
            }
            writePos += 1
            lastByte = 0
            bitShift = 0
        }
    }

    public func reset() {
        buffer = []
        writePos = 0
        bitShift = 0
        lastByte = 0
        savedPositionInBits = -1
    }

    private func emitByte(_ value: UInt8) {
        if writePos < buffer.count {
            buffer[writePos] = value
        } else {
            while buffer.count < writePos { buffer.append(0) }
            buffer.append(value)
        }
        writePos += 1
    }

    // MARK: - Bit primitives

    public func writeBit(_ value: Bool) {
        if bitShift < 7 {
            if value { lastByte |= UInt8(1) << (7 - bitShift) }
            bitShift += 1
        } else {
            if value { lastByte |= 1 }
            emitByte(lastByte)
            lastByte = 0
            bitShift = 0
        }
    }

    public func write2Bits(_ value: UInt8) {
        switch bitShift {
        case 0...5:
            lastByte |= (value & 0x03) << (6 - bitShift)
            bitShift += 2
        case 6:
            lastByte |= value & 0x03
            emitByte(lastByte)
            lastByte = 0
            bitShift = 0
        default:
            lastByte |= (value >> 1) & 0x01
            emitByte(lastByte)
            lastByte = (value & 0x01) << 7
            bitShift = 1
        }
    }

    private func write3Bits(_ value: UInt8) {
        writeBit(value & 4 != 0)
        writeBit(value & 2 != 0)
        writeBit(value & 1 != 0)
    }

    public func writeByte(_ value: UInt8) {
        if bitShift == 0 {
            emitByte(value)
        } else {
            emitByte(lastByte | (value >> bitShift))
            lastByte = value << (8 - bitShift)
        }
    }

    public func writeBytes(_ data: [UInt8]) {
        if bitShift == 0 {
            for b in data { emitByte(b) }
        } else {
            for b in data {
                emitByte(lastByte | (b >> bitShift))
                lastByte = b << (8 - bitShift)
            }
        }
    }

    // MARK: - Raw types

    public func writeRawShort(_ value: Int16) {
        let u = UInt16(bitPattern: value)
        writeBytes([UInt8(u & 0xFF), UInt8(u >> 8)])
    }

    public func writeRawUShort(_ value: UInt16) {
        writeBytes([UInt8(value & 0xFF), UInt8(value >> 8)])
    }

    public func writeRawLong(_ value: Int32) {
        let u = UInt32(bitPattern: value)
        writeBytes((0..<4).map { UInt8((u >> (8 * $0)) & 0xFF) })
    }

    public func writeRawDouble(_ value: Double) {
        let bits = value.bitPattern
        writeBytes((0..<8).map { UInt8((bits >> (8 * $0)) & 0xFF) })
    }

    public func writeInt(_ value: Int32) { writeRawLong(value) }

    // MARK: - Bit-coded types

    public func writeBitShort(_ value: Int16) {
        if value == 0 {
            write2Bits(2)
        } else if value > 0, value < 256 {
            write2Bits(1)
            writeByte(UInt8(value))
        } else if value == 256 {
            write2Bits(3)
        } else {
            write2Bits(0)
            writeRawShort(value)
        }
    }

    public func writeBitLong(_ value: Int32) {
        if value == 0 {
            write2Bits(2)
        } else if value > 0, value < 256 {
            write2Bits(1)
            writeByte(UInt8(value))
        } else {
            write2Bits(0)
            writeRawLong(value)
        }
    }

    public func writeBitDouble(_ value: Double) {
        if value == 0.0 {
            write2Bits(2)
        } else if value == 1.0 {
            write2Bits(1)
        } else {
            write2Bits(0)
            writeRawDouble(value)
        }
    }

    public func writeBitLongLong(_ value: Int64) {
        var size: UInt8 = 0
        var temp = UInt64(bitPattern: value)
        while temp > 0 {
            size += 1
            temp >>= 8
        }
        write3Bits(size)
        let bits = UInt64(bitPattern: value)
        for i in 0..<Int(size) {
            writeByte(UInt8((bits >> (8 * i)) & 0xFF))
        }
    }

    public func writeBitDoubleWithDefault(_ value: Double, default def: Double) {
        if value == def {
            write2Bits(0)
            return
        }
        let valueBytes = (0..<8).map { UInt8((value.bitPattern >> (8 * $0)) & 0xFF) }
        let defaultBytes = (0..<8).map { UInt8((def.bitPattern >> (8 * $0)) & 0xFF) }
        var matchingFromEnd = 0
        for i in stride(from: 7, through: 0, by: -1) {
            if valueBytes[i] == defaultBytes[i] { matchingFromEnd += 1 } else { break }
        }
        if matchingFromEnd >= 4 {
            write2Bits(1)
            for i in 0..<4 { writeByte(valueBytes[i]) }
        } else if matchingFromEnd >= 2 {
            write2Bits(2)
            for i in [4, 5, 0, 1, 2, 3] { writeByte(valueBytes[i]) }
        } else {
            write2Bits(3)
            writeRawDouble(value)
        }
    }

    // MARK: - Points

    public func write2BitDouble(_ value: DWGPoint2) {
        writeBitDouble(value.x)
        writeBitDouble(value.y)
    }

    public func write3BitDouble(_ value: Vector3) {
        writeBitDouble(value.x)
        writeBitDouble(value.y)
        writeBitDouble(value.z)
    }

    public func write2RawDouble(_ value: DWGPoint2) {
        writeRawDouble(value.x)
        writeRawDouble(value.y)
    }

    public func write3RawDouble(_ value: Vector3) {
        writeRawDouble(value.x)
        writeRawDouble(value.y)
        writeRawDouble(value.z)
    }

    public func write2BitDoubleWithDefault(_ value: DWGPoint2, default def: DWGPoint2) {
        writeBitDoubleWithDefault(value.x, default: def.x)
        writeBitDoubleWithDefault(value.y, default: def.y)
    }

    public func write3BitDoubleWithDefault(_ value: Vector3, default def: Vector3) {
        writeBitDoubleWithDefault(value.x, default: def.x)
        writeBitDoubleWithDefault(value.y, default: def.y)
        writeBitDoubleWithDefault(value.z, default: def.z)
    }

    public func writeBitThickness(_ thickness: Double) {
        if r13_14Only {
            writeBitDouble(thickness)
        } else if thickness == 0.0 {
            writeBit(true)
        } else {
            writeBit(false)
            writeBitDouble(thickness)
        }
    }

    public func writeBitExtrusion(_ normal: Vector3) {
        if r13_14Only {
            write3BitDouble(normal)
        } else if normal.x == 0, normal.y == 0, normal.z == 1.0 {
            writeBit(true)
        } else {
            writeBit(false)
            write3BitDouble(normal)
        }
    }

    public func writeObjectType(_ value: Int16) {
        if isAtLeast("AC1024") {
            if value >= 0, value <= 255 {
                write2Bits(0)
                writeByte(UInt8(value))
            } else if value >= 0x1F0, value <= 0x2EF {
                write2Bits(1)
                writeByte(UInt8(value - 0x1F0))
            } else {
                write2Bits(2)
                writeRawShort(value)
            }
        } else {
            writeBitShort(value)
        }
    }

    // MARK: - Text

    public func encodeLegacyText(_ text: String) -> [UInt8] {
        [UInt8](text.data(using: .windowsCP1252, allowLossyConversion: true) ?? Data())
    }

    public func writeVariableText(_ text: String) {
        if text.isEmpty {
            writeBitShort(0)
            return
        }
        if isAtLeast("AC1021") {
            let units = Array(text.utf16)
            writeBitShort(Int16(clamping: units.count))
            for unit in units { writeBytes([UInt8(unit & 0xFF), UInt8(unit >> 8)]) }
        } else {
            let encoded = encodeLegacyText(text)
            writeBitShort(Int16(clamping: encoded.count))
            writeBytes(encoded)
        }
    }

    public func writeTextUnicode(_ text: String) {
        let units = Array(text.utf16)
        writeRawShort(Int16(clamping: units.count + 1))
        for unit in units { writeBytes([UInt8(unit & 0xFF), UInt8(unit >> 8)]) }
        writeBytes([0, 0])
    }

    // MARK: - Handles

    private static func handleRefCode(_ refType: DWGReferenceType) -> UInt8 {
        switch refType {
        case .undefined: return 0
        case .softOwnership: return 2
        case .hardOwnership: return 3
        case .softPointer: return 4
        case .hardPointer: return 5
        }
    }

    private static func handleByteCount(_ handle: UInt64) -> Int {
        if handle == 0 { return 0 }
        var count = 0
        var v = handle
        while v > 0 { count += 1; v >>= 8 }
        return count
    }

    private func writeHandleBytesBE(_ value: UInt64, count: Int) {
        for i in stride(from: count - 1, through: 0, by: -1) {
            writeByte(UInt8((value >> (8 * i)) & 0xFF))
        }
    }

    public func writeHandle(refType: DWGReferenceType, handle: UInt64) {
        let count = Self.handleByteCount(handle)
        writeByte((Self.handleRefCode(refType) << 4) | UInt8(count))
        writeHandleBytesBE(handle, count: count)
    }

    public func writeHandleRelative(referenceHandle: UInt64, handle: UInt64) {
        if handle == referenceHandle &+ 1 { writeByte(0x60); return }
        if handle == referenceHandle &- 1 { writeByte(0x80); return }
        let (code, offset): (UInt8, UInt64) = handle >= referenceHandle
            ? (0xA0, handle - referenceHandle)
            : (0xC0, referenceHandle - handle)
        let count = Self.handleByteCount(offset)
        writeByte(code | UInt8(count))
        writeHandleBytesBE(offset, count: count)
    }

    public func writeHandleUndefined(_ handle: UInt64) {
        writeHandle(refType: .undefined, handle: handle)
    }

    // MARK: - Colors

    private func approximateIndex(_ color: DWGColorValue) -> Int16 {
        switch color {
        case .byLayer: return 256
        case .byBlock: return 0
        case .none: return 257
        case .index(let i): return i
        case .rgb(let r, let g, let b):
            return Int16(DXFColorTable.rgbaToACI(ColorRGBA(r: r, g: g, b: b, a: 255)))
        case .trueColor(let packed):
            return Int16(DXFColorTable.rgbaToACI(ColorRGBA(
                r: UInt8((packed >> 16) & 0xFF), g: UInt8((packed >> 8) & 0xFF),
                b: UInt8(packed & 0xFF), a: 255)))
        }
    }

    public func writeCmColor(_ color: DWGColorValue) {
        if r2004Plus {
            writeCmTrueColor(color)
        } else {
            writeBitShort(approximateIndex(color))
        }
    }

    public func writeCmTrueColor(_ color: DWGColorValue) {
        writeBitShort(0)
        let colorLong: UInt32
        switch color {
        case .rgb(let r, let g, let b):
            colorLong = UInt32(b) | (UInt32(g) << 8) | (UInt32(r) << 16) | (0xC2 << 24)
        case .trueColor(let packed):
            colorLong = (packed & 0x00FF_FFFF) | (0xC2 << 24)
        case .byLayer: colorLong = 0xC0 << 24
        case .none: colorLong = 0xC8 << 24
        case .byBlock: colorLong = 0xC1 << 24
        case .index(let i): colorLong = UInt32(UInt16(bitPattern: i)) | (0xC3 << 24)
        }
        writeBitLong(Int32(bitPattern: colorLong))
        writeByte(0)
    }

    public func writeEnColor(_ color: DWGColorValue, transparencyRaw: Int32?, isBookColor: Bool = false) {
        guard r2004Plus else {
            writeBitShort(approximateIndex(color))
            return
        }
        var packedRGB: UInt32?
        if !isBookColor {
            switch color {
            case .rgb(let r, let g, let b):
                packedRGB = 0xC200_0000 | (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b)
            case .trueColor(let packed):
                packedRGB = 0xC200_0000 | (packed & 0x00FF_FFFF)
            default: break
            }
        }
        var word: UInt16
        if isBookColor {
            word = 0xC000 | (UInt16(bitPattern: approximateIndex(color)) & 0x1FFF)
        } else if packedRGB != nil {
            word = 0x8000
        } else {
            word = UInt16(bitPattern: approximateIndex(color)) & 0x1FFF
        }
        if transparencyRaw != nil { word |= 0x2000 }
        writeBitShort(Int16(bitPattern: word))
        if let packedRGB { writeBitLong(Int32(bitPattern: packedRGB)) }
        if let transparencyRaw { writeBitLong(transparencyRaw) }
    }

    // MARK: - Modular / date-time

    public func writeModularShort(_ value: Int) {
        if value < 0x8000 {
            writeRawUShort(UInt16(clamping: value))
        } else {
            writeByte(UInt8(value & 0xFF))
            writeByte(UInt8(((value >> 8) & 0x7F) | 0x80))
            writeByte(UInt8((value >> 15) & 0xFF))
            writeByte(UInt8((value >> 23) & 0xFF))
        }
    }

    public func writeModularChar(_ value: Int) {
        var v = value
        while true {
            let byte = UInt8(v & 0x7F)
            v >>= 7
            if v == 0 {
                writeByte(byte)
                break
            }
            writeByte(byte | 0x80)
        }
    }

    public func writeDatetime(julianDay: Int32, milliseconds: Int32) {
        writeBitLong(julianDay)
        writeBitLong(milliseconds)
    }

    public func writeTimespan(days: Int32, milliseconds: Int32) {
        writeBitLong(days)
        writeBitLong(milliseconds)
    }

    // MARK: - Positioning

    public func writeSpearShift() {
        while bitShift > 0 { writeBit(false) }
    }

    public func savePositionForSize() {
        savedPositionInBits = positionInBits()
        writeInt(0)
    }

    public func setPositionInBits(_ pos: Int64) {
        let bytePos = Int(pos / 8)
        let newShift = UInt8(pos % 8)
        if bitShift > 0 {
            if writePos < buffer.count {
                let mask = ~((UInt8(1) << (8 - bitShift)) - 1)
                buffer[writePos] = (lastByte & mask) | (buffer[writePos] & ~mask)
            } else {
                while buffer.count < writePos { buffer.append(0) }
                buffer.append(lastByte)
            }
        }
        writePos = bytePos
        bitShift = newShift
        if newShift > 0, bytePos < buffer.count {
            lastByte = buffer[bytePos] & (0xFF << (8 - newShift))
        } else {
            lastByte = 0
        }
        if bytePos > buffer.count {
            buffer.append(contentsOf: [UInt8](repeating: 0, count: bytePos - buffer.count))
        }
    }

    public func setPositionByFlag(_ pos: Int64) {
        let pos = UInt64(bitPattern: pos)
        if pos >= 0x8000 {
            if pos >= 0x4000_0000 {
                writeRawUShort(UInt16((pos >> 30) & 0xFFFF))
                writeRawUShort(UInt16(((pos >> 15) & 0x7FFF) | 0x8000))
            } else {
                writeRawUShort(UInt16((pos >> 15) & 0xFFFF))
            }
            writeRawUShort(UInt16((pos & 0x7FFF) | 0x8000))
        } else {
            writeRawUShort(UInt16(pos))
        }
    }

    public func writeShiftValue() {
        if bitShift > 0, writePos < buffer.count {
            let existing = buffer[writePos]
            let lowerMask = (UInt8(1) << (8 - bitShift)) - 1
            buffer[writePos] = lastByte | (existing & lowerMask)
            writePos += 1
        }
        lastByte = 0
        bitShift = 0
    }

    public func appendWriter(_ other: DWGBitWriter) {
        if other.buffer.isEmpty && other.bitShift == 0 { return }
        if bitShift == 0 {
            for b in other.buffer { emitByte(b) }
            lastByte = other.lastByte
            bitShift = other.bitShift
        } else {
            for b in other.buffer { writeByte(b) }
            if other.bitShift > 0 {
                for i in 0..<other.bitShift {
                    writeBit((other.lastByte >> (7 - i)) & 1 != 0)
                }
            }
        }
    }
}
