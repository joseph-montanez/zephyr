import Foundation

// =========================================================================
// MARK: - DWGBitReader
//
// Bit-level DWG stream reader. Ported from acadrust
// src/io/dwg/dwg_stream_readers/bit_reader.rs (MPL-2.0; see
// NativeDWGCodec.swift for the full provenance chain), which mirrors
// the ACadSharp `DwgStreamReaderBase` family (MIT).
//
// Error model matches upstream: reads past the stream boundary record
// the first error (`errorMessage`) and return zero values; callers
// check `checkError()` before accepting a decoded record.
// Legacy (pre-R2007) text decodes as Windows-1252; \U+/\M+ escape
// expansion is deferred (upstream code_page helpers not yet ported).
// =========================================================================

public enum DWGReferenceType: Sendable {
    case undefined, softOwnership, hardOwnership, softPointer, hardPointer
}

public struct DWGPoint2: Sendable {
    public var x: Double
    public var y: Double
    public init(_ x: Double, _ y: Double) { self.x = x; self.y = y }
}

/// Raw decoded color; ACI index semantics are resolved by the importer.
public enum DWGColorValue: Sendable {
    case byLayer
    case byBlock
    case none
    case index(Int16)
    case rgb(r: UInt8, g: UInt8, b: UInt8)
    case trueColor(UInt32)
}

public final class DWGBitReader: @unchecked Sendable {
    public let data: [UInt8]
    public let tier: DWGFileTier
    /// Exact 6-char version string, e.g. "AC1027".
    public let dxfVersionRaw: String
    public var isEmptyTextStream = false

    private var position: Int = 0
    private var bitShift: UInt8 = 0
    private var lastByte: UInt8 = 0
    private var textStreamPos: Int64 = -1
    private var textStreamEndPos: Int64 = -1
    private var endBit: Int64
    public private(set) var errorMessage: String?

    public init(data: [UInt8], tier: DWGFileTier, dxfVersionRaw: String) {
        self.data = data
        self.tier = tier
        self.dxfVersionRaw = dxfVersionRaw
        self.endBit = Int64(data.count) * 8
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

    // MARK: - Error state

    public func checkError() throws {
        if let errorMessage {
            throw DWGHeaderError.invalidFormat(errorMessage)
        }
    }

    public var hasError: Bool { errorMessage != nil }

    func invalidate(_ message: String) {
        if errorMessage == nil { errorMessage = message }
    }

    func setEndBit(_ end: Int64) {
        if end < 0 || end > Int64(data.count) * 8 {
            invalidate("DWG stream boundary exceeds record data")
        } else {
            endBit = end
        }
    }

    public func remainingBits() -> Int64 {
        if hasError { return 0 }
        return max(0, endBit - positionInBits())
    }

    private func requireBits(_ bits: Int) -> Bool {
        if hasError { return false }
        if positionInBits() < 0 || Int64(bits) > remainingBits() {
            invalidate(
                "Truncated DWG stream at bit \(positionInBits()): requested \(bits) bits, \(remainingBits()) remain")
            return false
        }
        return true
    }

    private func requireBytes(_ length: Int) -> Bool {
        requireBits(length * 8)
    }

    // MARK: - Positioning

    public func positionInBits() -> Int64 {
        let bytePos = Int64(position) * 8
        return bitShift > 0 ? bytePos + Int64(bitShift) - 8 : bytePos
    }

    public var streamPosition: Int { position }
    public var dataLen: Int { data.count }

    public func setPosition(_ pos: Int) {
        guard pos <= data.count else {
            invalidate("DWG seek exceeds input data")
            return
        }
        position = pos
        bitShift = 0
    }

    public func setPositionInBits(_ pos: Int64) {
        guard pos >= 0, pos <= Int64(data.count) * 8 else {
            invalidate("DWG bit seek exceeds input data")
            return
        }
        position = Int(pos >> 3)
        bitShift = UInt8(pos & 7)
        if bitShift > 0 { advanceByte() }
    }

    public func advanceByte() {
        if position < data.count {
            lastByte = data[position]
            position += 1
        } else {
            invalidate("Read past the end of DWG data")
            lastByte = 0
        }
    }

    public func advance(_ offset: Int) {
        if offset > 1 { position += offset - 1 }
        advanceByte()
    }

    // MARK: - Byte reads

    public func readByte() -> UInt8 {
        guard requireBits(8) else { return 0 }
        if bitShift == 0 {
            advanceByte()
            return lastByte
        }
        let lastValues = UInt32(lastByte) << UInt32(bitShift)
        advanceByte()
        return UInt8(truncatingIfNeeded: lastValues | (UInt32(lastByte) >> (8 - UInt32(bitShift))))
    }

    public func readBytes(_ length: Int) -> [UInt8] {
        guard requireBytes(length) else { return [] }
        var arr = [UInt8](repeating: 0, count: length)
        applyShiftToArr(&arr)
        return arr
    }

    public func readSentinel() -> [UInt8] { readBytes(16) }

    private func applyShiftToArr(_ arr: inout [UInt8]) {
        let length = arr.count
        guard requireBytes(length) else {
            for i in arr.indices { arr[i] = 0 }
            return
        }
        let start = position
        guard start < data.count else {
            for i in arr.indices { arr[i] = 0 }
            return
        }
        let end = min(start + length, data.count)
        let available = end - start
        for i in 0..<available { arr[i] = data[start + i] }
        position = end
        if bitShift == 0 {
            if available > 0 { lastByte = arr[available - 1] }
            return
        }
        let shift = 8 - UInt32(bitShift)
        for i in 0..<available {
            let lastValue = UInt32(lastByte) << UInt32(bitShift)
            lastByte = arr[i]
            arr[i] = UInt8(truncatingIfNeeded: lastValue | (UInt32(lastByte) >> shift))
        }
    }

    /// Reset the bit shift and read a CRC (2 bytes, little-endian).
    public func resetShift() -> UInt16 {
        if bitShift > 0 { bitShift = 0 }
        advanceByte()
        let lo = UInt16(lastByte)
        advanceByte()
        return lo | (UInt16(lastByte) << 8)
    }

    public func readShortBigEndian() -> Int16 {
        let b0 = Int16(readByte())
        let b1 = Int16(readByte())
        return (b0 << 8) | b1
    }

    // MARK: - Bit primitives

    public func readBit() -> Bool {
        guard requireBits(1) else { return false }
        if bitShift == 0 {
            advanceByte()
            let result = (lastByte & 128) == 128
            bitShift = 1
            return result
        }
        let value = ((UInt32(lastByte) << UInt32(bitShift)) & 128) == 128
        bitShift += 1
        bitShift &= 7
        return value
    }

    public func readBitAsShort() -> Int16 { readBit() ? 1 : 0 }

    public func read2Bits() -> UInt8 {
        guard requireBits(2) else { return 0 }
        if bitShift == 0 {
            advanceByte()
            let value = lastByte >> 6
            bitShift = 2
            return value
        }
        if bitShift == 7 {
            let lastValue = (lastByte << 1) & 2
            advanceByte()
            let value = lastValue | (lastByte >> 7)
            bitShift = 1
            return value
        }
        let value = (lastByte >> (6 - bitShift)) & 3
        bitShift += 2
        bitShift &= 7
        return value
    }

    private func read3Bits() -> UInt8 {
        var b: UInt8 = 0
        if readBit() { b = 1 }
        b <<= 1
        if readBit() { b |= 1 }
        b <<= 1
        if readBit() { b |= 1 }
        return b
    }

    // MARK: - Variable-length integers

    public func readBitShort() -> Int16 {
        switch read2Bits() {
        case 0: return readRawShort()
        case 1: return Int16(readByte())
        case 2: return 0
        default: return 256
        }
    }

    public func tryReadBitShort() -> Int16? {
        guard remainingBits() >= 2 else { return nil }
        switch read2Bits() {
        case 0: return remainingBits() >= 16 ? readRawShort() : nil
        case 1: return remainingBits() >= 8 ? Int16(readByte()) : nil
        case 2: return 0
        default: return 256
        }
    }

    public func readBitShortAsBool() -> Bool { readBitShort() != 0 }

    public func readBitLong() -> Int32 {
        switch read2Bits() {
        case 0: return Int32(readRawLong())
        case 1: return Int32(readByte())
        default: return 0
        }
    }

    public func tryReadBitLong() -> Int32? {
        guard remainingBits() >= 2 else { return nil }
        switch read2Bits() {
        case 0: return remainingBits() >= 32 ? Int32(readRawLong()) : nil
        case 1: return remainingBits() >= 8 ? Int32(readByte()) : nil
        default: return 0
        }
    }

    public func readBitLongLong() -> Int64 {
        let size = read3Bits()
        var value: UInt64 = 0
        for i in 0..<size {
            value += UInt64(readByte()) << (UInt64(i) << 3)
        }
        return Int64(bitPattern: value)
    }

    public func readBitDouble() -> Double {
        switch read2Bits() {
        case 0: return readRawDouble()
        case 1: return 1.0
        default: return 0.0
        }
    }

    public func readBitDoubleWithDefault(_ def: Double) -> Double {
        var bits = def.bitPattern
        func byte(_ i: Int) -> UInt64 { (bits >> (8 * i)) & 0xFF }
        func setByte(_ i: Int, _ v: UInt8) {
            bits = (bits & ~(UInt64(0xFF) << (8 * i))) | (UInt64(v) << (8 * i))
        }
        _ = byte
        switch read2Bits() {
        case 0: return def
        case 1:
            setByte(0, readByte()); setByte(1, readByte())
            setByte(2, readByte()); setByte(3, readByte())
            return Double(bitPattern: bits)
        case 2:
            setByte(4, readByte()); setByte(5, readByte())
            setByte(0, readByte()); setByte(1, readByte())
            setByte(2, readByte()); setByte(3, readByte())
            return Double(bitPattern: bits)
        default: return readRawDouble()
        }
    }

    // MARK: - Raw types

    public func readRawChar() -> UInt8 { readByte() }
    public func readRawShort() -> Int16 {
        Int16(bitPattern: UInt16(readByte()) | (UInt16(readByte()) << 8))
    }
    public func readRawUShort() -> UInt16 {
        UInt16(readByte()) | (UInt16(readByte()) << 8)
    }
    public func readRawLong() -> Int64 {
        let b0 = UInt32(readByte()); let b1 = UInt32(readByte())
        let b2 = UInt32(readByte()); let b3 = UInt32(readByte())
        return Int64(Int32(bitPattern: b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)))
    }
    public func readRawULong() -> UInt64 {
        let b0 = UInt64(readByte()); let b1 = UInt64(readByte())
        let b2 = UInt64(readByte()); let b3 = UInt64(readByte())
        return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
    }
    public func readRawDouble() -> Double {
        var arr = [UInt8](repeating: 0, count: 8)
        applyShiftToArr(&arr)
        var bits: UInt64 = 0
        for i in 0..<8 { bits |= UInt64(arr[i]) << (8 * i) }
        return Double(bitPattern: bits)
    }

    // MARK: - Points

    public func read2BitDouble() -> DWGPoint2 { DWGPoint2(readBitDouble(), readBitDouble()) }
    public func read3BitDouble() -> Vector3 {
        Vector3(x: readBitDouble(), y: readBitDouble(), z: readBitDouble())
    }
    public func read2RawDouble() -> DWGPoint2 { DWGPoint2(readRawDouble(), readRawDouble()) }
    public func read3RawDouble() -> Vector3 {
        Vector3(x: readRawDouble(), y: readRawDouble(), z: readRawDouble())
    }
    public func read2BitDoubleWithDefault(_ def: DWGPoint2) -> DWGPoint2 {
        DWGPoint2(readBitDoubleWithDefault(def.x), readBitDoubleWithDefault(def.y))
    }
    public func read3BitDoubleWithDefault(_ def: Vector3) -> Vector3 {
        Vector3(
            x: readBitDoubleWithDefault(def.x),
            y: readBitDoubleWithDefault(def.y),
            z: readBitDoubleWithDefault(def.z))
    }

    public func readBitExtrusion() -> Vector3 {
        if isAtLeast("AC1015") {
            return readBit() ? Vector3(x: 0, y: 0, z: 1) : read3BitDouble()
        }
        return read3BitDouble()
    }

    public func readBitThickness() -> Double {
        if isAtLeast("AC1015") {
            return readBit() ? 0.0 : readBitDouble()
        }
        return readBitDouble()
    }

    // MARK: - Modular encodings

    public func readModularChar() -> UInt64 {
        var shift: UInt64 = 0
        let first = readByte()
        var value = UInt64(first & 0x7F)
        if first & 0x80 != 0 {
            while true {
                shift += 7
                let b = readByte()
                if shift >= 64 || UInt64(b & 0x7F) > (UInt64.max >> shift) {
                    invalidate("DWG modular char overflow")
                    return 0
                }
                value |= UInt64(b & 0x7F) << shift
                if b & 0x80 == 0 { break }
            }
        }
        return value
    }

    public func readSignedModularChar() -> Int64 {
        let first = readByte()
        if first & 0x80 == 0 {
            let value = Int64(first & 0x3F)
            return first & 0x40 != 0 ? -value : value
        }
        var totalShift: Int64 = 0
        var sum = Int64(first & 0x7F)
        while true {
            totalShift += 7
            let b = readByte()
            if totalShift >= 63 {
                invalidate("DWG signed modular char overflow")
                return 0
            }
            if b & 0x80 != 0 {
                sum |= Int64(b & 0x7F) << totalShift
            } else {
                let value = sum | (Int64(b & 0x3F) << totalShift)
                return b & 0x40 != 0 ? -value : value
            }
        }
    }

    public func readModularShort() -> Int32 {
        var shift: Int32 = 15
        let b1 = readByte()
        let b2 = readByte()
        var flag = (b2 & 0x80) == 0
        var value = Int32(b1) | ((Int32(b2 & 0x7F)) << 8)
        while !flag {
            if shift > 16 {
                invalidate("DWG modular short overflow")
                return 0
            }
            let nb1 = readByte()
            let nb2 = readByte()
            flag = (nb2 & 0x80) == 0
            value |= Int32(nb1) << shift
            shift += 8
            value |= (Int32(nb2 & 0x7F)) << shift
            shift += 7
        }
        return value
    }

    // MARK: - Handle references

    public func readHandle() -> UInt64 {
        readHandleReference(0).handle
    }

    public func readHandleRelative(_ referenceHandle: UInt64) -> UInt64 {
        readHandleReference(referenceHandle).handle
    }

    public func readHandleReference(
        _ referenceHandle: UInt64
    ) -> (handle: UInt64, refType: DWGReferenceType) {
        let form = readByte()
        let code = form >> 4
        let counter = Int(form & 0x0F)
        let refType: DWGReferenceType
        switch code {
        case 2: refType = .softOwnership
        case 3: refType = .hardOwnership
        case 4: refType = .softPointer
        case 5: refType = .hardPointer
        default: refType = .undefined
        }
        let handle: UInt64
        if code <= 0x5 {
            handle = readHandleBytes(counter)
        } else if code == 0x6 {
            handle = referenceHandle &+ 1
        } else if code == 0x8 {
            handle = referenceHandle &- 1
        } else if code == 0xA {
            handle = referenceHandle &+ readHandleBytes(counter)
        } else if code == 0xC {
            handle = referenceHandle &- readHandleBytes(counter)
        } else {
            handle = 0
        }
        return (handle, refType)
    }

    private func readHandleBytes(_ length: Int) -> UInt64 {
        guard length <= 8 else {
            invalidate("DWG handle exceeds 64 bits")
            return 0
        }
        var raw = [UInt8](repeating: 0, count: length)
        applyShiftToArr(&raw)
        var value: UInt64 = 0
        for byte in raw { value = (value << 8) | UInt64(byte) }
        return value
    }

    // MARK: - Text

    private func decodeUTF16LE(_ bytes: [UInt8]) -> String {
        var units: [UInt16] = []
        units.reserveCapacity(bytes.count / 2)
        var i = 0
        while i + 1 < bytes.count {
            units.append(UInt16(bytes[i]) | (UInt16(bytes[i + 1]) << 8))
            i += 2
        }
        return String(decoding: units, as: UTF16.self)
            .replacingOccurrences(of: "\0", with: "")
    }

    private func decodeLegacy(_ bytes: [UInt8]) -> String {
        let decoded = String(bytes: bytes, encoding: .windowsCP1252)
            ?? String(decoding: bytes, as: UTF8.self)
        return decoded.replacingOccurrences(of: "\0", with: "")
    }

    public func readTextUnicode() -> String {
        if isAtLeast("AC1021") {
            let charCount = readRawShort()
            guard charCount > 0 else { return "" }
            return decodeUTF16LE(readBytes(Int(charCount) * 2))
        }
        let textLength = readRawShort()
        guard textLength > 0 else { return "" }
        _ = readByte() // encoding key
        return decodeLegacy(readBytes(Int(textLength)))
    }

    public func readVariableText() -> String {
        if isAtLeast("AC1021") {
            if textStreamPos >= 0 {
                let savedPos = positionInBits()
                setPositionInBits(textStreamPos)
                let charCount = readBitShort()
                let result: String
                if charCount <= 0 {
                    result = ""
                } else {
                    result = decodeUTF16LE(readBytes(Int(charCount) * 2))
                }
                textStreamPos = positionInBits()
                setPositionInBits(savedPos)
                return result
            }
            let charCount = readBitShort()
            guard charCount > 0 else { return "" }
            return decodeUTF16LE(readBytes(Int(charCount) * 2))
        }
        return readLegacyText()
    }

    public func readLegacyText() -> String {
        let length = readBitShort()
        guard length > 0 else { return "" }
        return decodeLegacy(readBytes(Int(length)))
    }

    public var hasTextStream: Bool { textStreamPos >= 0 }

    public func tryReadVariableText() -> String? {
        if isAtLeast("AC1021") {
            if textStreamPos >= 0 {
                let savedPos = positionInBits()
                setPositionInBits(textStreamPos)
                let result = tryReadUnicodeText()
                textStreamPos = positionInBits()
                setPositionInBits(savedPos)
                return result
            }
            return tryReadUnicodeText()
        }
        guard let length = tryReadBitShort() else { return nil }
        if length <= 0 { return "" }
        let len = Int(length)
        guard remainingBits() >= Int64(len) * 8 else { return nil }
        return decodeLegacy(readBytes(len))
    }

    private func tryReadUnicodeText() -> String? {
        guard let charCount = tryReadBitShort() else { return nil }
        if charCount <= 0 { return "" }
        let byteCount = Int(charCount) * 2
        guard remainingBits() >= Int64(byteCount) * 8 else { return nil }
        return decodeUTF16LE(readBytes(byteCount))
    }

    // MARK: - Colors (stream-position parity; ACI mapping deferred)

    public func readCmColor() -> DWGColorValue {
        if isAtLeast("AC1018") {
            _ = readBitShort()
            let rgb = UInt32(bitPattern: readBitLong())
            let b0 = UInt8(truncatingIfNeeded: rgb)
            let b1 = UInt8(truncatingIfNeeded: rgb >> 8)
            let b2 = UInt8(truncatingIfNeeded: rgb >> 16)
            let color: DWGColorValue
            switch rgb >> 24 {
            case 0xC0: color = .byLayer
            case 0xC1: color = .byBlock
            case 0xC8: color = .none
            case 0xC3: color = .index(Int16(b0))
            default: color = .rgb(r: b2, g: b1, b: b0)
            }
            let flags = readByte()
            if flags & 1 == 1 { _ = readVariableText() }
            if flags & 2 == 2 { _ = readVariableText() }
            return color
        }
        return .index(readBitShort())
    }

    /// ENC word name flags (see upstream `en_color_names`).
    static func enColorNames(word: UInt16) -> UInt16 {
        if word & 0x4000 == 0 || word & 0x1FFF <= 257 {
            return 0
        }
        return word & (0x0100 | 0x0200)
    }

    public func readEnColorValue() -> (word: UInt16, color: DWGColorValue, hasBook: Bool) {
        let word = readBitShort()
        // ACI sentinels: 256 = ByLayer, 0 = ByBlock.
        func indexed(_ raw: Int16) -> DWGColorValue {
            switch raw {
            case 256: return .byLayer
            case 0: return .byBlock
            default: return .index(raw)
            }
        }
        guard isAtLeast("AC1018") else {
            return (0, indexed(word), false)
        }
        let w = UInt16(bitPattern: word)
        let hasBook = w & 0x4000 != 0
        let hasRGB = w & 0x8000 != 0 && !hasBook
        let color: DWGColorValue
        if hasRGB {
            let packed = UInt32(bitPattern: readBitLong())
            switch packed >> 24 {
            case 0xC0: color = .byLayer
            case 0xC1: color = .byBlock
            case 0xC3: color = .index(Int16(packed & 0xFF))
            case 0xC8: color = .none
            default: color = .trueColor(packed)
            }
        } else if hasBook {
            color = indexed(Int16(bitPattern: w & 0x1FFF & ~Self.enColorNames(word: w)))
        } else {
            color = indexed(Int16(bitPattern: w & 0x1FFF))
        }
        return (w, color, hasBook)
    }

    /// Returns the raw alpha long when the ENC word carries transparency.
    public func readEnTransparency(word: UInt16) -> Int32? {
        word & 0x2000 != 0 ? readBitLong() : nil
    }

    public func readColorByIndex() -> DWGColorValue { .index(readBitShort()) }

    // MARK: - Object type / date-time

    public func readObjectType() -> Int16 {
        if isAtLeast("AC1024") {
            switch read2Bits() {
            case 0: return Int16(readByte())
            case 1: return 0x1F0 + Int16(readByte())
            default: return readRawShort()
            }
        }
        return readBitShort()
    }

    public func readDatetimeJulian() -> Double {
        let jdate = Double(readBitLong())
        let millis = Double(readBitLong())
        return (jdate - 2440587.5) * 86400.0 + millis / 1000.0
    }

    public func readTimespan() -> Double {
        Double(readBitLong()) * 3600.0 + Double(readBitLong()) / 1000.0
    }

    // MARK: - R2007+ text stream positioning

    @discardableResult
    public func setPositionByFlag(_ position: Int64) -> Int64 {
        setPositionInBits(position)
        if readBit() {
            let (length, size) = applyFlagToPosition(position)
            let startPos = length - size
            if startPos < 0 || length > position || position >= endBit {
                invalidate("Invalid DWG text-stream size")
                isEmptyTextStream = true
                return 0
            }
            textStreamPos = startPos
            textStreamEndPos = length
            setPositionInBits(startPos)
            setEndBit(length)
            return startPos
        }
        isEmptyTextStream = true
        textStreamPos = -1
        textStreamEndPos = position
        self.position = data.count
        bitShift = 0
        return position
    }

    public func textStreamRemainingBits() -> Int64 {
        if hasError || textStreamPos < 0 || textStreamEndPos < 0 { return 0 }
        return max(0, textStreamEndPos - textStreamPos)
    }

    public func readTextStreamBit() -> Bool {
        guard textStreamPos >= 0 else { return false }
        let savedPos = positionInBits()
        setPositionInBits(textStreamPos)
        let value = readBit()
        textStreamPos = positionInBits()
        setPositionInBits(savedPos)
        return value
    }

    private func applyFlagToPosition(_ lastPos: Int64) -> (length: Int64, size: Int64) {
        var length = lastPos - 16
        setPositionInBits(length)
        var strDataSize = Int64(readRawUShort())
        if strDataSize & 0x8000 != 0 {
            length -= 16
            setPositionInBits(length)
            strDataSize &= 0x7FFF
            let hiSize = Int64(readRawUShort())
            strDataSize += (hiSize & 0xFFFF) << 15
        }
        return (length, strDataSize)
    }
}
