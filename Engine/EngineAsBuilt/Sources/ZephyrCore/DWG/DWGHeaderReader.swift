import Foundation

// =========================================================================
// MARK: - DWGHeaderReader
//
// Header-variables section (AcDb:Header) reader. Field order mirrors
// DWGHeaderWriter.writeHeader exactly (which is ported from acadrust
// header_writer.rs; MPL-2.0, see NativeDWGCodec.swift). Only the
// variables Zephyr's import pipeline consumes are retained; the rest
// are consumed to keep the stream aligned. Parsing stops after
// CEPSNTYPE — later fields (block/linetype handles, R2007+ camera
// tail) are not needed for import.
// =========================================================================

public struct DWGHeaderVars: Sendable {
    /// $PSLTSCALE (paper-space linetype scale), default on.
    public var psltscale: Bool = true
    /// $TILEMODE as written (true = show model space).
    public var showModelSpace: Bool = true
    /// $LTSCALE global linetype scale.
    public var linetypeScale: Double = 1.0
    /// $INSBASE in DWG (DXF) coordinates — caller Y-flips.
    public var insBase: Vector3 = .zero
    /// $EXTMIN/$EXTMAX in DWG (DXF) coordinates.
    public var extMin: Vector3 = .zero
    public var extMax: Vector3 = .zero
    /// Composite flags long (CELWEIGHT index in low bits; contains
    /// the plot-style-mode bit — see `pstyleMode`).
    public var flags: Int32 = 0
    /// $INSUNITS code.
    public var insertionUnits: Int16 = 0
    /// $CEPSNTYPE.
    public var cepsnType: Int16 = 0

    /// $PSTYLEMODE (1 = color-dependent .ctb, 0 = named .stb).
    /// DWG carries it as bit 0x2000 of the composite flags long
    /// (verified by ODA round-trip diff on the same base file:
    /// flags 0x281D with $PSTYLEMODE=1 vs 0x081D with 0). When the
    /// section is absent the DXF importer default (1) applies —
    /// see the builder's fallback.
    public var pstyleMode: Int {
        (flags & 0x2000) != 0 ? 1 : 0
    }

    public init() {}
}

public enum DWGHeaderReader {
    private static let startSentinel: [UInt8] = [
        0xCF, 0x7B, 0x1F, 0x23, 0xFD, 0xDE, 0x38, 0xA9,
        0x5F, 0x7C, 0x68, 0xB8, 0x4E, 0x6D, 0x33, 0x5F,
    ]

    /// Parse the AcDb:Header section. Returns nil when framing is
    /// unrecognized or the stream errors — callers fall back to
    /// defaults rather than failing the import.
    public static func read(
        sectionData: [UInt8], tier: DWGFileTier, dxfVersionRaw: String,
        maintenanceVersion: UInt8 = 0
    ) -> DWGHeaderVars? {
        guard let payload = stripFraming(
            sectionData, dxfVersionRaw: dxfVersionRaw,
            maintenanceVersion: maintenanceVersion),
              let r = makeReader(payload: payload, tier: tier, dxfVersionRaw: dxfVersionRaw)
        else { return nil }

        let r2004 = tier == .ac18 || tier == .ac21 || tier == .ac24
        let r2007 = tier == .ac21 || tier == .ac24
        var v = DWGHeaderVars()
        func bit() -> Bool { r.readBit() }
        func bs() -> Int16 { r.readBitShort() }
        func bl() -> Int32 { r.readBitLong() }
        func bd() -> Double { r.readBitDouble() }
        func tv() { _ = r.readVariableText() }
        func h() { _ = r.readHandle() }
        func d3() -> Vector3 { r.read3BitDouble() }
        func skipColor() { _ = r.readCmColor() }

        // Unknown defaults
        if dxfVersionRaw == "AC1027" || dxfVersionRaw == "AC1032" {
            _ = r.readBitLongLong() // REQUIREDVERSIONS (R2013+)
        }
        _ = bd() // 412148564080.0
        _ = bd(); _ = bd(); _ = bd()
        tv(); tv(); tv(); tv()
        _ = bl(); _ = bl()
        if !r2004 { h() } // current VX
        // Drawing mode flags
        _ = bit() // DIMASO
        _ = bit() // DIMSHO
        _ = bit() // PLINEGEN
        _ = bit() // ORTHOMODE
        _ = bit() // REGENMODE
        _ = bit() // FILLMODE
        _ = bit() // QTEXTMODE
        v.psltscale = bit() // PSLTSCALE
        _ = bit() // LIMCHECK
        if r2004 { _ = bit() } // undocumented
        _ = bit() // USRTIMER
        _ = bit() // SKPOLY
        _ = bit() // ANGDIR
        _ = bit() // SPLFRAME
        _ = bit() // MIRRTEXT
        _ = bit() // WORLDVIEW
        v.showModelSpace = bit() // TILEMODE
        _ = bit() // paper limit check
        _ = bit() // VISRETAIN
        _ = bit() // DISPSILH
        _ = bit() // PELLIPSE
        _ = bs() // PROXYGRAPHICS
        _ = bs() // TREEDEPTH
        _ = bs(); _ = bs(); _ = bs(); _ = bs()
        _ = bs() // ATTMODE
        _ = bs() // PDMODE
        if r2004 { _ = bl(); _ = bl(); _ = bl() }
        for _ in 0..<19 { _ = bs() }
        // Scale/size defaults
        v.linetypeScale = bd() // LTSCALE
        for _ in 0..<20 { _ = bd() }
        tv()
        // Dates
        _ = bl(); _ = bl(); _ = bl(); _ = bl()
        if r2004 { _ = bl(); _ = bl(); _ = bl() }
        _ = bl(); _ = bl(); _ = bl(); _ = bl()
        skipColor() // CECOLOR
        _ = r.readMainHandle() // HANDSEED (main stream)
        h() // CLAYER
        h() // TEXTSTYLE (current)
        h() // CELTYPE
        if r2007 { h() } // current material
        h() // DIMSTYLE (current)
        h() // current multiline style
        _ = bd() // PSVPSCALE
        // Paper space
        _ = d3() // PINSBASE
        _ = d3() // PEXTMIN
        _ = d3() // PEXTMAX
        _ = r.read2RawDouble(); _ = r.read2RawDouble()
        _ = bd()
        _ = d3(); _ = d3(); _ = d3()
        h() // PUCSNAME
        h(); _ = bs(); h()
        for _ in 0..<6 { _ = d3() }
        // Model space
        v.insBase = d3() // INSBASE
        v.extMin = d3() // EXTMIN
        v.extMax = d3() // EXTMAX
        _ = r.read2RawDouble(); _ = r.read2RawDouble()
        _ = bd()
        _ = d3(); _ = d3(); _ = d3()
        h() // UCSNAME
        h(); _ = bs(); h()
        for _ in 0..<6 { _ = d3() }
        tv(); tv() // DIMPOST, DIMAPOST
        // Dimension variables (header copies; consumed only)
        for _ in 0..<9 { _ = bd() }
        if r2007 {
            _ = bd(); _ = bd(); _ = bs(); skipColor()
        }
        for _ in 0..<6 { _ = bit() }
        _ = bs(); _ = bs(); _ = bs()
        if r2007 { _ = bs() } // DIMARCSYM
        for _ in 0..<8 { _ = bd() }
        _ = bd()
        _ = bit(); _ = bs(); _ = bit(); _ = bit(); _ = bit(); _ = bit()
        skipColor(); skipColor(); skipColor()
        for _ in 0..<11 { _ = bs() }
        _ = bit(); _ = bit()
        _ = bs(); _ = bs(); _ = bs(); _ = bs()
        _ = bit(); _ = bs()
        if r2007 { _ = bit() } // DIMFXLON
        if tier == .ac24 {
            _ = bit() // DIMTXTDIRECTION
            _ = bd() // DIMALTMZF
            tv() // DIMALTMZS
            _ = bd() // DIMMZF
            tv() // DIMMZS
        }
        h() // dim text style
        h(); h(); h(); h()
        if r2007 { h(); h(); h() }
        _ = bs(); _ = bs()
        // Table controls
        for _ in 0..<9 { h() }
        if !r2004 { h() } // VPENTHDR control
        h(); h(); h() // group, mline-style, named-objects dictionaries
        _ = bs(); _ = bs() // MEASUREMENT-adjacent shorts (1, 70)
        tv(); tv()
        h(); h(); h()
        if r2004 { h(); h() } // material, color dictionaries
        if r2007 {
            h() // visual style dictionary
            if dxfVersionRaw == "AC1027" || dxfVersionRaw == "AC1032" { h() }
        }
        v.flags = bl()
        v.insertionUnits = bs()
        v.cepsnType = bs()

        if r.hasError { return nil }
        return v
    }

    private static func stripFraming(
        _ data: [UInt8], dxfVersionRaw: String, maintenanceVersion: UInt8
    ) -> [UInt8]? {
        guard data.count > 16, Array(data[..<16]) == startSentinel else {
            return data.isEmpty ? nil : data
        }
        var pos = 16
        guard pos + 4 <= data.count else { return nil }
        let size = Int(data[pos]) | (Int(data[pos + 1]) << 8)
            | (Int(data[pos + 2]) << 16) | (Int(data[pos + 3]) << 24)
        pos += 4
        // Extra RL after the size, same rule as AcDb:Classes
        // (DWGClassesReader.hasSectionExtraRL).
        let probe = DWGBitReader(data: [], tier: .ac24, dxfVersionRaw: dxfVersionRaw)
        if (probe.isAtLeast("AC1024") && maintenanceVersion > 3)
            || dxfVersionRaw == "AC1032" {
            pos += 4
        }
        guard size >= 0, pos + size <= data.count else { return nil }
        return Array(data[pos..<(pos + size)])
    }

    private static func makeReader(
        payload: [UInt8], tier: DWGFileTier, dxfVersionRaw: String
    ) -> DWGMergedReader? {
        if tier == .ac21 || tier == .ac24 {
            // Three-stream merged protocol with saved total size
            // (mirrors DWGMergedWriter.mergeThreeStream with
            // savePositionForSize and readRawRecord's R2007 path).
            let temp = DWGBitReader(
                data: payload, tier: tier, dxfVersionRaw: dxfVersionRaw)
            let totalSizeBits = temp.readRawLong()
            let dataStartBits = temp.positionInBits()
            let handleStart = totalSizeBits
            let flagPosition = totalSizeBits - 1
            guard !temp.hasError,
                  handleStart > dataStartBits,
                  handleStart <= Int64(payload.count) * 8 else { return nil }
            let mainReader = DWGBitReader(
                data: payload, tier: tier, dxfVersionRaw: dxfVersionRaw)
            mainReader.setPositionInBits(dataStartBits)
            let textReader = DWGBitReader(
                data: payload, tier: tier, dxfVersionRaw: dxfVersionRaw)
            let mainDataEnd = textReader.setPositionByFlag(flagPosition)
            guard !textReader.hasError, mainDataEnd >= dataStartBits else { return nil }
            let handleReader = DWGBitReader(
                data: payload, tier: tier, dxfVersionRaw: dxfVersionRaw)
            handleReader.setPositionInBits(handleStart)
            let merged = DWGMergedReader(
                main: mainReader, text: textReader,
                handle: handleReader, dxfVersionRaw: dxfVersionRaw)
            merged.setHandleStart(handleStart)
            merged.setMainDataEnd(mainDataEnd)
            return merged
        }
        // Pre-R2007: single stream, handles inline.
        let mainReader = DWGBitReader(
            data: payload, tier: tier, dxfVersionRaw: dxfVersionRaw)
        return DWGMergedReader(
            main: mainReader, text: nil, handle: nil,
            dxfVersionRaw: dxfVersionRaw)
    }
}
