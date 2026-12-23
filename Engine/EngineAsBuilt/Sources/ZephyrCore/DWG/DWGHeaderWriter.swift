import Foundation

// =========================================================================
// MARK: - DWGHeaderWriter (AC1015)
//
// Header-variables section writer for R2000. Field order and defaults
// ported from acadrust header_writer.rs `write_header_fields` and
// HeaderVariables::default() (MPL-2.0; see NativeDWGCodec.swift).
// =========================================================================

public struct DWGHeaderWriteVars: Sendable {
    public var handseed: UInt64 = 1
    public var currentLayerHandle: UInt64 = 0
    public var currentTextStyleHandle: UInt64 = 0
    public var currentLinetypeHandle: UInt64 = 0
    public var currentDimStyleHandle: UInt64 = 0
    public var currentVXHandle: UInt64 = 0
    public var dimTextStyleHandle: UInt64 = 0
    public var blockControlHandle: UInt64 = 0
    public var layerControlHandle: UInt64 = 0
    public var styleControlHandle: UInt64 = 0
    public var linetypeControlHandle: UInt64 = 0
    public var viewControlHandle: UInt64 = 0
    public var ucsControlHandle: UInt64 = 0
    public var vportControlHandle: UInt64 = 0
    public var appidControlHandle: UInt64 = 0
    public var dimstyleControlHandle: UInt64 = 0
    public var vpentHdrControlHandle: UInt64 = 0
    public var groupDictHandle: UInt64 = 0
    public var mlineStyleDictHandle: UInt64 = 0
    public var namedObjectsHandle: UInt64 = 0
    public var paperSpaceBlockHandle: UInt64 = 0
    public var modelSpaceBlockHandle: UInt64 = 0
    public var byLayerLinetypeHandle: UInt64 = 0
    public var byBlockLinetypeHandle: UInt64 = 0
    public var continuousLinetypeHandle: UInt64 = 0
    public var extentsMin: Vector3 = Vector3(x: 1e20, y: 1e20, z: 1e20)
    public var extentsMax: Vector3 = Vector3(x: -1e20, y: -1e20, z: -1e20)
    public var insertionUnits: Int16 = 0
    public var linetypeScale: Double = 1.0
    /// $PSLTSCALE.
    public var psltscale: Bool = true
    /// $PSTYLEMODE (true = color-dependent): flags-long bit 0x2000.
    public var pstyleMode: Bool = true
    /// $TILEMODE (true = show model space).
    public var tilemodeModel: Bool = true

    public init() {}
}

/// Single-stream (pre-R2007) or three-stream (R2007+) header writer,
/// mirroring upstream `SectionWriter`.
private final class DWGHeaderStream {
    private var bit: DWGBitWriter?
    private var merged: DWGMergedWriter?

    init(tier: DWGFileTier, dxfVersionRaw: String) {
        if tier == .ac21 || tier == .ac24 {
            let m = DWGMergedWriter(tier: tier, dxfVersionRaw: dxfVersionRaw)
            m.savePositionForSize()
            merged = m
        } else {
            bit = DWGBitWriter(tier: tier, dxfVersionRaw: dxfVersionRaw)
        }
    }

    func writeBit(_ v: Bool) { bit?.writeBit(v); merged?.writeBit(v) }
    func writeByte(_ v: UInt8) { bit?.writeByte(v); merged?.writeByte(v) }
    func writeBitShort(_ v: Int16) { bit?.writeBitShort(v); merged?.writeBitShort(v) }
    func writeBitLong(_ v: Int32) { bit?.writeBitLong(v); merged?.writeBitLong(v) }
    func writeBitLongLong(_ v: Int64) { bit?.writeBitLongLong(v); merged?.writeBitLongLong(v) }
    func writeBitDouble(_ v: Double) { bit?.writeBitDouble(v); merged?.writeBitDouble(v) }
    func writeRawDouble(_ v: Double) { bit?.writeRawDouble(v); merged?.writeRawDouble(v) }
    func write2RawDouble(_ v: DWGPoint2) { bit?.write2RawDouble(v); merged?.write2RawDouble(v) }
    func write3BitDouble(_ v: Vector3) { bit?.write3BitDouble(v); merged?.write3BitDouble(v) }
    func writeVariableText(_ v: String) { bit?.writeVariableText(v); merged?.writeVariableText(v) }
    func writeCmColor(_ c: DWGColorValue) { bit?.writeCmColor(c); merged?.writeCmColor(c) }
    func writeDatetime(julianDay: Int32, milliseconds: Int32) {
        bit?.writeDatetime(julianDay: julianDay, milliseconds: milliseconds)
        merged?.writeDatetime(julianDay: julianDay, milliseconds: milliseconds)
    }
    func writeTimespan(days: Int32, milliseconds: Int32) {
        bit?.writeTimespan(days: days, milliseconds: milliseconds)
        merged?.writeTimespan(days: days, milliseconds: milliseconds)
    }
    func writeHandle(refType: DWGReferenceType, handle: UInt64) {
        bit?.writeHandle(refType: refType, handle: handle)
        merged?.writeHandle(refType: refType, handle: handle)
    }
    /// HANDSEED is a bare handle value on the main stream in both modes.
    func writeHandleUndefined(_ v: UInt64) {
        bit?.writeHandleUndefined(v)
        merged?.main.writeHandleUndefined(v)
    }
    func finish() -> [UInt8] {
        if let bit {
            bit.writeSpearShift()
            return bit.toBytes()
        }
        return merged!.merge()
    }
}

public enum DWGHeaderWriter {
    private static let startSentinel: [UInt8] = [
        0xCF, 0x7B, 0x1F, 0x23, 0xFD, 0xDE, 0x38, 0xA9,
        0x5F, 0x7C, 0x68, 0xB8, 0x4E, 0x6D, 0x33, 0x5F,
    ]
    private static let endSentinel: [UInt8] = [
        0x30, 0x84, 0xE0, 0xDC, 0x02, 0x21, 0xC7, 0x56,
        0xA0, 0x83, 0x97, 0x47, 0xB1, 0x92, 0xCC, 0xA0,
    ]

    public static func writeHeader(
        _ h: DWGHeaderWriteVars,
        tier: DWGFileTier = .ac15, dxfVersionRaw: String = "AC1015"
    ) -> [UInt8] {
        let r2004 = tier == .ac18 || tier == .ac21 || tier == .ac24
        let r2007 = tier == .ac21 || tier == .ac24
        let w = DWGHeaderStream(tier: tier, dxfVersionRaw: dxfVersionRaw)
        func hp(_ handle: UInt64) { w.writeHandle(refType: .hardPointer, handle: handle) }
        func ho(_ handle: UInt64) { w.writeHandle(refType: .hardOwnership, handle: handle) }
        let zero3 = Vector3(x: 0, y: 0, z: 0)
        let xAxis = Vector3(x: 1, y: 0, z: 0)
        let yAxis = Vector3(x: 0, y: 1, z: 0)
        let limitsMin = DWGPoint2(0, 0)
        let limitsMax = DWGPoint2(0, 0)

        // Unknown defaults
        if dxfVersionRaw == "AC1027" || dxfVersionRaw == "AC1032" {
            w.writeBitLongLong(0) // REQUIREDVERSIONS (R2013+)
        }
        w.writeBitDouble(412148564080.0)
        w.writeBitDouble(1.0); w.writeBitDouble(1.0); w.writeBitDouble(1.0)
        w.writeVariableText("m")
        w.writeVariableText(""); w.writeVariableText(""); w.writeVariableText("")
        w.writeBitLong(24); w.writeBitLong(0)
        if !r2004 { hp(h.currentVXHandle) }
        // Drawing mode flags (HeaderVariables defaults)
        w.writeBit(true)  // DIMASO
        w.writeBit(true)  // DIMSHO
        w.writeBit(false) // PLINEGEN
        w.writeBit(false) // ORTHOMODE
        w.writeBit(true)  // REGENMODE
        w.writeBit(true)  // FILLMODE
        w.writeBit(false) // QTEXTMODE
        w.writeBit(h.psltscale) // PSLTSCALE
        w.writeBit(false) // LIMCHECK
        if r2004 { w.writeBit(false) } // undocumented
        w.writeBit(true)  // USRTIMER
        w.writeBit(false) // SKPOLY
        w.writeBit(false) // ANGDIR
        w.writeBit(false) // SPLFRAME
        w.writeBit(false) // MIRRTEXT
        w.writeBit(true)  // WORLDVIEW
        w.writeBit(h.tilemodeModel) // TILEMODE (show model space)
        w.writeBit(false) // paper limit check
        w.writeBit(true)  // VISRETAIN
        w.writeBit(true)  // DISPSILH
        w.writeBit(false) // PELLIPSE
        w.writeBitShort(1) // PROXYGRAPHICS
        // Unit settings
        w.writeBitShort(3020) // TREEDEPTH
        w.writeBitShort(2); w.writeBitShort(4); w.writeBitShort(0); w.writeBitShort(0)
        w.writeBitShort(1) // ATTMODE
        w.writeBitShort(0) // PDMODE
        if r2004 {
            w.writeBitLong(0); w.writeBitLong(0); w.writeBitLong(0)
        }
        w.writeBitShort(0); w.writeBitShort(0); w.writeBitShort(0); w.writeBitShort(0); w.writeBitShort(0)
        w.writeBitShort(8); w.writeBitShort(6); w.writeBitShort(6); w.writeBitShort(6)
        w.writeBitShort(6); w.writeBitShort(6); w.writeBitShort(6); w.writeBitShort(3)
        w.writeBitShort(70); w.writeBitShort(0); w.writeBitShort(64); w.writeBitShort(4)
        w.writeBitShort(0); w.writeBitShort(50)
        // Scale/size defaults
        w.writeBitDouble(h.linetypeScale)
        w.writeBitDouble(2.5); w.writeBitDouble(0.05); w.writeBitDouble(0.1)
        // fillet radius, thickness, angle base, point display size, polyline width
        w.writeBitDouble(0); w.writeBitDouble(0); w.writeBitDouble(0)
        w.writeBitDouble(0); w.writeBitDouble(0)
        for _ in 0..<5 { w.writeBitDouble(0) }
        w.writeBitDouble(0); w.writeBitDouble(0); w.writeBitDouble(0); w.writeBitDouble(0)
        w.writeBitDouble(0.5); w.writeBitDouble(1.0); w.writeBitDouble(1.0)
        w.writeVariableText("")
        // Dates (universal create/update, zero)
        w.writeDatetime(julianDay: 0, milliseconds: 0)
        w.writeDatetime(julianDay: 0, milliseconds: 0)
        if r2004 {
            w.writeBitLong(0); w.writeBitLong(0); w.writeBitLong(0)
        }
        w.writeTimespan(days: 0, milliseconds: 0)
        w.writeTimespan(days: 0, milliseconds: 0)
        w.writeCmColor(.byLayer) // CECOLOR
        w.writeHandleUndefined(h.handseed) // HANDSEED (main stream)
        hp(h.currentLayerHandle)
        hp(h.currentTextStyleHandle)
        hp(h.currentLinetypeHandle)
        if r2007 { hp(0) } // current material
        hp(h.currentDimStyleHandle)
        hp(0) // current multiline style
        w.writeBitDouble(0) // PSVPSCALE
        // Paper space
        w.write3BitDouble(zero3)
        w.write3BitDouble(Vector3(x: 1e20, y: 1e20, z: 1e20))
        w.write3BitDouble(Vector3(x: -1e20, y: -1e20, z: -1e20))
        w.write2RawDouble(limitsMin); w.write2RawDouble(limitsMax)
        w.writeBitDouble(0)
        w.write3BitDouble(zero3); w.write3BitDouble(xAxis); w.write3BitDouble(yAxis)
        hp(0) // PUCSNAME
        hp(0); w.writeBitShort(0); hp(0)
        for _ in 0..<6 { w.write3BitDouble(zero3) }
        // Model space
        w.write3BitDouble(zero3)
        w.write3BitDouble(h.extentsMin)
        w.write3BitDouble(h.extentsMax)
        w.write2RawDouble(limitsMin); w.write2RawDouble(limitsMax)
        w.writeBitDouble(0)
        w.write3BitDouble(zero3); w.write3BitDouble(xAxis); w.write3BitDouble(yAxis)
        hp(0) // UCSNAME
        hp(0); w.writeBitShort(0); hp(0)
        for _ in 0..<6 { w.write3BitDouble(zero3) }
        w.writeVariableText(""); w.writeVariableText("")
        // Dimension variables (common)
        w.writeBitDouble(1.0); w.writeBitDouble(0.18); w.writeBitDouble(0.0625)
        w.writeBitDouble(0.38); w.writeBitDouble(0.18); w.writeBitDouble(0)
        w.writeBitDouble(0); w.writeBitDouble(0); w.writeBitDouble(0)
        if r2007 {
            w.writeBitDouble(0) // DIMFXL
            w.writeBitDouble(0) // DIMJOGANG
            w.writeBitShort(0) // DIMTFILL
            w.writeCmColor(.byBlock) // DIMTFILLCLR
        }
        // R2000+ dim flags
        w.writeBit(false); w.writeBit(false); w.writeBit(true); w.writeBit(true)
        w.writeBit(false); w.writeBit(false)
        w.writeBitShort(0); w.writeBitShort(0); w.writeBitShort(0)
        if r2007 { w.writeBitShort(0) } // DIMARCSYM
        // Dimension sizes
        w.writeBitDouble(0.18); w.writeBitDouble(0.09); w.writeBitDouble(0)
        w.writeBitDouble(25.4); w.writeBitDouble(1.0); w.writeBitDouble(0)
        w.writeBitDouble(1.0); w.writeBitDouble(0.09)
        // R2000+ dim settings
        w.writeBitDouble(0)
        w.writeBit(false); w.writeBitShort(2); w.writeBit(false)
        w.writeBit(false); w.writeBit(false); w.writeBit(false)
        // Dimension colors
        w.writeCmColor(.byBlock); w.writeCmColor(.byBlock); w.writeCmColor(.byBlock)
        // R2000+ dim units
        w.writeBitShort(0); w.writeBitShort(4); w.writeBitShort(4); w.writeBitShort(2)
        w.writeBitShort(4); w.writeBitShort(0); w.writeBitShort(0); w.writeBitShort(2)
        w.writeBitShort(46); w.writeBitShort(0); w.writeBitShort(0)
        w.writeBit(false); w.writeBit(false)
        w.writeBitShort(1); w.writeBitShort(0); w.writeBitShort(0); w.writeBitShort(0)
        w.writeBit(false); w.writeBitShort(3)
        if r2007 { w.writeBit(false) } // DIMFXLON
        if tier == .ac24 {
            w.writeBit(false) // DIMTXTDIRECTION
            w.writeBitDouble(0) // DIMALTMZF
            w.writeVariableText("") // DIMALTMZS
            w.writeBitDouble(0) // DIMMZF
            w.writeVariableText("") // DIMMZS
        }
        // R2000+ dim handles
        hp(h.dimTextStyleHandle)
        hp(0); hp(0); hp(0); hp(0)
        if r2007 {
            hp(0); hp(0); hp(0) // dim linetype handles
        }
        w.writeBitShort(-2); w.writeBitShort(-2)
        // Table controls
        ho(h.blockControlHandle); ho(h.layerControlHandle); ho(h.styleControlHandle)
        ho(h.linetypeControlHandle); ho(h.viewControlHandle); ho(h.ucsControlHandle)
        ho(h.vportControlHandle); ho(h.appidControlHandle); ho(h.dimstyleControlHandle)
        if !r2004 { ho(h.vpentHdrControlHandle) }
        // Dictionaries
        hp(h.groupDictHandle); hp(h.mlineStyleDictHandle); ho(h.namedObjectsHandle)
        // R2000+ dictionaries and flags
        w.writeBitShort(1); w.writeBitShort(70)
        w.writeVariableText(""); w.writeVariableText("")
        hp(0); hp(0); hp(0)
        if r2004 {
            hp(0) // material dictionary
            hp(0) // color dictionary
        }
        if r2007 {
            hp(0) // visual style dictionary
            if dxfVersionRaw == "AC1027" || dxfVersionRaw == "AC1032" {
                hp(0) // R2013+ unknown
            }
        }
        // flags: lw ByLayer(31) | 0x200 | 0x800 | PSTYLEMODE(0x2000)
        w.writeBitLong(Int32(10783 & ~0x2000 | (h.pstyleMode ? 0x2000 : 0)))
        w.writeBitShort(h.insertionUnits)
        w.writeBitShort(0) // CEPSNTYPE
        w.writeVariableText(""); w.writeVariableText("")
        if r2004 {
            // R2004+ extra entity settings
            for _ in 0..<8 { w.writeByte(0) }
            w.writeBitShort(0); w.writeBitShort(0)
            w.writeByte(0); w.writeByte(0)
            w.writeVariableText("")
        }
        // Block record / linetype handles
        hp(h.paperSpaceBlockHandle)
        hp(h.modelSpaceBlockHandle)
        hp(h.byLayerLinetypeHandle)
        hp(h.byBlockLinetypeHandle)
        hp(h.continuousLinetypeHandle)
        if r2007 {
            // R2007+ extended fields
            w.writeBit(false) // camera display
            w.writeBitLong(0); w.writeBitLong(0); w.writeBitDouble(0)
            w.writeBitDouble(0); w.writeBitDouble(0) // steps/sec, step size
            w.writeBitDouble(4) // 3D DWF precision
            w.writeBitDouble(50); w.writeBitDouble(0) // lens, camera height
            w.writeByte(0); w.writeByte(0) // solid history
            w.writeBitDouble(0.25); w.writeBitDouble(4) // polysolid w/h
            w.writeBitDouble(0); w.writeBitDouble(0)
            w.writeBitDouble(0); w.writeBitDouble(0)
            w.writeBitShort(0); w.writeByte(0)
            w.writeBitDouble(0); w.writeBitDouble(0); w.writeBitDouble(0)
            w.writeBitLong(0) // timezone
            w.writeByte(0); w.writeByte(0); w.writeByte(0); w.writeByte(0)
            w.writeBit(false) // real world scale
            w.writeCmColor(.byBlock) // interference color
            hp(0); hp(0); hp(0)
            w.writeByte(0) // CSHADOW
            w.writeBitDouble(0) // shadow plane
        }
        // R14+ trailing
        w.writeBitShort(-1); w.writeBitShort(-1); w.writeBitShort(-1); w.writeBitShort(-1)
        if r2004 {
            w.writeBitLong(0); w.writeBitLong(0); w.writeBit(false)
        }

        let sectionData = w.finish()
        var output = startSentinel
        var crcContent: [UInt8] = []
        crcContent.append(contentsOf: withUnsafeBytes(of: Int32(sectionData.count).littleEndian) { Array($0) })
        if dxfVersionRaw == "AC1032" {
            crcContent.append(contentsOf: [0, 0, 0, 0])
        }
        crcContent.append(contentsOf: sectionData)
        let crc = DWGChecksum.crc16(seed: DWGChecksum.crc16Seed, data: crcContent)
        output.append(contentsOf: crcContent)
        output.append(UInt8(crc & 0xFF))
        output.append(UInt8(crc >> 8))
        output.append(contentsOf: endSentinel)
        if r2004 {
            output.append(contentsOf: [UInt8](repeating: 0, count: 8))
        }
        return output
    }
}
