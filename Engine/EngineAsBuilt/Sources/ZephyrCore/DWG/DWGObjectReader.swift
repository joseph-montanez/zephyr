import Foundation

// =========================================================================
// MARK: - DWGObjectReader
//
// Object-record framing and common-data decode for AcDb:AcDbObjects.
// Ported from acadrust src/io/dwg/dwg_stream_readers/object_reader/
// mod.rs (framing + common data), entities.rs (simple entities), and
// tables.rs (layer/block/style entries). MPL-2.0; see
// NativeDWGCodec.swift for the full provenance chain.
//
// Record framing: [MS size][R2010+: MC handle_bits][merged data][CRC16]
// =========================================================================

/// One extended-entity-data (EED) block: the APPID handle it is
/// registered under plus its decoded string items (code 0). Other
/// EED item codes are framing-skipped, not decoded.
public struct DWGExtendedData: Sendable {
    public var appHandle: UInt64
    public var strings: [String]
}

public struct DWGObjectCommon: Sendable {
    public var typeCode: Int16
    public var handle: UInt64
    public var eedCount: Int
    public var extendedData: [DWGExtendedData] = []
}

public struct DWGEntityCommon: Sendable {
    public var common: DWGObjectCommon
    public var hasGraphic: Bool
    public var entityMode: UInt8
    public var ownerHandle: UInt64
    public var reactors: [UInt64]
    public var xdictionaryHandle: UInt64?
    public var color: DWGColorValue
    public var transparencyRaw: Int32?
    public var lineWeight: UInt8
    public var linetypeScale: Double
    public var invisible: Bool
    public var layerHandle: UInt64
    public var linetypeFlags: UInt8
    public var linetypeHandle: UInt64
    public var hasDsData: Bool
}

public struct DWGNonEntityCommon: Sendable {
    public var common: DWGObjectCommon
    public var ownerHandle: UInt64
    public var reactors: [UInt64]
    public var xdictionaryHandle: UInt64?
    public var hasDsData: Bool
}

/// DWG fixed object type codes (subset; full table in upstream common.rs).
public enum DWGObjectType {
    public static let text: Int16 = 1
    public static let attrib: Int16 = 2
    public static let attdef: Int16 = 3
    public static let block: Int16 = 4
    public static let endblk: Int16 = 5
    public static let seqend: Int16 = 6
    public static let insert: Int16 = 7
    public static let vertex2D: Int16 = 10
    public static let polyline2D: Int16 = 15
    public static let polyline3D: Int16 = 16
    public static let arc: Int16 = 17
    public static let circle: Int16 = 18
    public static let line: Int16 = 19
    public static let point: Int16 = 27
    public static let solid: Int16 = 31
    public static let viewport: Int16 = 34
    public static let ellipse: Int16 = 35
    public static let spline: Int16 = 36
    public static let ray: Int16 = 40
    public static let xline: Int16 = 41
    public static let dictionary: Int16 = 42
    public static let mtext: Int16 = 44
    public static let leader: Int16 = 45
    public static let blockControl: Int16 = 48
    public static let blockHeader: Int16 = 49
    public static let layerControl: Int16 = 50
    public static let layer: Int16 = 51
    public static let styleControl: Int16 = 52
    public static let style: Int16 = 53
    public static let ltypeControl: Int16 = 56
    public static let ltype: Int16 = 57
    public static let dimstyle: Int16 = 69
    public static let lwpolyline: Int16 = 77
    public static let face3D: Int16 = 28
    public static let vertex3D: Int16 = 11
    public static let minsert: Int16 = 8
    public static let hatch: Int16 = 78
    public static let xrecord: Int16 = 79
    public static let viewControl: Int16 = 60
    public static let ucsControl: Int16 = 62
    public static let vportControl: Int16 = 64
    public static let vport: Int16 = 65
    public static let appidControl: Int16 = 66
    public static let appid: Int16 = 67
    public static let dimstyleControl: Int16 = 68
    public static let vpentHdrControl: Int16 = 70
}

public final class DWGObjectReader: @unchecked Sendable {
    public let data: [UInt8]
    public let tier: DWGFileTier
    public let dxfVersionRaw: String
    public let handleMap: [UInt64: Int64]
    /// AC15 handle offsets are absolute file offsets; subtract this.
    public let objectsBaseOffset: Int64

    private static let versionOrder = [
        "AC1009", "AC1012", "AC1014", "AC1015", "AC1018",
        "AC1021", "AC1024", "AC1027", "AC1032",
    ]

    public init(
        data: [UInt8], tier: DWGFileTier, dxfVersionRaw: String,
        handleMap: [UInt64: Int64], objectsBaseOffset: Int64 = 0
    ) {
        self.data = data
        self.tier = tier
        self.dxfVersionRaw = dxfVersionRaw
        self.handleMap = handleMap
        self.objectsBaseOffset = objectsBaseOffset
    }

    private func isAtLeast(_ version: String) -> Bool {
        let normalized = dxfVersionRaw.hasPrefix("AD")
            ? "AC" + dxfVersionRaw.dropFirst(2) : dxfVersionRaw
        guard let mine = Self.versionOrder.firstIndex(of: normalized),
              let target = Self.versionOrder.firstIndex(of: version) else { return false }
        return mine >= target
    }

    public var r2000Plus: Bool { isAtLeast("AC1015") }
    public var r2004Plus: Bool { isAtLeast("AC1018") }
    public var r2007Plus: Bool { isAtLeast("AC1021") }
    var r2010Plus: Bool { isAtLeast("AC1024") }
    var r2013Plus: Bool { isAtLeast("AC1027") }
    var r13_14Only: Bool { tier == .ac12 }

    public func bufferOffset(forHandle handle: UInt64) -> Int? {
        guard let raw = handleMap[handle] else { return nil }
        let rel = raw - objectsBaseOffset
        guard rel >= 0, rel < Int64(data.count) else { return nil }
        return Int(rel)
    }

    public func handlesByOffset() -> [(handle: UInt64, offset: Int)] {
        handleMap.compactMap { handle, raw in
            let rel = raw - objectsBaseOffset
            guard rel >= 0, rel < Int64(data.count) else { return nil }
            return (handle, Int(rel))
        }.sorted { $0.offset < $1.offset }
    }

    // MARK: - Byte-level modular framing

    static func readModularUnsigned(
        _ data: [UInt8], from start: Int, width: Int, payloadBits: UInt32
    ) throws -> (value: Int, consumed: Int) {
        var value = 0
        var shift = 0
        var offset = start
        let payloadMask = (1 << Int(payloadBits)) - 1
        while true {
            guard offset + width <= data.count else {
                throw DWGHeaderError.truncated("DWG record framing")
            }
            let word = width == 2
                ? Int(data[offset]) | (Int(data[offset + 1]) << 8)
                : Int(data[offset])
            let payload = word & payloadMask
            guard shift < 63, payload <= (Int.max >> shift) else {
                throw DWGHeaderError.invalidFormat("DWG record framing integer overflow")
            }
            value |= payload << shift
            offset += width
            if word & (1 << Int(payloadBits)) == 0 {
                return (value, offset - start)
            }
            shift += Int(payloadBits)
        }
    }

    // MARK: - Record framing

    public func typeCodeAt(offset: Int) throws -> Int16 {
        guard offset >= 0, offset < data.count else {
            throw DWGHeaderError.truncated("object offset \(offset)")
        }
        let (size, msLen) = try Self.readModularUnsigned(data, from: offset, width: 2, payloadBits: 15)
        var pos = offset + msLen
        if r2010Plus {
            let (_, mcLen) = try Self.readModularUnsigned(data, from: pos, width: 1, payloadBits: 7)
            pos += mcLen
        }
        guard size != 0, pos < data.count, size <= data.count - pos else {
            throw DWGHeaderError.invalidFormat("Object record at \(offset) has no type prefix")
        }
        let prefixLen = min(size, 32, data.count - pos)
        let prefix = DWGBitReader(
            data: Array(data[pos..<(pos + prefixLen)]),
            tier: tier, dxfVersionRaw: dxfVersionRaw)
        return prefix.readObjectType()
    }

    public func readRecordAt(offset: Int) throws -> (typeCode: Int16, reader: DWGMergedReader) {
        guard offset >= 0, offset < data.count else {
            throw DWGHeaderError.truncated("object offset \(offset)")
        }
        var pos = offset
        let (size, msLen) = try Self.readModularUnsigned(data, from: pos, width: 2, payloadBits: 15)
        pos += msLen
        var handleBits: Int64 = 0
        if r2010Plus {
            let (hb, mcLen) = try Self.readModularUnsigned(data, from: pos, width: 1, payloadBits: 7)
            pos += mcLen
            handleBits = Int64(hb)
        }
        guard size <= data.count - pos else {
            throw DWGHeaderError.truncated(
                "Object record extends past data: offset=\(offset) size=\(size) data_len=\(data.count)")
        }
        return try readRawRecord(Array(data[pos..<(pos + size)]), handleBits: handleBits)
    }

    public func readRawRecord(
        _ recordData: [UInt8], handleBits: Int64
    ) throws -> (typeCode: Int16, reader: DWGMergedReader) {
        let size = recordData.count
        if r2007Plus {
            let temp = DWGBitReader(data: recordData, tier: tier, dxfVersionRaw: dxfVersionRaw)
            let typeCode = temp.readObjectType()
            let flagPosition: Int64
            let handleStart: Int64
            let dataStartBits: Int64
            if !r2010Plus {
                let totalSizeBits = temp.readRawLong()
                dataStartBits = temp.positionInBits()
                flagPosition = totalSizeBits - 1
                handleStart = totalSizeBits
            } else {
                dataStartBits = temp.positionInBits()
                handleStart = Int64(size) * 8 - handleBits
                flagPosition = handleStart - 1
            }
            guard handleStart > dataStartBits, handleStart <= Int64(size) * 8 else {
                throw DWGHeaderError.invalidFormat("Invalid DWG object handle-stream boundary")
            }
            let mainReader = DWGBitReader(data: recordData, tier: tier, dxfVersionRaw: dxfVersionRaw)
            mainReader.setPositionInBits(dataStartBits)
            let textReader = DWGBitReader(data: recordData, tier: tier, dxfVersionRaw: dxfVersionRaw)
            let mainDataEnd = textReader.setPositionByFlag(flagPosition)
            try textReader.checkError()
            guard mainDataEnd >= dataStartBits else {
                throw DWGHeaderError.invalidFormat("DWG text stream overlaps object prefix")
            }
            let handleReader = DWGBitReader(data: recordData, tier: tier, dxfVersionRaw: dxfVersionRaw)
            handleReader.setPositionInBits(handleStart)
            let merged = DWGMergedReader(
                main: mainReader, text: textReader,
                handle: handleReader, dxfVersionRaw: dxfVersionRaw)
            merged.setHandleBits(handleBits)
            merged.setHandleStart(handleStart)
            merged.setMainDataEnd(mainDataEnd)
            return (typeCode, merged)
        }

        let handleStartBits: Int64
        if r2000Plus {
            let temp = DWGBitReader(data: recordData, tier: tier, dxfVersionRaw: dxfVersionRaw)
            _ = temp.readObjectType()
            handleStartBits = temp.readRawLong()
        } else {
            handleStartBits = 0
        }
        guard handleStartBits >= 0, handleStartBits <= Int64(size) * 8 else {
            throw DWGHeaderError.invalidFormat("Invalid DWG object handle-stream boundary")
        }
        let mainReader = DWGBitReader(data: recordData, tier: tier, dxfVersionRaw: dxfVersionRaw)
        let handleReader = DWGBitReader(data: recordData, tier: tier, dxfVersionRaw: dxfVersionRaw)
        handleReader.setPositionInBits(handleStartBits)
        let merged = DWGMergedReader(
            main: mainReader, text: nil, handle: handleReader, dxfVersionRaw: dxfVersionRaw)
        merged.setHandleStart(handleStartBits)
        merged.setMainDataEnd(handleStartBits)
        let typeCode = merged.readObjectType()
        return (typeCode, merged)
    }

    // MARK: - Common data

    public func readCommonData(reader: DWGMergedReader, typeCode: Int16) -> DWGObjectCommon {
        if r2000Plus && !r2007Plus {
            _ = reader.readRawLong()
        }
        let handle = reader.main.readHandle()
        reader.setRefHandle(handle)
        let extended = readExtendedDataRaw(reader)
        var common = DWGObjectCommon(
            typeCode: typeCode, handle: handle, eedCount: extended.count)
        common.extendedData = extended
        return common
    }

    private func readExtendedDataRaw(_ reader: DWGMergedReader) -> [DWGExtendedData] {
        var result: [DWGExtendedData] = []
        while true {
            let size = reader.readBitShort()
            if size < 0 { reader.invalidate("Negative DWG extended-data length") }
            if size <= 0 { break }
            let appHandle = reader.main.readHandle()
            let bytes = reader.readBytes(Int(size))
            result.append(DWGExtendedData(
                appHandle: appHandle,
                strings: Self.decodeExtendedStrings(
                    bytes: bytes, r2007Plus: r2007Plus)))
        }
        return result
    }

    /// Decode code-0 (string) EED items. Item layout verified
    /// against ODA-generated AC1027/AC1018 records: RC code 0,
    /// raw LE UInt16 character count, then the characters —
    /// UTF-16LE for R2007+, single-byte with a leading codepage
    /// byte (30 = ANSI_1252) before that. Unknown item codes
    /// stop decoding (their payload sizes are not modeled);
    /// framing already consumed the block, so the record stays
    /// intact.
    static func decodeExtendedStrings(bytes: [UInt8], r2007Plus: Bool) -> [String] {
        var result: [String] = []
        var index = 0
        while index < bytes.count {
            let code = bytes[index]
            index += 1
            guard code == 0, index + 2 <= bytes.count else { break }
            let count = Int(bytes[index]) | Int(bytes[index + 1]) << 8
            index += 2
            if r2007Plus {
                guard index + count * 2 <= bytes.count else { break }
                var units: [UInt16] = []
                units.reserveCapacity(count)
                for offset in 0..<count {
                    units.append(
                        UInt16(bytes[index + offset * 2])
                        | UInt16(bytes[index + offset * 2 + 1]) << 8)
                }
                index += count * 2
                result.append(String(utf16CodeUnits: units, count: units.count))
            } else {
                // Codepage byte precedes the single-byte payload.
                guard index + 1 + count <= bytes.count else { break }
                index += 1
                result.append(String(
                    decoding: bytes[index..<index + count], as: UTF8.self))
                index += count
            }
        }
        return result
    }

    public func readCommonEntityData(reader: DWGMergedReader, typeCode: Int16) -> DWGEntityCommon {
        let common = readCommonData(reader: reader, typeCode: typeCode)
        let hasGraphic = reader.readBit()
        if hasGraphic {
            let graphicSize = r2010Plus ? reader.readBitLongLong() : reader.readRawLong()
            let count = reader.checkedMainCount(graphicSize, bitsPerItem: 8)
            _ = reader.readBytes(Int(count))
        }
        if r13_14Only {
            let mainSizeBits = reader.readRawLong()
            reader.repositionHandleReader(mainSizeBits)
        }
        let entityMode = reader.main.read2Bits()
        let ownerHandle: UInt64 = entityMode == 0 ? reader.readHandle() : 0
        let reactorCount = reader.checkedCount(Int64(reader.readBitLong()))
        var reactors: [UInt64] = []
        for _ in 0..<reactorCount { reactors.append(reader.readHandle()) }
        let xdictionaryHandle: UInt64?
        if r2004Plus {
            xdictionaryHandle = reader.readBit() ? nil : reader.readHandle()
        } else {
            let h = reader.readHandle()
            xdictionaryHandle = h != 0 ? h : nil
        }
        let hasDsData = r2013Plus && reader.readBit()

        var layerHandle: UInt64 = 0
        var linetypeFlags: UInt8 = 0
        var linetypeHandle: UInt64 = 0
        if r13_14Only {
            layerHandle = reader.readHandle()
            if !reader.readBit() {
                linetypeFlags = 0b11
                linetypeHandle = reader.readHandle()
            }
        }
        var prevHandle: UInt64?
        var nextHandle: UInt64?
        if !r2004Plus {
            if !reader.readBit() {
                prevHandle = reader.readHandle()
                nextHandle = reader.readHandle()
            }
        }
        _ = (prevHandle, nextHandle)

        let color: DWGColorValue
        let transparencyRaw: Int32?
        let hasColorHandle: Bool
        if r2000Plus {
            let enc = reader.readEnColor()
            color = enc.color
            transparencyRaw = enc.transparency
            hasColorHandle = enc.hasBook
        } else {
            color = reader.readCmColor()
            transparencyRaw = nil
            hasColorHandle = false
        }
        if r2004Plus && hasColorHandle { _ = reader.readHandle() }
        let linetypeScale = reader.readBitDouble()

        if r13_14Only {
            let invisible = reader.readBitShort() & 1 != 0
            return DWGEntityCommon(
                common: common, hasGraphic: hasGraphic, entityMode: entityMode,
                ownerHandle: ownerHandle, reactors: reactors,
                xdictionaryHandle: xdictionaryHandle, color: color,
                transparencyRaw: transparencyRaw, lineWeight: 29,
                linetypeScale: linetypeScale, invisible: invisible,
                layerHandle: layerHandle, linetypeFlags: linetypeFlags,
                linetypeHandle: linetypeHandle, hasDsData: hasDsData)
        }

        if r2000Plus { layerHandle = reader.readHandle() }
        linetypeFlags = reader.main.read2Bits()
        linetypeHandle = linetypeFlags == 0b11 ? reader.readHandle() : 0
        if r2007Plus {
            let materialFlags = reader.main.read2Bits()
            if materialFlags == 0b11 { _ = reader.readHandle() }
            _ = reader.readByte()
        }
        if r2000Plus {
            let plotstyleFlags = reader.main.read2Bits()
            if plotstyleFlags == 0b11 { _ = reader.readHandle() }
        }
        if r2010Plus {
            if reader.readBit() { _ = reader.readHandle() }
            if reader.readBit() { _ = reader.readHandle() }
            if reader.readBit() { _ = reader.readHandle() }
        }
        let invisible = reader.readBitShort() & 1 != 0
        let lineWeight: UInt8 = r2000Plus ? reader.readByte() : 29
        return DWGEntityCommon(
            common: common, hasGraphic: hasGraphic, entityMode: entityMode,
            ownerHandle: ownerHandle, reactors: reactors,
            xdictionaryHandle: xdictionaryHandle, color: color,
            transparencyRaw: transparencyRaw, lineWeight: lineWeight,
            linetypeScale: linetypeScale, invisible: invisible,
            layerHandle: layerHandle, linetypeFlags: linetypeFlags,
            linetypeHandle: linetypeHandle, hasDsData: hasDsData)
    }

    public func readCommonNonEntityData(reader: DWGMergedReader, typeCode: Int16) -> DWGNonEntityCommon {
        let common = readCommonData(reader: reader, typeCode: typeCode)
        if r13_14Only {
            let mainSizeBits = reader.readRawLong()
            reader.repositionHandleReader(mainSizeBits)
        }
        let ownerHandle = reader.readHandle()
        let reactorCount = reader.checkedCount(Int64(reader.readBitLong()))
        var reactors: [UInt64] = []
        for _ in 0..<reactorCount { reactors.append(reader.readHandle()) }
        let xdictionaryHandle: UInt64?
        if r2004Plus {
            xdictionaryHandle = reader.readBit() ? nil : reader.readHandle()
        } else {
            let h = reader.readHandle()
            xdictionaryHandle = h != 0 ? h : nil
        }
        let hasDsData = r2013Plus && reader.readBit()
        return DWGNonEntityCommon(
            common: common, ownerHandle: ownerHandle, reactors: reactors,
            xdictionaryHandle: xdictionaryHandle, hasDsData: hasDsData)
    }
}
