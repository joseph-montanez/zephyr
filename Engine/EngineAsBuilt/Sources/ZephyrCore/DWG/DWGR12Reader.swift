import Foundation

// =========================================================================
// MARK: - DWGR12Reader (AC1009 / R11-R12, plus AC1006 / R10 reading)
//
// Byte-aligned pre-R13 codec, ported from acadrust io/dwg/r12 (MPL-2.0;
// see NativeDWGCodec.swift for the provenance chain). Fixed-layout
// header with table locators, sentinel-wrapped entity sections, and
// per-record CRC-16. Decodes directly into DXFImportResult using the
// same Y-flip conventions as DWGDocumentBuilder.
// =========================================================================

public enum DWGR12Reader {

    private static let entitiesBegin: [UInt8] = [
        0xc4, 0x6e, 0x68, 0x54, 0xf8, 0x6e, 0x33, 0x30,
        0x63, 0x3e, 0xc1, 0x85, 0x2a, 0xdc, 0x94, 0x01]
    private static let entitiesEnd: [UInt8] = [
        0x3b, 0x91, 0x97, 0xab, 0x07, 0x91, 0xcc, 0xcf,
        0x9c, 0xc1, 0x3e, 0x7a, 0xd5, 0x23, 0x6b, 0xfe]
    private static let blockEntitiesBegin: [UInt8] = [
        0x72, 0x2b, 0x7d, 0xec, 0x3e, 0x8c, 0x88, 0x6c,
        0x7a, 0x72, 0x0a, 0xfd, 0xc8, 0x6c, 0x84, 0x26]
    private static let blockEntitiesEnd: [UInt8] = [
        0x8d, 0xd4, 0x82, 0x13, 0xc1, 0x73, 0x77, 0x93,
        0x85, 0x8d, 0xf5, 0x02, 0x37, 0x93, 0x7b, 0xd9]
    private static let extraEntitiesBegin: [UInt8] = [
        0xd5, 0xf9, 0xd3, 0xbb, 0x0a, 0xa9, 0x69, 0xa6,
        0xcd, 0x1c, 0x87, 0xc7, 0xee, 0x80, 0x4b, 0x17]
    private static let extraEntitiesEnd: [UInt8] = [
        0x2a, 0x06, 0x2c, 0x44, 0xf5, 0x56, 0x96, 0x59,
        0x32, 0xe3, 0x78, 0x38, 0x11, 0x7f, 0xb4, 0xe8]

    private static let tableNames = [
        "BLOCK", "LAYER", "STYLE", "LTYPE", "VIEW",
        "UCS", "VPORT", "APPID", "DIMSTYLE", "VX"]
    private static let tableOffsets = [
        0x2c, 0x36, 0x40, 0x4a, 0x54, 0x3ef, 0x500, 0x512, 0x522, 0x69f]
    private static let recordSizes: [UInt16] = [45, 41, 198, 191, 153, 109, 253, 37, 324, 43]
    private static let r10RecordSizes: [UInt16] = [37, 37, 194, 187, 149, 105, 249, 33]

    private struct TableLocator {
        var recordSize: UInt16 = 0
        var count: UInt16 = 0
        var flags: UInt16 = 0
        var address: UInt32 = 0
    }

    private struct Cursor {
        let bytes: [UInt8]
        var pos: Int = 0
        init(_ bytes: [UInt8], pos: Int = 0) { self.bytes = bytes; self.pos = pos }
        mutating func take(_ n: Int) throws -> ArraySlice<UInt8> {
            guard pos >= 0, n >= 0, pos + n <= bytes.count else {
                throw DWGHeaderError.truncated("R12 record")
            }
            defer { pos += n }
            return bytes[pos..<(pos + n)]
        }
        mutating func byte() throws -> UInt8 { try take(1).first! }
        mutating func short() throws -> Int16 {
            let b = try take(2)
            return Int16(bitPattern: UInt16(b[b.startIndex]) | (UInt16(b[b.startIndex + 1]) << 8))
        }
        mutating func ushort() throws -> UInt16 {
            let b = try take(2)
            return UInt16(b[b.startIndex]) | (UInt16(b[b.startIndex + 1]) << 8)
        }
        mutating func long() throws -> UInt32 {
            let b = Array(try take(4))
            return UInt32(b[0]) | (UInt32(b[1]) << 8) | (UInt32(b[2]) << 16) | (UInt32(b[3]) << 24)
        }
        mutating func double() throws -> Double {
            let b = Array(try take(8))
            var bits: UInt64 = 0
            for i in 0..<8 { bits |= UInt64(b[i]) << (8 * i) }
            let value = Double(bitPattern: bits)
            guard value.isFinite else {
                throw DWGHeaderError.invalidFormat("Non-finite AC1009 number")
            }
            return value
        }
        mutating func string() throws -> String {
            let len = Int(try ushort())
            let raw = Array(try take(len))
            return Self.decodeText(raw)
        }
        mutating func fixedText(_ size: Int) throws -> String {
            let raw = Array(try take(size))
            let end = raw.firstIndex(of: 0) ?? raw.count
            return Self.decodeText(Array(raw[..<end]))
        }
        static func decodeText(_ raw: [UInt8]) -> String {
            // Code-page text; CP1252 covers the ANSI range used by R12 names.
            String(bytes: raw, encoding: .windowsCP1252)
                ?? String(decoding: raw, as: UTF8.self)
        }
    }

    private struct Header {
        var isR10 = false
        var numVariables: UInt16 = 0
        var entitiesStart: UInt32 = 0
        var entitiesEnd: UInt32 = 0
        var blocksStart: UInt32 = 0
        var blocksSize: UInt32 = 0
        var extrasStart: UInt32 = 0
        var extrasSize: UInt32 = 0
        var tables: [TableLocator] = []
    }

    private static func u16le(_ b: [UInt8], _ at: Int) -> UInt16 {
        UInt16(b[at]) | (UInt16(b[at + 1]) << 8)
    }

    private static func parseHeader(_ data: [UInt8]) throws -> Header {
        let magic = data.count >= 6 ? String(decoding: data[..<6], as: UTF8.self) : ""
        let r10 = magic == "AC1006"
        var header = Header()
        header.isR10 = r10
        let variablesEnd: Int
        if r10 {
            guard data.count >= 0x512 else { throw DWGHeaderError.invalidFormat("Invalid AC1006 header") }
            let count = u16le(data, 0x11)
            switch count {
            case 158: variablesEnd = 0x512
            case 160: variablesEnd = 0x51e
            default:
                throw DWGHeaderError.invalidFormat("Unsupported AC1006 header variable count: \(count)")
            }
            guard data.count >= variablesEnd else {
                throw DWGHeaderError.invalidFormat("Invalid AC1006 header")
            }
            header.numVariables = count
        } else {
            guard data.count >= 0x6cd, magic == "AC1009" || magic == "AD1009" else {
                throw DWGHeaderError.invalidFormat("Invalid AC1009 header")
            }
            let count = u16le(data, 0x11)
            guard count == 204 || count == 205 else {
                throw DWGHeaderError.invalidFormat("Unsupported AC1009 header variable count: \(count)")
            }
            variablesEnd = count == 204 ? 0x6bb : 0x6bd
            let storedCrc = u16le(data, variablesEnd)
            guard storedCrc == DWGChecksum.crc16(
                seed: DWGChecksum.crc16Seed, data: Array(data[..<variablesEnd]))
            else {
                throw DWGHeaderError.invalidFormat("AC1009 header CRC mismatch")
            }
            guard Array(data[(variablesEnd + 2)..<(variablesEnd + 18)]) == entitiesBegin else {
                throw DWGHeaderError.invalidFormat("Missing AC1009 entity sentinel")
            }
            header.numVariables = count
        }
        var c = Cursor(data, pos: 0x14)
        header.entitiesStart = try c.long()
        header.entitiesEnd = try c.long()
        header.blocksStart = try c.long()
        header.blocksSize = try c.long() & 0x3fff_ffff
        header.extrasStart = try c.long()
        header.extrasSize = try c.long() & 0x3fff_ffff
        let tableCount: Int
        switch header.numVariables {
        case 158: tableCount = 7
        case 160: tableCount = 8
        default: tableCount = 10
        }
        header.tables = [TableLocator](repeating: TableLocator(), count: 10)
        for i in 0..<tableCount {
            c.pos = tableOffsets[i]
            var loc = TableLocator()
            loc.recordSize = UInt16(bitPattern: try c.short())
            loc.count = UInt16(bitPattern: try c.short())
            loc.flags = UInt16(bitPattern: try c.short())
            loc.address = try c.long()
            let end = UInt64(loc.address) + UInt64(loc.recordSize) * UInt64(loc.count)
            if loc.count != 0, loc.recordSize == 0 || end > UInt64(data.count) {
                throw DWGHeaderError.invalidFormat("AC1009 table exceeds file bounds")
            }
            header.tables[i] = loc
        }
        let sentinels = r10 ? 0 : 18
        guard header.entitiesStart >= UInt32(variablesEnd + sentinels),
              header.entitiesEnd >= header.entitiesStart,
              Int(header.entitiesEnd) <= data.count
        else {
            throw DWGHeaderError.invalidFormat("Invalid AC1009 entity bounds")
        }
        return header
    }

    // MARK: - Tables

    private struct R12Tables {
        var layerNames: [String] = []
        var layerColors: [Int16] = []
        var layerFlags: [UInt8] = []
        var layerLinetypes: [Int16] = []
        var linetypeNames: [String] = []
        var linetypeDashes: [[Double]] = []
        var styleNames: [String] = []
        var styleFonts: [String] = []
        var styleHeights: [Double] = []
        var styleWidths: [Double] = []
        var styleObliques: [Double] = []
        var blockNames: [String] = []
        var blockOffsets: [UInt32] = []
        var blockFlags: [UInt8] = []
        var dimstyleNames: [String] = []
        var appidNames: [String] = []

        func layerName(_ index: Int16) -> String? {
            guard index >= 0, Int(index) < layerNames.count else { return nil }
            return layerNames[Int(index)]
        }
        func linetypeName(_ index: Int16) -> String {
            switch index {
            case 32767, -1: return "BYLAYER"
            case 32766, -2: return "BYBLOCK"
            default:
                guard index >= 0, Int(index) < linetypeNames.count else { return "Continuous" }
                return linetypeNames[Int(index)]
            }
        }
    }

    private static func decodeTables(
        _ data: [UInt8], header: Header
    ) throws -> R12Tables {
        var tables = R12Tables()
        let r10 = header.isR10
        for index in 0..<10 {
            let loc = header.tables[index]
            guard loc.count != 0 else { continue }
            let expected: UInt16? = r10
                ? (index < r10RecordSizes.count ? r10RecordSizes[index] : nil)
                : recordSizes[index]
            guard expected == loc.recordSize else {
                throw DWGHeaderError.invalidFormat(
                    "Unsupported AC1009 \(tableNames[index]) record size \(loc.recordSize)")
            }
            let size = Int(loc.recordSize)
            let start = Int(loc.address)
            let payloadLen = size * Int(loc.count)
            guard start >= 0, start + payloadLen <= data.count else {
                throw DWGHeaderError.invalidFormat("AC1009 table exceeds file bounds")
            }
            let body = r10 ? size : size - 2
            for row in 0..<Int(loc.count) {
                let raw = Array(data[(start + row * size)..<(start + (row + 1) * size)])
                if !r10 {
                    let expectedCrc = u16le(raw, size - 2)
                    guard DWGChecksum.crc16(seed: 0xC0C1, data: Array(raw[..<(size - 2)])) == expectedCrc else {
                        throw DWGHeaderError.invalidFormat(
                            "AC1009 \(tableNames[index]) record \(row) CRC mismatch")
                    }
                }
                var r = Cursor(Array(raw[..<body]))
                let flag = try r.byte()
                let name = try r.fixedText(32)
                if !r10 { _ = try r.short() } // table usage word
                switch index {
                case 0: // BLOCK
                    tables.blockNames.append(name)
                    tables.blockFlags.append(flag)
                    tables.blockOffsets.append(try r.long() & 0x3fff_ffff)
                case 1: // LAYER
                    tables.layerNames.append(name)
                    tables.layerFlags.append(flag)
                    tables.layerColors.append(try r.short())
                    tables.layerLinetypes.append(try r.short())
                case 2: // STYLE
                    tables.styleNames.append(name)
                    tables.styleHeights.append(try r.double())
                    tables.styleWidths.append(try r.double())
                    tables.styleObliques.append(try r.double())
                    _ = try r.byte()
                    _ = try r.double()
                    tables.styleFonts.append(try r.fixedText(64))
                case 3: // LTYPE
                    tables.linetypeNames.append(name)
                    _ = try r.fixedText(48)
                    _ = try r.byte() // alignment
                    let dashCount = Int(try r.byte())
                    _ = try r.double() // pattern length
                    var dashes: [Double] = []
                    for i in 0..<12 {
                        let d = try r.double()
                        if i < dashCount { dashes.append(d) }
                    }
                    tables.linetypeDashes.append(dashes)
                case 7: // APPID
                    tables.appidNames.append(name)
                case 8: // DIMSTYLE
                    tables.dimstyleNames.append(name)
                default:
                    break
                }
            }
        }
        return tables
    }

    // MARK: - Entity records

    private enum R12Body {
        case prims([CADPrimitive])
        case text(position: Vector3, value: String, height: Double, rotation: Double,
                  style: String?, alignH: Int, alignV: Int, tag: String?, isAttrib: Bool,
                  alignmentPoint: Vector3?, widthFactor: Double?, oblique: Double?,
                  generation: Int)
        case insert(blockName: String, point: Vector3, xScale: Double, yScale: Double,
                    zScale: Double, rotation: Double, columns: Int, rows: Int,
                    columnSpacing: Double, rowSpacing: Double, hasAttribs: Bool)
        case polylineHeader(flags: UInt8)
        case vertex(point: Vector3, bulge: Double, flags: UInt8)
        case dimension(blockName: String?, textMidpoint: Vector3, defPoint: Vector3,
                       defPoint2: Vector3, defPoint3: Vector3, subtype: Int,
                       text: String, styleName: String?, rotation: Double)
        case blockBegin(basePoint: Vector3, name: String?)
        case blockEnd
        case seqEnd
        case jump(UInt32)
        case skipped(kind: Int)
    }

    private struct R12Record {
        var address: UInt32
        var size: Int
        var layerName: String?
        var colorByte: Int8?
        var isPaper = false
        var body: R12Body
    }

    private static func yflip(_ v: Vector3) -> Vector3 {
        Vector3(x: v.x, y: -v.y, z: v.z)
    }

    private static func sectionSlice(
        _ data: [UInt8], fieldStart: UInt32, contentSize: UInt32, prelude: Int,
        begin: [UInt8], end: [UInt8], isR10: Bool
    ) throws -> ArraySlice<UInt8> {
        if contentSize == 0 { return [] }
        let start = Int(fieldStart)
        if isR10 {
            guard start >= 0, start + Int(contentSize) <= data.count else {
                throw DWGHeaderError.invalidFormat("AC1006 section exceeds file bounds")
            }
            return data[start..<(start + Int(contentSize))]
        }
        let sectionStart = start - prelude
        let total = Int(contentSize) + prelude + 16
        guard sectionStart >= 0, sectionStart + total <= data.count else {
            throw DWGHeaderError.invalidFormat("AC1009 section exceeds file bounds")
        }
        let section = data[sectionStart..<(sectionStart + total)]
        let beginOffset = prelude - 16
        guard Array(section[(sectionStart + beginOffset)..<(sectionStart + beginOffset + 16)]) == begin,
              Array(section[(sectionStart + total - 16)..<(sectionStart + total)]) == end
        else {
            throw DWGHeaderError.invalidFormat("Invalid AC1009 section sentinels")
        }
        return data[start..<(start + Int(contentSize))]
    }

    private static func decodeSectionRecords(
        _ bytes: ArraySlice<UInt8>, baseAddress: UInt32,
        tables: R12Tables, isR10: Bool, report: inout DWGBuildReport
    ) throws -> [R12Record] {
        var records: [R12Record] = []
        var offset = 0
        let base = bytes.startIndex
        while offset < bytes.count {
            guard offset + 4 <= bytes.count else {
                throw DWGHeaderError.truncated("R12 entity header")
            }
            let h0 = bytes[base + offset]
            let size = Int(u16le(Array(bytes[(base + offset)..<(base + offset + 4)]), 2))
            guard size >= 6, offset + size <= bytes.count else {
                throw DWGHeaderError.invalidFormat("Invalid R12 entity length")
            }
            let raw = Array(bytes[(base + offset)..<(base + offset + size)])
            let isJump = (h0 & 127) == 18
            let crcOffset: Int
            if isR10 {
                crcOffset = isJump ? min(8, size) : size
            } else {
                crcOffset = isJump ? 8 : size - 2
                guard crcOffset + 2 <= size else {
                    throw DWGHeaderError.truncated("R12 JUMP record")
                }
                let expected = u16le(raw, crcOffset)
                guard DWGChecksum.crc16(seed: 0xC0C1, data: Array(raw[..<crcOffset])) == expected else {
                    throw DWGHeaderError.invalidFormat(
                        "R12 entity CRC mismatch at section offset \(offset)")
                }
            }
            let address = baseAddress + UInt32(offset)
            let deleted = h0 & 128 != 0
            if !deleted || isJump {
                if isJump {
                    var target: UInt32 = 0
                    if raw.count >= 8 {
                        target = UInt32(raw[4]) | (UInt32(raw[5]) << 8)
                            | (UInt32(raw[6]) << 16) | (UInt32(raw[7]) << 24)
                    }
                    records.append(R12Record(
                        address: address, size: size, body: .jump(target)))
                } else {
                    do {
                        let rec = try decodeRecord(
                            Array(raw[..<crcOffset]), address: address, size: size,
                            tables: tables, isR10: isR10)
                        records.append(rec)
                    } catch {
                        report.failedRecords += 1
                    }
                }
            }
            offset += size
        }
        return records
    }

    private static func decodeRecord(
        _ raw: [UInt8], address: UInt32, size: Int, tables: R12Tables, isR10: Bool
    ) throws -> R12Record {
        var r = Cursor(raw)
        let kind = Int(try r.byte() & 127)
        let flag = try r.byte()
        _ = try r.ushort()
        let layerIdx = try r.short()
        let options = try r.ushort()
        if isR10, flag & 64 != 0 {
            throw DWGHeaderError.invalidFormat("Unsupported R10 entity flag 0x40")
        }
        let extra: UInt8 = flag & 64 != 0 ? try r.byte() : 0
        var record = R12Record(
            address: address, size: size, body: .skipped(kind: kind))
        record.layerName = tables.layerName(layerIdx)
        record.isPaper = extra & 1 != 0
        if extra & 2 != 0 {
            let eedSize = Int(try r.ushort())
            _ = try r.take(eedSize)
        }
        if flag & 1 != 0 {
            record.colorByte = Int8(bitPattern: try r.byte())
        }
        if flag & 2 != 0 {
            if isR10 { _ = try r.byte() } else { _ = try r.short() }
        }
        let is3dKind = [1, 2, 21, 22].contains(kind)
        let elevation = (flag & 4 != 0 && !is3dKind) ? try r.double() : 0
        if flag & 8 != 0 { _ = try r.double() } // thickness
        if flag & 32 != 0 {
            let handleSize = Int(try r.byte())
            guard handleSize <= 8 else {
                throw DWGHeaderError.invalidFormat("R12 handle exceeds 8 bytes")
            }
            _ = try r.take(handleSize)
        }
        if extra & 4 != 0 { _ = try r.ushort() } // viewport index

        func bit(_ b: UInt16) -> Bool { options & b != 0 }
        func point3(_ is3d: Bool, _ z: Double) throws -> Vector3 {
            let x = try r.double()
            let y = try r.double()
            let zz = is3d ? try r.double() : z
            return Vector3(x: x, y: y, z: zz)
        }
        func point2(_ z: Double) throws -> Vector3 { try point3(false, z) }
        let pointsAre3D = flag & 4 == 0

        switch kind {
        case 1, 21: // LINE, 3DLINE
            let s = try point3(pointsAre3D, 0)
            let e = try point3(pointsAre3D, 0)
            if bit(1) { _ = try point3(true, 1) }
            record.body = .prims([.line(start: yflip(s), end: yflip(e))])
        case 2: // POINT
            let p = try point3(pointsAre3D, 0)
            if bit(1) { _ = try point3(true, 1) }
            if bit(2) { _ = try r.double() }
            record.body = .prims([.point(position: yflip(p))])
        case 3, 8: // CIRCLE, ARC
            let c = try point2(elevation)
            let radius = try r.double()
            if kind == 8 {
                let start = try r.double()
                let end = try r.double()
                if bit(1) { _ = try point3(true, 1) }
                if bit(2) { _ = try r.double() }
                record.body = .prims([.arc(
                    center: yflip(c), radius: radius, startAngle: -end, endAngle: -start)])
            } else {
                if bit(1) { _ = try point3(true, 1) }
                if bit(2) { _ = try r.double() }
                record.body = .prims([.circle(center: yflip(c), radius: radius)])
            }
        case 9, 11: // TRACE, SOLID
            var corners: [Vector3] = []
            for _ in 0..<4 { corners.append(try point2(elevation)) }
            if bit(1) { _ = try point3(true, 1) }
            if bit(2) { _ = try r.double() }
            record.body = .prims([.fillPolygon(points: corners.map(yflip))])
        case 22: // 3DFACE
            var corners: [Vector3] = []
            for _ in 0..<4 { corners.append(try point3(pointsAre3D, 0)) }
            if bit(1) { _ = try r.short() }
            record.body = .prims([.polygon(points: corners.map(yflip))])
        case 7, 15, 16: // TEXT, ATTDEF, ATTRIB
            let pos = try point2(elevation)
            let height = try r.double()
            let value = try r.string()
            if kind == 15 { _ = try r.string() } // prompt
            var tag: String?
            let shift: UInt16 = kind == 7 ? 0 : 1
            if kind != 7 {
                tag = try r.string()
                _ = try r.byte() // attribute flags
            }
            var rotation = 0.0
            var style: String?
            var alignH = 0
            var alignV = 0
            var alignPoint: Vector3?
            var widthFactor: Double?
            var oblique: Double?
            var generation = 0
            if bit(1 << shift) { rotation = try r.double() }
            if bit(2 << shift) { widthFactor = try r.double() }
            if bit(4 << shift) { oblique = try r.double() }
            if bit(8 << shift) {
                let idx = Int(try r.byte())
                if idx < tables.styleNames.count { style = tables.styleNames[idx] }
            }
            if bit(16 << shift) { generation = Int(try r.byte()) }
            if bit(32 << shift) { alignH = Int(try r.byte()) }
            if bit(64 << shift) { alignPoint = try point2(elevation) }
            if bit(128 << shift) { _ = try point3(true, 1) }
            if bit(256 << shift) { alignV = Int(try r.byte()) }
            record.body = .text(
                position: yflip(pos), value: value,
                height: height, rotation: -rotation, style: style,
                alignH: alignH, alignV: alignV, tag: tag, isAttrib: kind == 16,
                alignmentPoint: alignPoint.map(yflip),
                widthFactor: widthFactor, oblique: oblique, generation: generation)
        case 12: // BLOCK
            let base = try point2(elevation)
            if bit(2) { _ = try r.string() }
            var name: String?
            if bit(4) { name = try r.string() }
            record.body = .blockBegin(basePoint: base, name: name)
        case 13, 5: // ENDBLK, REPEAT
            record.body = .blockEnd
        case 17: // SEQEND
            _ = try r.long()
            record.body = .seqEnd
        case 14: // INSERT
            let blockIdx = try r.short()
            let blockName = (blockIdx >= 0 && Int(blockIdx) < tables.blockNames.count)
                ? tables.blockNames[Int(blockIdx)] : ""
            let point = try point2(elevation)
            var xs = 1.0, ys = 1.0, zs = 1.0, rot = 0.0
            if bit(1) { xs = try r.double() }
            if bit(2) { ys = try r.double() }
            if bit(4) { rot = try r.double() }
            if bit(8) { zs = try r.double() }
            var cols = 1, rows = 1
            var colSpacing = 0.0, rowSpacing = 0.0
            if bit(16) { cols = Int(try r.short()) }
            if bit(32) { rows = Int(try r.short()) }
            if bit(64) { colSpacing = try r.double() }
            if bit(128) { rowSpacing = try r.double() }
            if bit(256) { _ = try point3(true, 1) }
            record.body = .insert(
                blockName: blockName, point: point, xScale: xs, yScale: ys,
                zScale: zs, rotation: rot, columns: cols, rows: rows,
                columnSpacing: colSpacing, rowSpacing: rowSpacing,
                hasAttribs: flag & 128 != 0)
        case 19: // POLYLINE
            var pflags: UInt8 = 0
            if bit(1) { pflags = try r.byte() }
            if bit(2) { _ = try r.double() }
            if bit(4) { _ = try r.double() }
            if bit(8) { _ = try point3(true, 1) }
            for b in [16, 32, 64, 128, 256] as [UInt16] where bit(b) { _ = try r.short() }
            record.body = .polylineHeader(flags: pflags)
        case 20: // VERTEX
            var point = Vector3(x: 0, y: 0, z: 0)
            if !bit(0x4000) { point = try point2(elevation) }
            var bulge = 0.0
            if bit(1) { _ = try r.double() }
            if bit(2) { _ = try r.double() }
            if bit(4) { bulge = try r.double() }
            var vflags: UInt8 = 0
            if bit(8) { vflags = try r.byte() }
            if bit(16) { _ = try r.double() }
            for b in [32, 64, 128, 256] as [UInt16] where bit(b) { _ = try r.short() }
            record.body = .vertex(point: point, bulge: bulge, flags: vflags)
        case 23: // DIMENSION
            let blockIdx = try r.short()
            let blockName = (blockIdx >= 0 && Int(blockIdx) < tables.blockNames.count)
                ? tables.blockNames[Int(blockIdx)] : nil
            let defPoint = try point3(true, 0)
            let textMid = try point2(elevation)
            if bit(1) { _ = try point2(elevation) }
            let dimFlag: UInt8 = bit(2) ? try r.byte() : 0
            var text = ""
            if bit(4) { text = try r.string() }
            let subtype = Int(dimFlag & 7)
            var def2 = Vector3(x: 0, y: 0, z: 0)
            var def3 = Vector3(x: 0, y: 0, z: 0)
            if bit(8) { def2 = try point3(!(subtype == 3 && dimFlag & 4 != 0), elevation) }
            if bit(16) { def3 = try point3(!(subtype == 3 && dimFlag & 4 != 0), elevation) }
            if bit(32) { _ = try point3(!(subtype == 3 && dimFlag & 4 != 0), elevation) }
            if bit(64) { _ = try point2(elevation) }
            if bit(128) { _ = try r.double() }
            var dimRotation = 0.0
            if bit(256) { dimRotation = try r.double() }
            if bit(512), subtype == 0 { _ = try r.double() }
            if bit(1024) { _ = try r.double() }
            if bit(0x4000) { _ = try point3(true, 1) }
            var styleName: String?
            if bit(0x8000) {
                let idx = try r.short()
                if idx >= 0, Int(idx) < tables.dimstyleNames.count {
                    styleName = tables.dimstyleNames[Int(idx)]
                }
            }
            record.body = .dimension(
                blockName: blockName, textMidpoint: textMid, defPoint: defPoint,
                defPoint2: def2, defPoint3: def3, subtype: subtype,
                text: text, styleName: styleName, rotation: dimRotation)
        case 24: // VIEWPORT
            _ = try point3(true, 0)
            _ = try r.double(); _ = try r.double(); _ = try r.short()
            record.isPaper = true
            record.body = .skipped(kind: kind)
        default:
            record.body = .skipped(kind: kind)
        }
        return record
    }

    // MARK: - Document assembly

    public static func readImportWithReport(
        bytes: [UInt8]
    ) throws -> (result: DXFImportResult, report: DWGBuildReport) {
        var report = DWGBuildReport()
        let header = try parseHeader(bytes)
        let tables = try decodeTables(bytes, header: header)
        let isR10 = header.isR10

        let entityBytes = try sectionSlice(
            bytes, fieldStart: header.entitiesStart,
            contentSize: header.entitiesEnd - header.entitiesStart,
            prelude: 18, begin: entitiesBegin, end: entitiesEnd, isR10: isR10)
        let blockBytes = header.blocksSize != 0
            ? try sectionSlice(
                bytes, fieldStart: header.blocksStart,
                contentSize: header.blocksSize, prelude: 16,
                begin: blockEntitiesBegin, end: blockEntitiesEnd, isR10: isR10)
            : []
        let extraBytes = header.extrasSize != 0
            ? try sectionSlice(
                bytes, fieldStart: header.extrasStart,
                contentSize: header.extrasSize, prelude: 16,
                begin: extraEntitiesBegin, end: extraEntitiesEnd, isR10: isR10)
            : []

        let entityRecords = try decodeSectionRecords(
            entityBytes, baseAddress: header.entitiesStart,
            tables: tables, isR10: isR10, report: &report)
        let blockRecords = try decodeSectionRecords(
            blockBytes, baseAddress: header.blocksStart,
            tables: tables, isR10: isR10, report: &report)
        let extraRecords = try decodeSectionRecords(
            extraBytes, baseAddress: header.extrasStart,
            tables: tables, isR10: isR10, report: &report)

        var byAddress: [UInt32: R12Record] = [:]
        for rec in entityRecords + blockRecords + extraRecords {
            byAddress[rec.address] = rec
        }
        // Walk a section following JUMP records through the address map.
        func walk(from start: UInt32) -> [R12Record] {
            var out: [R12Record] = []
            var addr = start
            var seen = Set<UInt32>()
            while let rec = byAddress[addr], seen.insert(addr).inserted {
                if case .jump(let target) = rec.body {
                    addr = target
                    continue
                }
                out.append(rec)
                addr += UInt32(rec.size)
            }
            return out
        }

        // Layers
        var layers: [Layer] = []
        var layerUUIDByName: [String: UUID] = [:]
        for (i, name) in tables.layerNames.enumerated() {
            let colorRaw = i < tables.layerColors.count ? tables.layerColors[i] : 7
            let flags = i < tables.layerFlags.count ? tables.layerFlags[i] : 0
            let layer = Layer(
                name: name.isEmpty ? "Layer_\(i)" : name,
                isVisible: colorRaw >= 0,
                isFrozen: flags & 1 != 0,
                freezeInNewViewports: flags & 2 != 0,
                isLocked: flags & 4 != 0,
                color: DXFColorTable.aciToRGBA(Int32(abs(Int(colorRaw))), color24: -1))
            layers.append(layer)
            layerUUIDByName[layer.name.uppercased()] = layer.handle
        }
        if !layers.contains(where: { $0.name == "0" }) {
            layers.insert(Layer(name: "0"), at: 0)
            layerUUIDByName["0"] = layers[0].handle
        }
        let layer0 = layers.first(where: { $0.name == "0" })!
        report.decodedLayers = layers.count

        func colorFor(_ record: R12Record) -> ColorRGBA? {
            guard let byte = record.colorByte else { return nil }
            if byte == 0 { return nil } // BYBLOCK
            return DXFColorTable.aciToRGBA(Int32(abs(Int(byte))), color24: -1)
        }
        func recolored(_ prims: [CADPrimitive], _ record: R12Record) -> [CADPrimitive] {
            guard let color = colorFor(record) else { return prims }
            return prims.map { prim in
                switch prim {
                case .point(let p, _): return .point(position: p, color: color)
                case .line(let s, let e, _): return .line(start: s, end: e, color: color)
                case .circle(let c, let r, _): return .circle(center: c, radius: r, color: color)
                case .arc(let c, let r, let s, let e, _):
                    return .arc(center: c, radius: r, startAngle: s, endAngle: e, color: color)
                case .polygon(let pts, _): return .polygon(points: pts, color: color)
                case .fillPolygon(let pts, _): return .fillPolygon(points: pts, color: color)
                case .polyline(let path, _): return .polyline(path: path, color: color)
                case .text(let pos, let t, let h, let rot, let st, let ah, let av, let w, _):
                    return .text(position: pos, text: t, height: h, rotation: rot,
                                 style: st, alignH: ah, alignV: av, mtextWidth: w, color: color)
                default: return prim
                }
            }
        }

        // Assemble a walked record stream into entities (sequences folded).
        // `resolveBlock` maps a block name to (id, local box) for INSERT and
        // DIMENSION records; nil during block-geometry assembly.
        func assemble(
            _ walked: [R12Record],
            resolveBlock: ((String) -> (UUID, BoundingBox3D?)?)? = nil,
            standalone: Bool = false,
            into sink: (CADEntity, Bool) -> Void
        ) {
            var i = 0
            func layerID(_ record: R12Record) -> UUID {
                layerUUIDByName[(record.layerName ?? "0").uppercased()] ?? layer0.handle
            }
            while i < walked.count {
                let record = walked[i]
                i += 1
                switch record.body {
                case .prims(let prims):
                    report.decodedEntities += 1
                    sink(CADEntity(
                        layerID: layerID(record),
                        localGeometry: recolored(prims, record)), record.isPaper)
                case .text(let pos, let value, let height, let rotation,
                           let style, let alignH, let alignV, let tag, let isAttrib,
                           let alignmentPoint, let widthFactor, let oblique,
                           let generation):
                    if isAttrib { break } // stray ATTRIB outside INSERT
                    // Same cleaning + anchoring as DXFEntityConverter.
                    // convertText: fit/aligned anchor at the first
                    // point, any other nonzero alignment at the second.
                    let cleaned = DXFEntityConverter.cleanTextFormatting(
                        value, entityType: .tEXT)
                    guard !cleaned.isEmpty else { break }
                    report.decodedEntities += 1
                    let isFitAligned = alignH == 3 || alignH == 5
                    let useAlignment = !isFitAligned && (alignH != 0 || alignV != 0)
                    let anchor = useAlignment ? (alignmentPoint ?? pos) : pos
                    // DXF importer TEXT key set; R12's absent-field
                    // defaults (width 1.0, oblique 0) match DXF's, so
                    // the override flags are unconditional.
                    var xdata: [String: XDataValue] = [
                        "dxf.text": .string(cleaned),
                        "dxf.textEntityType": .string(tag != nil ? "ATTDEF" : "TEXT"),
                        "dxf.textHeight": .double(height),
                        "dxf.textHeightOverride": .int(1),
                        "dxf.alignH": .int(alignH),
                        "dxf.alignV": .int(alignV),
                        "dxf.textWidthScale": .double(widthFactor ?? 1.0),
                        "dxf.textWidthScaleOverride": .int(1),
                        "dxf.textOblique": .double((oblique ?? 0) * 180.0 / .pi),
                        "dxf.textObliqueOverride": .int(1),
                        "dxf.textGenerationFlags": .int(generation),
                    ]
                    if isFitAligned, let alignmentPoint {
                        let span = alignmentPoint.distance(to: pos)
                        if span > 1e-12 {
                            xdata["dxf.textFitWidth"] = .double(span)
                        }
                    }
                    if let style { xdata["dxf.textStyle"] = .string(style) }
                    if let tag {
                        xdata["dxf.attributeType"] = .string("ATTDEF")
                        xdata["dxf.attributeTag"] = .string(tag)
                    }
                    var entity = CADEntity(
                        layerID: layerID(record),
                        localGeometry: recolored([.text(
                            position: standalone ? .zero : anchor, text: cleaned,
                            height: height > 0 ? height : 2.5,
                            rotation: standalone ? 0 : rotation,
                            style: style, alignH: alignH, alignV: alignV,
                            mtextWidth: nil)], record))
                    if standalone {
                        // DXF import model: placement in the entity
                        // transform, geometry at the origin.
                        var t = Transform3D.translated(by: anchor)
                        if abs(rotation) > 1e-12 {
                            t = t.multiplying(by: .rotated(by: rotation))
                        }
                        entity.transform = t
                    }
                    entity.xdata = xdata
                    sink(entity, record.isPaper)
                case .polylineHeader(let flags):
                    var vertices: [CADPolylineVertex] = []
                    while i < walked.count {
                        if case .vertex(let point, let bulge, _) = walked[i].body {
                            vertices.append(CADPolylineVertex(
                                position: yflip(point), bulge: -bulge))
                            i += 1
                        } else if case .seqEnd = walked[i].body {
                            i += 1
                            break
                        } else { break }
                    }
                    guard !vertices.isEmpty else { break }
                    report.decodedEntities += 1
                    let path = CADPolyline(
                        vertices: vertices, isClosed: flags & 1 != 0,
                        lineTypeGenerationEnabled: flags & 0x80 != 0)
                    sink(CADEntity(
                        layerID: layerID(record),
                        localGeometry: recolored([.polyline(path: path)], record)),
                         record.isPaper)
                case .insert(let blockName, let point, let xs, let ys, let zs,
                             let rotation, let cols, let rows, let colSpc, let rowSpc,
                             let hasAttribs):
                    var values: [String: CADAttributeValue] = [:]
                    if hasAttribs {
                        while i < walked.count {
                            if case .text(_, let value, _, _, _, _, _, let tag, true, _, _, _, _) = walked[i].body {
                                if let tag { values[tag.uppercased()] = CADAttributeValue(value: value) }
                                i += 1
                            } else if case .seqEnd = walked[i].body {
                                i += 1
                                break
                            } else { break }
                        }
                    }
                    guard let (blockID, localBox) = resolveBlock?(blockName) else {
                        report.skippedByType[14, default: 0] += 1
                        break
                    }
                    report.decodedEntities += 1
                    let insertion = yflip(point)
                    let base = Transform3D.translated(by: insertion)
                        .multiplying(by: .rotated(by: -rotation))
                        .multiplying(by: .scaled(by: Vector3(
                            x: xs == 0 ? 1 : xs, y: ys == 0 ? 1 : ys, z: zs == 0 ? 1 : zs)))
                    // Expand MINSERT arrays into individual inserts.
                    for row in 0..<max(rows, 1) {
                        for col in 0..<max(cols, 1) {
                            let cell = (row == 0 && col == 0) ? base
                                : base.multiplying(by: .translated(by: Vector3(
                                    x: Double(col) * colSpc, y: Double(row) * rowSpc, z: 0)))
                            sink(CADEntity(
                                layerID: layerID(record), blockID: blockID,
                                transform: cell, attributeValues: values,
                                localBoundingBox: localBox),
                                 record.isPaper)
                        }
                    }
                case .dimension(let blockName, let textMid, let defPoint, let def2, let def3,
                                let subtype, let text, let styleName, let dimRotation):
                    report.decodedEntities += 1
                    let type: CADDimensionType
                    switch subtype {
                    case 1: type = .aligned
                    case 2: type = .angular
                    case 3: type = .diameter
                    case 4: type = .radius
                    case 5: type = .angular3Point
                    case 6: type = .ordinate
                    default: type = .linearOrRotated
                    }
                    let metadata = CADDimensionMetadata(
                        styleName: styleName ?? "STANDARD", type: type, measurement: 0,
                        defPoint: yflip(defPoint), defPoint2: yflip(def2),
                        defPoint3: yflip(def3), textMidpoint: yflip(textMid),
                        textOverride: text.isEmpty ? nil : text,
                        rotationAngle: -dimRotation)
                    let resolved = blockName.flatMap { resolveBlock?($0) }
                    sink(CADEntity(
                        layerID: layerID(record), blockID: resolved?.0,
                        dimensionMetadata: CADDimensionMetadataBox(metadata),
                        localBoundingBox: resolved?.1), record.isPaper)
                case .skipped(let kind):
                    report.skippedByType[Int16(kind), default: 0] += 1
                default:
                    break
                }
            }
        }

        // Blocks from the blocks section walk.
        var blocks: [CADBlock] = []
        var blockUUIDByName: [String: UUID] = [:]
        let blockWalk = walk(from: header.blocksStart)
        var bi = 0
        while bi < blockWalk.count {
            guard case .blockBegin(let basePoint, let nameInRecord) = blockWalk[bi].body else {
                bi += 1
                continue
            }
            let beginRecord = blockWalk[bi]
            bi += 1
            var inner: [R12Record] = []
            while bi < blockWalk.count {
                if case .blockEnd = blockWalk[bi].body { bi += 1; break }
                inner.append(blockWalk[bi])
                bi += 1
            }
            var name = nameInRecord ?? ""
            if name.isEmpty {
                if let idx = tables.blockOffsets.firstIndex(where: {
                    header.blocksStart + $0 == beginRecord.address
                }), idx < tables.blockNames.count {
                    name = tables.blockNames[idx]
                }
            }
            if name.isEmpty { name = "Block_\(beginRecord.address)" }
            var geometry: [CADPrimitive] = []
            var primXData: [Int: [String: XDataValue]] = [:]
            assemble(inner) { entity, _ in
                let prims = entity.localGeometry ?? []
                if prims.count == 1, !entity.xdata.isEmpty {
                    primXData[geometry.count] = entity.xdata
                }
                geometry.append(contentsOf: prims)
            }
            let base = yflip(basePoint)
            if base != Vector3(x: 0, y: 0, z: 0) {
                geometry = geometry.map { prim in
                    func shift(_ v: Vector3) -> Vector3 {
                        Vector3(x: v.x - base.x, y: v.y - base.y, z: v.z - base.z)
                    }
                    switch prim {
                    case .point(let p, let c): return .point(position: shift(p), color: c)
                    case .line(let s, let e, let c): return .line(start: shift(s), end: shift(e), color: c)
                    case .circle(let c, let r, let col): return .circle(center: shift(c), radius: r, color: col)
                    case .arc(let c, let r, let s, let e, let col):
                        return .arc(center: shift(c), radius: r, startAngle: s, endAngle: e, color: col)
                    case .polyline(let path, let col):
                        var moved = path
                        moved.vertices = path.vertices.map { v in
                            var vertex = v
                            vertex.position = shift(v.position)
                            return vertex
                        }
                        return .polyline(path: moved, color: col)
                    case .polygon(let pts, let col): return .polygon(points: pts.map(shift), color: col)
                    case .fillPolygon(let pts, let col): return .fillPolygon(points: pts.map(shift), color: col)
                    case .text(let pos, let t, let h, let rot, let st, let ah, let av, let w, let col):
                        return .text(position: shift(pos), text: t, height: h, rotation: rot,
                                     style: st, alignH: ah, alignV: av, mtextWidth: w, color: col)
                    default: return prim
                    }
                }
            }
            let block = CADBlock(
                name: name, geometry: geometry, primitiveXData: primXData)
            blocks.append(block)
            blockUUIDByName[name.uppercased()] = block.handle
        }
        report.decodedBlocks = blocks.count

        var modelEntities: [CADEntity] = []
        var paperEntities: [CADEntity] = []
        assemble(walk(from: header.entitiesStart), resolveBlock: { name in
            guard let blockID = blockUUIDByName[name.uppercased()],
                  let block = blocks.first(where: { $0.handle == blockID })
            else { return nil }
            return (blockID, block.localBoundingBox)
        }, standalone: true) { entity, isPaper in
            if isPaper { paperEntities.append(entity) } else { modelEntities.append(entity) }
        }

        var views: [DXFDrawingView] = [
            DXFDrawingView(name: "Model", kind: .model, entities: modelEntities)
        ]
        if !paperEntities.isEmpty {
            views.append(DXFDrawingView(name: "Layout1", kind: .sheet, entities: paperEntities))
        }
        var textStyles: [String: CADTextStyle] = [:]
        for (i, name) in tables.styleNames.enumerated() where !name.isEmpty {
            textStyles[name] = CADTextStyle(
                name: name,
                fontFile: i < tables.styleFonts.count && !tables.styleFonts[i].isEmpty
                    ? tables.styleFonts[i] : "txt")
        }
        if textStyles.isEmpty { textStyles = ["Standard": .standard] }
        var linetypePatterns: [String: [Double]] = [:]
        for (i, name) in tables.linetypeNames.enumerated() where !name.isEmpty {
            if i < tables.linetypeDashes.count, !tables.linetypeDashes[i].isEmpty {
                linetypePatterns[name] = tables.linetypeDashes[i]
            }
        }
        let result = DXFImportResult(
            layers: layers, blocks: blocks, entities: modelEntities,
            textStyles: textStyles, linetypePatterns: linetypePatterns,
            dimensionStyles: ["Standard": .default],
            views: views)
        return (result, report)
    }
}

