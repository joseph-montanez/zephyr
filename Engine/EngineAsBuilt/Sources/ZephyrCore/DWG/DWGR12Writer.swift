import Foundation

// =========================================================================
// MARK: - DWGR12Writer (AC1009 / R12)
//
// Byte-aligned pre-R13 writer, ported from acadrust io/dwg/r12
// (write_document / write_header / write_auxheader / encode_tables /
// encode_entities; MPL-2.0 — see NativeDWGCodec.swift). Input geometry
// arrives in Zephyr internal coordinates and is Y-negated back to DWG
// space, mirroring DWGFileWriter. Unsupported primitives/entities throw
// `notImplemented` instead of silently dropping content.
// =========================================================================

public enum DWGR12Writer {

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
    private static let auxheaderBegin: [UInt8] = [
        0x29, 0x8d, 0xd1, 0x49, 0xa9, 0x73, 0x1f, 0xea,
        0x99, 0xde, 0x32, 0xf9, 0x4d, 0x0a, 0xe0, 0x19]
    private static let auxheaderEnd: [UInt8] = [
        0xd6, 0x72, 0x2e, 0xb6, 0x56, 0x8c, 0xe0, 0x15,
        0x66, 0x21, 0xcd, 0x06, 0xb2, 0xf5, 0x1f, 0xe6]

    private static let tableNames = [
        "BLOCK", "LAYER", "STYLE", "LTYPE", "VIEW",
        "UCS", "VPORT", "APPID", "DIMSTYLE", "VX"]
    private static let tableIDs: [UInt16] = [1, 2, 3, 5, 6, 7, 8, 9, 10, 11]
    private static let tableOffsets = [
        0x2c, 0x36, 0x40, 0x4a, 0x54, 0x3ef, 0x500, 0x512, 0x522, 0x69f]
    private static let recordSizes: [UInt16] = [45, 41, 198, 191, 153, 109, 253, 37, 324, 43]
    private static let tableBegin: [[UInt8]] = [
        [0xdb, 0xef, 0xb3, 0xf0, 0xc7, 0x3e, 0x6d, 0xa6, 0xc9, 0xb6, 0x24, 0x5c, 0x4c, 0x6f, 0x32, 0xcb],
        [0x0e, 0xc4, 0x64, 0x6f, 0xbb, 0x1d, 0xd3, 0x8b, 0x00, 0x49, 0xc2, 0xef, 0x18, 0xea, 0x6f, 0xfb],
        [0xe2, 0x3e, 0xc1, 0x82, 0x43, 0x9f, 0x61, 0x77, 0x50, 0xab, 0xc7, 0x66, 0x96, 0x00, 0x06, 0x18],
        [0xac, 0x90, 0x1a, 0xca, 0x1c, 0xbd, 0x95, 0x15, 0x16, 0x16, 0x4c, 0x14, 0xce, 0x18, 0x88, 0xaf],
        [0xc1, 0x3c, 0xaa, 0x56, 0x68, 0xf4, 0xb4, 0x1e, 0x4b, 0x74, 0xf4, 0x08, 0x42, 0x4d, 0xbf, 0xa5],
        [0x60, 0x4a, 0xfa, 0x3d, 0x84, 0x90, 0xcc, 0x5b, 0xef, 0xe7, 0xd6, 0xa5, 0x7f, 0x1e, 0x61, 0xcd],
        [0xf6, 0xed, 0x44, 0x61, 0x2a, 0xdc, 0xe4, 0x7b, 0x4e, 0xb9, 0x2b, 0xbb, 0x66, 0x60, 0x63, 0x8d],
        [0xe1, 0x25, 0xc2, 0x50, 0x36, 0x68, 0x6c, 0x0c, 0x3b, 0xd3, 0x5d, 0x56, 0xc1, 0x79, 0x1c, 0x3a],
        [0xb4, 0x18, 0x3e, 0x42, 0xc9, 0x9f, 0xff, 0xe5, 0xb6, 0xe2, 0xcb, 0xb3, 0x75, 0xc3, 0xc3, 0xb0],
        [0xe0, 0xca, 0x36, 0x7c, 0xce, 0xe7, 0x58, 0x6f, 0x2b, 0x7d, 0x74, 0x55, 0x05, 0xf1, 0x44, 0x7f],
    ]
    private static let tableEnd: [[UInt8]] = [
        [0x24, 0x10, 0x4c, 0x0f, 0x38, 0xc1, 0x92, 0x59, 0x36, 0x49, 0xdb, 0xa3, 0xb3, 0x90, 0xcd, 0x34],
        [0xf1, 0x3b, 0x9b, 0x90, 0x44, 0xe2, 0x2c, 0x74, 0xff, 0xb6, 0x3d, 0x10, 0xe7, 0x15, 0x90, 0x04],
        [0x1d, 0xc1, 0x3e, 0x7d, 0xbc, 0x60, 0x9e, 0x88, 0xaf, 0x54, 0x38, 0x99, 0x69, 0xff, 0xf9, 0xe7],
        [0x53, 0x6f, 0xe5, 0x35, 0xe3, 0x42, 0x6a, 0xea, 0xe9, 0xe9, 0xb3, 0xeb, 0x31, 0xe7, 0x77, 0x50],
        [0x3e, 0xc3, 0x55, 0xa9, 0x97, 0x0b, 0x4b, 0xe1, 0xb4, 0x8b, 0x0b, 0xf7, 0xbd, 0xb2, 0x40, 0x5a],
        [0x9f, 0xb5, 0x05, 0xc2, 0x7b, 0x6f, 0x33, 0xa4, 0x10, 0x18, 0x29, 0x5a, 0x80, 0xe1, 0x9e, 0x32],
        [0x09, 0x12, 0xbb, 0x9e, 0xd5, 0x23, 0x1b, 0x84, 0xb1, 0x46, 0xd4, 0x44, 0x99, 0x9f, 0x9c, 0x72],
        [0x1e, 0xda, 0x3d, 0xaf, 0xc9, 0x97, 0x93, 0xf3, 0xc4, 0x2c, 0xa2, 0xa9, 0x3e, 0x86, 0xe3, 0xc5],
        [0x4b, 0xe7, 0xc1, 0xbd, 0x36, 0x60, 0x00, 0x1a, 0x49, 0x1d, 0x34, 0x4c, 0x8a, 0x3c, 0x3c, 0x4f],
        [0x1f, 0x35, 0xc9, 0x83, 0x11, 0x8a, 0x79, 0x0d, 0x48, 0x28, 0x8b, 0xaa, 0xfa, 0x0e, 0xbb, 0x80],
    ]

    private static let entitiesStart: UInt32 = 0x6cf
    private static let headerVariablesEnd = 0x6bd

    // MARK: - Byte writer

    private struct Out {
        var bytes: [UInt8] = []
        mutating func byte(_ v: UInt8) { bytes.append(v) }
        mutating func short(_ v: Int16) {
            bytes.append(UInt8(v & 0xFF)); bytes.append(UInt8((v >> 8) & 0xFF))
        }
        mutating func ushort(_ v: UInt16) {
            bytes.append(UInt8(v & 0xFF)); bytes.append(UInt8(v >> 8))
        }
        mutating func long(_ v: UInt32) {
            for i in 0..<4 { bytes.append(UInt8((v >> (8 * i)) & 0xFF)) }
        }
        mutating func double(_ v: Double) {
            var bits = v.bitPattern
            for _ in 0..<8 { bytes.append(UInt8(bits & 0xFF)); bits >>= 8 }
        }
        mutating func string(_ value: String) {
            let raw = [UInt8](value.utf8)
            ushort(UInt16(min(raw.count, 0xFFFF)))
            bytes.append(contentsOf: raw.prefix(0xFFFF))
        }
        mutating func fixedText(_ value: String, _ size: Int) {
            let raw = [UInt8](value.utf8)
            bytes.append(contentsOf: raw.prefix(size))
            if raw.count < size {
                bytes.append(contentsOf: [UInt8](repeating: 0, count: size - raw.count))
            }
        }
        mutating func point(_ p: Vector3, _ is3d: Bool) {
            double(p.x); double(p.y)
            if is3d { double(p.z) }
        }
    }

    private static func yflip(_ v: Vector3) -> Vector3 {
        Vector3(x: v.x, y: -v.y, z: v.z)
    }

    // MARK: - Record model (DWG coordinates, pre-encode)

    private enum WBody {
        case line(Vector3, Vector3)
        case point(Vector3)
        case circle(Vector3, Double)
        case arc(Vector3, Double, Double, Double)
        case solid([Vector3])
        case face([Vector3])
        // pos, value, height, rotation, styleIdx, alignH, alignV,
        // alignPoint, widthFactor, oblique (radians), generation
        case text(Vector3, String, Double, Double, Int?, Int, Int, Vector3?,
                  Double, Double, Int)
        case attrib(Vector3, String, String, Double)
        case insert(Int, Vector3, Double, Double, Double, Double)
        case polylineHeader(UInt8, Double)
        case vertex(Vector3, Double, Double, Double)
        case blockBegin(Vector3, String?)
        case blockEnd
        case seqEnd
        case dimension(Int?, Vector3, Vector3, Vector3, Vector3, Int, String, Int?, Double)
    }

    private struct WRecord {
        var kind: UInt8
        var layer: Int
        var color: Int16?
        var paper = false
        var hasAttribs = false
        var body: WBody
    }

    private static func unsupported(_ what: String) -> NativeDWGError {
        .notImplemented("Native R12 DWG write of \(what)")
    }

    // MARK: - Entity encoding

    private static func encodeRecord(
        _ rec: WRecord, tables: (layers: [String], linetypes: [String]),
        sequenceOwner: UInt32
    ) -> [UInt8] {
        var w = Out()
        var flag: UInt8 = 0
        if rec.color != nil { flag |= 1 }
        // Elevation (flag 4) only for 2D kinds with nonzero z.
        let kind = rec.kind
        let is3dKind = [1, 2, 21, 22].contains(Int(kind))
        let elevation = elevationOf(rec.body)
        if !is3dKind, elevation != 0 { flag |= 4 }
        if rec.paper { flag |= 64 }
        if kind == 19 { flag |= 128 }
        if case .insert = rec.body, rec.hasAttribs { flag |= 128 }
        let options = optionsOf(rec)

        w.byte(kind)
        w.byte(flag)
        w.short(0) // size placeholder
        w.short(Int16(rec.layer))
        w.ushort(options)
        if flag & 64 != 0 { w.byte(rec.paper ? 1 : 0) }
        if let color = rec.color { w.byte(UInt8(bitPattern: Int8(truncatingIfNeeded: color))) }
        if flag & 4 != 0 { w.double(elevation) }
        encodeGeometry(&w, rec: rec, options: options, sequenceOwner: sequenceOwner)
        let size = UInt16(w.bytes.count + 2)
        w.bytes[2] = UInt8(size & 0xFF)
        w.bytes[3] = UInt8(size >> 8)
        let crc = DWGChecksum.crc16(seed: 0xC0C1, data: w.bytes)
        w.ushort(crc)
        return w.bytes
    }

    private static func elevationOf(_ body: WBody) -> Double {
        switch body {
        case .circle(let c, _), .arc(let c, _, _, _): return c.z
        case .solid(let pts): return pts.first?.z ?? 0
        case .text(let p, _, _, _, _, _, _, _, _, _, _): return p.z
        case .attrib(let p, _, _, _): return p.z
        case .insert(_, let p, _, _, _, _): return p.z
        case .polylineHeader(_, let z): return z
        case .vertex(let p, _, _, _): return p.z
        case .blockBegin(let p, _): return p.z
        case .dimension(_, let textMid, _, _, _, _, _, _, _): return textMid.z
        default: return 0
        }
    }

    private static func optionsOf(_ rec: WRecord) -> UInt16 {
        var o: UInt16 = 0
        switch rec.body {
        case .text(_, _, _, let rot, let style, let alignH, let alignV, let alignPoint,
                   let widthFactor, let oblique, let generation):
            if rot != 0 { o |= 1 }
            if widthFactor != 1.0 { o |= 2 }
            if oblique != 0 { o |= 4 }
            if style != nil { o |= 8 }
            if generation != 0 { o |= 16 }
            if alignH != 0 { o |= 32 }
            if alignPoint != nil { o |= 64 }
            if alignV != 0 { o |= 256 }
        case .attrib:
            break
        case .insert(_, _, let xs, let ys, let zs, let rot):
            if xs != 1 { o |= 1 }
            if ys != 1 { o |= 2 }
            if rot != 0 { o |= 4 }
            if zs != 1 { o |= 8 }
        case .polylineHeader:
            o |= 1
        case .vertex(_, let bulge, let sw, let ew):
            if sw != 0 { o |= 1 }
            if ew != 0 { o |= 2 }
            if bulge != 0 { o |= 4 }
        case .blockBegin(_, let name):
            if name != nil { o |= 4 }
        case .dimension(let blockIdx, _, _, _, _, _, let text, let styleIdx, let rot):
            _ = blockIdx
            o |= 2 // dimension flag byte
            if !text.isEmpty { o |= 4 }
            o |= 8 | 16
            if rot != 0 { o |= 256 }
            if styleIdx != nil { o |= 0x8000 }
        default:
            break
        }
        return o
    }

    private static func encodeGeometry(
        _ w: inout Out, rec: WRecord, options: UInt16, sequenceOwner: UInt32
    ) {
        func bit(_ b: UInt16) -> Bool { options & b != 0 }
        switch rec.body {
        case .line(let s, let e):
            w.point(s, true); w.point(e, true)
        case .point(let p):
            w.point(p, true)
        case .circle(let c, let r):
            w.point(c, false); w.double(r)
        case .arc(let c, let r, let start, let end):
            w.point(c, false); w.double(r); w.double(start); w.double(end)
        case .solid(let pts), .face(let pts):
            let is3d = rec.kind == 22
            for p in pts.prefix(4) { w.point(p, is3d) }
        case .text(let pos, let value, let height, let rot, let styleIdx, let alignH, let alignV, let alignPoint,
                   let widthFactor, let oblique, let generation):
            w.point(pos, false)
            w.double(height)
            w.string(value)
            // Optional fields in option-bit order, as the reader walks them.
            if bit(1) { w.double(rot) }
            if bit(2) { w.double(widthFactor) }
            if bit(4) { w.double(oblique) }
            if bit(8), let styleIdx { w.byte(UInt8(truncatingIfNeeded: styleIdx)) }
            if bit(16) { w.byte(UInt8(truncatingIfNeeded: generation)) }
            if bit(32) { w.byte(UInt8(truncatingIfNeeded: alignH)) }
            if bit(64), let alignPoint { w.point(alignPoint, false) }
            if bit(256) { w.byte(UInt8(truncatingIfNeeded: alignV)) }
        case .attrib(let pos, let value, let tag, let height):
            w.point(pos, false)
            w.double(height)
            w.string(value)
            w.string(tag)
            w.byte(0)
        case .insert(let blockIdx, let point, let xs, let ys, let zs, let rot):
            w.short(Int16(blockIdx))
            w.point(point, false)
            if bit(1) { w.double(xs) }
            if bit(2) { w.double(ys) }
            if bit(4) { w.double(rot) }
            if bit(8) { w.double(zs) }
        case .polylineHeader(let flags, _):
            if bit(1) { w.byte(flags) }
        case .vertex(let point, let bulge, let sw, let ew):
            w.point(point, false)
            if bit(1) { w.double(sw) }
            if bit(2) { w.double(ew) }
            if bit(4) { w.double(bulge) }
        case .blockBegin(let base, let name):
            w.point(base, false)
            if bit(4), let name { w.string(name) }
        case .blockEnd:
            break
        case .seqEnd:
            w.long(sequenceOwner)
        case .dimension(let blockIdx, let textMid, let defPoint, let def2, let def3,
                         let subtype, let text, let styleIdx, let rot):
            w.short(Int16(blockIdx ?? 0))
            w.point(defPoint, true)
            w.point(textMid, false)
            if bit(2) { w.byte(UInt8(truncatingIfNeeded: subtype)) }
            if bit(4) { w.string(text) }
            if bit(8) { w.point(def2, true) }
            if bit(16) { w.point(def3, true) }
            if bit(256) { w.double(rot) }
            if bit(0x8000), let styleIdx { w.short(Int16(styleIdx)) }
        }
    }

    private static func encodeEntities(
        _ records: [WRecord], tables: (layers: [String], linetypes: [String]),
        baseAddress: UInt32
    ) -> [UInt8] {
        var out: [UInt8] = []
        var sequence: [UInt32] = []
        for rec in records {
            let address = baseAddress + UInt32(out.count)
            if rec.kind == 19 || (rec.kind == 14 && rec.hasAttribs) {
                sequence.append(address)
            }
            var owner: UInt32 = 0
            if case .seqEnd = rec.body { owner = sequence.popLast() ?? 0 }
            out.append(contentsOf: encodeRecord(rec, tables: tables, sequenceOwner: owner))
        }
        return out
    }

    // MARK: - Tables encoding

    private struct TableLocatorW {
        var recordSize: UInt16 = 0
        var count: UInt16 = 0
        var address: UInt32 = 0
    }

    private static func encodeRow(
        size: Int, flag: UInt8, name: String, fields: (inout Out) -> Void
    ) -> [UInt8] {
        var w = Out()
        w.byte(flag)
        w.fixedText(name, 32)
        w.short(0) // usage word
        fields(&w)
        while w.bytes.count < size - 2 { w.byte(0) }
        let crc = DWGChecksum.crc16(seed: 0xC0C1, data: w.bytes)
        w.ushort(crc)
        return w.bytes
    }

    // MARK: - Header

    private struct HeaderLayoutW {
        var entitiesStart: UInt32
        var entitiesEnd: UInt32
        var blocksStart: UInt32
        var blocksSize: UInt32
        var extrasStart: UInt32
    }

    private static func writeHeader(
        layout: HeaderLayoutW,
        locators: [TableLocatorW],
        layerIndex: Int16, styleIndex: Int16, linetypeIndex: Int16,
        extentsMin: Vector3, extentsMax: Vector3,
        handleSeed: UInt64
    ) -> [UInt8] {
        var data = [UInt8](repeating: 0, count: headerVariablesEnd)
        func putShort(_ at: Int, _ v: Int16) {
            data[at] = UInt8(v & 0xFF); data[at + 1] = UInt8((v >> 8) & 0xFF)
        }
        func putLong(_ at: Int, _ v: UInt32) {
            for i in 0..<4 { data[at + i] = UInt8((v >> (8 * i)) & 0xFF) }
        }
        // Sequential variable writer mirroring acadrust Codec.
        var pos = 0x5e
        func p3(_ v: Vector3) {
            for c in [v.x, v.y, v.z] { putDouble(c) }
        }
        func p2(_ x: Double, _ y: Double) { putDouble(x); putDouble(y) }
        func putDouble(_ v: Double) {
            var bits = v.bitPattern
            for _ in 0..<8 { data[pos] = UInt8(bits & 0xFF); bits >>= 8; pos += 1 }
        }
        func putFlag(_ v: Bool) { putShort(pos, v ? 1 : 0); pos += 2 }
        func putShortV(_ v: Int16) { putShort(pos, v); pos += 2 }
        func putByteFlag(_ v: Bool) { data[pos] = v ? 1 : 0; pos += 1 }
        func putByteShort(_ v: Int16) { data[pos] = UInt8(truncatingIfNeeded: v); pos += 1 }
        func putText(_ v: String, _ len: Int) {
            let raw = [UInt8](v.utf8).prefix(len)
            for (i, b) in raw.enumerated() { data[pos + i] = b }
            pos += len
        }
        func putTimer(_ v: Double) {
            putLong(pos, UInt32(v.rounded(.down))); pos += 4
            putLong(pos, UInt32(((v - v.rounded(.down)) * 86_400_000).rounded())); pos += 4
        }
        func skip(_ n: Int) { pos += n }

        data.replaceSubrange(0..<6, with: [UInt8]("AC1009".utf8))
        data[0x0b] = 0
        data[0x0c] = 1
        putShort(0x0d, 3)
        putShort(0x0f, 5)
        putShort(0x11, 205)
        data[0x13] = 0
        putLong(0x14, layout.entitiesStart)
        putLong(0x18, layout.entitiesEnd)
        putLong(0x1c, layout.blocksStart)
        putLong(0x20, layout.blocksSize | 0x4000_0000)
        putLong(0x24, layout.extrasStart)
        putLong(0x28, 0x8000_0000)
        for (i, loc) in locators.enumerated() {
            let at = tableOffsets[i]
            putShort(at, Int16(bitPattern: loc.recordSize))
            putShort(at + 2, Int16(bitPattern: loc.count))
            putShort(at + 4, 0)
            putLong(at + 6, loc.address)
        }

        // variables() sequence (acadrust header.rs), R12 defaults.
        p3(Vector3(x: 0, y: 0, z: 0))                    // INSBASE
        putFlag(false)                                   // PLINEGEN
        p3(extentsMin)                                   // EXTMIN
        p3(extentsMax)                                   // EXTMAX
        p2(0, 0)                                         // LIMMIN
        p2(12, 9)                                        // LIMMAX
        skip(24 + 8 + 2 + 16 + 16 + 8 + 2 + 2 + 2 + 16)  // view/snap/grid
        putFlag(false)                                   // ORTHOMODE
        putFlag(true)                                    // REGENMODE
        putFlag(true)                                    // FILLMODE
        putFlag(false)                                   // QTEXTMODE
        putShortV(2)                                     // DRAGMODE
        putDouble(1)                                     // LTSCALE
        putDouble(2.5)                                   // TEXTSIZE
        putDouble(0.05)                                  // TRACEWID
        putShortV(layerIndex)                            // CLAYER
        skip(8 + 2)
        putFlag(true)                                    // PSLTSCALE
        putShortV(3020)                                  // TREEDEPTH
        skip(2 + 8)
        putShortV(2)                                     // LUNITS
        putShortV(4)                                     // LUPREC
        skip(2 + 16)
        putDouble(0.1)                                   // SKETCHINC
        putDouble(0)                                     // FILLETRAD
        putShortV(0)                                     // AUNITS
        putShortV(0)                                     // AUPREC
        putShortV(styleIndex)                            // TEXTSTYLE
        putShortV(0)                                     // OSMODE
        putShortV(1)                                     // ATTMODE
        // MENU (split 15 + 45 at 0x1fc); sequence position is MENU_START.
        let menuBytes = [UInt8]("acad".utf8)
        for (i, b) in menuBytes.enumerated() { data[0x194 + i] = b }
        pos += 15
        putDouble(1)                                     // DIMSCALE
        putDouble(0.18)                                  // DIMASZ
        putDouble(0.0625)                                // DIMEXO
        putDouble(0.38)                                  // DIMDLI
        putDouble(0.18)                                  // DIMEXE
        putDouble(0)                                     // DIMTP
        putDouble(0)                                     // DIMTM
        putDouble(0.18)                                  // DIMTXT
        putDouble(0.09)                                  // DIMCEN
        putDouble(0)                                     // DIMTSZ
        putByteFlag(false)                               // DIMTOL
        putByteFlag(false)                               // DIMLIM
        putByteFlag(true)                                // DIMTIH
        putByteFlag(true)                                // DIMTOH
        putByteFlag(false)                               // DIMSE1
        putByteFlag(false)                               // DIMSE2
        putByteShort(0)                                  // DIMTAD
        putByteFlag(false)                               // LIMCHECK
        skip(46)
        putDouble(0)                                     // ELEVATION
        putDouble(0)                                     // THICKNESS
        skip(24 * 7 + 2)
        putFlag(false)                                   // BLIPMODE
        putByteShort(0)                                  // DIMZIN
        putDouble(0)                                     // DIMRND
        putDouble(0)                                     // DIMDLE
        putText("", 33)                                  // DIMBLK
        skip(2)
        putShortV(2)                                     // COORDS
        putShortV(256)                                   // CECOLOR (ByLayer)
        putShortV(linetypeIndex)                         // CELTYPE
        putTimer(2460000.5)                              // TDCREATE
        putTimer(2460000.5)                              // TDUPDATE
        putTimer(0)                                      // TDINDWG
        putTimer(0)                                      // TDUSRTIMER
        putFlag(true)                                    // USRTIMER
        skip(2)
        putFlag(false)                                   // SKPOLY
        skip(14)
        putDouble(0)                                     // ANGBASE
        putShortV(0)                                     // ANGDIR
        putShortV(0)                                     // PDMODE
        putDouble(0)                                     // PDSIZE
        putDouble(0)                                     // PLINEWID
        for _ in 0..<5 { putShortV(0) }                  // USERI1-5
        for _ in 0..<5 { putDouble(0) }                  // USERR1-5
        putByteFlag(false)                               // DIMALT
        putByteShort(2)                                  // DIMALTD
        putByteFlag(true)                                // DIMASO
        putByteFlag(true)                                // DIMSHO
        putText("", 16)                                  // DIMPOST
        putText("", 16)                                  // DIMAPOST
        putDouble(25.4)                                  // DIMALTF
        putDouble(1)                                     // DIMLFAC
        putShortV(8)                                     // SPLINESEGS
        putFlag(false)                                   // SPLFRAME
        putFlag(true)                                    // ATTREQ
        putFlag(true)                                    // ATTDIA
        putDouble(0)                                     // CHAMFERA
        putDouble(0)                                     // CHAMFERB
        putFlag(false)                                   // MIRRTEXT
        // pos must be 0x3ef here (UCS table locator).
        skip(10)
        putShortV(30)                                    // code page ANSI_1252 @0x3f9
        p3(Vector3(x: 0, y: 0, z: 0))                    // UCSORG
        p3(Vector3(x: 1, y: 0, z: 0))                    // UCSXDIR
        p3(Vector3(x: 0, y: 1, z: 0))                    // UCSYDIR
        skip(24)
        putDouble(50)                                    // LENSLENGTH
        putDouble(0)                                     // VIEWTWIST
        skip(8 + 8 + 2)
        putByteFlag(false)                               // DIMTOFL
        putText("", 33)                                  // DIMBLK1
        putText("", 33)                                  // DIMBLK2
        putByteFlag(false)                               // DIMSAH
        putByteFlag(false)                               // DIMTIX
        putByteFlag(false)                               // DIMSOXD
        putDouble(0)                                     // DIMTVP
        skip(33)
        putShortV(1)
        for i in 0..<8 {                                 // HANDSEED (big-endian)
            data[pos + i] = UInt8((handleSeed >> (8 * (7 - i))) & 0xFF)
        }
        pos += 8
        putShortV(6); putShortV(6); putShortV(6); putShortV(6); putShortV(6)
        // pos must be 0x500 here (VPORT table locator).
        skip(10 + 2)
        putShortV(6)                                     // SPLINETYPE
        skip(2)
        putShortV(-1)                                    // UCSNAME index
        skip(10)
        putFlag(true)                                    // WORLDVIEW
        skip(4 + 10 + 5)
        putShortV(0)                                     // DIMCLRD
        putShortV(0)                                     // DIMCLRE
        putShortV(0)                                     // DIMCLRT
        putShortV(3)                                     // SHADEDGE
        putShortV(70)                                    // SHADEDIF
        skip(2 + 2 + 32 + 128)
        putDouble(1)                                     // DIMTFAC
        p3(Vector3(x: 0, y: 0, z: 0))
        p3(Vector3(x: 1, y: 0, z: 0))
        p3(Vector3(x: 0, y: 1, z: 0))
        putShortV(-1)                                    // PUCSNAME index
        putFlag(true)                                    // TILEMODE
        putFlag(false)                                   // PLIMCHECK
        skip(2)
        p3(extentsMin)
        p3(extentsMax)
        p2(0, 0)
        p2(12, 9)
        p3(Vector3(x: 0, y: 0, z: 0))
        // pos must be 0x69f here (VX table locator).
        skip(10)
        putShortV(64)                                    // MAXACTVP
        putDouble(0.09)                                  // DIMGAP
        putDouble(0)                                     // PELEVATION
        putFlag(true)                                    // VISRETAIN (205th var)

        let checksum = DWGChecksum.crc16(seed: DWGChecksum.crc16Seed, data: data)
        var out = data
        out.append(UInt8(checksum & 0xFF))
        out.append(UInt8(checksum >> 8))
        out.append(contentsOf: entitiesBegin)
        return out
    }

    private static func writeAuxheader(
        layout: HeaderLayoutW, locators: [TableLocatorW],
        handleSeed: UInt64, address: UInt32
    ) -> [UInt8] {
        var w = Out()
        w.bytes.append(contentsOf: auxheaderBegin)
        w.ushort(16)
        w.ushort(138)
        for v in [layout.entitiesStart, layout.entitiesEnd,
                  layout.blocksStart, layout.extrasStart] {
            w.long(v)
        }
        w.ushort(1)
        for i in 0..<8 {
            w.byte(UInt8((handleSeed >> (8 * (7 - i))) & 0xFF))
        }
        w.ushort(10)
        for (i, loc) in locators.enumerated() {
            w.ushort(tableIDs[i])
            w.ushort(loc.recordSize)
            w.ushort(loc.count)
            w.long(loc.address)
        }
        w.long(address)
        let crc = DWGChecksum.crc16(
            seed: DWGChecksum.crc16Seed, data: Array(w.bytes[16...]))
        w.ushort(crc)
        w.bytes.append(contentsOf: auxheaderEnd)
        return w.bytes
    }

    // MARK: - View conversion

    public static func write(views: [DrawingView]) throws -> [UInt8] {
        guard views.first?.document != nil else {
            throw NativeDWGError.notImplemented("Native DWG write of an empty view list")
        }
        var layersByName: [String: Layer] = [:]
        var layerOrder: [String] = []
        var blocksByName: [String: CADBlock] = [:]
        var blockOrder: [String] = []
        var stylesByName: [String: CADTextStyle] = [:]
        for view in views {
            for layer in view.document.allLayers where layersByName[layer.name] == nil {
                layersByName[layer.name] = layer
                layerOrder.append(layer.name)
            }
            for block in view.document.allBlocks where block.xrefDescriptor == nil {
                let key = block.name.uppercased()
                if blocksByName[key] == nil {
                    blocksByName[key] = block
                    blockOrder.append(key)
                }
            }
            for (name, style) in view.document.textStyles where stylesByName[name] == nil {
                stylesByName[name] = style
            }
        }
        if layersByName["0"] == nil {
            layersByName["0"] = Layer(name: "0")
            layerOrder.insert("0", at: 0)
        }
        if stylesByName["Standard"] == nil { stylesByName["Standard"] = .standard }
        let sortedLayers = layerOrder.sorted()
        let layerIndexByName = Dictionary(
            uniqueKeysWithValues: sortedLayers.enumerated().map { ($0.element, $0.offset) })
        let sortedStyles = stylesByName.keys.sorted()
        let styleIndexByName = Dictionary(
            uniqueKeysWithValues: sortedStyles.enumerated().map { ($0.element, $0.offset) })
        let linetypeNames = ["Continuous"]
        let sortedBlocks = blockOrder.sorted()
        let blockIndexByKey = Dictionary(
            uniqueKeysWithValues: sortedBlocks.enumerated().map { ($0.element, $0.offset) })

        func layerIndex(for layerID: UUID) -> Int {
            let name = views.lazy.compactMap {
                $0.document.allLayers.first { $0.handle == layerID }
            }.first?.name
            return name.flatMap { layerIndexByName[$0] } ?? layerIndexByName["0"] ?? 0
        }
        func bakePoint(_ t: Transform3D, _ p: Vector3) -> Vector3 {
            let m = t.rawElements
            return Vector3(
                x: m[0] * p.x + m[1] * p.y + m[2] * p.z + m[3],
                y: m[4] * p.x + m[5] * p.y + m[6] * p.z + m[7],
                z: m[8] * p.x + m[9] * p.y + m[10] * p.z + m[11])
        }

        // Convert one CADEntity into records (DWG coords). Throws on
        // unsupported content, mirroring DWGFileWriter's honesty contract.
        func records(for entity: CADEntity) throws -> [WRecord] {
            let layer = layerIndex(for: entity.layerID)
            if entity.arrayData != nil {
                throw unsupported("array entities")
            }
            // R12 predates the LEADER entity (R13+): fall through to
            // the primitive path, which bakes the leader's rendered
            // geometry (path lines, arrowhead, content) into plain
            // R12 records — the same downgrade the DXF exporter makes
            // below AC1021. Unsupported baked prims still throw.
            if let blockID = entity.blockID {
                guard let block = views.lazy.compactMap({
                    $0.document.allBlocks.first { $0.handle == blockID }
                }).first, let blockIdx = blockIndexByKey[block.name.uppercased()] else {
                    throw unsupported("INSERT of unknown block")
                }
                let m = entity.transform.rawElements
                guard abs(m[2]) < 1e-9, abs(m[6]) < 1e-9,
                      abs(m[8]) < 1e-9, abs(m[9]) < 1e-9, m[10] > 0 else {
                    throw unsupported("INSERT with non-planar transform")
                }
                let point = Vector3(
                    x: entity.transform.position.x,
                    y: -entity.transform.position.y,
                    z: entity.transform.position.z)
                let rotation = -atan2(m[4], m[0])
                var out: [WRecord] = []
                var insert = WRecord(
                    kind: 14, layer: layer,
                    body: .insert(blockIdx, point, entity.transform.scale.x,
                                  entity.transform.scale.y, entity.transform.scale.z,
                                  rotation))
                insert.hasAttribs = !entity.attributeValues.isEmpty
                out.append(insert)
                if insert.hasAttribs {
                    for tag in entity.attributeValues.keys.sorted() {
                        out.append(WRecord(
                            kind: 16, layer: layer,
                            body: .attrib(point, entity.attributeValues[tag]?.value ?? "", tag, 2.5)))
                    }
                    out.append(WRecord(kind: 17, layer: layer, body: .seqEnd))
                }
                // Dimension entities also reference their anonymous block.
                if let dimBox = entity.dimensionMetadata {
                    let meta = dimBox.value
                    let subtype: Int
                    switch meta.type {
                    case .aligned: subtype = 1
                    case .angular: subtype = 2
                    case .diameter: subtype = 3
                    case .radius: subtype = 4
                    case .angular3Point: subtype = 5
                    case .ordinate: subtype = 6
                    default: subtype = 0
                    }
                    return [WRecord(
                        kind: 23, layer: layer,
                        body: .dimension(
                            blockIdx, yflip(meta.textMidpoint), yflip(meta.defPoint),
                            yflip(meta.defPoint2), yflip(meta.defPoint3 ?? meta.defPoint2),
                            subtype, meta.textOverride ?? "", 0, -meta.rotationAngle))]
                }
                return out
            }
            if let dimBox = entity.dimensionMetadata {
                throw unsupported("DIMENSION without anonymous block (\(dimBox.value.type))")
            }
            guard let prims = entity.localGeometry else { return [] }
            var out: [WRecord] = []
            for prim in prims {
                let t = entity.transform
                func bp(_ p: Vector3) throws -> Vector3 {
                    yflip(t == .identity ? p : bakePoint(t, p))
                }
                switch prim {
                case .point(let p, let color):
                    var r = WRecord(kind: 2, layer: layer, body: .point(try bp(p)))
                    r.color = color.map { Int16(DXFColorTable.rgbaToACI($0)) }
                    out.append(r)
                case .line(let s, let e, let color):
                    var r = WRecord(kind: 1, layer: layer, body: .line(try bp(s), try bp(e)))
                    r.color = color.map { Int16(DXFColorTable.rgbaToACI($0)) }
                    out.append(r)
                case .circle(let c, let radius, let color):
                    guard t == .identity else { throw unsupported("transformed circle") }
                    var r = WRecord(kind: 3, layer: layer, body: .circle(yflip(c), radius))
                    r.color = color.map { Int16(DXFColorTable.rgbaToACI($0)) }
                    out.append(r)
                case .arc(let c, let radius, let s, let e, let color):
                    guard t == .identity else { throw unsupported("transformed arc") }
                    var r = WRecord(kind: 8, layer: layer, body: .arc(yflip(c), radius, -e, -s))
                    r.color = color.map { Int16(DXFColorTable.rgbaToACI($0)) }
                    out.append(r)
                case .polyline(let path, let color):
                    let zs = Set(path.vertices.map { $0.position.z })
                    guard zs.count <= 1 else { throw unsupported("3D polyline") }
                    var flags: UInt8 = path.isClosed ? 1 : 0
                    if path.lineTypeGenerationEnabled { flags |= 0x80 }
                    var header = WRecord(
                        kind: 19, layer: layer,
                        body: .polylineHeader(flags, -(zs.first ?? 0)))
                    header.color = color.map { Int16(DXFColorTable.rgbaToACI($0)) }
                    out.append(header)
                    for v in path.vertices {
                        out.append(WRecord(
                            kind: 20, layer: layer,
                            body: .vertex(try bp(v.position), -v.bulge, v.startWidth, v.endWidth)))
                    }
                    out.append(WRecord(kind: 17, layer: layer, body: .seqEnd))
                case .fillPolygon(let pts, let color):
                    guard pts.count == 3 || pts.count == 4 else {
                        throw unsupported("fill polygon with \(pts.count) points")
                    }
                    var corners = try pts.map { try bp($0) }
                    if corners.count == 3 { corners.append(corners[2]) }
                    var r = WRecord(kind: 11, layer: layer, body: .solid(corners))
                    r.color = color.map { Int16(DXFColorTable.rgbaToACI($0)) }
                    out.append(r)
                case .polygon(let pts, let color):
                    guard pts.count == 3 || pts.count == 4 else {
                        throw unsupported("polygon with \(pts.count) points")
                    }
                    var corners = try pts.map { try bp($0) }
                    if corners.count == 3 { corners.append(corners[2]) }
                    var r = WRecord(kind: 22, layer: layer, body: .face(corners))
                    r.color = color.map { Int16(DXFColorTable.rgbaToACI($0)) }
                    out.append(r)
                case .rect(let origin, let size, let color):
                    var header = WRecord(
                        kind: 19, layer: layer,
                        body: .polylineHeader(1, -origin.z))
                    header.color = color.map { Int16(DXFColorTable.rgbaToACI($0)) }
                    out.append(header)
                    for corner in [
                        origin,
                        Vector3(x: origin.x + size.x, y: origin.y, z: origin.z),
                        Vector3(x: origin.x + size.x, y: origin.y + size.y, z: origin.z),
                        Vector3(x: origin.x, y: origin.y + size.y, z: origin.z),
                    ] {
                        out.append(WRecord(
                            kind: 20, layer: layer,
                            body: .vertex(try bp(corner), 0, 0, 0)))
                    }
                    out.append(WRecord(kind: 17, layer: layer, body: .seqEnd))
                case .text(let pos, let value, let height, let rotation, let style,
                           let alignH, let alignV, _, let color):
                    // Bake the entity transform (standalone texts carry
                    // placement there), like DWGFileWriter.bakeEntity.
                    let bakedPos = bakePoint(t, pos)
                    let scale = t.scale
                    let hScale = max(abs(scale.x), abs(scale.y), 1e-12)
                    let bakedRotation = rotation + atan2(t.rawElements[4], t.rawElements[0])
                    var alignPoint: Vector3?
                    if alignH == 3 || alignH == 5,
                       case .double(let fitWidth)? = entity.xdata["dxf.textFitWidth"],
                       fitWidth > 0 {
                        let second = Vector3(
                            x: pos.x + fitWidth * cos(rotation),
                            y: pos.y + fitWidth * sin(rotation), z: pos.z)
                        alignPoint = yflip(bakePoint(t, second))
                    } else if alignH != 0 || alignV != 0 {
                        alignPoint = yflip(bakedPos)
                    }
                    let widthFactor: Double = {
                        if case .double(let w)? = entity.xdata["dxf.textWidthScale"] { return w }
                        return 1.0
                    }()
                    let obliqueRad: Double = {
                        if case .double(let deg)? = entity.xdata["dxf.textOblique"] {
                            return deg * .pi / 180.0
                        }
                        return 0
                    }()
                    let generation: Int = {
                        if case .int(let g)? = entity.xdata["dxf.textGenerationFlags"] { return g }
                        return 0
                    }()
                    var r = WRecord(
                        kind: 7, layer: layer,
                        body: .text(yflip(bakedPos), value, height * hScale, -bakedRotation,
                                    style.flatMap { styleIndexByName[$0] },
                                    alignH, alignV, alignPoint,
                                    widthFactor, obliqueRad, generation))
                    r.color = color.map { Int16(DXFColorTable.rgbaToACI($0)) }
                    out.append(r)
                default:
                    throw unsupported("primitive \(prim)")
                }
            }
            return out
        }

        // Model + paper records.
        var entityRecords: [WRecord] = []
        for view in views {
            let isPaper = view.kind == .sheet
            for entity in view.document.entitiesView {
                var recs = try records(for: entity)
                for i in recs.indices { recs[i].paper = isPaper }
                entityRecords.append(contentsOf: recs)
            }
        }

        // Block section records: BLOCK, geometry, ENDBLK per block.
        var blockRecords: [WRecord] = []
        var blockOffsets: [String: UInt32] = [:]
        var blockCursor: UInt32 = 0
        let tablesMeta = (layers: sortedLayers, linetypes: linetypeNames)
        for key in sortedBlocks {
            guard let block = blocksByName[key] else { continue }
            blockOffsets[key] = blockCursor
            let begin = WRecord(
                kind: 12, layer: layerIndexByName["0"] ?? 0,
                body: .blockBegin(Vector3(x: 0, y: 0, z: 0), block.name))
            blockCursor += UInt32(encodeRecord(begin, tables: tablesMeta, sequenceOwner: 0).count)
            blockRecords.append(begin)
            for (primIndex, prim) in block.geometry.enumerated() {
                // Block geometry is stored untransformed on a synthetic entity.
                var carrier = CADEntity(
                    layerID: views.first!.document.allLayers.first?.handle ?? UUID(),
                    localGeometry: [prim])
                carrier.xdata = block.primitiveXData[primIndex] ?? [:]
                for rec in try records(for: carrier) {
                    blockCursor += UInt32(encodeRecord(rec, tables: tablesMeta, sequenceOwner: 0).count)
                    blockRecords.append(rec)
                }
            }
            let end = WRecord(kind: 13, layer: layerIndexByName["0"] ?? 0, body: .blockEnd)
            blockCursor += UInt32(encodeRecord(end, tables: tablesMeta, sequenceOwner: 0).count)
            blockRecords.append(end)
        }

        let encodedEntities = encodeEntities(
            entityRecords, tables: tablesMeta, baseAddress: entitiesStart)
        let entitiesEnd = entitiesStart + UInt32(encodedEntities.count)
        let blocksStart = entitiesEnd + 32
        let encodedBlocks = encodeEntities(
            blockRecords, tables: tablesMeta, baseAddress: blocksStart)
        let extrasStart = blocksStart + UInt32(encodedBlocks.count) + 32
        let tablesStart = extrasStart + 16

        // Tables payloads.
        func aci(_ layer: Layer) -> Int16 {
            let idx = Int16(DXFColorTable.rgbaToACI(layer.color))
            return layer.isVisible ? idx : -abs(idx)
        }
        var tablePayloads: [[UInt8]] = []
        var tableCounts: [UInt16] = []
        // BLOCK
        var blockRows: [UInt8] = []
        for key in sortedBlocks {
            blockRows.append(contentsOf: encodeRow(
                size: Int(recordSizes[0]), flag: 0, name: blocksByName[key]!.name
            ) { w in
                w.long((blockOffsets[key] ?? 0) | 0x4000_0000)
                w.short(0); w.short(0)
            })
        }
        tablePayloads.append(blockRows)
        tableCounts.append(UInt16(sortedBlocks.count))
        // LAYER
        var layerRows: [UInt8] = []
        for name in sortedLayers {
            let layer = layersByName[name]!
            var flags: UInt8 = 0
            if layer.isFrozen { flags |= 1 }
            if layer.freezeInNewViewports { flags |= 2 }
            if layer.isLocked { flags |= 4 }
            layerRows.append(contentsOf: encodeRow(
                size: Int(recordSizes[1]), flag: flags, name: name
            ) { w in
                w.short(aci(layer))
                w.short(32767)
            })
        }
        tablePayloads.append(layerRows)
        tableCounts.append(UInt16(sortedLayers.count))
        // STYLE
        var styleRows: [UInt8] = []
        for name in sortedStyles {
            let style = stylesByName[name]!
            styleRows.append(contentsOf: encodeRow(
                size: Int(recordSizes[2]), flag: 0, name: name
            ) { w in
                w.double(style.fixedHeight)
                w.double(style.widthFactor)
                w.double(style.obliqueAngle)
                w.byte(0)
                w.double(0.2)
                w.fixedText(style.fontFile.isEmpty ? "txt" : style.fontFile, 64)
                w.fixedText("", 64)
            })
        }
        tablePayloads.append(styleRows)
        tableCounts.append(UInt16(sortedStyles.count))
        // LTYPE
        var ltypeRows: [UInt8] = []
        for name in linetypeNames {
            ltypeRows.append(contentsOf: encodeRow(
                size: Int(recordSizes[3]), flag: 0, name: name
            ) { w in
                w.fixedText("", 48)
                w.byte(65)
                w.byte(0)
                w.double(0)
                for _ in 0..<12 { w.double(0) }
            })
        }
        tablePayloads.append(ltypeRows)
        tableCounts.append(UInt16(linetypeNames.count))
        // VIEW, UCS (empty)
        tablePayloads.append([]); tableCounts.append(0)
        tablePayloads.append([]); tableCounts.append(0)
        // VPORT (*ACTIVE)
        let vportRow = encodeRow(size: Int(recordSizes[6]), flag: 0, name: "*ACTIVE") { w in
            w.point(Vector3(x: 0, y: 0, z: 0), false)
            w.point(Vector3(x: 1, y: 1, z: 0), false)
            w.point(Vector3(x: 0, y: 0, z: 0), true)
            w.point(Vector3(x: 0, y: 0, z: 1), true)
            w.double(0) // twist (angle stored as radians double here)
            w.double(1)
            w.point(Vector3(x: 0, y: 0, z: 0), false)
            w.double(1); w.double(50); w.double(0); w.double(0)
            for v in [0, 100, 1, 3, 0, 0, 0, 0] as [Int16] { w.short(v) }
            w.double(0)
            w.point(Vector3(x: 0, y: 0, z: 0), false)
            w.point(Vector3(x: 0.5, y: 0.5, z: 0), false)
            w.point(Vector3(x: 0.5, y: 0.5, z: 0), false)
        }
        tablePayloads.append(vportRow)
        tableCounts.append(1)
        // APPID
        tablePayloads.append(encodeRow(size: Int(recordSizes[7]), flag: 0, name: "ACAD") { _ in })
        tableCounts.append(1)
        // DIMSTYLE (STANDARD)
        let dimDoubles: [Double] = [
            1.0, 0.18, 0.0625, 0.38, 0.18, 0, 0, 0, 0, 0.18, 0.09, 0, 25.4, 1.0, 0]
        let dimBytes: [UInt8] = [0, 0, 1, 1, 0, 0, 0, 0, 0, 2, 0, 0, 0, 0]
        let dimRow = encodeRow(size: Int(recordSizes[8]), flag: 0, name: "STANDARD") { w in
            for v in dimDoubles { w.double(v) }
            for v in dimBytes { w.byte(v) }
            for len in [16, 16, 16, 16, 66] { w.fixedText("", len) }
            w.short(0); w.short(0); w.short(0)
            w.byte(0)
            w.double(1)
            w.double(0.09)
        }
        tablePayloads.append(dimRow)
        tableCounts.append(1)
        // VX (empty)
        tablePayloads.append([]); tableCounts.append(0)

        var locators: [TableLocatorW] = []
        var tableBytes: [UInt8] = []
        var tableAddress = tablesStart
        for i in 0..<10 {
            tableBytes.append(contentsOf: tableBegin[i])
            tableAddress += 16
            locators.append(TableLocatorW(
                recordSize: recordSizes[i], count: tableCounts[i], address: tableAddress))
            tableBytes.append(contentsOf: tablePayloads[i])
            tableAddress += UInt32(tablePayloads[i].count)
            tableBytes.append(contentsOf: tableEnd[i])
            tableAddress += 16
        }
        let auxAddress = tablesStart + UInt32(tableBytes.count)

        // Extents (DWG coords) from encoded geometry bounds.
        var minV = Vector3(x: 0, y: 0, z: 0)
        var maxV = Vector3(x: 0, y: 0, z: 0)
        var firstPoint = true
        func feed(_ p: Vector3) {
            if firstPoint { minV = p; maxV = p; firstPoint = false; return }
            minV = Vector3(x: min(minV.x, p.x), y: min(minV.y, p.y), z: min(minV.z, p.z))
            maxV = Vector3(x: max(maxV.x, p.x), y: max(maxV.y, p.y), z: max(maxV.z, p.z))
        }
        for view in views {
            for entity in view.document.entitiesView {
                for prim in entity.localGeometry ?? [] {
                    switch prim {
                    case .point(let p, _): feed(yflip(p))
                    case .line(let s, let e, _): feed(yflip(s)); feed(yflip(e))
                    case .circle(let c, let r, _), .arc(let c, let r, _, _, _):
                        feed(yflip(Vector3(x: c.x - r, y: c.y - r, z: c.z)))
                        feed(yflip(Vector3(x: c.x + r, y: c.y + r, z: c.z)))
                    default: break
                    }
                }
            }
        }

        let layout = HeaderLayoutW(
            entitiesStart: entitiesStart, entitiesEnd: entitiesEnd,
            blocksStart: blocksStart, blocksSize: UInt32(encodedBlocks.count),
            extrasStart: extrasStart)
        let header = writeHeader(
            layout: layout, locators: locators,
            layerIndex: Int16(layerIndexByName["0"] ?? 0),
            styleIndex: Int16(styleIndexByName["Standard"] ?? 0),
            linetypeIndex: 32767,
            extentsMin: minV, extentsMax: maxV, handleSeed: 1)
        var out = header
        out.append(contentsOf: encodedEntities)
        out.append(contentsOf: entitiesEndSentinel())
        out.append(contentsOf: blockEntitiesBegin)
        out.append(contentsOf: encodedBlocks)
        out.append(contentsOf: blockEntitiesEnd)
        out.append(contentsOf: extraEntitiesBegin)
        out.append(contentsOf: extraEntitiesEnd)
        out.append(contentsOf: tableBytes)
        out.append(contentsOf: writeAuxheader(
            layout: layout, locators: locators, handleSeed: 1, address: auxAddress))
        return out
    }

    private static func entitiesEndSentinel() -> [UInt8] { entitiesEnd }
}
