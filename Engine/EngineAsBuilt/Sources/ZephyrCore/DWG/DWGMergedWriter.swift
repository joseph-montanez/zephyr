import Foundation

// =========================================================================
// MARK: - DWGMergedWriter
//
// Coordinates main/text/handle sub-streams for one DWG object record
// and merges them per version protocol. Ported from acadrust
// src/io/dwg/dwg_stream_writers/merged_writer.rs (MPL-2.0; see
// NativeDWGCodec.swift for the provenance chain).
// =========================================================================

public final class DWGMergedWriter: @unchecked Sendable {
    public let main: DWGBitWriter
    public let text: DWGBitWriter
    public let handle: DWGBitWriter
    private let threeStream: Bool
    private var savedPosition = false
    private var savedPosBits: Int64 = -1
    public private(set) var handleStartBits: Int64 = -1

    public init(tier: DWGFileTier, dxfVersionRaw: String) {
        main = DWGBitWriter(tier: tier, dxfVersionRaw: dxfVersionRaw)
        text = DWGBitWriter(tier: tier, dxfVersionRaw: dxfVersionRaw)
        handle = DWGBitWriter(tier: tier, dxfVersionRaw: dxfVersionRaw)
        threeStream = tier == .ac21 || tier == .ac24
    }

    public var tier: DWGFileTier { main.tier }
    public func isAtLeast(_ v: String) -> Bool { main.isAtLeast(v) }

    public func reset() {
        main.reset()
        text.reset()
        handle.reset()
        savedPosition = false
        savedPosBits = -1
        handleStartBits = -1
    }

    public func savePositionForSize() {
        savedPosition = true
        savedPosBits = main.positionInBits()
        main.writeInt(0)
    }

    // MARK: Main-stream delegation

    public func writeBit(_ v: Bool) { main.writeBit(v) }
    public func write2Bits(_ v: UInt8) { main.write2Bits(v) }
    public func writeByte(_ v: UInt8) { main.writeByte(v) }
    public func writeBytes(_ d: [UInt8]) { main.writeBytes(d) }
    public func writeRawShort(_ v: Int16) { main.writeRawShort(v) }
    public func writeRawLong(_ v: Int32) { main.writeRawLong(v) }
    public func writeRawDouble(_ v: Double) { main.writeRawDouble(v) }
    public func writeInt(_ v: Int32) { main.writeInt(v) }
    public func writeBitShort(_ v: Int16) { main.writeBitShort(v) }
    public func writeBitLong(_ v: Int32) { main.writeBitLong(v) }
    public func writeBitLongLong(_ v: Int64) { main.writeBitLongLong(v) }
    public func writeDatetime(julianDay: Int32, milliseconds: Int32) {
        main.writeDatetime(julianDay: julianDay, milliseconds: milliseconds)
    }
    public func writeTimespan(days: Int32, milliseconds: Int32) {
        main.writeTimespan(days: days, milliseconds: milliseconds)
    }
    public func writeHandleUndefined(_ value: UInt64) {
        handle.writeHandleUndefined(value)
    }
    public func writeBitDouble(_ v: Double) { main.writeBitDouble(v) }
    public func encodeLegacyText(_ t: String) -> [UInt8] { main.encodeLegacyText(t) }
    public func writeBitDoubleWithDefault(_ v: Double, default d: Double) {
        main.writeBitDoubleWithDefault(v, default: d)
    }
    public func write2BitDouble(_ v: DWGPoint2) { main.write2BitDouble(v) }
    public func write3BitDouble(_ v: Vector3) { main.write3BitDouble(v) }
    public func write2RawDouble(_ v: DWGPoint2) { main.write2RawDouble(v) }
    public func write3RawDouble(_ v: Vector3) { main.write3RawDouble(v) }
    public func write2BitDoubleWithDefault(_ v: DWGPoint2, default d: DWGPoint2) {
        main.write2BitDoubleWithDefault(v, default: d)
    }
    public func write3BitDoubleWithDefault(_ v: Vector3, default d: Vector3) {
        main.write3BitDoubleWithDefault(v, default: d)
    }
    public func writeBitThickness(_ v: Double) { main.writeBitThickness(v) }
    public func writeBitExtrusion(_ v: Vector3) { main.writeBitExtrusion(v) }
    public func writeObjectType(_ v: Int16) { main.writeObjectType(v) }
    public func writeCmColor(_ c: DWGColorValue) { main.writeCmColor(c) }
    public func writeCmTrueColor(_ c: DWGColorValue) { main.writeCmTrueColor(c) }
    public func writeEnColor(_ c: DWGColorValue, transparencyRaw: Int32?, isBookColor: Bool = false) {
        main.writeEnColor(c, transparencyRaw: transparencyRaw, isBookColor: isBookColor)
    }

    public func writeCmColorWithNames(
        _ color: DWGColorValue, colorName: String?, bookName: String?
    ) {
        guard main.isAtLeast("AC1018") else {
            main.writeCmColor(color)
            return
        }
        main.writeBitShort(0)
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
        main.writeBitLong(Int32(bitPattern: colorLong))
        main.writeByte((colorName != nil ? 1 : 0) | (bookName != nil ? 2 : 0))
        if let colorName { writeVariableText(colorName) }
        if let bookName { writeVariableText(bookName) }
    }

    // MARK: Text routing

    public func writeVariableText(_ value: String) {
        if threeStream { text.writeVariableText(value) } else { main.writeVariableText(value) }
    }

    public func writeTextBit(_ value: Bool) {
        if threeStream { text.writeBit(value) } else { main.writeBit(value) }
    }

    public func writeTextUnicode(_ value: String) {
        if threeStream { text.writeTextUnicode(value) } else { main.writeTextUnicode(value) }
    }

    // MARK: Handle routing

    public func writeHandle(refType: DWGReferenceType, handle value: UInt64) {
        handle.writeHandle(refType: refType, handle: value)
    }

    public func writeHandleRelative(referenceHandle: UInt64, handle value: UInt64) {
        handle.writeHandleRelative(referenceHandle: referenceHandle, handle: value)
    }

    public func writeMainHandle(refType: DWGReferenceType, handle value: UInt64) {
        main.writeHandle(refType: refType, handle: value)
    }

    // MARK: Merge

    public func merge() -> [UInt8] {
        threeStream ? mergeThreeStream() : mergeTwoStream()
    }

    private func mergeTwoStream() -> [UInt8] {
        let mainSizeBits = main.positionInBits()
        main.writeSpearShift()
        if savedPosition {
            main.setPositionInBits(savedPosBits)
            main.writeRawLong(Int32(mainSizeBits))
            main.writeShiftValue()
            main.setPositionInBits(mainSizeBits)
        }
        handle.writeSpearShift()
        handleStartBits = main.positionInBits()
        handle.flush()
        main.writeBytes(handle.buffer)
        main.writeSpearShift()
        return main.takeBytes()
    }

    private func mergeThreeStream() -> [UInt8] {
        let mainSizeBits = main.positionInBits()
        let textSizeBits = text.positionInBits()
        main.writeSpearShift()
        if savedPosition {
            var totalBits = mainSizeBits + textSizeBits + 1
            if textSizeBits > 0 {
                totalBits += 16
                if textSizeBits >= 0x8000 {
                    totalBits += 16
                    if textSizeBits >= 0x4000_0000 { totalBits += 16 }
                }
            }
            main.setPositionInBits(savedPosBits)
            main.writeRawLong(Int32(totalBits))
            main.writeShiftValue()
        }
        main.setPositionInBits(mainSizeBits)
        if textSizeBits > 0 {
            text.writeSpearShift()
            text.flush()
            main.writeBytes(text.buffer)
            main.writeSpearShift()
            main.setPositionInBits(mainSizeBits + textSizeBits)
            main.setPositionByFlag(textSizeBits)
            main.writeBit(true)
        } else {
            main.writeBit(false)
        }
        handle.writeSpearShift()
        handleStartBits = main.positionInBits()
        handle.flush()
        main.writeBytes(handle.buffer)
        main.writeSpearShift()
        return main.takeBytes()
    }
}
