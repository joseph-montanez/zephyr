import Foundation

// =========================================================================
// MARK: - DWGMergedReader
//
// Demultiplexes a DWG object record's interleaved streams: main data,
// R2007+ text, and handle references. Ported from acadrust
// src/io/dwg/dwg_stream_readers/merged_reader.rs (MPL-2.0; see
// NativeDWGCodec.swift for the full provenance chain).
// Construction follows upstream `from_readers`; stream boundaries are
// set up by DWGObjectReader.readRawRecord.
// =========================================================================

public final class DWGMergedReader: @unchecked Sendable {
    public let main: DWGBitReader
    public let text: DWGBitReader?
    public let handle: DWGBitReader?
    public let dxfVersionRaw: String

    private var handleBits: Int64 = 0
    private var refHandle: UInt64 = 0
    private var handleStartBit: Int64 = 0
    private var textStartBit: Int64 = 0

    public init(
        main: DWGBitReader, text: DWGBitReader?,
        handle: DWGBitReader?, dxfVersionRaw: String
    ) {
        self.main = main
        self.text = text
        self.handle = handle
        self.dxfVersionRaw = dxfVersionRaw
    }

    public func setHandleBits(_ bits: Int64) { handleBits = bits }
    public func getHandleBits() -> Int64 { handleBits }
    public func setRefHandle(_ handle: UInt64) { refHandle = handle }
    public func setHandleStart(_ bit: Int64) { handleStartBit = bit }
    public var handleStart: Int64 { handleStartBit }

    public func setMainDataEnd(_ bit: Int64) {
        textStartBit = bit
        if bit != 0 { main.setEndBit(bit) }
    }

    public func checkError() throws {
        try main.checkError()
        if let text { try text.checkError() }
        if let handle { try handle.checkError() }
    }

    public var hasError: Bool {
        main.hasError || (text?.hasError ?? false) || (handle?.hasError ?? false)
    }

    func invalidate(_ message: String) { main.invalidate(message) }

    public func mainRemainingBits() -> Int64 {
        if hasError { return 0 }
        let end = textStartBit > 0 ? textStartBit : handleStartBit
        if end > 0 {
            return min(max(0, end - main.positionInBits()), main.remainingBits())
        }
        return main.remainingBits()
    }

    public func remainingBytes() -> Int { Int(mainRemainingBits() / 8) }

    public func textRemainingBits() -> Int64 {
        text?.textStreamRemainingBits() ?? 0
    }

    public func handleRemainingBits() -> Int64 {
        if hasError { return 0 }
        if let handle {
            return max(0, Int64(handle.dataLen) * 8 - handle.positionInBits())
        }
        return max(0, Int64(main.dataLen) * 8 - main.positionInBits())
    }

    @discardableResult
    public func checkedCount(_ count: Int64) -> Int64 {
        let remaining = mainRemainingBits() + textRemainingBits() + max(0, handleRemainingBits())
        if hasError { return 0 }
        if count < 0 || count > remaining {
            invalidate("Invalid DWG array count \(count): \(remaining) record bits remain")
            return 0
        }
        return count
    }

    public func readCount() -> Int32 { Int32(checkedCount(Int64(readBitLong()))) }
    public func readShortCount() -> Int16 { Int16(checkedCount(Int64(readBitShort()))) }

    @discardableResult
    public func checkedMainCount(_ count: Int64, bitsPerItem: Int64) -> Int64 {
        if hasError { return 0 }
        if count < 0 || bitsPerItem <= 0 || count > mainRemainingBits() / bitsPerItem {
            invalidate(
                "Invalid DWG array count \(count): needs \(bitsPerItem) main bits per item, \(mainRemainingBits()) remain")
            return 0
        }
        return count
    }

    // MARK: - Main-stream passthrough

    public func readBit() -> Bool { main.readBit() }
    public func readByte() -> UInt8 { main.readByte() }
    public func readBytes(_ length: Int) -> [UInt8] { main.readBytes(length) }
    public func readBitShort() -> Int16 { main.readBitShort() }
    public func tryReadBitShort() -> Int16? { main.tryReadBitShort() }
    public func readBitLong() -> Int32 { main.readBitLong() }
    public func tryReadBitLong() -> Int32? { main.tryReadBitLong() }
    public func readBitLongLong() -> Int64 { main.readBitLongLong() }
    public func readBitDouble() -> Double { main.readBitDouble() }
    public func readRawLong() -> Int64 { main.readRawLong() }
    public func readRawShort() -> Int16 { main.readRawShort() }
    public func readRawDouble() -> Double { main.readRawDouble() }
    public func read2BitDouble() -> DWGPoint2 { main.read2BitDouble() }
    public func read3BitDouble() -> Vector3 { main.read3BitDouble() }
    public func read2RawDouble() -> DWGPoint2 { main.read2RawDouble() }
    public func read3RawDouble() -> Vector3 { main.read3RawDouble() }
    public func readBitExtrusion() -> Vector3 { main.readBitExtrusion() }
    public func readBitThickness() -> Double { main.readBitThickness() }
    public func readBitDoubleWithDefault(_ def: Double) -> Double {
        main.readBitDoubleWithDefault(def)
    }
    public func readModularChar() -> UInt64 { main.readModularChar() }
    public func readSignedModularChar() -> Int64 { main.readSignedModularChar() }
    public func readModularShort() -> Int32 { main.readModularShort() }
    public func readObjectType() -> Int16 { main.readObjectType() }
    public func positionInBits() -> Int64 { main.positionInBits() }
    public func setPositionInBits(_ pos: Int64) { main.setPositionInBits(pos) }

    // MARK: - Colors (names resolved through the text stream)

    public func readCmColor() -> DWGColorValue { readCmColorWithNames().color }

    public func readCmColorWithNames() -> (color: DWGColorValue, colorName: String?, bookName: String?) {
        guard main.isAtLeast("AC1018") else {
            return (.index(main.readBitShort()), nil, nil)
        }
        _ = main.readBitShort()
        let rgb = UInt32(bitPattern: main.readBitLong())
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
        let flags = main.readByte()
        let colorName = flags & 1 != 0 ? readVariableText() : nil
        let bookName = flags & 2 != 0 ? readVariableText() : nil
        return (color, colorName, bookName)
    }

    /// Full CMTC payload used by linked/formatted table records
    /// (`ACAD_TABLE`, `TABLESTYLE`, `CELLSTYLEMAP`) regardless of file
    /// version — even when down-saved into AC1015.
    public func readCmTrueColor() -> DWGColorValue {
        _ = main.readBitShort() // color index
        let rgb = UInt32(bitPattern: main.readBitLong())
        let b0 = UInt8(truncatingIfNeeded: rgb)
        let b1 = UInt8(truncatingIfNeeded: rgb >> 8)
        let b2 = UInt8(truncatingIfNeeded: rgb >> 16)
        let color: DWGColorValue
        switch rgb >> 24 {
        case 0xC0: color = .byLayer
        case 0xC1: color = .byBlock
        case 0xC8: color = .none
        case 0xC3: color = .index(Int16(b0))
        default:
            if (rgb & 0x0100_0000) != 0 {
                color = .index(Int16(b0))
            } else {
                color = .rgb(r: b2, g: b1, b: b0)
            }
        }
        let flags = main.readByte()
        if flags & 1 != 0 { _ = readVariableText() }
        if flags & 2 != 0 { _ = readVariableText() }
        return color
    }

    public func readEnColor() -> (color: DWGColorValue, transparency: Int32?, hasBook: Bool) {
        let (word, color, hasBook) = main.readEnColorValue()
        let names = DWGBitReader.enColorNames(word: word)
        for flag: UInt16 in [0x0100, 0x0200] where names & flag != 0 {
            _ = readEnColorName()
        }
        return (color, main.readEnTransparency(word: word), hasBook)
    }

    private func readEnColorName() -> String {
        if let text, !text.hasTextStream {
            return main.readLegacyText()
        }
        return readVariableText()
    }

    public func readColorByIndex() -> DWGColorValue { main.readColorByIndex() }

    // MARK: - Text routing

    public func readVariableText() -> String {
        if let text { return text.readVariableText() }
        return main.readVariableText()
    }

    public func tryReadVariableText() -> String? {
        if let text { return text.tryReadVariableText() }
        return main.tryReadVariableText()
    }

    public func readTextBit() -> Bool {
        text?.readTextStreamBit() ?? false
    }

    /// Text that is always inline in the main stream, even for R2007+.
    public func readTextInline() -> String { main.readVariableText() }

    // MARK: - Handle routing

    public func repositionHandleReader(_ bitPosition: Int64) {
        handle?.setPositionInBits(bitPosition)
        handleStartBit = bitPosition
        if text == nil {
            textStartBit = bitPosition
            main.setEndBit(bitPosition)
        }
    }

    public func readHandle() -> UInt64 {
        if let handle { return handle.readHandleRelative(refHandle) }
        return main.readHandleRelative(refHandle)
    }

    public func readMainHandle() -> UInt64 { main.readHandleRelative(refHandle) }

    public func readHandleReference(
        _ base: UInt64
    ) -> (handle: UInt64, refType: DWGReferenceType) {
        if let handle { return handle.readHandleReference(base) }
        return main.readHandleReference(base)
    }

    public func readTypedHandle() -> (handle: UInt64, refType: DWGReferenceType) {
        readHandleReference(refHandle)
    }
}
