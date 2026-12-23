import Foundation

// =========================================================================
// MARK: - DWGObjectWriter
//
// Object-record framing and common-data writers; inverse of
// DWGObjectReader. Ported from acadrust object_writer/mod.rs
// (register_object) and object_writer/common.rs, entities.rs (simple
// entities), and table writers in mod.rs (MPL-2.0; see
// NativeDWGCodec.swift for the provenance chain).
// Record format: [MS size][R2010+: MC handle_bits][merged data][CRC16]
// =========================================================================

public struct DWGEntityWriteCommon: Sendable {
    public var handle: UInt64
    public var ownerHandle: UInt64 = 0
    /// 0 = use ownerHandle, 1 = paper, 2 = model.
    public var entityMode: UInt8 = 2
    public var layerHandle: UInt64 = 0
    public var color: DWGColorValue = .byLayer
    public var transparencyRaw: Int32? = nil
    public var invisible: Bool = false
    public var linetypeScale: Double = 1.0
    public var linetypeHandle: UInt64 = 0
    public var lineWeightIndex: UInt8 = 0
    /// Extended entity data (APPID handle + string items) written
    /// in the common-data preamble; nil for most entities.
    public var extendedData: DWGExtendedData? = nil

    public init(handle: UInt64) { self.handle = handle }
}

public final class DWGObjectWriter: @unchecked Sendable {
    public let tier: DWGFileTier
    public let dxfVersionRaw: String
    public let writer: DWGMergedWriter
    public private(set) var output: [UInt8] = []
    public private(set) var handleMap: [(handle: UInt64, offset: Int)] = []
    private var registeredHandles: Set<UInt64> = []
    public var prevHandle: UInt64 = 0
    public var nextHandle: UInt64 = 0

    public init(tier: DWGFileTier, dxfVersionRaw: String) {
        self.tier = tier
        self.dxfVersionRaw = dxfVersionRaw
        self.writer = DWGMergedWriter(tier: tier, dxfVersionRaw: dxfVersionRaw)
        // R2004+: AcDbObjects stream opens with the 0x0DCA marker
        // (acadrust object_writer write_with_class_metadata).
        if writer.isAtLeast("AC1018") {
            output = [0xCA, 0x0D, 0x00, 0x00]
        }
    }

    private var r2000Plus: Bool { writer.isAtLeast("AC1015") }
    private var r2004Plus: Bool { writer.isAtLeast("AC1018") }
    var r2007Plus: Bool { writer.isAtLeast("AC1021") }
    private var r2010Plus: Bool { writer.isAtLeast("AC1024") }
    var r2013Plus: Bool { writer.isAtLeast("AC1027") }
    private var r13_14Only: Bool { tier == .ac12 }

    // MARK: - Framing

    private static func modularShortBytes(_ value: Int) -> [UInt8] {
        let w = DWGBitWriter(tier: .ac15, dxfVersionRaw: "AC1015")
        w.writeModularShort(value)
        return w.toBytes()
    }

    private static func modularCharBytes(_ value: Int) -> [UInt8] {
        let w = DWGBitWriter(tier: .ac15, dxfVersionRaw: "AC1015")
        w.writeModularChar(value)
        return w.toBytes()
    }

    public func registerObject(handle: UInt64) {
        if handle != 0, !registeredHandles.insert(handle).inserted {
            writer.reset()
            return
        }
        let data = writer.merge()
        let handleBits: Int64 = r2010Plus
            ? Int64(data.count) * 8 - writer.handleStartBits
            : 0
        let pos = output.count
        output.append(contentsOf: Self.modularShortBytes(data.count))
        if r2010Plus {
            output.append(contentsOf: Self.modularCharBytes(Int(handleBits)))
        }
        output.append(contentsOf: data)
        let crc = DWGChecksum.crc16(
            seed: DWGChecksum.crc16Seed, data: Array(output[pos...]))
        output.append(UInt8(crc & 0xFF))
        output.append(UInt8(crc >> 8))
        if handle != 0 {
            handleMap.append((handle, pos))
        }
        writer.reset()
    }

    // MARK: - Common data

    public func writeCommonData(
        typeCode: Int16, handle: UInt64, extendedData: DWGExtendedData? = nil
    ) {
        writer.writeObjectType(typeCode)
        if r2000Plus && !r2010Plus {
            writer.savePositionForSize()
        }
        writer.main.writeHandleUndefined(handle)
        if let extendedData, !extendedData.strings.isEmpty {
            let payload = Self.encodeExtendedStrings(
                extendedData.strings, r2007Plus: r2007Plus)
            writer.writeBitShort(Int16(payload.count))
            writer.main.writeHandleUndefined(extendedData.appHandle)
            writer.writeBytes(payload)
        }
        writer.writeBitShort(0) // extended-data terminator
    }

    /// Encode code-0 (string) EED items, mirroring
    /// DWGObjectReader.decodeExtendedStrings (layout verified
    /// against ODA-generated records). Pre-R2007 payloads are
    /// single-byte under codepage 30 (ANSI_1252); Zephyr's EED
    /// strings are ASCII by construction.
    static func encodeExtendedStrings(_ strings: [String], r2007Plus: Bool) -> [UInt8] {
        var out: [UInt8] = []
        for string in strings {
            out.append(0)
            if r2007Plus {
                let units = Array(string.utf16)
                out.append(UInt8(units.count & 0xFF))
                out.append(UInt8((units.count >> 8) & 0xFF))
                for unit in units {
                    out.append(UInt8(unit & 0xFF))
                    out.append(UInt8((unit >> 8) & 0xFF))
                }
            } else {
                let bytes = Array(string.utf8)
                out.append(UInt8(bytes.count & 0xFF))
                out.append(UInt8((bytes.count >> 8) & 0xFF))
                out.append(30) // ANSI_1252 codepage
                out.append(contentsOf: bytes)
            }
        }
        return out
    }

    public func writeCommonEntityData(typeCode: Int16, common c: DWGEntityWriteCommon) {
        writeCommonData(typeCode: typeCode, handle: c.handle, extendedData: c.extendedData)
        writer.writeBit(false) // has graphic data
        if r13_14Only { writer.savePositionForSize() }
        writer.main.write2Bits(c.entityMode)
        if c.entityMode == 0 {
            writer.writeHandle(refType: .softPointer, handle: c.ownerHandle)
        }
        writer.writeBitLong(0) // reactor count
        if r2004Plus {
            writer.writeBit(true) // no xdictionary
        } else {
            writer.writeHandle(refType: .hardOwnership, handle: 0)
        }
        if r2013Plus { writer.writeBit(false) } // has_ds_data

        if r13_14Only {
            writer.writeHandle(refType: .hardPointer, handle: c.layerHandle)
            if c.linetypeHandle == 0 {
                writer.writeBit(true)
            } else {
                writer.writeBit(false)
                writer.writeHandle(refType: .hardPointer, handle: c.linetypeHandle)
            }
        }
        if !r2004Plus {
            let hasLinks = prevHandle != 0 && prevHandle == c.handle &- 1
                && nextHandle != 0 && nextHandle == c.handle &+ 1
            writer.writeBit(hasLinks)
            if !hasLinks {
                writer.writeHandle(refType: .softPointer, handle: prevHandle)
                writer.writeHandle(refType: .softPointer, handle: nextHandle)
            }
        }
        if r2000Plus {
            writer.writeEnColor(c.color, transparencyRaw: c.transparencyRaw)
        } else {
            writer.writeCmColor(c.color)
        }
        writer.writeBitDouble(c.linetypeScale)
        if r13_14Only {
            writer.writeBitShort(c.invisible ? 1 : 0)
            return
        }
        writer.writeHandle(refType: .hardPointer, handle: c.layerHandle)
        if c.linetypeHandle != 0 {
            writer.main.write2Bits(0b11)
            writer.writeHandle(refType: .hardPointer, handle: c.linetypeHandle)
        } else {
            writer.main.write2Bits(0)
        }
        if r2007Plus {
            writer.main.write2Bits(0) // material flags
            writer.writeByte(0) // shadow flags
        }
        writer.main.write2Bits(0) // plotstyle flags
        if r2010Plus {
            writer.writeBit(false)
            writer.writeBit(false)
            writer.writeBit(false)
        }
        writer.writeBitShort(c.invisible ? 1 : 0)
        if r2000Plus { writer.writeByte(c.lineWeightIndex) }
    }

    public func writeCommonNonEntityData(typeCode: Int16, handle: UInt64, ownerHandle: UInt64) {
        writeCommonData(typeCode: typeCode, handle: handle)
        if r13_14Only { writer.savePositionForSize() }
        writer.writeHandle(refType: .softPointer, handle: ownerHandle)
        writer.writeBitLong(0) // reactor count
        if r2004Plus {
            writer.writeBit(true) // no xdictionary
        } else {
            writer.writeHandle(refType: .hardOwnership, handle: 0)
        }
        if r2013Plus { writer.writeBit(false) } // has_ds_data
    }

    public func writeXrefDependantBit(_ dependent: Bool = false) {
        if r2007Plus {
            writer.writeBitShort(dependent ? 0x100 : 0)
        } else {
            writer.writeBit(false)
            writer.writeBitShort(dependent ? 0x100 : 0)
            writer.writeBit(dependent)
        }
    }

    // MARK: - Tables

    public func writeTableControl(typeCode: Int16, handle: UInt64, entries: [UInt64]) {
        writeCommonNonEntityData(typeCode: typeCode, handle: handle, ownerHandle: 0)
        writer.writeBitLong(Int32(entries.count))
        for entry in entries {
            writer.writeHandle(refType: .softOwnership, handle: entry)
        }
        registerObject(handle: handle)
    }

    public func writeBlockControl(
        handle: UInt64, regular: [UInt64], modelSpace: UInt64, paperSpace: UInt64
    ) {
        writeCommonNonEntityData(
            typeCode: DWGObjectType.blockControl, handle: handle, ownerHandle: 0)
        writer.writeBitLong(Int32(regular.count))
        for entry in regular {
            writer.writeHandle(refType: .softOwnership, handle: entry)
        }
        writer.writeHandle(refType: .hardOwnership, handle: modelSpace)
        writer.writeHandle(refType: .hardOwnership, handle: paperSpace)
        registerObject(handle: handle)
    }

    public func writeDimStyleControl(handle: UInt64, entries: [UInt64]) {
        writeCommonNonEntityData(
            typeCode: DWGObjectType.dimstyleControl, handle: handle, ownerHandle: 0)
        writer.writeBitLong(Int32(entries.count))
        if r2000Plus { writer.writeByte(0) }
        for entry in entries {
            writer.writeHandle(refType: .softOwnership, handle: entry)
        }
        registerObject(handle: handle)
    }

    public func writeVPEntHdrControl(handle: UInt64, entries: [UInt64]) {
        writeCommonNonEntityData(
            typeCode: DWGObjectType.vpentHdrControl, handle: handle, ownerHandle: 0)
        writer.writeBitShort(Int16(entries.count))
        for entry in entries {
            writer.writeHandle(refType: .softOwnership, handle: entry)
        }
        registerObject(handle: handle)
    }

    public func writeLayer(
        handle: UInt64, owner: UInt64, layer: DWGLayerData
    ) {
        writeCommonNonEntityData(typeCode: DWGObjectType.layer, handle: handle, ownerHandle: owner)
        writer.writeVariableText(layer.name)
        writeXrefDependantBit()
        if r2000Plus {
            var values = Int16(layer.lineWeightIndex & 0x1F) << 5
            if layer.frozen { values |= 0b0001 }
            if layer.off { values |= 0b0010 }
            if layer.frozenInNewVP { values |= 0b0100 }
            if layer.locked { values |= 0b1000 }
            if layer.plottable { values |= 0b10000 }
            writer.writeBitShort(values)
        } else {
            writer.writeBit(layer.frozen)
            writer.writeBit(layer.off)
            writer.writeBit(layer.frozenInNewVP)
            writer.writeBit(layer.locked)
        }
        writer.writeCmColorWithNames(layer.color, colorName: nil, bookName: nil)
        writer.writeHandle(refType: .hardPointer, handle: 0) // xref block
        if r2000Plus { writer.writeHandle(refType: .hardPointer, handle: 0) } // plotstyle
        if r2007Plus { writer.writeHandle(refType: .hardPointer, handle: 0) } // material
        writer.writeHandle(refType: .hardPointer, handle: layer.linetypeHandle)
        if r2013Plus { writer.writeHandle(refType: .hardPointer, handle: 0) }
        registerObject(handle: handle)
    }

    public func writeTextStyleEntry(
        handle: UInt64, owner: UInt64, style: DWGTextStyleData
    ) {
        writeCommonNonEntityData(typeCode: DWGObjectType.style, handle: handle, ownerHandle: owner)
        writer.writeVariableText(style.name)
        writeXrefDependantBit()
        writer.writeBit(false) // shape file
        writer.writeBit(false) // vertical
        writer.writeBitDouble(style.height)
        writer.writeBitDouble(style.widthFactor)
        writer.writeBitDouble(style.obliqueAngle)
        writer.writeByte(0) // generation
        writer.writeBitDouble(style.height > 0 ? style.height : 2.5) // last height
        writer.writeVariableText(style.fontFile)
        writer.writeVariableText(style.bigFontFile)
        writer.writeHandle(refType: .hardPointer, handle: 0)
        registerObject(handle: handle)
    }

    public func writeLineTypeEntry(
        handle: UInt64, owner: UInt64, name: String, pattern: [Double] = []
    ) {
        writeCommonNonEntityData(typeCode: DWGObjectType.ltype, handle: handle, ownerHandle: owner)
        writer.writeVariableText(name)
        writeXrefDependantBit()
        writer.writeVariableText("") // description
        // Segment layout mirrors DWGTableDecoders.readLineType
        // (verified bit-exactly against ODA-generated records):
        // BD length, BS complex code, 2RD offset, BD scale,
        // BD rotation, BS shape number.
        let dashes = Array(pattern.prefix(255))
        writer.writeBitDouble(dashes.reduce(0) { $0 + abs($1) }) // pattern length
        writer.writeByte(0x41) // 'A' alignment
        writer.writeByte(UInt8(dashes.count)) // num dashes
        for dash in dashes {
            writer.writeBitDouble(dash)
            writer.writeBitShort(0) // simple segment
            writer.writeRawDouble(0) // offset x
            writer.writeRawDouble(0) // offset y
            writer.writeBitDouble(1) // scale
            writer.writeBitDouble(0) // rotation
            writer.writeBitShort(0) // shape number
            // One (text/shape) style handle per segment — ODA
            // records carry dashes+2 post-common handles total
            // (verified by handle-stream census) and ODA rejects
            // records missing them.
            writer.writeHandle(refType: .hardPointer, handle: 0)
        }
        if !r2007Plus {
            for _ in 0..<256 { writer.writeByte(0) }
        }
        writer.writeHandle(refType: .hardPointer, handle: 0)
        registerObject(handle: handle)
    }

    public func writeAppIdEntry(handle: UInt64, owner: UInt64, name: String) {
        writeCommonNonEntityData(typeCode: DWGObjectType.appid, handle: handle, ownerHandle: owner)
        writer.writeVariableText(name)
        writeXrefDependantBit()
        writer.writeByte(0)
        writer.writeHandle(refType: .hardPointer, handle: 0)
        registerObject(handle: handle)
    }

    public func writeBlockHeader(
        handle: UInt64, owner: UInt64, name: String,
        blockEntityHandle: UInt64, blockEndHandle: UInt64,
        entityHandles: [UInt64], insertHandles: [UInt64] = [],
        basePoint: Vector3 = .zero, layoutHandle: UInt64 = 0,
        hasAttributes: Bool = false
    ) {
        writeCommonNonEntityData(
            typeCode: DWGObjectType.blockHeader, handle: handle, ownerHandle: owner)
        writer.writeVariableText(name)
        writeXrefDependantBit()
        writer.writeBit(name.hasPrefix("*") && name.uppercased() != "*MODEL_SPACE"
            && !name.uppercased().hasPrefix("*PAPER_SPACE")) // anonymous
        writer.writeBit(hasAttributes)
        writer.writeBit(false) // is xref
        writer.writeBit(false) // is xref overlay
        if r2000Plus { writer.writeBit(false) } // loaded
        if r2004Plus { writer.writeBitLong(Int32(entityHandles.count)) }
        writer.write3BitDouble(basePoint)
        writer.writeVariableText("") // xref path
        if r2000Plus {
            for _ in insertHandles { writer.writeByte(1) }
            writer.writeByte(0)
            writer.writeVariableText("") // description
            writer.writeBitLong(0) // preview size
        }
        if r2007Plus {
            writer.writeBitShort(0) // units
            writer.writeBit(true) // explodable
            writer.writeByte(0) // scale uniformly
        }
        writer.writeHandle(refType: .hardPointer, handle: 0)
        writer.writeHandle(refType: .hardOwnership, handle: blockEntityHandle)
        if tier == .ac12 || tier == .ac15 {
            writer.writeHandle(
                refType: .softPointer, handle: entityHandles.first ?? 0)
            writer.writeHandle(
                refType: .softPointer, handle: entityHandles.last ?? 0)
        }
        if r2004Plus {
            for entityHandle in entityHandles {
                writer.writeHandle(refType: .hardOwnership, handle: entityHandle)
            }
        }
        writer.writeHandle(refType: .hardOwnership, handle: blockEndHandle)
        if r2000Plus {
            for insertHandle in insertHandles {
                writer.writeHandle(refType: .softPointer, handle: insertHandle)
            }
            writer.writeHandle(refType: .hardPointer, handle: layoutHandle)
        }
        registerObject(handle: handle)
    }

    // MARK: - Entities

    func entityPreamble(_ typeCode: Int16, _ c: DWGEntityWriteCommon) {
        writeCommonEntityData(typeCode: typeCode, common: c)
    }

    /// VIEWPORT entity (type 34). Field order mirrors
    /// DWGTableDecoders.readViewport (verified against ODA-generated
    /// AC1027/AC1018 records); coordinates are DXF/DWG space.
    public func writeViewport(
        common c: DWGEntityWriteCommon,
        center: Vector3, width: Double, height: Double,
        viewTarget: Vector3, viewDirection: Vector3 = Vector3(x: 0, y: 0, z: 1),
        twistAngle: Double, viewHeight: Double,
        viewCenter: DWGPoint2, frozenLayerHandles: [UInt64],
        statusFlags: Int32
    ) {
        entityPreamble(DWGObjectType.viewport, c)
        writer.write3BitDouble(center) // 10,20,30
        writer.writeBitDouble(width) // 40
        writer.writeBitDouble(height) // 41
        writer.write3BitDouble(viewTarget) // 17,27,37
        writer.write3BitDouble(viewDirection) // 16,26,36
        writer.writeBitDouble(twistAngle) // 51 (radians)
        writer.writeBitDouble(viewHeight) // 45
        writer.writeBitDouble(50) // lens length (42)
        writer.writeBitDouble(0) // front clip (43)
        writer.writeBitDouble(0) // back clip (44)
        writer.writeBitDouble(0) // snap angle (50)
        writer.write2RawDouble(viewCenter) // 12,22
        writer.write2RawDouble(DWGPoint2(0, 0)) // snap base (13,23)
        writer.write2RawDouble(DWGPoint2(0.5, 0.5)) // snap spacing (14,24)
        writer.write2RawDouble(DWGPoint2(0, 0)) // grid spacing (15,25)
        writer.writeBitShort(100) // circle sides (72)
        if r2007Plus { writer.writeBitLong(5) } // unknown (61), R2007+
        writer.writeBitLong(Int32(frozenLayerHandles.count))
        for handle in frozenLayerHandles {
            writer.writeHandle(refType: .hardPointer, handle: handle)
        }
        writer.writeBitLong(statusFlags) // 90
        // Tail: style sheet, render mode, UCS and (R2007+)
        // lighting/visual defaults. The field layout after the
        // flags was verified bit-exactly against ODA-generated
        // AC1027/AC1018 records: TV, RC render mode, two flag
        // bits, UCS origin/X/Y (3BD each), BD elevation, BS
        // ortho type, BS shade plot mode. The remaining R2007+
        // lighting bits are emitted as the exact 57-bit default
        // pattern ODA writes (Zephyr does not model non-default
        // viewport UCS/lighting), followed by the tail handle
        // slots (UCS/background/visual-style/clip placeholders).
        writer.writeVariableText("") // style sheet (1)
        writer.writeByte(0) // render mode (281)
        writer.writeBit(false) // grid/UCS flag bits (71/74 area)
        writer.writeBit(true)
        writer.write3BitDouble(Vector3(x: 0, y: 0, z: 0)) // UCS origin (110)
        writer.write3BitDouble(Vector3(x: 1, y: 0, z: 0)) // UCS X (111)
        writer.write3BitDouble(Vector3(x: 0, y: 1, z: 0)) // UCS Y (112)
        writer.writeBitDouble(0) // UCS elevation (146)
        writer.writeBitShort(0) // UCS ortho type (79)
        writer.writeBitShort(0) // shade plot mode (170)
        if r2007Plus {
            for bit in Self.viewportTailR2007Bits { writer.writeBit(bit) }
            for _ in 0..<8 {
                writer.writeHandle(refType: .hardPointer, handle: 0)
            }
        } else {
            for _ in 0..<4 {
                writer.writeHandle(refType: .hardPointer, handle: 0)
            }
        }
        registerObject(handle: c.handle)
    }

    /// Post-shade-plot tail bits (lighting/ambient defaults) of a
    /// R2007+ VIEWPORT record, copied bit-exactly from
    /// ODA-generated AC1027 records (all viewports share it).
    private static let viewportTailR2007Bits: [Bool] =
        "100000001101010000000000000000000000000001100000000000000"
            .map { $0 == "1" }

    public func writePoint(common c: DWGEntityWriteCommon, location: Vector3) {
        entityPreamble(DWGObjectType.point, c)
        writer.write3BitDouble(location)
        writer.writeBitThickness(0)
        writer.writeBitExtrusion(Vector3(x: 0, y: 0, z: 1))
        writer.writeBitDouble(0)
        registerObject(handle: c.handle)
    }

    public func writeLine(common c: DWGEntityWriteCommon, start: Vector3, end: Vector3) {
        entityPreamble(DWGObjectType.line, c)
        if tier == .ac12 {
            writer.write3BitDouble(start)
            writer.write3BitDouble(end)
        } else {
            let zAreZero = start.z == 0 && end.z == 0
            writer.writeBit(zAreZero)
            writer.writeRawDouble(start.x)
            writer.writeBitDoubleWithDefault(end.x, default: start.x)
            writer.writeRawDouble(start.y)
            writer.writeBitDoubleWithDefault(end.y, default: start.y)
            if !zAreZero {
                writer.writeRawDouble(start.z)
                writer.writeBitDoubleWithDefault(end.z, default: start.z)
            }
        }
        writer.writeBitThickness(0)
        writer.writeBitExtrusion(Vector3(x: 0, y: 0, z: 1))
        registerObject(handle: c.handle)
    }

    public func writeCircle(
        common c: DWGEntityWriteCommon, center: Vector3, radius: Double,
        normal: Vector3 = Vector3(x: 0, y: 0, z: 1)
    ) {
        entityPreamble(DWGObjectType.circle, c)
        writer.write3BitDouble(center)
        writer.writeBitDouble(radius)
        writer.writeBitThickness(0)
        writer.writeBitExtrusion(normal)
        registerObject(handle: c.handle)
    }

    public func writeArc(
        common c: DWGEntityWriteCommon, center: Vector3, radius: Double,
        normal: Vector3 = Vector3(x: 0, y: 0, z: 1),
        startAngle: Double, endAngle: Double
    ) {
        entityPreamble(DWGObjectType.arc, c)
        writer.write3BitDouble(center)
        writer.writeBitDouble(radius)
        writer.writeBitThickness(0)
        writer.writeBitExtrusion(normal)
        writer.writeBitDouble(startAngle)
        writer.writeBitDouble(endAngle)
        registerObject(handle: c.handle)
    }

    public func writeEllipse(
        common c: DWGEntityWriteCommon, center: Vector3, majorAxis: Vector3,
        normal: Vector3 = Vector3(x: 0, y: 0, z: 1),
        minorRatio: Double, startParameter: Double = 0, endParameter: Double = 2 * .pi
    ) {
        entityPreamble(DWGObjectType.ellipse, c)
        writer.write3BitDouble(center)
        writer.write3BitDouble(majorAxis)
        writer.write3BitDouble(normal)
        writer.writeBitDouble(minorRatio)
        writer.writeBitDouble(startParameter)
        writer.writeBitDouble(endParameter)
        registerObject(handle: c.handle)
    }

    public func writeSpline(
        common c: DWGEntityWriteCommon, degree: Int,
        knots: [Double], controlPoints: [Vector3], weights: [Double]?,
        closed: Bool = false
    ) {
        entityPreamble(DWGObjectType.spline, c)
        if r2013Plus {
            writer.writeBitLong(0) // flags1 (scenario 1 via knot param below)
            writer.writeBitLong(15) // knot parameterization → scenario 1
        } else {
            writer.writeBitLong(1) // scenario
        }
        writer.writeBitLong(Int32(degree))
        if r2013Plus {
            // scenario-1 body is shared below
        }
        writer.writeBit(weights != nil) // rational
        writer.writeBit(closed)
        writer.writeBit(false) // periodic
        writer.writeBitDouble(0) // knot tolerance
        writer.writeBitDouble(0) // ctrl tolerance
        writer.writeBitLong(Int32(knots.count))
        writer.writeBitLong(Int32(controlPoints.count))
        writer.writeBit(weights != nil)
        for knot in knots { writer.writeBitDouble(knot) }
        for (index, point) in controlPoints.enumerated() {
            writer.write3BitDouble(point)
            if let weights { writer.writeBitDouble(weights[index]) }
        }
        registerObject(handle: c.handle)
    }

    public func writeSolid(common c: DWGEntityWriteCommon, corners: [Vector3]) {
        entityPreamble(DWGObjectType.solid, c)
        writer.writeBitThickness(0)
        writer.writeBitDouble(corners.first?.z ?? 0)
        for corner in corners.prefix(4) {
            writer.write2RawDouble(DWGPoint2(corner.x, corner.y))
        }
        writer.writeBitExtrusion(Vector3(x: 0, y: 0, z: 1))
        registerObject(handle: c.handle)
    }

    public func writeFace3D(common c: DWGEntityWriteCommon, corners: [Vector3]) {
        entityPreamble(DWGObjectType.face3D, c)
        if tier == .ac12 {
            for corner in corners.prefix(4) { writer.write3BitDouble(corner) }
            writer.writeBitShort(0)
        } else {
            let p = Array(corners.prefix(4))
            writer.writeBit(true) // has no flags
            writer.writeBit(p.allSatisfy { $0.z == 0 })
            writer.writeRawDouble(p[0].x)
            writer.writeRawDouble(p[0].y)
            if !p.allSatisfy({ $0.z == 0 }) { writer.writeRawDouble(p[0].z) }
            writer.writeBitDoubleWithDefault(p[1].x, default: p[0].x)
            writer.writeBitDoubleWithDefault(p[1].y, default: p[0].y)
            writer.writeBitDoubleWithDefault(p[1].z, default: p[0].z)
            writer.writeBitDoubleWithDefault(p[2].x, default: p[1].x)
            writer.writeBitDoubleWithDefault(p[2].y, default: p[1].y)
            writer.writeBitDoubleWithDefault(p[2].z, default: p[1].z)
            writer.writeBitDoubleWithDefault(p[3].x, default: p[2].x)
            writer.writeBitDoubleWithDefault(p[3].y, default: p[2].y)
            writer.writeBitDoubleWithDefault(p[3].z, default: p[2].z)
        }
        registerObject(handle: c.handle)
    }

    public func writeRay(common c: DWGEntityWriteCommon, base: Vector3, direction: Vector3) {
        entityPreamble(DWGObjectType.ray, c)
        writer.write3BitDouble(base)
        writer.write3BitDouble(direction)
        registerObject(handle: c.handle)
    }

    public func writeXLine(common c: DWGEntityWriteCommon, base: Vector3, direction: Vector3) {
        entityPreamble(DWGObjectType.xline, c)
        writer.write3BitDouble(base)
        writer.write3BitDouble(direction)
        registerObject(handle: c.handle)
    }

    public func writeLWPolyline(
        common c: DWGEntityWriteCommon, polyline: CADPolyline, elevation: Double
    ) {
        entityPreamble(DWGObjectType.lwpolyline, c)
        let vertices = polyline.vertices
        let hasBulges = vertices.contains { $0.bulge != 0 }
        let hasWidths = vertices.contains { $0.startWidth != 0 || $0.endWidth != 0 }
        var flags: Int16 = polyline.isClosed ? 0x200 : 0
        if elevation != 0 { flags |= 0x8 }
        if hasBulges { flags |= 0x10 }
        if hasWidths { flags |= 0x20 }
        if polyline.lineTypeGenerationEnabled { flags |= 0x100 }
        writer.writeBitShort(flags)
        if elevation != 0 { writer.writeBitDouble(elevation) }
        writer.writeBitLong(Int32(vertices.count))
        if hasBulges { writer.writeBitLong(Int32(vertices.count)) }
        if hasWidths { writer.writeBitLong(Int32(vertices.count)) }
        if tier == .ac12 {
            for vertex in vertices {
                writer.writeRawDouble(vertex.position.x)
                writer.writeRawDouble(vertex.position.y)
            }
        } else if let first = vertices.first {
            writer.writeRawDouble(first.position.x)
            writer.writeRawDouble(first.position.y)
            for i in 1..<vertices.count {
                writer.writeBitDoubleWithDefault(
                    vertices[i].position.x, default: vertices[i - 1].position.x)
                writer.writeBitDoubleWithDefault(
                    vertices[i].position.y, default: vertices[i - 1].position.y)
            }
        }
        if hasBulges {
            for vertex in vertices { writer.writeBitDouble(vertex.bulge) }
        }
        if hasWidths {
            for vertex in vertices {
                writer.writeBitDouble(vertex.startWidth)
                writer.writeBitDouble(vertex.endWidth)
            }
        }
        registerObject(handle: c.handle)
    }

    public func writePolyline2DHeader(
        common c: DWGEntityWriteCommon, flags: Int16, elevation: Double,
        ownedCount: Int32
    ) {
        entityPreamble(DWGObjectType.polyline2D, c)
        writer.writeBitShort(flags)
        writer.writeBitShort(0) // smooth surface
        writer.writeBitDouble(0) // start width
        writer.writeBitDouble(0) // end width
        writer.writeBitThickness(0)
        writer.writeBitDouble(elevation)
        writer.writeBitExtrusion(Vector3(x: 0, y: 0, z: 1))
        if r2004Plus { writer.writeBitLong(ownedCount) }
        registerObject(handle: c.handle)
    }

    public func writeVertex2D(common c: DWGEntityWriteCommon, vertex: CADPolylineVertex) {
        entityPreamble(DWGObjectType.vertex2D, c)
        writer.writeByte(0) // flags
        writer.writeBitDouble(vertex.position.x)
        writer.writeBitDouble(vertex.position.y)
        writer.writeBitDouble(vertex.position.z)
        if vertex.startWidth == vertex.endWidth, vertex.startWidth != 0 {
            writer.writeBitDouble(-vertex.startWidth)
        } else {
            writer.writeBitDouble(vertex.startWidth)
            writer.writeBitDouble(vertex.endWidth)
        }
        writer.writeBitDouble(vertex.bulge)
        if r2010Plus { writer.writeBitLong(0) } // vertex id
        writer.writeBitDouble(0) // tangent direction
        registerObject(handle: c.handle)
    }

    public func writeSeqEnd(common c: DWGEntityWriteCommon) {
        entityPreamble(DWGObjectType.seqend, c)
        registerObject(handle: c.handle)
    }

    public func writePolyline3DHeader(common c: DWGEntityWriteCommon, closedFlag: UInt8) {
        entityPreamble(DWGObjectType.polyline3D, c)
        writer.writeByte(0) // smooth surface type
        writer.writeByte(closedFlag)
        if r2004Plus { writer.writeBitLong(0) }
        registerObject(handle: c.handle)
    }

    public func writeVertex3D(common c: DWGEntityWriteCommon, position: Vector3) {
        entityPreamble(DWGObjectType.vertex3D, c)
        writer.writeByte(0)
        writer.write3BitDouble(position)
        registerObject(handle: c.handle)
    }

    public func writeText(common c: DWGEntityWriteCommon, text: DWGTextData) {
        entityPreamble(DWGObjectType.text, c)
        writeTextBody(text)
        writer.writeHandle(refType: .hardPointer, handle: text.styleHandle)
        registerObject(handle: c.handle)
    }

    /// Main-stream TEXT fields shared by TEXT, ATTRIB, and ATTDEF
    /// (the style handle and attribute tail are written by callers).
    private func writeTextBody(_ text: DWGTextData) {
        if tier == .ac12 {
            writer.writeBitDouble(text.insertionPoint.z)
            writer.writeRawDouble(text.insertionPoint.x)
            writer.writeRawDouble(text.insertionPoint.y)
            writer.writeRawDouble(text.alignmentPoint.x)
            writer.writeRawDouble(text.alignmentPoint.y)
            writer.write3BitDouble(text.normal)
            writer.writeBitDouble(0) // thickness
            writer.writeBitDouble(text.oblique ?? 0)
            writer.writeBitDouble(text.rotation)
            writer.writeBitDouble(text.height)
            writer.writeBitDouble(text.widthFactor ?? 1)
            writer.writeVariableText(text.value)
            writer.writeBitShort(text.generationFlags)
            writer.writeBitShort(text.horizontalAlignment)
            writer.writeBitShort(text.verticalAlignment)
        } else {
            writer.writeByte(0) // data flags: all fields present
            writer.writeRawDouble(text.insertionPoint.z)
            writer.writeRawDouble(text.insertionPoint.x)
            writer.writeRawDouble(text.insertionPoint.y)
            writer.writeBitDoubleWithDefault(text.alignmentPoint.x, default: text.insertionPoint.x)
            writer.writeBitDoubleWithDefault(text.alignmentPoint.y, default: text.insertionPoint.y)
            writer.writeBitExtrusion(text.normal)
            writer.writeBitThickness(0)
            writer.writeRawDouble(text.oblique ?? 0)
            writer.writeRawDouble(text.rotation)
            writer.writeRawDouble(text.height)
            writer.writeRawDouble(text.widthFactor ?? 1)
            writer.writeVariableText(text.value)
            writer.writeBitShort(text.generationFlags)
            writer.writeBitShort(text.horizontalAlignment)
            writer.writeBitShort(text.verticalAlignment)
        }
    }

    private var r2018Plus: Bool { writer.isAtLeast("AC1032") }

    /// TEXT body + style handle + common attribute tail shared by
    /// ATTRIB and ATTDEF (port of acadrust writeCommonAttData).
    /// Values containing newlines are multiline: on R2018 the TEXT
    /// field holds the first line and the full value rides in an
    /// embedded MTEXT (att_type 2); pre-R2018 the TEXT field holds
    /// the value with \P line breaks.
    private func writeAttributeBody(
        text: DWGTextData, layerHandle: UInt64,
        tag: String, fieldLength: Int16, flags: UInt8
    ) {
        let multiline = text.value.contains("\n")
        var body = text
        if multiline {
            body.value = r2018Plus
                ? String(text.value.prefix { $0 != "\n" })
                : text.value.replacingOccurrences(of: "\n", with: "\\P")
        }
        writeTextBody(body)
        writer.writeHandle(refType: .hardPointer, handle: text.styleHandle)
        if r2010Plus { writer.writeByte(0) } // att version
        if r2018Plus {
            writer.writeByte(multiline ? 2 : 1) // att type
            if multiline {
                writeEmbeddedMText(text: text, layerHandle: layerHandle)
                writer.writeBitShort(0) // annotative data size
            }
        }
        writer.writeVariableText(tag)
        writer.writeBitShort(fieldLength)
        writer.writeByte(flags)
        if r2007Plus { writer.writeBit(false) } // lock position
    }

    /// AcDbMTextObjectEmbedded payload (port of acadrust
    /// write_embedded_attribute_mtext with fallback MTEXT derived
    /// from the attribute's own text data). R2018 only.
    private func writeEmbeddedMText(text: DWGTextData, layerHandle: UInt64) {
        let xDirection = Vector3(x: cos(text.rotation), y: sin(text.rotation), z: 0)
        // Common entity data starting at Entmode.
        writer.main.write2Bits(0)
        writer.writeHandle(refType: .softPointer, handle: 0)
        writer.writeBitLong(0) // reactors
        writer.writeBit(true) // no xdictionary
        writer.writeBit(false) // has_ds_data
        writer.writeEnColor(.byLayer, transparencyRaw: nil)
        writer.writeBitDouble(1.0) // linetype scale
        writer.writeHandle(refType: .hardPointer, handle: layerHandle)
        writer.main.write2Bits(0) // linetype flags
        writer.main.write2Bits(0) // material flags
        writer.writeByte(0) // shadow flags
        writer.main.write2Bits(0) // plotstyle flags
        writer.writeBit(false)
        writer.writeBit(false)
        writer.writeBit(false)
        writer.writeBitShort(0) // invisible
        writer.writeByte(29) // lineweight ByLayer
        // MTEXT body (R2018 form).
        writer.write3BitDouble(text.insertionPoint)
        writer.write3BitDouble(Vector3(x: 0, y: 0, z: 1)) // normal
        writer.write3BitDouble(xDirection)
        writer.writeBitDouble(0) // rectangle width
        writer.writeBitDouble(0) // rectangle height
        writer.writeBitDouble(text.height)
        writer.writeBitShort(1) // attachment point
        writer.writeBitShort(1) // drawing direction
        writer.writeBitDouble(0) // extents width
        writer.writeBitDouble(0) // extents height
        writer.writeVariableText(
            text.value.replacingOccurrences(of: "\n", with: "\\P"))
        writer.writeHandle(refType: .hardPointer, handle: text.styleHandle)
        writer.writeBitShort(0) // line spacing style
        writer.writeBitDouble(1) // line spacing factor
        writer.writeBit(false) // unknown bit
        writer.writeBitLong(0) // background flags
        writer.writeBit(true) // is_not_annotative
        writer.writeBitShort(4) // annotative version
        writer.writeBit(true) // default flag
        writer.writeHandle(refType: .hardPointer, handle: 0)
        writer.writeBitLong(1) // attachment point
        writer.write3BitDouble(xDirection)
        writer.write3BitDouble(text.insertionPoint)
        writer.writeBitDouble(0) // rectangle width
        writer.writeBitDouble(0) // rectangle height
        writer.writeBitDouble(0) // extents width
        writer.writeBitDouble(0) // extents height
        writer.writeBitShort(0) // column type: none
    }

    /// ATTRIB owned by an INSERT (common.ownerHandle = insert handle).
    public func writeAttrib(common c: DWGEntityWriteCommon, data: DWGAttribData) {
        entityPreamble(DWGObjectType.attrib, c)
        writeAttributeBody(
            text: data.text, layerHandle: c.layerHandle,
            tag: data.tag, fieldLength: data.fieldLength, flags: data.flags)
        registerObject(handle: c.handle)
    }

    /// ATTDEF owned by a block header.
    public func writeAttDef(common c: DWGEntityWriteCommon, data: DWGAttDefData) {
        entityPreamble(DWGObjectType.attdef, c)
        writeAttributeBody(
            text: data.text, layerHandle: c.layerHandle,
            tag: data.tag, fieldLength: data.fieldLength, flags: data.flags)
        if r2010Plus { writer.writeByte(0) } // attdef version
        writer.writeVariableText(data.prompt)
        registerObject(handle: c.handle)
    }

    public func writeMText(common c: DWGEntityWriteCommon, mtext: DWGMTextData) {
        entityPreamble(DWGObjectType.mtext, c)
        writer.write3BitDouble(mtext.insertionPoint)
        writer.write3BitDouble(Vector3(x: 0, y: 0, z: 1)) // normal
        writer.write3BitDouble(mtext.xDirection)
        writer.writeBitDouble(mtext.rectangleWidth)
        if writer.isAtLeast("AC1021") { writer.writeBitDouble(0) } // rect height
        writer.writeBitDouble(mtext.height)
        writer.writeBitShort(mtext.attachmentPoint)
        writer.writeBitShort(mtext.drawingDirection)
        writer.writeBitDouble(0) // extents height
        writer.writeBitDouble(0) // extents width
        writer.writeVariableText(mtext.value)
        writer.writeHandle(refType: .hardPointer, handle: mtext.styleHandle)
        if writer.isAtLeast("AC1015") {
            writer.writeBitShort(mtext.lineSpacingStyle)
            writer.writeBitDouble(mtext.lineSpacingFactor)
            writer.writeBit(false) // unknown bit
        }
        if writer.isAtLeast("AC1018") {
            writer.writeBitLong(0) // background flags
        }
        if writer.isAtLeast("AC1032") {
            writer.writeBit(false) // not annotative
        }
        registerObject(handle: c.handle)
    }

    // MARK: - Dimensions / hatch

    private func writeDimensionCommon(_ data: DWGDimensionData) {
        if writer.isAtLeast("AC1024") { writer.writeByte(0) } // version
        writer.write3BitDouble(Vector3(x: 0, y: 0, z: 1)) // normal
        writer.write2RawDouble(DWGPoint2(data.textMiddlePoint.x, data.textMiddlePoint.y))
        writer.writeBitDouble(data.textMiddlePoint.z)
        writer.writeByte(data.flagsByte)
        writer.writeVariableText(data.text)
        writer.writeBitDouble(data.textRotation)
        writer.writeBitDouble(0) // horizontal direction
        writer.write3BitDouble(Vector3(x: 1, y: 1, z: 1)) // insertion scale
        writer.writeBitDouble(0) // insertion rotation
        if writer.isAtLeast("AC1015") {
            writer.writeBitShort(0)
            writer.writeBitShort(0)
            writer.writeBitDouble(0)
            writer.writeBitDouble(data.actualMeasurement)
        }
        if writer.isAtLeast("AC1021") {
            writer.writeBit(false)
            writer.writeBit(false)
            writer.writeBit(false)
        }
        writer.write2RawDouble(DWGPoint2(data.textMiddlePoint.x, data.textMiddlePoint.y))
        writer.writeHandle(refType: .hardPointer, handle: data.dimstyleHandle)
        writer.writeHandle(refType: .hardPointer, handle: data.blockHandle)
    }

    public func writeDimension(
        common c: DWGEntityWriteCommon, typeCode: Int16, data: DWGDimensionData
    ) {
        entityPreamble(typeCode, c)
        writeDimensionCommon(data)
        switch typeCode {
        case 21:
            writer.write3BitDouble(data.first)
            writer.write3BitDouble(data.second)
            writer.write3BitDouble(data.definition)
            writer.writeBitDouble(data.extLineRotation)
            writer.writeBitDouble(data.rotation)
        case 22:
            writer.write3BitDouble(data.first)
            writer.write3BitDouble(data.second)
            writer.write3BitDouble(data.definition)
            writer.writeBitDouble(data.extLineRotation)
        case 25, 26:
            writer.write3BitDouble(data.vertex)
            writer.write3BitDouble(data.definition)
            writer.writeBitDouble(data.leaderLength)
        case 24:
            writer.write2RawDouble(DWGPoint2(data.arcPoint.x, data.arcPoint.y))
            writer.write3BitDouble(data.first)
            writer.write3BitDouble(data.second)
            writer.write3BitDouble(data.vertex)
            writer.write3BitDouble(data.definition)
        case 23:
            writer.write3BitDouble(data.definition)
            writer.write3BitDouble(data.first)
            writer.write3BitDouble(data.second)
            writer.write3BitDouble(data.vertex)
        case 20:
            writer.write3BitDouble(data.definition)
            writer.write3BitDouble(data.first)
            writer.write3BitDouble(data.second)
            writer.writeByte(data.isOrdinateX ? 1 : 0)
        default:
            break
        }
        registerObject(handle: c.handle)
    }

    /// Legacy LEADER (DWG coordinates), port of acadrust write_leader.
    public func writeLeader(common c: DWGEntityWriteCommon, leader: DWGEntityDecoders.DWGLeaderData) {
        entityPreamble(DWGObjectType.leader, c)
        writer.writeBit(false) // unknown bit
        writer.writeBitShort(leader.annotationType)
        writer.writeBitShort(leader.pathType)
        writer.writeBitLong(Int32(leader.vertices.count))
        for vertex in leader.vertices {
            writer.write3BitDouble(vertex)
        }
        let origin = leader.origin == .zero
            ? (leader.vertices.first ?? .zero) : leader.origin
        writer.write3BitDouble(origin)
        writer.write3BitDouble(Vector3(x: 0, y: 0, z: 1)) // normal
        writer.write3BitDouble(leader.horizontalDirection)
        writer.write3BitDouble(Vector3(x: 0, y: 0, z: 0)) // block offset
        if writer.isAtLeast("AC1014") {
            writer.write3BitDouble(Vector3(x: 0, y: 0, z: 0)) // annotation offset
        }
        if r13_14Only {
            writer.writeBitDouble(0) // dimgap
        }
        if !r2010Plus {
            writer.writeBitDouble(leader.textHeight)
            writer.writeBitDouble(leader.textWidth)
        }
        writer.writeBit(leader.hooklineOnXDir)
        writer.writeBit(leader.arrowheadOn)
        writer.writeBitShort(0) // arrowhead type / unknown short
        // Trailing bits stay zero: DXF 75 (hookline) is derived from
        // annotation type + last-segment angle on read, never stored.
        if r13_14Only {
            writer.writeBitDouble(0) // dimasz
            writer.writeBit(false)
            writer.writeBit(false)
            writer.writeBitShort(0)
            writer.writeBitShort(0) // byblock color
            writer.writeBit(false)
            writer.writeBit(false)
        } else {
            writer.writeBit(false)
            writer.writeBit(false)
        }
        writer.writeHandle(refType: .hardPointer, handle: leader.annotationHandle)
        writer.writeHandle(refType: .hardPointer, handle: leader.dimstyleHandle)
        registerObject(handle: c.handle)
    }

    /// MULTILEADER class entity (DWG coordinates), inverse of
    /// DWGEntityDecoders.readMultiLeader; port of acadrust
    /// write_multileader. Type code is the MULTILEADER class number
    /// from the Classes section (513 in the standard list).
    public func writeMultiLeader(
        common c: DWGEntityWriteCommon,
        leader d: DWGEntityDecoders.DWGMultiLeaderData,
        typeCode: Int16 = 513,
        byBlockLinetypeHandle: UInt64 = 0
    ) {
        entityPreamble(typeCode, c)
        if r2010Plus { writer.writeBitShort(2) } // dwg version

        // Annotation context.
        writer.writeBitLong(Int32(d.roots.count))
        for root in d.roots {
            writer.writeBit(true) // content valid
            writer.writeBit(true) // unknown (ODA writes true)
            writer.write3BitDouble(root.connectionPoint)
            writer.write3BitDouble(root.direction)
            writer.writeBitLong(0) // break point pairs
            writer.writeBitLong(root.leaderIndex)
            writer.writeBitDouble(root.landingDistance)
            writer.writeBitLong(Int32(root.lines.count))
            for line in root.lines {
                writer.writeBitLong(Int32(line.points.count))
                for point in line.points { writer.write3BitDouble(point) }
                writer.writeBitLong(0) // break infos
                writer.writeBitLong(line.index)
                if r2010Plus {
                    writer.writeBitShort(line.pathType == 0 ? d.pathType : line.pathType)
                    writer.writeCmColor(.byBlock)
                    writer.writeHandle(refType: .hardPointer, handle: 0)
                    writer.writeBitLong(-2) // lineweight ByBlock
                    writer.writeBitDouble(line.arrowheadSize)
                    writer.writeHandle(refType: .hardPointer, handle: line.arrowheadHandle)
                    writer.writeBitLong(0) // override flags
                }
            }
            if r2010Plus { writer.writeBitShort(d.textAttachmentDirection) }
        }
        writer.writeBitDouble(d.contextScaleFactor)
        writer.write3BitDouble(d.contentBasePoint)
        writer.writeBitDouble(d.contextTextHeight)
        writer.writeBitDouble(d.contextArrowheadSize)
        writer.writeBitDouble(d.landingGap)
        writer.writeBitShort(d.contextLeftAttachment)
        writer.writeBitShort(d.contextRightAttachment)
        writer.writeBitShort(d.contextTextAlignment)
        writer.writeBitShort(0) // block connection type
        writer.writeBit(d.hasText)
        if d.hasText {
            writer.writeVariableText(d.text)
            writer.write3BitDouble(Vector3(x: 0, y: 0, z: 1)) // text normal
            writer.writeHandle(refType: .hardPointer, handle: d.contextTextStyleHandle)
            writer.write3BitDouble(d.textLocation)
            writer.write3BitDouble(d.textDirection)
            writer.writeBitDouble(d.textRotation)
            writer.writeBitDouble(d.textWidth)
            writer.writeBitDouble(0) // boundary height
            writer.writeBitDouble(1) // line spacing factor
            writer.writeBitShort(1) // line spacing style: at least
            writer.writeCmColor(.byBlock)
            writer.writeBitShort(d.contextTextAttachmentPoint)
            writer.writeBitShort(d.textFlowDirection)
            writer.writeCmColor(.byLayer) // background fill color
            writer.writeBitDouble(1.5) // background scale factor
            writer.writeBitLong(0) // background transparency
            writer.writeBit(false) // background fill enabled
            writer.writeBit(false) // background mask fill
            writer.writeBitShort(0) // column type
            writer.writeBit(false) // text height automatic
            writer.writeBitDouble(0) // column width
            writer.writeBitDouble(0) // column gutter
            writer.writeBit(false) // column flow reversed
            writer.writeBitLong(0) // column sizes
            writer.writeBit(false) // word break
            writer.writeBit(false) // unknown text bit
        } else {
            writer.writeBit(d.hasBlock)
            if d.hasBlock {
                writer.writeHandle(refType: .softPointer, handle: d.contextBlockHandle)
                writer.write3BitDouble(Vector3(x: 0, y: 0, z: 1)) // block normal
                writer.write3BitDouble(d.blockLocation)
                writer.write3BitDouble(d.contextBlockScale)
                writer.writeBitDouble(d.contextBlockRotation)
                writer.writeCmColor(.byBlock)
                // Transform matrix: translate(location) * rotate * scale.
                let cs = cos(d.contextBlockRotation)
                let sn = sin(d.contextBlockRotation)
                let sx = d.contextBlockScale.x
                let sy = d.contextBlockScale.y
                let sz = d.contextBlockScale.z
                let m: [Double] = [
                    cs * sx, -sn * sy, 0, d.blockLocation.x,
                    sn * sx, cs * sy, 0, d.blockLocation.y,
                    0, 0, sz, d.blockLocation.z,
                    0, 0, 0, 1,
                ]
                for v in m { writer.writeBitDouble(v) }
            }
        }
        writer.write3BitDouble(d.basePoint)
        writer.write3BitDouble(d.baseDirection)
        writer.write3BitDouble(Vector3(x: 0, y: 1, z: 0)) // base vertical
        writer.writeBit(false) // normal reversed
        if r2010Plus {
            writer.writeBitShort(d.contextTopAttachment)
            writer.writeBitShort(d.contextBottomAttachment)
        }

        // Common data.
        writer.writeHandle(refType: .hardPointer, handle: d.styleHandle)
        writer.writeBitLong(0) // property override flags
        writer.writeBitShort(d.pathType)
        writer.writeCmColor(.byBlock)
        writer.writeHandle(refType: .hardPointer, handle: byBlockLinetypeHandle)
        writer.writeBitLong(-2) // lineweight ByBlock
        writer.writeBit(d.enableLanding)
        writer.writeBit(d.enableDogleg)
        writer.writeBitDouble(d.doglegLength)
        writer.writeHandle(refType: .hardPointer, handle: d.arrowheadHandle)
        writer.writeBitDouble(d.arrowheadSize)
        writer.writeBitShort(d.contentType)
        writer.writeHandle(refType: .hardPointer, handle: d.textStyleHandle)
        writer.writeBitShort(d.leftAttachment)
        writer.writeBitShort(d.rightAttachment)
        writer.writeBitShort(d.textAngleType)
        writer.writeBitShort(d.textAlignment)
        writer.writeCmColor(.byBlock)
        writer.writeBit(d.textFrame)
        writer.writeHandle(refType: .hardPointer, handle: d.blockContentHandle)
        writer.writeCmColor(.byBlock)
        writer.write3BitDouble(d.blockScale)
        writer.writeBitDouble(d.blockRotation)
        writer.writeBitShort(0) // block connection type
        writer.writeBit(false) // enable annotation scale
        if !r2010Plus {
            writer.writeBitLong(0) // arrowhead overrides
        }
        writer.writeBitLong(Int32(d.blockAttributes.count))
        for ba in d.blockAttributes {
            writer.writeHandle(refType: .hardPointer, handle: ba.definitionHandle)
            writer.writeVariableText(ba.text)
            writer.writeBitShort(ba.index)
            writer.writeBitDouble(ba.width)
        }
        writer.writeBit(d.textDirectionNegative)
        writer.writeBitShort(0) // text align in IPE
        writer.writeBitShort(d.textAttachmentPoint)
        writer.writeBitDouble(d.scaleFactor)
        if r2010Plus {
            writer.writeBitShort(d.textAttachmentDirection)
            writer.writeBitShort(d.bottomAttachment)
            writer.writeBitShort(d.topAttachment)
        }
        if r2013Plus { writer.writeBit(d.extendLeaderToText) }
        registerObject(handle: c.handle)
    }

    /// Hatch with polyline boundary paths (DWG coordinates).
    public func writeHatch(common c: DWGEntityWriteCommon, hatch: DWGHatchData) {
        entityPreamble(DWGObjectType.hatch, c)
        if r2004Plus {
            writer.writeBitLong(0) // gradient flag (not 3 = no gradient block)
            writer.writeBitLong(0)
            writer.writeBitDouble(0)
            writer.writeBitDouble(0)
            writer.writeBitLong(0)
            writer.writeBitDouble(0)
            writer.writeBitLong(0) // gradient color count
            writer.writeVariableText("")
        }
        writer.writeBitDouble(hatch.loops.first?.vertices.first?.position.z ?? 0)
        writer.write3BitDouble(Vector3(x: 0, y: 0, z: 1)) // normal
        writer.writeVariableText(hatch.isSolid ? "SOLID" : hatch.patternName)
        writer.writeBit(hatch.isSolid)
        writer.writeBit(false) // associative
        writer.writeBitLong(Int32(hatch.loops.count))
        var hasDerived = false
        for loop in hatch.loops {
            writer.writeBitLong(2 | 1) // polyline + external
            writer.writeBit(loop.vertices.contains { $0.bulge != 0 })
            writer.writeBit(loop.isClosed)
            writer.writeBitLong(Int32(loop.vertices.count))
            let hasBulge = loop.vertices.contains { $0.bulge != 0 }
            for vertex in loop.vertices {
                writer.write2RawDouble(DWGPoint2(vertex.position.x, vertex.position.y))
                if hasBulge { writer.writeBitDouble(vertex.bulge) }
            }
            writer.writeBitLong(0) // boundary handles
        }
        _ = hasDerived
        writer.writeBitShort(0) // style
        writer.writeBitShort(1) // pattern type (predefined)
        if !hatch.isSolid {
            writer.writeBitDouble(hatch.patternAngle)
            writer.writeBitDouble(hatch.patternScale)
            writer.writeBit(false) // double
            writer.writeBitShort(Int16(clamping: hatch.patternLines.count))
            for line in hatch.patternLines {
                // Stored DXF-style (degrees); DWG writes radians.
                writer.writeBitDouble(line.angle * .pi / 180.0)
                writer.write2BitDouble(DWGPoint2(line.base.x, line.base.y))
                writer.write2BitDouble(DWGPoint2(line.offset.x, line.offset.y))
                writer.writeBitShort(Int16(clamping: line.dashes.count))
                for dash in line.dashes { writer.writeBitDouble(dash) }
            }
        }
        writer.writeBitLong(0) // seed count
        registerObject(handle: c.handle)
    }

    public func writeInsert(
        common c: DWGEntityWriteCommon, insertPoint: Vector3,
        xScale: Double, yScale: Double, zScale: Double,
        rotation: Double, normal: Vector3 = Vector3(x: 0, y: 0, z: 1),
        blockHandle: UInt64,
        attribs: [(common: DWGEntityWriteCommon, data: DWGAttribData)] = [],
        seqEndHandle: UInt64 = 0
    ) {
        entityPreamble(DWGObjectType.insert, c)
        writer.write3BitDouble(insertPoint)
        if tier == .ac12 {
            writer.writeBitDouble(xScale)
            writer.writeBitDouble(yScale)
            writer.writeBitDouble(zScale)
        } else if xScale == 1, yScale == 1, zScale == 1 {
            writer.main.write2Bits(3)
        } else if xScale == yScale, yScale == zScale {
            writer.main.write2Bits(2)
            writer.writeRawDouble(xScale)
        } else if xScale == 1 {
            writer.main.write2Bits(1)
            writer.writeBitDoubleWithDefault(yScale, default: 1.0)
            writer.writeBitDoubleWithDefault(zScale, default: 1.0)
        } else {
            writer.main.write2Bits(0)
            writer.writeRawDouble(xScale)
            writer.writeBitDoubleWithDefault(yScale, default: xScale)
            writer.writeBitDoubleWithDefault(zScale, default: xScale)
        }
        writer.writeBitDouble(rotation)
        writer.write3BitDouble(normal)
        let hasAttribs = !attribs.isEmpty
        writer.writeBit(hasAttribs)
        if hasAttribs, r2004Plus {
            writer.writeBitLong(Int32(attribs.count)) // owned object count
        }
        writer.writeHandle(refType: .hardPointer, handle: blockHandle)
        if hasAttribs {
            if r2004Plus {
                for attrib in attribs {
                    writer.writeHandle(refType: .hardOwnership, handle: attrib.common.handle)
                }
            } else {
                writer.writeHandle(
                    refType: .softPointer, handle: attribs.first?.common.handle ?? 0)
                writer.writeHandle(
                    refType: .softPointer, handle: attribs.last?.common.handle ?? 0)
            }
            writer.writeHandle(refType: .hardOwnership, handle: seqEndHandle)
        }
        registerObject(handle: c.handle)

        if hasAttribs {
            // Child ATTRIBs + SEQEND follow the INSERT record
            // (acadrust write_insert); chain attribs among themselves.
            let savedPrev = prevHandle
            let savedNext = nextHandle
            for (i, attrib) in attribs.enumerated() {
                prevHandle = i > 0 ? attribs[i - 1].common.handle : 0
                nextHandle = i + 1 < attribs.count ? attribs[i + 1].common.handle : 0
                writeAttrib(common: attrib.common, data: attrib.data)
            }
            prevHandle = 0
            nextHandle = 0
            var seqEnd = DWGEntityWriteCommon(handle: seqEndHandle)
            seqEnd.ownerHandle = c.handle
            seqEnd.entityMode = 0
            seqEnd.layerHandle = c.layerHandle
            writeSeqEnd(common: seqEnd)
            prevHandle = savedPrev
            nextHandle = savedNext
        }
    }

    // MARK: - Dictionaries / layouts / scaffold objects

    public func writeDictionary(
        handle: UInt64, owner: UInt64,
        entries: [(name: String, handle: UInt64)], hardOwner: Bool = false
    ) {
        writeCommonNonEntityData(typeCode: 42, handle: handle, ownerHandle: owner)
        writer.writeBitLong(Int32(entries.count))
        if r2000Plus {
            writer.writeBitShort(0) // duplicate cloning
            writer.writeByte(hardOwner ? 1 : 0)
        }
        for entry in entries {
            writer.writeVariableText(entry.name)
            writer.writeHandle(refType: .softOwnership, handle: entry.handle)
        }
        registerObject(handle: handle)
    }

    public func writeDictionaryWithDefault(
        handle: UInt64, owner: UInt64,
        entries: [(name: String, handle: UInt64)], defaultHandle: UInt64
    ) {
        // Pre-R2004 uses the DXF class number (500).
        writeCommonNonEntityData(typeCode: 500, handle: handle, ownerHandle: owner)
        writer.writeBitLong(Int32(entries.count))
        writer.writeBitShort(0) // duplicate cloning
        writer.writeByte(0) // hard owner
        for entry in entries {
            writer.writeVariableText(entry.name)
            writer.writeHandle(refType: .softOwnership, handle: entry.handle)
        }
        writer.writeHandle(refType: .hardPointer, handle: defaultHandle)
        registerObject(handle: handle)
    }

    public func writePlaceholder(handle: UInt64, owner: UInt64) {
        writeCommonNonEntityData(typeCode: 80, handle: handle, ownerHandle: owner)
        registerObject(handle: handle)
    }

    /// AcDbPlotSettings data (shared by LAYOUT and standalone
    /// PLOTSETTINGS), mirroring DWGTableDecoders.readPlotSettingsPrefix.
    public func writePlotSettingsData(_ d: DWGLayoutData, isModel: Bool) {
        writer.writeVariableText(d.pageSetupName) // 1
        writer.writeVariableText(d.plotConfigName) // 2 printer
        var flags = d.plotFlags
        if isModel { flags |= 0x400 } // model-type bit (DXF 70 bit 1024)
        writer.writeBitShort(flags) // 70
        writer.writeBitDouble(d.marginL) // 40
        writer.writeBitDouble(d.marginB) // 41
        writer.writeBitDouble(d.marginR) // 42
        writer.writeBitDouble(d.marginT) // 43
        writer.writeBitDouble(d.paperWidth) // 44
        writer.writeBitDouble(d.paperHeight) // 45
        writer.writeVariableText(d.canonicalMediaName) // 4 paper size
        writer.writeBitDouble(d.plotOriginX) // 46
        writer.writeBitDouble(d.plotOriginY) // 47
        writer.writeBitShort(d.plotPaperUnits) // 72
        writer.writeBitShort(d.plotRotation) // 73
        writer.writeBitShort(d.plotType) // 74
        writer.writeBitDouble(d.windowMinX) // 48
        writer.writeBitDouble(d.windowMinY) // 49
        writer.writeBitDouble(d.windowMaxX) // 140
        writer.writeBitDouble(d.windowMaxY) // 141
        if tier == .ac12 || tier == .ac15 {
            writer.writeVariableText(d.plotViewName) // 6 (R13-R2000 only)
        }
        writer.writeBitDouble(d.customScaleNumerator) // 142
        writer.writeBitDouble(d.customScaleDenominator) // 143
        writer.writeVariableText(d.styleSheet) // 7
        writer.writeBitShort(d.standardScaleType) // 75
        writer.writeBitDouble(d.standardScaleFactor) // 147
        writer.writeBitDouble(d.paperImageOriginX) // 148
        writer.writeBitDouble(d.paperImageOriginY) // 149
        if r2004Plus {
            writer.writeBitShort(d.shadePlotMode) // 76
            writer.writeBitShort(d.shadePlotResolution) // 77
            writer.writeBitShort(d.shadePlotCustomDPI) // 78
            writer.writeHandle(refType: .hardPointer, handle: 0) // plot view
        }
        if r2007Plus {
            writer.writeHandle(refType: .hardPointer, handle: 0) // visual style
        }
    }

    /// Standalone PLOTSETTINGS object (named page setup, class 504).
    public func writePlotSettingsObject(
        handle: UInt64, owner: UInt64, data: DWGLayoutData, isModel: Bool
    ) {
        writeCommonNonEntityData(typeCode: 504, handle: handle, ownerHandle: owner)
        writePlotSettingsData(data, isModel: isModel)
        registerObject(handle: handle)
    }

    /// LAYOUT object (class 502 pre-R2004) with plot settings and
    /// an optional viewport handle list (R2004+).
    public func writeLayout(
        handle: UInt64, owner: UInt64, name: String, tabOrder: Int16,
        isModel: Bool, blockRecordHandle: UInt64,
        extentsMin: Vector3, extentsMax: Vector3,
        settings: DWGLayoutData? = nil,
        viewportHandles: [UInt64] = [], lastViewportHandle: UInt64 = 0
    ) {
        // Pre-R2004 uses the DXF class number (502); R2004+ the fixed code 82.
        writeCommonNonEntityData(
            typeCode: r2004Plus ? 82 : 502, handle: handle, ownerHandle: owner)
        var data = settings ?? DWGLayoutData()
        if settings == nil {
            data.paperWidth = 297
            data.paperHeight = 210
        }
        writePlotSettingsData(data, isModel: isModel)
        // Layout data
        writer.writeVariableText(name)
        writer.writeBitShort(tabOrder)
        writer.writeBitShort(data.layoutFlags) // flags
        writer.write3BitDouble(data.insertionBase) // insertion base
        writer.writeRawDouble(data.minimumLimits.x)
        writer.writeRawDouble(data.minimumLimits.y)
        writer.writeRawDouble(data.maximumLimits.x)
        writer.writeRawDouble(data.maximumLimits.y)
        writer.write3BitDouble(Vector3(x: 0, y: 0, z: 0)) // ucs origin
        writer.write3BitDouble(Vector3(x: 1, y: 0, z: 0))
        writer.write3BitDouble(Vector3(x: 0, y: 1, z: 0))
        writer.writeBitDouble(0) // elevation
        writer.writeBitShort(0) // ucs ortho type
        writer.write3BitDouble(extentsMin)
        writer.write3BitDouble(extentsMax)
        if r2004Plus {
            writer.writeBitLong(Int32(viewportHandles.count))
        }
        writer.writeHandle(refType: .softPointer, handle: blockRecordHandle)
        writer.writeHandle(refType: .softPointer, handle: lastViewportHandle)
        writer.writeHandle(refType: .hardPointer, handle: 0) // base UCS
        writer.writeHandle(refType: .hardPointer, handle: 0) // named UCS
        if r2004Plus {
            for viewport in viewportHandles {
                writer.writeHandle(refType: .hardPointer, handle: viewport)
            }
        }
        registerObject(handle: handle)
    }

    /// STANDARD dimstyle with default field values (R2000 layout).
    public func writeDimStyleEntry(
        handle: UInt64, owner: UInt64, name: String, textStyleHandle: UInt64
    ) {
        writeCommonNonEntityData(
            typeCode: DWGObjectType.dimstyle, handle: handle, ownerHandle: owner)
        writer.writeVariableText(name)
        writeXrefDependantBit()
        writer.writeVariableText("") // DIMPOST
        writer.writeVariableText("") // DIMAPOST
        for v in [1.0, 0.18, 0.0625, 0.38, 0.18, 0, 0, 0, 0] { writer.writeBitDouble(v) }
        if r2007Plus {
            writer.writeBitDouble(0) // DIMFXL
            writer.writeBitDouble(0.7853981633974483) // DIMJOGANG 45°
            writer.writeBitShort(0) // DIMTFILL
            writer.writeCmColor(.byBlock) // DIMTFILLCLR
        }
        writer.writeBit(false); writer.writeBit(false); writer.writeBit(true)
        writer.writeBit(true); writer.writeBit(false); writer.writeBit(false)
        writer.writeBitShort(0); writer.writeBitShort(0); writer.writeBitShort(0)
        if r2007Plus { writer.writeBitShort(0) } // DIMARCSYM
        for v in [0.18, 0.09, 0, 25.4, 1.0, 0, 1.0, 0.09] { writer.writeBitDouble(v) }
        writer.writeBitDouble(0) // DIMALTRND
        writer.writeBit(false); writer.writeBitShort(2)
        writer.writeBit(false); writer.writeBit(false); writer.writeBit(false); writer.writeBit(false)
        writer.writeCmColor(.byBlock); writer.writeCmColor(.byBlock); writer.writeCmColor(.byBlock)
        for v: Int16 in [0, 4, 4, 2, 4, 0, 0, 2, 46, 0, 0] { writer.writeBitShort(v) }
        writer.writeBit(false); writer.writeBit(false)
        for v: Int16 in [1, 0, 0, 0] { writer.writeBitShort(v) }
        writer.writeBit(false)
        writer.writeBitShort(3) // DIMATFIT
        if r2007Plus { writer.writeBit(false) } // DIMFXLON
        if r2010Plus {
            writer.writeBit(false) // DIMTXTDIRECTION
            writer.writeBitDouble(0) // DIMALTMZF
            writer.writeVariableText("") // DIMALTMZS
            writer.writeBitDouble(0) // DIMMZF
            writer.writeVariableText("") // DIMMZS
        }
        writer.writeBitShort(-2); writer.writeBitShort(-2)
        writer.writeBit(false) // unknown
        writer.writeHandle(refType: .hardPointer, handle: 0) // xref
        writer.writeHandle(refType: .hardPointer, handle: textStyleHandle)
        writer.writeHandle(refType: .hardPointer, handle: 0)
        writer.writeHandle(refType: .hardPointer, handle: 0)
        writer.writeHandle(refType: .hardPointer, handle: 0)
        writer.writeHandle(refType: .hardPointer, handle: 0)
        if r2007Plus {
            writer.writeHandle(refType: .hardPointer, handle: 0)
            writer.writeHandle(refType: .hardPointer, handle: 0)
            writer.writeHandle(refType: .hardPointer, handle: 0)
        }
        registerObject(handle: handle)
    }

    /// Default *Active viewport entry.
    public func writeVPortEntry(handle: UInt64, owner: UInt64) {
        writeCommonNonEntityData(typeCode: 65, handle: handle, ownerHandle: owner)
        writer.writeVariableText("*Active")
        writeXrefDependantBit()
        writer.writeBitDouble(10) // view height
        writer.writeBitDouble(10) // aspect * height (aspect 1.0)
        writer.write2RawDouble(DWGPoint2(0, 0))
        writer.write3BitDouble(Vector3(x: 0, y: 0, z: 0))
        writer.write3BitDouble(Vector3(x: 0, y: 0, z: 1))
        writer.writeBitDouble(0) // twist
        writer.writeBitDouble(50) // lens
        writer.writeBitDouble(0); writer.writeBitDouble(0) // clips
        writer.writeBit(false); writer.writeBit(false)
        writer.writeBit(false); writer.writeBit(false)
        writer.writeByte(0) // render mode (R2000+)
        if r2007Plus {
            writer.writeBit(true) // use default lights
            writer.writeByte(1) // default lighting type
            writer.writeBitDouble(0) // brightness
            writer.writeBitDouble(0) // contrast
            writer.writeCmColor(.index(250)) // ambient color
        }
        writer.write2RawDouble(DWGPoint2(0, 0))
        writer.write2RawDouble(DWGPoint2(1, 1))
        writer.writeBit(false) // ucsfollow
        writer.writeBitShort(100) // circle zoom
        writer.writeBit(true) // fast zoom
        writer.writeBit(true); writer.writeBit(false) // ucsicon
        writer.writeBit(false) // grid on
        writer.write2RawDouble(DWGPoint2(0.5, 0.5))
        writer.writeBit(false) // snap on
        writer.writeBit(false) // snap style
        writer.writeBitShort(0) // snap isopair
        writer.writeBitDouble(0) // snap rotation
        writer.write2RawDouble(DWGPoint2(0, 0))
        writer.write2RawDouble(DWGPoint2(0.5, 0.5))
        // R2000+
        writer.writeBit(true) // ucs at origin
        writer.writeBit(false) // ucs per viewport
        writer.write3BitDouble(Vector3(x: 0, y: 0, z: 0))
        writer.write3BitDouble(Vector3(x: 1, y: 0, z: 0))
        writer.write3BitDouble(Vector3(x: 0, y: 1, z: 0))
        writer.writeBitDouble(0) // ucs elevation
        writer.writeBitShort(0) // ucs ortho type
        if r2007Plus {
            writer.writeBitShort(2) // grid flags
            writer.writeBitShort(5) // grid major
        }
        writer.writeHandle(refType: .hardPointer, handle: 0) // xref
        if r2007Plus {
            writer.writeHandle(refType: .hardPointer, handle: 0) // background
            writer.writeHandle(refType: .hardPointer, handle: 0) // visual style
            writer.writeHandle(refType: .hardPointer, handle: 0) // sun
        }
        if r2000Plus {
            writer.writeHandle(refType: .hardPointer, handle: 0) // named UCS
            writer.writeHandle(refType: .hardPointer, handle: 0) // base UCS
        }
        registerObject(handle: handle)
    }

    /// BLOCK begin marker; body is the (already Y-flipped) block name.
    public func writeBlockBegin(common c: DWGEntityWriteCommon, name: String) {
        entityPreamble(DWGObjectType.block, c)
        writer.writeVariableText(name)
        registerObject(handle: c.handle)
    }

    public func writeBlockEnd(common c: DWGEntityWriteCommon) {
        entityPreamble(DWGObjectType.endblk, c)
        registerObject(handle: c.handle)
    }
}
