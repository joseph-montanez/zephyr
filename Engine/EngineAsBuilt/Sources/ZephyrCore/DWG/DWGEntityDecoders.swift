import Foundation

// =========================================================================
// MARK: - DWG entity/table record decoders
//
// Ported from acadrust object_reader/entities.rs (point, line, circle,
// arc, ellipse, ray, xline) and tables.rs (layer, block control, block
// header, text style, generic table control). MPL-2.0; see
// NativeDWGCodec.swift for the full provenance chain.
// =========================================================================

public struct DWGLineData: Sendable {
    public var start: Vector3
    public var end: Vector3
}
public struct DWGCircleData: Sendable {
    public var center: Vector3
    public var radius: Double
    public var normal: Vector3
}
public struct DWGArcData: Sendable {
    public var center: Vector3
    public var radius: Double
    public var normal: Vector3
    public var startAngle: Double
    public var endAngle: Double
}
public struct DWGEllipseData: Sendable {
    public var center: Vector3
    public var majorAxis: Vector3
    public var normal: Vector3
    public var minorRatio: Double
    public var startParameter: Double
    public var endParameter: Double
}

public enum DWGEntityDecoders {

    public static func readPoint(
        _ r: DWGMergedReader
    ) -> (location: Vector3, normal: Vector3) {
        let location = r.read3BitDouble()
        _ = r.readBitThickness()
        let normal = r.readBitExtrusion()
        _ = r.readBitDouble()
        return (location, normal)
    }

    public static func readLine(_ r: DWGMergedReader, r13_14Only: Bool) -> DWGLineData {
        let start: Vector3
        let end: Vector3
        if r13_14Only {
            start = r.read3BitDouble()
            end = r.read3BitDouble()
        } else {
            let zAreZero = r.readBit()
            let sx = r.readRawDouble()
            let ex = r.readBitDoubleWithDefault(sx)
            let sy = r.readRawDouble()
            let ey = r.readBitDoubleWithDefault(sy)
            var sz = 0.0
            var ez = 0.0
            if !zAreZero {
                sz = r.readRawDouble()
                ez = r.readBitDoubleWithDefault(sz)
            }
            start = Vector3(x: sx, y: sy, z: sz)
            end = Vector3(x: ex, y: ey, z: ez)
        }
        _ = r.readBitThickness()
        _ = r.readBitExtrusion()
        return DWGLineData(start: start, end: end)
    }

    public static func readCircle(_ r: DWGMergedReader) -> DWGCircleData {
        let center = r.read3BitDouble()
        let radius = r.readBitDouble()
        _ = r.readBitThickness()
        let normal = r.readBitExtrusion()
        return DWGCircleData(center: center, radius: radius, normal: normal)
    }

    public static func readArc(_ r: DWGMergedReader) -> DWGArcData {
        let center = r.read3BitDouble()
        let radius = r.readBitDouble()
        _ = r.readBitThickness()
        let normal = r.readBitExtrusion()
        let startAngle = r.readBitDouble()
        let endAngle = r.readBitDouble()
        return DWGArcData(
            center: center, radius: radius, normal: normal,
            startAngle: startAngle, endAngle: endAngle)
    }

    public static func readEllipse(_ r: DWGMergedReader) -> DWGEllipseData {
        DWGEllipseData(
            center: r.read3BitDouble(),
            majorAxis: r.read3BitDouble(),
            normal: r.read3BitDouble(),
            minorRatio: r.readBitDouble(),
            startParameter: r.readBitDouble(),
            endParameter: r.readBitDouble())
    }

    public static func readRayOrXline(_ r: DWGMergedReader) -> (base: Vector3, direction: Vector3) {
        (r.read3BitDouble(), r.read3BitDouble())
    }

    public static func readSolid(
        _ r: DWGMergedReader
    ) -> (corners: [Vector3], normal: Vector3) {
        _ = r.readBitThickness()
        let elevation = r.readBitDouble()
        func corner() -> Vector3 {
            let p = r.read2RawDouble()
            return Vector3(x: p.x, y: p.y, z: elevation)
        }
        let corners = [corner(), corner(), corner(), corner()]
        let normal = r.readBitExtrusion()
        return (corners, normal)
    }

    public static func readFace3D(_ r: DWGMergedReader, r13_14Only: Bool) -> [Vector3] {
        if r13_14Only {
            let corners = [r.read3BitDouble(), r.read3BitDouble(), r.read3BitDouble(), r.read3BitDouble()]
            _ = r.readBitShort()
            return corners
        }
        let hasNoFlags = r.readBit()
        let zIsZero = r.readBit()
        let x1 = r.readRawDouble()
        let y1 = r.readRawDouble()
        let z1 = zIsZero ? 0.0 : r.readRawDouble()
        let x2 = r.readBitDoubleWithDefault(x1)
        let y2 = r.readBitDoubleWithDefault(y1)
        let z2 = r.readBitDoubleWithDefault(z1)
        let x3 = r.readBitDoubleWithDefault(x2)
        let y3 = r.readBitDoubleWithDefault(y2)
        let z3 = r.readBitDoubleWithDefault(z2)
        let x4 = r.readBitDoubleWithDefault(x3)
        let y4 = r.readBitDoubleWithDefault(y3)
        let z4 = r.readBitDoubleWithDefault(z3)
        if !hasNoFlags { _ = r.readBitShort() }
        return [
            Vector3(x: x1, y: y1, z: z1), Vector3(x: x2, y: y2, z: z2),
            Vector3(x: x3, y: y3, z: z3), Vector3(x: x4, y: y4, z: z4),
        ]
    }
}

public struct DWGInsertData: Sendable {
    public var insertPoint: Vector3
    public var xScale: Double
    public var yScale: Double
    public var zScale: Double
    public var rotation: Double
    public var normal: Vector3
    public var hasAttribs: Bool
    public var blockHandle: UInt64
}

public struct DWGLWPolylineData: Sendable {
    public var flags: Int16
    public var elevation: Double
    public var constantWidth: Double = 0
    public var vertices: [CADPolylineVertex]
    /// OCS extrusion (normal); vertices are OCS coordinates.
    public var normal: Vector3 = Vector3(x: 0, y: 0, z: 1)
    public var isClosed: Bool { flags & 0x200 != 0 }
}

public struct DWGTextData: Sendable {
    public var insertionPoint: Vector3
    public var alignmentPoint: Vector3
    public var height: Double
    public var rotation: Double
    public var value: String
    public var horizontalAlignment: Int16
    public var verticalAlignment: Int16
    public var styleHandle: UInt64
    /// Extrusion (normal); negative Z mirrors the text plane.
    public var normal: Vector3 = Vector3(x: 0, y: 0, z: 1)
    /// Entity width factor, nil when defaulted in the record.
    public var widthFactor: Double? = nil
    /// Oblique angle in radians (DWG convention), nil when defaulted.
    public var oblique: Double? = nil
    /// Text generation flags (DXF 71 semantics).
    public var generationFlags: Int16 = 0
}

/// ATTRIB payload (DWG coordinates): text data plus tag/flags.
public struct DWGAttribData: Sendable {
    public var tag: String
    public var flags: UInt8
    public var fieldLength: Int16
    public var text: DWGTextData
}

/// ATTDEF payload (DWG coordinates): attrib fields plus the prompt.
public struct DWGAttDefData: Sendable {
    public var tag: String
    public var prompt: String
    public var flags: UInt8
    public var fieldLength: Int16
    public var text: DWGTextData
}

public struct DWGMTextData: Sendable {
    public var insertionPoint: Vector3
    public var xDirection: Vector3
    public var rectangleWidth: Double
    public var height: Double
    public var attachmentPoint: Int16
    public var value: String
    public var styleHandle: UInt64
    /// Drawing direction (DXF 72: 1 = left-to-right, 3 = top-to-bottom,
    /// 5 = by style).
    public var drawingDirection: Int16 = 1
    /// Line spacing style (DXF 73: 1 = at least, 2 = exact).
    public var lineSpacingStyle: Int16 = 1
    /// Line spacing factor (DXF 44).
    public var lineSpacingFactor: Double = 1.0
}

extension DWGEntityDecoders {

    public static func readInsert(_ r: DWGMergedReader, r13_14Only: Bool, r2004Plus: Bool) -> DWGInsertData {
        let insertPoint = r.read3BitDouble()
        var xScale = 1.0, yScale = 1.0, zScale = 1.0
        if r13_14Only {
            xScale = r.readBitDouble()
            yScale = r.readBitDouble()
            zScale = r.readBitDouble()
        } else {
            switch r.main.read2Bits() {
            case 3:
                break
            case 2:
                xScale = r.readRawDouble()
                yScale = xScale
                zScale = xScale
            case 1:
                yScale = r.readBitDoubleWithDefault(1.0)
                zScale = r.readBitDoubleWithDefault(1.0)
            default:
                xScale = r.readRawDouble()
                yScale = r.readBitDoubleWithDefault(xScale)
                zScale = r.readBitDoubleWithDefault(xScale)
            }
        }
        let rotation = r.readBitDouble()
        let normal = r.read3BitDouble()
        let hasAttribs = r.readBit()
        if r2004Plus && hasAttribs { _ = r.readBitLong() }
        let blockHandle = r.readHandle()
        return DWGInsertData(
            insertPoint: insertPoint, xScale: xScale, yScale: yScale,
            zScale: zScale, rotation: rotation, normal: normal,
            hasAttribs: hasAttribs, blockHandle: blockHandle)
    }

    public static func readLWPolyline(_ r: DWGMergedReader, r13_14Only: Bool) -> DWGLWPolylineData {
        let flag = r.readBitShort()
        let hasConstantWidth = flag & 0x4 != 0
        let hasElevation = flag & 0x8 != 0
        let hasThickness = flag & 0x2 != 0
        let hasNormal = flag & 0x1 != 0
        let hasBulges = flag & 0x10 != 0
        let hasWidths = flag & 0x20 != 0
        let constantWidth = hasConstantWidth ? r.readBitDouble() : 0.0
        let elevation = hasElevation ? r.readBitDouble() : 0.0
        if hasThickness { _ = r.readBitDouble() }
        let normal = hasNormal ? r.read3BitDouble() : Vector3(x: 0, y: 0, z: 1)
        let rawNumPts = r.readBitLong()
        let pointBits: Int64 = r13_14Only ? 128 : 4
        let numPts = Int(r.checkedMainCount(Int64(rawNumPts), bitsPerItem: pointBits))
        let numBulges = hasBulges ? Int(r.checkedCount(Int64(r.readBitLong()))) : 0
        let hasVertexIds = flag & 0x400 != 0
        let numVertexIds = hasVertexIds ? Int(r.checkedCount(Int64(r.readBitLong()))) : 0
        let numWidths = hasWidths ? Int(r.checkedCount(Int64(r.readBitLong()))) : 0
        if numBulges > numPts || numVertexIds > numPts || numWidths > numPts {
            r.invalidate("LWPOLYLINE optional array exceeds vertex count")
        }
        let count = r.hasError ? 0 : numPts
        var xs: [Double] = []
        var ys: [Double] = []
        if r13_14Only {
            for _ in 0..<count {
                xs.append(r.readRawDouble())
                ys.append(r.readRawDouble())
            }
        } else if count > 0 {
            xs.append(r.readRawDouble())
            ys.append(r.readRawDouble())
            for i in 1..<count {
                xs.append(r.readBitDoubleWithDefault(xs[i - 1]))
                ys.append(r.readBitDoubleWithDefault(ys[i - 1]))
            }
        }
        var bulges = [Double](repeating: 0, count: count)
        if hasBulges {
            for i in 0..<min(numBulges, count) { bulges[i] = r.readBitDouble() }
            for _ in count..<numBulges { _ = r.readBitDouble() }
        }
        if hasVertexIds {
            for _ in 0..<numVertexIds { _ = r.readBitLong() }
        }
        var startWidths = [Double](repeating: 0, count: count)
        var endWidths = [Double](repeating: 0, count: count)
        if hasWidths {
            for i in 0..<min(numWidths, count) {
                startWidths[i] = r.readBitDouble()
                endWidths[i] = r.readBitDouble()
            }
            for _ in count..<numWidths { _ = r.readBitDouble(); _ = r.readBitDouble() }
        }
        let vertices = (0..<count).map { i in
            CADPolylineVertex(
                position: Vector3(x: xs[i], y: ys[i], z: elevation),
                bulge: bulges[i], startWidth: startWidths[i], endWidth: endWidths[i])
        }
        return DWGLWPolylineData(
            flags: flag, elevation: elevation, constantWidth: constantWidth,
            vertices: vertices, normal: normal)
    }

    public static func readSpline(
        _ r: DWGMergedReader, r2013Plus: Bool
    ) -> (controlPoints: [Vector3], knots: [Double], degree: Int, weights: [Double]?, fitPoints: [Vector3]) {
        var scenario = r.readBitLong()
        var flags1: Int32 = 0
        if r2013Plus {
            flags1 = r.readBitLong()
            let knotParam = r.readBitLong()
            scenario = (knotParam == 15 || flags1 & 8 == 0) ? 1 : 2
        }
        let degree = Int(r.readBitLong())
        if scenario == 1 {
            _ = r.readBit() // rational
            _ = r.readBit() // closed
            _ = r.readBit() // periodic
            _ = r.readBitDouble()
            _ = r.readBitDouble()
            let numKnots = Int(r.checkedCount(Int64(r.readBitLong())))
            let numCtrl = Int(r.checkedCount(Int64(r.readBitLong())))
            let hasWeights = r.readBit()
            var knots: [Double] = []
            for _ in 0..<numKnots { knots.append(r.readBitDouble()) }
            var controls: [Vector3] = []
            var weights: [Double] = []
            for _ in 0..<numCtrl {
                controls.append(r.read3BitDouble())
                if hasWeights { weights.append(r.readBitDouble()) }
            }
            return (controls, knots, degree, hasWeights ? weights : nil, [])
        }
        _ = r.readBitDouble() // fit tolerance
        _ = r.read3BitDouble()
        _ = r.read3BitDouble()
        let numFit = Int(r.checkedCount(Int64(r.readBitLong())))
        var fit: [Vector3] = []
        for _ in 0..<numFit { fit.append(r.read3BitDouble()) }
        return ([], [], degree, nil, fit)
    }

    public static func readTextData(_ r: DWGMergedReader, r13_14Only: Bool) -> DWGTextData {
        if r13_14Only {
            let elevation = r.readBitDouble()
            let ix = r.readRawDouble()
            let iy = r.readRawDouble()
            let ax = r.readRawDouble()
            let ay = r.readRawDouble()
            let normal = r.read3BitDouble()
            _ = r.readBitDouble() // thickness
            let oblique = r.readBitDouble()
            let rotation = r.readBitDouble()
            let height = r.readBitDouble()
            let widthFactor = r.readBitDouble()
            let value = r.readVariableText()
            let generation = r.readBitShort()
            let alignH = r.readBitShort()
            let alignV = r.readBitShort()
            return DWGTextData(
                insertionPoint: Vector3(x: ix, y: iy, z: elevation),
                alignmentPoint: Vector3(x: ax, y: ay, z: elevation),
                height: height, rotation: rotation, value: value,
                horizontalAlignment: alignH, verticalAlignment: alignV,
                styleHandle: 0, normal: normal,
                widthFactor: widthFactor, oblique: oblique,
                generationFlags: generation)
        }
        let flags = r.readByte()
        let elevation = flags & 0x01 == 0 ? r.readRawDouble() : 0.0
        let ix = r.readRawDouble()
        let iy = r.readRawDouble()
        var ax = 0.0, ay = 0.0
        if flags & 0x02 == 0 {
            ax = r.readBitDoubleWithDefault(ix)
            ay = r.readBitDoubleWithDefault(iy)
        }
        let normal = r.readBitExtrusion()
        _ = r.readBitThickness()
        let oblique: Double? = flags & 0x04 == 0 ? r.readRawDouble() : nil
        let rotation = flags & 0x08 == 0 ? r.readRawDouble() : 0.0
        let height = r.readRawDouble()
        let widthFactor: Double? = flags & 0x10 == 0 ? r.readRawDouble() : nil
        let value = r.readVariableText()
        let generation: Int16 = flags & 0x20 == 0 ? r.readBitShort() : 0
        let alignH: Int16 = flags & 0x40 == 0 ? r.readBitShort() : 0
        let alignV: Int16 = flags & 0x80 == 0 ? r.readBitShort() : 0
        return DWGTextData(
            insertionPoint: Vector3(x: ix, y: iy, z: elevation),
            alignmentPoint: Vector3(x: ax, y: ay, z: elevation),
            height: height, rotation: rotation, value: value,
            horizontalAlignment: alignH, verticalAlignment: alignV,
            styleHandle: 0, normal: normal,
            widthFactor: widthFactor, oblique: oblique,
            generationFlags: generation)
    }

    public static func readText(_ r: DWGMergedReader, r13_14Only: Bool) -> DWGTextData {
        var data = readTextData(r, r13_14Only: r13_14Only)
        data.styleHandle = r.readHandle()
        return data
    }

    /// Embedded MTEXT payload of a multiline R2018 attribute
    /// (AcDbMTextObjectEmbedded): common entity data starting at
    /// Entmode, then the R2018 MTEXT body. Port of acadrust
    /// read_embedded_mtext.
    public static func readEmbeddedMText(_ r: DWGMergedReader) -> DWGMTextData {
        let entmode = r.main.read2Bits()
        if entmode == 0 { _ = r.readHandle() }
        let reactors = r.checkedCount(Int64(r.readBitLong()))
        for _ in 0..<reactors { _ = r.readHandle() }
        if !r.readBit() { _ = r.readHandle() } // xdictionary
        _ = r.readBit() // has_ds_data
        let enc = r.readEnColor()
        if enc.hasBook { _ = r.readHandle() }
        _ = r.readBitDouble() // linetype scale
        _ = r.readHandle() // layer
        if r.main.read2Bits() == 0b11 { _ = r.readHandle() } // linetype
        if r.main.read2Bits() == 0b11 { _ = r.readHandle() } // material
        _ = r.readByte() // shadow flags
        if r.main.read2Bits() == 0b11 { _ = r.readHandle() } // plotstyle
        for _ in 0..<3 { if r.readBit() { _ = r.readHandle() } } // visual styles
        _ = r.readBitShort() // invisible
        _ = r.readByte() // lineweight

        let insertion = r.read3BitDouble()
        _ = r.read3BitDouble() // normal
        let xDirection = r.read3BitDouble()
        let rectWidth = r.readBitDouble()
        _ = r.readBitDouble() // rectangle height
        let height = r.readBitDouble()
        let attachment = r.readBitShort()
        let drawingDirection = r.readBitShort()
        _ = r.readBitDouble() // extents width
        _ = r.readBitDouble() // extents height
        let value = r.readVariableText()
        let styleHandle = r.readHandle()
        let lineSpacingStyle = r.readBitShort()
        let lineSpacingFactor = r.readBitDouble()
        _ = r.readBit() // unknown bit
        let bgFlags = r.readBitLong()
        if bgFlags & 0x01 != 0 || bgFlags & 0x10 != 0 {
            _ = r.readBitDouble()
            _ = r.readCmColor()
            _ = r.readBitLong()
        }
        if r.readBit() { // is_not_annotative payload
            _ = r.readBitShort()
            _ = r.readBit()
            _ = r.readHandle()
            _ = r.readBitLong()
            _ = r.read3BitDouble()
            _ = r.read3BitDouble()
            _ = r.readBitDouble()
            _ = r.readBitDouble()
            _ = r.readBitDouble()
            _ = r.readBitDouble()
            let columnType = r.readBitShort()
            if columnType != 0 {
                let columnCount = r.checkedCount(Int64(r.readBitLong()))
                _ = r.readBitDouble()
                _ = r.readBitDouble()
                let autoHeight = r.readBit()
                _ = r.readBit()
                if columnType == 2 && !autoHeight {
                    for _ in 0..<columnCount { _ = r.readBitDouble() }
                }
            }
        }
        return DWGMTextData(
            insertionPoint: insertion, xDirection: xDirection,
            rectangleWidth: rectWidth, height: height,
            attachmentPoint: attachment, value: value, styleHandle: styleHandle,
            drawingDirection: drawingDirection,
            lineSpacingStyle: lineSpacingStyle,
            lineSpacingFactor: lineSpacingFactor)
    }

    /// After a multiline attribute's embedded MTEXT: annotative data
    /// size (BS) and, when nonzero, its payload.
    private static func skipAttributeAnnotativeData(_ r: DWGMergedReader) {
        let size = r.readBitShort()
        if size > 0 {
            _ = r.readBytes(Int(size))
            _ = r.readHandle()
            _ = r.readBitShort()
        }
    }

    /// ATTRIB body: returns (tag, text data). For multiline R2018
    /// attributes (att_type > 1) the text value comes from the
    /// embedded MTEXT, replacing the truncated first line.
    public static func readAttrib(
        _ r: DWGMergedReader, r13_14Only: Bool, r2007Plus: Bool,
        r2010Plus: Bool, r2018Plus: Bool
    ) -> (tag: String, text: DWGTextData) {
        var data = readTextData(r, r13_14Only: r13_14Only)
        data.styleHandle = r.readHandle()
        if r2010Plus { _ = r.readByte() } // att version
        if r2018Plus {
            let attType = r.readByte()
            if attType > 1 {
                data.value = readEmbeddedMText(r).value
                skipAttributeAnnotativeData(r)
            }
        }
        let tag = r.readVariableText()
        _ = r.readBitShort() // field length
        _ = r.readByte() // flags
        if r2007Plus { _ = r.readBit() } // lock position
        return (tag, data)
    }

    /// ATTDEF body: the ATTRIB common attribute data plus the R2010+
    /// second version byte and the prompt. Multiline R2018 definitions
    /// take their default value from the embedded MTEXT.
    public static func readAttDef(
        _ r: DWGMergedReader, r13_14Only: Bool, r2007Plus: Bool,
        r2010Plus: Bool, r2018Plus: Bool
    ) -> DWGAttDefData {
        var data = readTextData(r, r13_14Only: r13_14Only)
        data.styleHandle = r.readHandle()
        if r2010Plus { _ = r.readByte() } // att version
        if r2018Plus {
            let attType = r.readByte()
            if attType > 1 {
                data.value = readEmbeddedMText(r).value
                skipAttributeAnnotativeData(r)
            }
        }
        let tag = r.readVariableText()
        let fieldLength = r.readBitShort()
        let flags = r.readByte()
        if r2007Plus { _ = r.readBit() } // lock position
        if r2010Plus { _ = r.readByte() } // attdef version
        let prompt = r.readVariableText()
        return DWGAttDefData(
            tag: tag, prompt: prompt, flags: flags,
            fieldLength: fieldLength, text: data)
    }

    public static func readMText(
        _ r: DWGMergedReader, r2000Plus: Bool, r2004Plus: Bool,
        r2007Plus: Bool, r2018Plus: Bool
    ) -> DWGMTextData {
        let insertion = r.read3BitDouble()
        _ = r.read3BitDouble() // normal
        let xDirection = r.read3BitDouble()
        let rectWidth = r.readBitDouble()
        if r2007Plus { _ = r.readBitDouble() } // rectangle height
        let height = r.readBitDouble()
        let attachment = r.readBitShort()
        let drawingDirection = r.readBitShort()
        _ = r.readBitDouble() // extents height
        _ = r.readBitDouble() // extents width
        let value = r.readVariableText()
        let styleHandle = r.readHandle()
        var lineSpacingStyle: Int16 = 1
        var lineSpacingFactor = 1.0
        if r2000Plus {
            lineSpacingStyle = r.readBitShort()
            lineSpacingFactor = r.readBitDouble()
            _ = r.readBit()
        }
        if r2004Plus {
            let bgFlags = r.readBitLong()
            if bgFlags & 0x01 != 0 {
                _ = r.readBitDouble()
                _ = r.readCmColor()
                _ = r.readBitLong()
            }
        }
        if r2018Plus {
            let isNotAnnotative = r.readBit()
            if isNotAnnotative {
                _ = r.readBitShort()
                _ = r.readBit()
                _ = r.readHandle()
                _ = r.readBitLong()
                _ = r.read3BitDouble()
                _ = r.read3BitDouble()
                _ = r.readBitDouble()
                _ = r.readBitDouble()
                _ = r.readBitDouble()
                _ = r.readBitDouble()
                let columnType = r.readBitShort()
                if columnType != 0 {
                    let columnCount = r.checkedCount(Int64(r.readBitLong()))
                    _ = r.readBitDouble()
                    _ = r.readBitDouble()
                    let autoHeight = r.readBit()
                    _ = r.readBit()
                    if !autoHeight && columnType == 2 && columnCount > 0 {
                        for _ in 0..<columnCount { _ = r.readBitDouble() }
                    }
                }
            }
        }
        return DWGMTextData(
            insertionPoint: insertion, xDirection: xDirection,
            rectangleWidth: rectWidth, height: height,
            attachmentPoint: attachment, value: value, styleHandle: styleHandle,
            drawingDirection: drawingDirection,
            lineSpacingStyle: lineSpacingStyle,
            lineSpacingFactor: lineSpacingFactor)
    }

    // MARK: Polylines (header records; vertices are separate records)

    public static func readPolyline2DHeader(
        _ r: DWGMergedReader, r2004Plus: Bool
    ) -> (flags: Int16, elevation: Double, startWidth: Double, endWidth: Double, normal: Vector3) {
        let flags = r.readBitShort()
        _ = r.readBitShort() // smooth surface
        let startWidth = r.readBitDouble()
        let endWidth = r.readBitDouble()
        _ = r.readBitThickness()
        let elevation = r.readBitDouble()
        let normal = r.readBitExtrusion()
        if r2004Plus { _ = r.readBitLong() } // owned count
        return (flags, elevation, startWidth, endWidth, normal)
    }

    public static func readVertex2D(
        _ r: DWGMergedReader, r2010Plus: Bool
    ) -> CADPolylineVertex {
        _ = r.readByte() // flags
        let x = r.readBitDouble()
        let y = r.readBitDouble()
        let z = r.readBitDouble()
        let sw = r.readBitDouble()
        let startWidth: Double
        let endWidth: Double
        if sw < 0 {
            startWidth = -sw
            endWidth = -sw
        } else {
            startWidth = sw
            endWidth = r.readBitDouble()
        }
        let bulge = r.readBitDouble()
        if r2010Plus { _ = r.readBitLong() } // vertex id
        _ = r.readBitDouble() // tangent direction
        return CADPolylineVertex(
            position: Vector3(x: x, y: y, z: z), bulge: bulge,
            startWidth: startWidth, endWidth: endWidth)
    }

    public static func readPolyline3DHeader(_ r: DWGMergedReader, r2004Plus: Bool) -> UInt8 {
        _ = r.readByte() // smooth type
        let closedFlag = r.readByte()
        if r2004Plus { _ = r.readBitLong() }
        return closedFlag
    }

    public static func readVertex3D(_ r: DWGMergedReader) -> Vector3 {
        _ = r.readByte() // flags
        return r.read3BitDouble()
    }
}

// MARK: - Dimensions

public struct DWGDimensionData: Sendable {
    public var textMiddlePoint: Vector3
    public var flagsByte: UInt8
    public var text: String
    public var textRotation: Double
    public var actualMeasurement: Double
    public var dimstyleHandle: UInt64
    public var blockHandle: UInt64
    public var definition: Vector3
    public var first: Vector3
    public var second: Vector3
    public var vertex: Vector3
    public var arcPoint: Vector3
    public var leaderLength: Double
    public var rotation: Double
    public var extLineRotation: Double
    public var isOrdinateX: Bool
    public var insertionPoint: Vector3 = .zero
}

extension DWGEntityDecoders {

    private static func readDimensionCommon(_ r: DWGMergedReader) -> DWGDimensionData {
        if r.main.isAtLeast("AC1024") { _ = r.readByte() } // version
        _ = r.read3BitDouble() // normal
        let textMid = r.read2RawDouble()
        let textMidZ = r.readBitDouble()
        let flagsByte = r.readByte()
        let text = r.readVariableText()
        let textRotation = r.readBitDouble()
        _ = r.readBitDouble() // horizontal direction
        _ = r.read3BitDouble() // insertion scale
        _ = r.readBitDouble() // insertion rotation
        var measurement = 0.0
        if r.main.isAtLeast("AC1015") {
            _ = r.readBitShort()
            _ = r.readBitShort()
            _ = r.readBitDouble()
            measurement = r.readBitDouble()
        }
        if r.main.isAtLeast("AC1021") {
            _ = r.readBit()
            _ = r.readBit()
            _ = r.readBit()
        }
        let insPt = r.read2RawDouble() // insertion point (12/22)
        let dimstyleHandle = r.readHandle()
        let blockHandle = r.readHandle()
        return DWGDimensionData(
            textMiddlePoint: Vector3(x: textMid.x, y: textMid.y, z: textMidZ),
            flagsByte: flagsByte, text: text, textRotation: textRotation,
            actualMeasurement: measurement,
            dimstyleHandle: dimstyleHandle, blockHandle: blockHandle,
            definition: .zero, first: .zero, second: .zero, vertex: .zero,
            arcPoint: .zero, leaderLength: 0, rotation: 0,
            extLineRotation: 0, isOrdinateX: false,
            insertionPoint: Vector3(x: insPt.x, y: insPt.y, z: 0))
    }

    /// Decode one dimension record body. `typeCode` is 20...26.
    public static func readDimension(_ r: DWGMergedReader, typeCode: Int16) -> DWGDimensionData {
        var data = readDimensionCommon(r)
        switch typeCode {
        case 21: // linear
            data.first = r.read3BitDouble()
            data.second = r.read3BitDouble()
            data.definition = r.read3BitDouble()
            data.extLineRotation = r.readBitDouble()
            data.rotation = r.readBitDouble()
        case 22: // aligned
            data.first = r.read3BitDouble()
            data.second = r.read3BitDouble()
            data.definition = r.read3BitDouble()
            data.extLineRotation = r.readBitDouble()
        case 25, 26: // radius, diameter (centre stored before chord)
            data.vertex = r.read3BitDouble()
            data.definition = r.read3BitDouble()
            data.leaderLength = r.readBitDouble()
        case 24: // angular 2-line
            let arc = r.read2RawDouble()
            data.arcPoint = Vector3(x: arc.x, y: arc.y, z: 0)
            data.first = r.read3BitDouble()
            data.second = r.read3BitDouble()
            data.vertex = r.read3BitDouble()
            data.definition = r.read3BitDouble()
        case 23: // angular 3-point
            data.definition = r.read3BitDouble()
            data.first = r.read3BitDouble()
            data.second = r.read3BitDouble()
            data.vertex = r.read3BitDouble()
        case 20: // ordinate
            data.definition = r.read3BitDouble()
            data.first = r.read3BitDouble()
            data.second = r.read3BitDouble()
            data.isOrdinateX = r.readByte() == 1
        default:
            break
        }
        return data
    }
}

// MARK: - Hatch

public struct DWGHatchData: Sendable {
    public var patternName: String
    public var isSolid: Bool
    public var patternAngle: Double
    public var patternScale: Double
    public var style: Int = 0
    /// Serialized pattern definition lines as stored in the file
    /// (DWG coordinates, hatch angle/scale already applied; line angle
    /// converted to degrees like DXF group 53). Empty when the writer
    /// stored no definition lines.
    public var patternLines: [DXFHatchPatternLineData] = []
    /// Boundary loops in DWG (OCS) coordinates (bulges as stored).
    public var loops: [CADPolyline]
    /// OCS extrusion (normal); loop points are OCS coordinates at
    /// this elevation.
    public var normal: Vector3 = Vector3(x: 0, y: 0, z: 1)
    public var elevation: Double = 0
}

extension DWGEntityDecoders {

    private static func readHatchBoundaryPath(
        _ r: DWGMergedReader, r2010Plus: Bool
    ) -> (flags: Int32, loop: CADPolyline) {
        let flags = r.readBitLong()
        let isPolyline = flags & 2 != 0
        var vertices: [CADPolylineVertex] = []
        var closed = true
        if !isPolyline {
            let numEdges = Int(r.checkedCount(Int64(r.readBitLong())))
            var points: [Vector3] = []
            for _ in 0..<numEdges {
                switch r.readByte() {
                case 1:
                    let s = r.read2RawDouble()
                    let e = r.read2RawDouble()
                    appendEdgePoint(&points, Vector3(x: s.x, y: s.y, z: 0))
                    appendEdgePoint(&points, Vector3(x: e.x, y: e.y, z: 0))
                case 2:
                    let c = r.read2RawDouble()
                    let radius = r.readBitDouble()
                    let start = r.readBitDouble()
                    let end = r.readBitDouble()
                    let ccw = r.readBit()
                    appendArcPoints(&points, center: c, radius: radius,
                                    start: start, end: end, ccw: ccw)
                case 3:
                    let c = r.read2RawDouble()
                    let major = r.read2RawDouble()
                    let ratio = r.readBitDouble()
                    let start = r.readBitDouble()
                    let end = r.readBitDouble()
                    let ccw = r.readBit()
                    appendEllipsePoints(&points, center: c, major: major,
                                        ratio: ratio, start: start, end: end, ccw: ccw)
                case 4:
                    _ = r.readBitLong() // degree
                    let rational = r.readBit()
                    _ = r.readBit() // periodic
                    let numKnots = Int(r.checkedCount(Int64(r.readBitLong())))
                    let numCtrl = Int(r.checkedCount(Int64(r.readBitLong())))
                    for _ in 0..<numKnots { _ = r.readBitDouble() }
                    var controls: [Vector3] = []
                    for _ in 0..<numCtrl {
                        let pt = r.read2RawDouble()
                        if rational { _ = r.readBitDouble() }
                        controls.append(Vector3(x: pt.x, y: pt.y, z: 0))
                    }
                    var fit: [Vector3] = []
                    if r2010Plus {
                        let numFit = Int(r.checkedCount(Int64(r.readBitLong())))
                        if numFit > 0 {
                            for _ in 0..<numFit {
                                let pt = r.read2RawDouble()
                                fit.append(Vector3(x: pt.x, y: pt.y, z: 0))
                            }
                            _ = r.read2RawDouble()
                            _ = r.read2RawDouble()
                        }
                    }
                    for p in fit.isEmpty ? controls : fit { appendEdgePoint(&points, p) }
                default:
                    break
                }
            }
            // Edge loops are implicitly closed; drop a repeated closing point.
            if points.count > 1, points.first == points.last {
                points.removeLast()
            }
            vertices = points.map { CADPolylineVertex(position: $0) }
        } else {
            let hasBulge = r.readBit()
            closed = r.readBit()
            let numVerts = Int(r.checkedCount(Int64(r.readBitLong())))
            for _ in 0..<numVerts {
                let pt = r.read2RawDouble()
                let bulge = hasBulge ? r.readBitDouble() : 0.0
                vertices.append(CADPolylineVertex(
                    position: Vector3(x: pt.x, y: pt.y, z: 0), bulge: bulge))
            }
        }
        _ = r.checkedCount(Int64(r.readBitLong())) // boundary handle count
        return (flags, CADPolyline(vertices: vertices, isClosed: closed, hatchLoopType: Int(flags)))
    }

    private static func appendEdgePoint(_ points: inout [Vector3], _ p: Vector3) {
        if let last = points.last, last.x == p.x, last.y == p.y, last.z == p.z { return }
        points.append(p)
    }

    private static func arcSweep(start: Double, end: Double, ccw: Bool) -> Double {
        var sweep = end - start
        if ccw {
            while sweep <= 0 { sweep += 2 * .pi }
        } else {
            while sweep >= 0 { sweep -= 2 * .pi }
        }
        return sweep
    }

    private static func appendArcPoints(
        _ points: inout [Vector3], center: DWGPoint2, radius: Double,
        start: Double, end: Double, ccw: Bool
    ) {
        let sweep = arcSweep(start: start, end: end, ccw: ccw)
        let steps = max(2, Int(abs(sweep) / (.pi / 12)))
        for i in 0...steps {
            let t = start + sweep * Double(i) / Double(steps)
            appendEdgePoint(&points, Vector3(
                x: center.x + radius * cos(t), y: center.y + radius * sin(t), z: 0))
        }
    }

    private static func appendEllipsePoints(
        _ points: inout [Vector3], center: DWGPoint2, major: DWGPoint2,
        ratio: Double, start: Double, end: Double, ccw: Bool
    ) {
        let sweep = arcSweep(start: start, end: end, ccw: ccw)
        let steps = max(2, Int(abs(sweep) / (.pi / 12)))
        let minor = DWGPoint2(-major.y * ratio, major.x * ratio)
        for i in 0...steps {
            let t = start + sweep * Double(i) / Double(steps)
            appendEdgePoint(&points, Vector3(
                x: center.x + major.x * cos(t) + minor.x * sin(t),
                y: center.y + major.y * cos(t) + minor.y * sin(t), z: 0))
        }
    }

    // MARK: - Leader (port of acadrust read_leader)

    public struct DWGLeaderData: Sendable {
        public var annotationType: Int16 = 0
        public var pathType: Int16 = 0
        public var vertices: [Vector3] = []
        public var origin: Vector3 = .zero
        public var horizontalDirection: Vector3 = Vector3(x: 1, y: 0, z: 0)
        public var textHeight: Double = 0
        public var textWidth: Double = 0
        public var hooklineOnXDir = false
        /// DXF 75 hookline flag. DWG records do not store it (the two
        /// trailing bits after the arrowhead-type short are zero even
        /// on hookline leaders in AutoCAD-authored files); AutoCAD and
        /// ODA derive it: an MTEXT/tolerance-annotated leader has a
        /// hookline when its last segment is more than 15 degrees from
        /// horizontal. `readLeader` derives it the same way.
        public var hooklineOn = false
        public var arrowheadOn = true
        public var dimasz: Double = 0
        public var annotationHandle: UInt64 = 0
        public var dimstyleHandle: UInt64 = 0
    }

    public static func readLeader(
        _ r: DWGMergedReader, r13_14Only: Bool, r2010Plus: Bool
    ) -> DWGLeaderData {
        var data = DWGLeaderData()
        _ = r.readBit() // unknown bit
        data.annotationType = r.readBitShort()
        data.pathType = r.readBitShort()
        let numPts = Int(r.checkedCount(Int64(r.readBitLong())))
        for _ in 0..<numPts {
            data.vertices.append(r.read3BitDouble())
        }
        data.origin = r.read3BitDouble()
        _ = r.read3BitDouble() // normal
        data.horizontalDirection = r.read3BitDouble()
        _ = r.read3BitDouble() // block offset
        if !r13_14Only || r.main.isAtLeast("AC1014") {
            _ = r.read3BitDouble() // annotation offset (R14+)
        }
        if r13_14Only {
            _ = r.readBitDouble() // dimgap
        }
        if !r2010Plus {
            data.textHeight = r.readBitDouble()
            data.textWidth = r.readBitDouble()
        }
        data.hooklineOnXDir = r.readBit()
        data.arrowheadOn = r.readBit()
        _ = r.readBitShort() // arrowhead type (R13-14) / unknown short
        if r13_14Only {
            data.dimasz = r.readBitDouble()
            _ = r.readBit(); _ = r.readBit()
            _ = r.readBitShort()
            _ = r.readBitShort() // byblock color
            _ = r.readBit(); _ = r.readBit()
        } else {
            _ = r.readBit(); _ = r.readBit()
        }
        data.annotationHandle = r.readHandle()
        data.dimstyleHandle = r.readHandle()
        data.hooklineOn = Self.derivedHooklineOn(data)
        return data
    }

    /// DXF 75 derivation (AutoCAD/ODA `hasHookLine`): only MTEXT (0)
    /// and tolerance (1) annotated leaders hook, and only when the
    /// last segment (the end tangent for a splined leader) is more
    /// than 15 degrees from the horizontal direction. Verified
    /// handle-by-handle against the ODA DXF export of an
    /// AutoCAD-authored AC1027 file (109/109 leaders).
    public static func derivedHooklineOn(_ data: DWGLeaderData) -> Bool {
        guard data.annotationType == 0 || data.annotationType == 1,
              data.vertices.count >= 2,
              let last = data.vertices.last
        else { return false }
        let segment = last - data.vertices[data.vertices.count - 2]
        let segmentLength = segment.magnitude
        guard segmentLength > 1e-12 else { return false }
        let horizontal = data.horizontalDirection
        let horizontalLength = horizontal.magnitude
        guard horizontalLength > 1e-12 else { return false }
        let cosine = abs(segment.dot(horizontal)
            / (segmentLength * horizontalLength))
        let angleDegrees = acos(min(1, cosine)) * 180 / Double.pi
        return angleDegrees > 15
    }

    // MARK: - MultiLeader (port of acadrust read_multileader)

    public struct DWGMultiLeaderData: Sendable {
        public struct Line: Sendable {
            public var points: [Vector3] = []
            public var index: Int32 = 0
            public var pathType: Int16 = 0
            public var arrowheadSize: Double = 0
            public var arrowheadHandle: UInt64 = 0
        }
        public struct Root: Sendable {
            public var connectionPoint: Vector3 = .zero
            public var direction: Vector3 = Vector3(x: 1, y: 0, z: 0)
            public var leaderIndex: Int32 = 0
            public var landingDistance: Double = 0
            public var lines: [Line] = []
        }
        public struct BlockAttribute: Sendable {
            public var definitionHandle: UInt64 = 0
            public var text: String = ""
            public var index: Int16 = 0
            public var width: Double = 0
        }
        // Annotation context
        public var roots: [Root] = []
        public var contextScaleFactor: Double = 1
        public var contentBasePoint: Vector3 = .zero
        public var contextTextHeight: Double = 0
        public var contextArrowheadSize: Double = 0
        public var landingGap: Double = 0
        public var contextLeftAttachment: Int16 = 0
        public var contextRightAttachment: Int16 = 0
        public var contextTextAlignment: Int16 = 0
        public var hasText = false
        public var text: String = ""
        public var contextTextStyleHandle: UInt64 = 0
        public var textLocation: Vector3 = .zero
        public var textDirection: Vector3 = Vector3(x: 1, y: 0, z: 0)
        public var textRotation: Double = 0
        public var textWidth: Double = 0
        public var contextTextAttachmentPoint: Int16 = 1
        public var textFlowDirection: Int16 = 5
        public var hasBlock = false
        public var contextBlockHandle: UInt64 = 0
        public var blockLocation: Vector3 = .zero
        public var contextBlockScale: Vector3 = Vector3(x: 1, y: 1, z: 1)
        public var contextBlockRotation: Double = 0
        public var basePoint: Vector3 = .zero
        public var baseDirection: Vector3 = .zero
        public var contextTopAttachment: Int16 = 9
        public var contextBottomAttachment: Int16 = 9
        // Common data
        public var styleHandle: UInt64 = 0
        public var pathType: Int16 = 0
        public var enableLanding = true
        public var enableDogleg = true
        public var doglegLength: Double = 0
        public var arrowheadHandle: UInt64 = 0
        public var arrowheadSize: Double = 0
        public var contentType: Int16 = 0
        public var textStyleHandle: UInt64 = 0
        public var leftAttachment: Int16 = 0
        public var rightAttachment: Int16 = 0
        public var textAngleType: Int16 = 0
        public var textAlignment: Int16 = 0
        public var textFrame = false
        public var blockContentHandle: UInt64 = 0
        public var blockScale: Vector3 = Vector3(x: 1, y: 1, z: 1)
        public var blockRotation: Double = 0
        public var blockAttributes: [BlockAttribute] = []
        public var textDirectionNegative = false
        public var textAttachmentPoint: Int16 = 1
        public var scaleFactor: Double = 1
        public var textAttachmentDirection: Int16 = 0
        public var bottomAttachment: Int16 = 9
        public var topAttachment: Int16 = 9
        public var extendLeaderToText = false
    }

    public static func readMultiLeader(_ r: DWGMergedReader) -> DWGMultiLeaderData {
        let r2010Plus = r.main.isAtLeast("AC1024")
        var d = DWGMultiLeaderData()
        if r2010Plus { _ = r.readBitShort() } // dwg version

        // Annotation context: leader roots, then content.
        let rootCount = Int(r.checkedCount(Int64(r.readBitLong())))
        for _ in 0..<rootCount {
            var root = DWGMultiLeaderData.Root()
            _ = r.readBit() // content valid
            _ = r.readBit() // unknown
            root.connectionPoint = r.read3BitDouble()
            root.direction = r.read3BitDouble()
            let bpCount = Int(r.checkedCount(Int64(r.readBitLong())))
            for _ in 0..<bpCount {
                _ = r.read3BitDouble()
                _ = r.read3BitDouble()
            }
            root.leaderIndex = r.readBitLong()
            root.landingDistance = r.readBitDouble()
            let lineCount = Int(r.checkedCount(Int64(r.readBitLong())))
            for _ in 0..<lineCount {
                var line = DWGMultiLeaderData.Line()
                let ptCount = Int(r.checkedCount(Int64(r.readBitLong())))
                for _ in 0..<ptCount { line.points.append(r.read3BitDouble()) }
                let breakCount = Int(r.checkedCount(Int64(r.readBitLong())))
                for _ in 0..<breakCount {
                    _ = r.readBitLong() // segment index
                    let sepCount = Int(r.checkedCount(Int64(r.readBitLong())))
                    for _ in 0..<sepCount {
                        _ = r.read3BitDouble()
                        _ = r.read3BitDouble()
                    }
                }
                line.index = r.readBitLong()
                if r2010Plus {
                    line.pathType = r.readBitShort()
                    _ = r.readCmColor() // line color
                    _ = r.readHandle() // linetype
                    _ = r.readBitLong() // lineweight
                    line.arrowheadSize = r.readBitDouble()
                    line.arrowheadHandle = r.readHandle()
                    _ = r.readBitLong() // override flags
                }
                root.lines.append(line)
            }
            if r2010Plus { _ = r.readBitShort() } // text attachment direction
            d.roots.append(root)
        }
        d.contextScaleFactor = r.readBitDouble()
        d.contentBasePoint = r.read3BitDouble()
        d.contextTextHeight = r.readBitDouble()
        d.contextArrowheadSize = r.readBitDouble()
        d.landingGap = r.readBitDouble()
        d.contextLeftAttachment = r.readBitShort()
        d.contextRightAttachment = r.readBitShort()
        d.contextTextAlignment = r.readBitShort()
        _ = r.readBitShort() // block connection type
        d.hasText = r.readBit()
        if d.hasText {
            d.text = r.readVariableText()
            _ = r.read3BitDouble() // text normal
            d.contextTextStyleHandle = r.readHandle()
            d.textLocation = r.read3BitDouble()
            d.textDirection = r.read3BitDouble()
            d.textRotation = r.readBitDouble()
            d.textWidth = r.readBitDouble()
            _ = r.readBitDouble() // boundary height
            _ = r.readBitDouble() // line spacing factor
            _ = r.readBitShort() // line spacing style
            _ = r.readCmColor() // text color
            d.contextTextAttachmentPoint = r.readBitShort()
            d.textFlowDirection = r.readBitShort()
            _ = r.readCmColor() // background fill color
            _ = r.readBitDouble() // background scale
            _ = r.readBitLong() // background transparency
            _ = r.readBit() // background fill enabled
            _ = r.readBit() // background mask fill
            _ = r.readBitShort() // column type
            _ = r.readBit() // text height automatic
            _ = r.readBitDouble() // column width
            _ = r.readBitDouble() // column gutter
            _ = r.readBit() // column flow reversed
            let colCount = Int(r.checkedCount(Int64(r.readBitLong())))
            for _ in 0..<colCount { _ = r.readBitDouble() }
            _ = r.readBit() // word break
            _ = r.readBit() // unknown text bit
        } else {
            d.hasBlock = r.readBit()
            if d.hasBlock {
                d.contextBlockHandle = r.readHandle()
                _ = r.read3BitDouble() // block normal
                d.blockLocation = r.read3BitDouble()
                d.contextBlockScale = r.read3BitDouble()
                d.contextBlockRotation = r.readBitDouble()
                _ = r.readCmColor() // block color
                for _ in 0..<16 { _ = r.readBitDouble() } // transform matrix
            }
        }
        d.basePoint = r.read3BitDouble()
        d.baseDirection = r.read3BitDouble()
        _ = r.read3BitDouble() // base vertical
        _ = r.readBit() // normal reversed
        if r2010Plus {
            d.contextTopAttachment = r.readBitShort()
            d.contextBottomAttachment = r.readBitShort()
        }

        // Common data. Handles continue in handle-stream order.
        d.styleHandle = r.readHandle()
        _ = r.readBitLong() // property override flags
        d.pathType = r.readBitShort()
        _ = r.readCmColor() // line color
        _ = r.readHandle() // linetype
        _ = r.readBitLong() // lineweight
        d.enableLanding = r.readBit()
        d.enableDogleg = r.readBit()
        d.doglegLength = r.readBitDouble()
        d.arrowheadHandle = r.readHandle()
        d.arrowheadSize = r.readBitDouble()
        d.contentType = r.readBitShort()
        d.textStyleHandle = r.readHandle()
        d.leftAttachment = r.readBitShort()
        d.rightAttachment = r.readBitShort()
        d.textAngleType = r.readBitShort()
        d.textAlignment = r.readBitShort()
        _ = r.readCmColor() // text color
        d.textFrame = r.readBit()
        d.blockContentHandle = r.readHandle()
        _ = r.readCmColor() // block content color
        d.blockScale = r.read3BitDouble()
        d.blockRotation = r.readBitDouble()
        _ = r.readBitShort() // block connection type
        _ = r.readBit() // enable annotation scale
        if !r2010Plus {
            let ahCount = Int(r.checkedCount(Int64(r.readBitLong())))
            for _ in 0..<ahCount {
                _ = r.readBit()
                _ = r.readHandle()
            }
        }
        let baCount = Int(r.checkedCount(Int64(r.readBitLong())))
        for _ in 0..<baCount {
            var ba = DWGMultiLeaderData.BlockAttribute()
            ba.definitionHandle = r.readHandle()
            ba.text = r.readVariableText()
            ba.index = r.readBitShort()
            ba.width = r.readBitDouble()
            d.blockAttributes.append(ba)
        }
        d.textDirectionNegative = r.readBit()
        _ = r.readBitShort() // text align in IPE
        d.textAttachmentPoint = r.readBitShort()
        d.scaleFactor = r.readBitDouble()
        if r2010Plus {
            d.textAttachmentDirection = r.readBitShort()
            d.bottomAttachment = r.readBitShort()
            d.topAttachment = r.readBitShort()
        }
        if r.main.isAtLeast("AC1027") {
            d.extendLeaderToText = r.readBit()
        }
        return d
    }

    public static func readHatch(
        _ r: DWGMergedReader, r2004Plus: Bool, r2010Plus: Bool
    ) -> DWGHatchData {
        if r2004Plus {
            _ = r.readBitLong() // gradient flag
            _ = r.readBitLong() // reserved
            _ = r.readBitDouble()
            _ = r.readBitDouble()
            _ = r.readBitLong()
            _ = r.readBitDouble()
            let numColors = Int(r.checkedCount(Int64(r.readBitLong())))
            for _ in 0..<numColors {
                _ = r.readBitDouble()
                _ = r.readCmColorWithNames()
            }
            _ = r.readVariableText() // gradient name
        }
        let elevation = r.readBitDouble()
        let normal = r.read3BitDouble()
        let patternName = r.readVariableText()
        let isSolid = r.readBit()
        _ = r.readBit() // associative
        let numPaths = Int(r.checkedCount(Int64(r.readBitLong())))
        var loops: [CADPolyline] = []
        var hasDerived = false
        for _ in 0..<numPaths {
            let path = readHatchBoundaryPath(r, r2010Plus: r2010Plus)
            if path.flags & 4 != 0 { hasDerived = true }
            loops.append(path.loop)
        }
        let style = Int(r.readBitShort()) // style
        _ = r.readBitShort() // pattern type
        var patternAngle = 0.0
        var patternScale = 1.0
        var patternLines: [DXFHatchPatternLineData] = []
        if !isSolid {
            patternAngle = r.readBitDouble()
            patternScale = r.readBitDouble()
            _ = r.readBit() // double
            let numLines = Int(r.readBitShort())
            for _ in 0..<max(0, numLines) {
                // DWG stores the line angle in radians; keep the
                // DXF-style degrees so DWG and DXF definition lines
                // share one normalization path.
                let lineAngleDegrees = r.readBitDouble() * 180.0 / .pi
                let base = r.read2BitDouble()
                let offset = r.read2BitDouble()
                let numDashes = Int(r.readBitShort())
                var dashes: [Double] = []
                for _ in 0..<max(0, numDashes) { dashes.append(r.readBitDouble()) }
                patternLines.append(DXFHatchPatternLineData(
                    angle: lineAngleDegrees,
                    base: Vector3(x: base.x, y: base.y, z: 0),
                    offset: Vector3(x: offset.x, y: offset.y, z: 0),
                    dashes: dashes))
            }
        }
        if hasDerived { _ = r.readBitDouble() } // pixel size
        let numSeeds = Int(r.checkedCount(Int64(r.readBitLong())))
        for _ in 0..<numSeeds { _ = r.read2RawDouble() }
        return DWGHatchData(
            patternName: patternName, isSolid: isSolid,
            patternAngle: patternAngle, patternScale: patternScale,
            style: style, patternLines: patternLines, loops: loops,
            normal: normal, elevation: elevation)
    }
}

// MARK: - Tables

public struct DWGLayerData: Sendable {
    public var name: String
    public var frozen: Bool
    public var off: Bool
    public var frozenInNewVP: Bool
    public var locked: Bool
    public var plottable: Bool
    /// DWG lineweight index (bits 5-9 of the R2000+ values short).
    public var lineWeightIndex: UInt8
    public var color: DWGColorValue
    public var linetypeHandle: UInt64
}

/// VPORT table entry (type 65), minimal fields for saved-view
/// restore: view center/height plus direction and twist gates.
public struct DWGVPortData: Sendable {
    public var name: String = ""
    public var viewHeight: Double = 0
    public var viewCenter: Vector3 = .zero
    public var viewDirection: Vector3 = Vector3(x: 0, y: 0, z: 1)
    public var twistAngle: Double = 0
}

public struct DWGLayoutData: Sendable {
    public var name: String = ""
    public var tabOrder: Int16 = 0
    public var blockRecordHandle: UInt64 = 0
    // AcDbPlotSettings prefix (field order mirrors the DXF codes in
    // DXFReader.parseLayout; verified against ODA DXF exports).
    public var pageSetupName: String = "" // 1
    public var plotConfigName: String = "" // 2 (printer)
    public var plotFlags: Int16 = 0 // 70
    public var marginL: Double = 0 // 40
    public var marginB: Double = 0 // 41
    public var marginR: Double = 0 // 42
    public var marginT: Double = 0 // 43
    public var paperWidth: Double = 0 // 44
    public var paperHeight: Double = 0 // 45
    public var canonicalMediaName: String = "" // 4 (paper size name)
    public var plotOriginX: Double = 0 // 46
    public var plotOriginY: Double = 0 // 47
    public var plotPaperUnits: Int16 = 0 // 72
    public var plotRotation: Int16 = 0 // 73
    public var plotType: Int16 = 5 // 74
    public var windowMinX: Double = 0 // 48
    public var windowMinY: Double = 0 // 49
    public var windowMaxX: Double = 0 // 140
    public var windowMaxY: Double = 0 // 141
    public var plotViewName: String = "" // 6 (string form, R13-R2000 only)
    public var customScaleNumerator: Double = 1 // 142
    public var customScaleDenominator: Double = 1 // 143
    public var styleSheet: String = "" // 7
    public var standardScaleType: Int16 = 0 // 75
    public var standardScaleFactor: Double = 1 // 147
    public var paperImageOriginX: Double = 0 // 148
    public var paperImageOriginY: Double = 0 // 149
    public var shadePlotMode: Int16 = 0 // 76
    public var shadePlotResolution: Int16 = 2 // 77
    public var shadePlotCustomDPI: Int16 = 300 // 78
    // AcDbLayout half.
    public var layoutFlags: Int16 = 0 // 70 (post-marker)
    public var insertionBase: Vector3 = .zero // 12,22,32
    public var minimumLimits: Vector3 = .zero // 10,20
    public var maximumLimits: Vector3 = Vector3(x: 12, y: 9, z: 0) // 11,21
    public var lastViewportHandle: UInt64 = 0 // 331
    public var viewportHandles: [UInt64] = [] // R2004+ viewport list
}

public struct DWGBlockHeaderData: Sendable {
    public var name: String
    public var anonymous: Bool
    public var hasAttributes: Bool
    public var isXref: Bool
    public var isXrefOverlay: Bool
    public var basePoint: Vector3
    public var xrefPath: String
    public var entityHandles: [UInt64]
    public var layoutHandle: UInt64?
    public var units: Int16?
}

public struct DWGTextStyleData: Sendable {
    public var name: String
    public var fontFile: String
    public var bigFontFile: String
    public var height: Double
    public var widthFactor: Double
    public var obliqueAngle: Double
}

public enum DWGTableDecoders {

    static func readXrefTableFlags(_ r: DWGMergedReader, r2007Plus: Bool) -> Bool {
        if r2007Plus {
            return r.readBitShort() == 256
        }
        _ = r.readBit()
        _ = r.readBitShort()
        return r.readBit()
    }

    public static func readTableControl(_ r: DWGMergedReader) -> [UInt64] {
        let count = r.checkedCount(Int64(r.readBitLong()))
        var handles: [UInt64] = []
        for _ in 0..<count { handles.append(r.readHandle()) }
        return handles
    }

    public static func readBlockControl(
        _ r: DWGMergedReader
    ) -> (entries: [UInt64], modelSpace: UInt64, paperSpace: UInt64) {
        let entries = readTableControl(r)
        return (entries, r.readHandle(), r.readHandle())
    }

    public static func readLayer(
        _ r: DWGMergedReader, r2000Plus: Bool, r2007Plus: Bool, r2013Plus: Bool
    ) -> DWGLayerData {
        let name = r.readVariableText()
        _ = readXrefTableFlags(r, r2007Plus: r2007Plus)
        var frozen = false, off = false, frozenNewVP = false, locked = false
        var plottable = true
        var lineWeightIndex: UInt8 = 0
        if r2000Plus {
            let values = r.readBitShort()
            lineWeightIndex = UInt8((values >> 5) & 0x1F)
            frozen = values & 0b0001 != 0
            off = values & 0b0010 != 0
            frozenNewVP = values & 0b0100 != 0
            locked = values & 0b1000 != 0
            plottable = values & 0b10000 != 0
        } else {
            frozen = r.readBit()
            off = r.readBit()
            frozenNewVP = r.readBit()
            locked = r.readBit()
        }
        let color = r.readCmColor()
        _ = r.readHandle() // xref block handle
        if r2000Plus { _ = r.readHandle() } // plotstyle
        if r2007Plus { _ = r.readHandle() } // material
        let linetypeHandle = r.readHandle()
        if r2013Plus { _ = r.readHandle() } // unknown
        return DWGLayerData(
            name: name, frozen: frozen, off: off,
            frozenInNewVP: frozenNewVP, locked: locked,
            plottable: plottable, lineWeightIndex: lineWeightIndex,
            color: color, linetypeHandle: linetypeHandle)
    }

    /// DIMSTYLE entry (type 45), decoded into the DXF-side entry
    /// so DXFImporter.convertDimensionStyles applies unchanged.
    /// Field order mirrors DWGObjectWriter.writeDimStyleEntry
    /// (DXF group codes in comments).
    public static func readDimStyle(
        _ r: DWGMergedReader, r2007Plus: Bool, r2010Plus: Bool
    ) -> DXFDimstyleEntry {
        let e = DXFDimstyleEntry()
        e.name = r.readVariableText()
        _ = readXrefTableFlags(r, r2007Plus: r2007Plus)
        e.dimpost = r.readVariableText() // 3
        e.dimapost = r.readVariableText() // 4
        e.dimscale = r.readBitDouble() // 40
        e.dimasz = r.readBitDouble() // 41
        e.dimexo = r.readBitDouble() // 42
        e.dimdli = r.readBitDouble() // 43
        e.dimexe = r.readBitDouble() // 44
        e.dimrnd = r.readBitDouble() // 45
        e.dimdle = r.readBitDouble() // 46
        e.dimtp = r.readBitDouble() // 47
        e.dimtm = r.readBitDouble() // 48
        if r2007Plus {
            e.dimfxl = r.readBitDouble() // 49
            _ = r.readBitDouble() // DIMJOGANG (50)
            _ = r.readBitShort() // DIMTFILL (69)
            _ = r.readCmColor() // DIMTFILLCLR (70)
        }
        e.dimtol = r.readBit() ? 1 : 0 // 71
        e.dimlim = r.readBit() ? 1 : 0 // 72
        e.dimtih = r.readBit() ? 1 : 0 // 73
        e.dimtoh = r.readBit() ? 1 : 0 // 74
        e.dimse1 = r.readBit() ? 1 : 0 // 75
        e.dimse2 = r.readBit() ? 1 : 0 // 76
        e.dimtad = Int(r.readBitShort()) // 77
        e.dimzin = Int(r.readBitShort()) // 78
        e.dimazin = Int(r.readBitShort()) // 79
        if r2007Plus { _ = r.readBitShort() } // DIMARCSYM
        e.dimtxt = r.readBitDouble() // 140
        e.dimcen = r.readBitDouble() // 141
        e.dimtsz = r.readBitDouble() // 142
        e.dimaltf = r.readBitDouble() // 143
        e.dimlfac = r.readBitDouble() // 144
        e.dimtvp = r.readBitDouble() // 145
        e.dimtfac = r.readBitDouble() // 146
        e.dimgap = r.readBitDouble() // 147
        e.dimaltrnd = r.readBitDouble() // 148
        e.dimalt = r.readBit() ? 1 : 0 // 170
        e.dimaltd = Int(r.readBitShort()) // 171
        e.dimtofl = r.readBit() ? 1 : 0 // 172
        e.dimsah = r.readBit() ? 1 : 0 // 173
        e.dimtix = r.readBit() ? 1 : 0 // 174
        e.dimsoxd = r.readBit() ? 1 : 0 // 175
        _ = r.readCmColor() // DIMCLRD (176)
        _ = r.readCmColor() // DIMCLRE (177)
        _ = r.readCmColor() // DIMCLRT (178)
        e.dimadec = Int(r.readBitShort()) // 179
        e.dimdec = Int(r.readBitShort()) // 271
        e.dimtdec = Int(r.readBitShort()) // 272
        e.dimaltu = Int(r.readBitShort()) // 273
        e.dimalttd = Int(r.readBitShort()) // 274
        e.dimaunit = Int(r.readBitShort()) // 275
        e.dimfrac = Int(r.readBitShort()) // 276
        e.dimlunit = Int(r.readBitShort()) // 277
        e.dimdsep = Int(r.readBitShort()) // 278
        e.dimtmove = Int(r.readBitShort()) // 279
        e.dimjust = Int(r.readBitShort()) // 280
        e.dimsd1 = r.readBit() ? 1 : 0 // 281
        e.dimsd2 = r.readBit() ? 1 : 0 // 282
        e.dimtolj = Int(r.readBitShort()) // 283
        e.dimtzin = Int(r.readBitShort()) // 284
        e.dimaltz = Int(r.readBitShort()) // 285
        e.dimaltttz = Int(r.readBitShort()) // 286
        e.dimupt = r.readBit() ? 1 : 0 // 288
        e.dimatfit = Int(r.readBitShort()) // 289
        if r2007Plus { e.dimfxlon = r.readBit() ? 1 : 0 } // 290
        if r2010Plus {
            _ = r.readBit() // DIMTXTDIRECTION
            _ = r.readBitDouble() // DIMALTMZF
            _ = r.readVariableText() // DIMALTMZS
            _ = r.readBitDouble() // DIMMZF
            _ = r.readVariableText() // DIMMZS
        }
        e.dimlwd = Int(r.readBitShort()) // 371
        e.dimlwe = Int(r.readBitShort()) // 372
        _ = r.readBit() // unknown
        _ = r.readHandle() // xref
        e.dimtxstyHandle = UInt32(clamping: r.readHandle()) // 340
        e.dimldrblkHandle = UInt32(clamping: r.readHandle()) // 341
        e.dimblkHandle = UInt32(clamping: r.readHandle()) // 342
        e.dimblk1Handle = UInt32(clamping: r.readHandle()) // 343
        e.dimblk2Handle = UInt32(clamping: r.readHandle()) // 344
        if r2007Plus {
            _ = r.readHandle() // DIMLTYPE (345)
            _ = r.readHandle() // DIMLTEX1 (346)
            _ = r.readHandle() // DIMLTEX2 (347)
        }
        return e
    }

    /// VIEWPORT entity (type 34), decoded into the DXF-side field
    /// carrier (DXF group semantics: paper center/size in DXF Y-up
    /// paper space, view center/target in DXF model space, twist
    /// in degrees) so DXFImporter's SheetViewport pipeline applies
    /// unchanged. Only sheet-assembly fields are retained; the
    /// remaining UCS/shade/lighting tail is not consumed (records
    /// are size-framed, so under-reading is safe).
    public static func readViewport(
        _ r: DWGMergedReader, r2000Plus: Bool, r2004Plus: Bool,
        r2007Plus: Bool
    ) -> DXFViewportEntity {
        // Field order verified bit-exactly against ODA-generated
        // AC1027/AC1018 fixtures (distinctive center/size/target/
        // twist/height/frozen-handle/flags values round-tripped
        // DXF->DWG->DXF). DWG stores no DXF 68/69: ODA renumbers
        // IDs on DXF export, so status derives from flags bit
        // 0x20000 ("turns the viewport off") and IDs are assigned
        // by the builder in layout order (first = system ID 1).
        let vp = DXFViewportEntity()
        vp.basePoint = r.read3BitDouble() // 10,20,30 paper center
        vp.psWidth = r.readBitDouble() // 40
        vp.psHeight = r.readBitDouble() // 41
        vp.viewTarget = r.read3BitDouble() // 17,27,37
        _ = r.read3BitDouble() // view direction (16,26,36)
        vp.twistAngle = r.readBitDouble() * 180.0 / .pi // 51 (DWG radians -> DXF degrees)
        vp.viewHeight = r.readBitDouble() // 45
        _ = r.readBitDouble() // perspective lens length (42)
        _ = r.readBitDouble() // front clip Z (43)
        _ = r.readBitDouble() // back clip Z (44)
        _ = r.readBitDouble() // snap angle (50)
        let viewCenter = r.read2RawDouble() // 12,22
        vp.centerPX = viewCenter.x
        vp.centerPY = viewCenter.y
        _ = r.read2RawDouble() // snap base (13,23)
        _ = r.read2RawDouble() // snap spacing (14,24)
        _ = r.read2RawDouble() // grid spacing (15,25)
        _ = r.readBitShort() // circle sides (72)
        // R2007+ only (DXF code 61 in ODA/Zephyr emission order);
        // AC1018 records go straight to the frozen-layer count
        // (verified: pre-R2007 the next BL reads as the count and
        // the flags BL follows immediately).
        if r2007Plus { _ = r.readBitLong() }
        // Frozen layers (331): count + handles.
        let frozenCount = Int(r.checkedCount(Int64(r.readBitLong())))
        for _ in 0..<frozenCount {
            vp.frozenLayerHandles.append(UInt32(clamping: r.readHandle()))
            if r.hasError { break }
        }
        vp.vpStatusFlags = Int(r.readBitLong()) // 90
        // Remaining tail (style sheet, render mode, UCS, lighting,
        // clip/background handles) is not consumed.
        vp.vpStatus = (vp.vpStatusFlags & 0x20000) != 0 ? 0 : 2
        vp.vpID = 0 // builder assigns (system = 1, then DXF normalization)
        return vp
    }

    /// LTYPE entry (type 57): name + dash lengths. Complex dash
    /// elements (shape/text) are consumed per the DWG spec dash
    /// sub-record so the stream stays aligned; only the signed
    /// dash lengths are retained (matching DXFReader's `path`).
    public static func readLineType(
        _ r: DWGMergedReader, r2007Plus: Bool
    ) -> (name: String, path: [Double]) {
        let name = r.readVariableText()
        _ = readXrefTableFlags(r, r2007Plus: r2007Plus)
        _ = r.readVariableText() // description (3)
        _ = r.readBitDouble() // pattern length (40)
        _ = r.readByte() // alignment (72)
        let numDashes = Int(r.readByte()) // number of dashes (73)
        var path: [Double] = []
        for _ in 0..<min(numDashes, 256) {
            // Segment layout (136-bit tail for zero segments,
            // verified bit-exactly against ODA DXF dash values):
            // BD length, BS complex code, 2RD offset, BD scale,
            // BD rotation, BS shape number.
            let length = r.readBitDouble() // dash length (49)
            let code = r.readBitShort() // complex code (74)
            _ = r.readRawDouble() // offset x (44)
            _ = r.readRawDouble() // offset y (45)
            _ = r.readBitDouble() // scale (46)
            _ = r.readBitDouble() // rotation (50)
            _ = r.readBitShort() // shape number (75)
            if code & 4 != 0 { _ = r.readVariableText() } // text (9)
            _ = r.readHandle() // segment style handle (340), always present
            path.append(length)
            if r.hasError { break }
        }
        if !r2007Plus { _ = r.readBytes(256) }
        _ = r.readHandle() // xref handle
        return (name, path)
    }

    public static func readTextStyle(
        _ r: DWGMergedReader, r2007Plus: Bool
    ) -> DWGTextStyleData {
        let name = r.readVariableText()
        _ = readXrefTableFlags(r, r2007Plus: r2007Plus)
        _ = r.readBit() // shape file
        _ = r.readBit() // vertical
        let height = r.readBitDouble()
        let widthFactor = r.readBitDouble()
        let oblique = r.readBitDouble()
        _ = r.readByte() // generation
        _ = r.readBitDouble() // last height
        let fontFile = r.readVariableText()
        let bigFontFile = r.readVariableText()
        _ = r.readHandle() // xref handle
        return DWGTextStyleData(
            name: name, fontFile: fontFile, bigFontFile: bigFontFile,
            height: height, widthFactor: widthFactor, obliqueAngle: oblique)
    }

    /// VPORT entry (type 65), prefix fields only (port of acadrust
    /// read_vport): TV name, xref flags, BD view height, BD view
    /// width, 2RD view center, 3BD target, 3BD direction, BD twist.
    /// The remaining snap/grid/ucs fields are not consumed.
    public static func readVPort(
        _ r: DWGMergedReader, r2007Plus: Bool
    ) -> DWGVPortData {
        var vport = DWGVPortData()
        vport.name = r.readVariableText()
        _ = readXrefTableFlags(r, r2007Plus: r2007Plus)
        vport.viewHeight = r.readBitDouble()
        _ = r.readBitDouble() // view width (aspect * height)
        let center = r.read2RawDouble()
        vport.viewCenter = Vector3(x: center.x, y: center.y, z: 0)
        _ = r.read3BitDouble() // view target (not added to center)
        vport.viewDirection = r.read3BitDouble()
        vport.twistAngle = r.readBitDouble()
        return vport
    }

    /// AcDbPlotSettings data shared by LAYOUT (type 82) and
    /// standalone PLOTSETTINGS objects (named page setups),
    /// retained field-by-field (port of acadrust
    /// read_plot_settings_data, cross-checked against
    /// DXFReader.parseLayout codes and ODA DXF exports).
    public static func readPlotSettingsPrefix(
        _ r: DWGMergedReader, r2004Plus: Bool, r2007Plus: Bool,
        r13_15Only: Bool, into layout: inout DWGLayoutData
    ) {
        layout.pageSetupName = r.readVariableText() // 1
        layout.plotConfigName = r.readVariableText() // 2 printer name
        layout.plotFlags = r.readBitShort() // 70
        layout.marginL = r.readBitDouble() // 40
        layout.marginB = r.readBitDouble() // 41
        layout.marginR = r.readBitDouble() // 42
        layout.marginT = r.readBitDouble() // 43
        layout.paperWidth = r.readBitDouble() // 44
        layout.paperHeight = r.readBitDouble() // 45
        layout.canonicalMediaName = r.readVariableText() // 4 paper size name
        layout.plotOriginX = r.readBitDouble() // 46
        layout.plotOriginY = r.readBitDouble() // 47
        layout.plotPaperUnits = r.readBitShort() // 72
        layout.plotRotation = r.readBitShort() // 73
        layout.plotType = r.readBitShort() // 74
        layout.windowMinX = r.readBitDouble() // 48
        layout.windowMinY = r.readBitDouble() // 49
        layout.windowMaxX = r.readBitDouble() // 140
        layout.windowMaxY = r.readBitDouble() // 141
        if r13_15Only { layout.plotViewName = r.readVariableText() } // 6
        layout.customScaleNumerator = r.readBitDouble() // 142
        layout.customScaleDenominator = r.readBitDouble() // 143
        layout.styleSheet = r.readVariableText() // 7
        layout.standardScaleType = r.readBitShort() // 75
        layout.standardScaleFactor = r.readBitDouble() // 147
        layout.paperImageOriginX = r.readBitDouble() // 148
        layout.paperImageOriginY = r.readBitDouble() // 149
        if r2004Plus {
            layout.shadePlotMode = r.readBitShort() // 76
            layout.shadePlotResolution = r.readBitShort() // 77
            layout.shadePlotCustomDPI = r.readBitShort() // 78
            _ = r.readHandle() // plot view
        }
        if r2007Plus { _ = r.readHandle() } // visual style
    }

    /// LAYOUT object (type 82): plot-settings prefix, then the
    /// layout half (name, tab order, limits, block record and
    /// viewport handles).
    public static func readLayout(
        _ r: DWGMergedReader, r2004Plus: Bool, r2007Plus: Bool,
        r13_15Only: Bool
    ) -> DWGLayoutData {
        var layout = DWGLayoutData()
        readPlotSettingsPrefix(
            r, r2004Plus: r2004Plus, r2007Plus: r2007Plus,
            r13_15Only: r13_15Only, into: &layout)

        layout.name = r.readVariableText()
        layout.tabOrder = r.readBitShort()
        layout.layoutFlags = r.readBitShort() // 70 post-marker
        layout.insertionBase = r.read3BitDouble() // 12,22,32
        let limitMinX = r.readRawDouble() // 10
        let limitMinY = r.readRawDouble() // 20
        let limitMaxX = r.readRawDouble() // 11
        let limitMaxY = r.readRawDouble() // 21
        layout.minimumLimits = Vector3(x: limitMinX, y: limitMinY, z: 0)
        layout.maximumLimits = Vector3(x: limitMaxX, y: limitMaxY, z: 0)
        _ = r.read3BitDouble() // ucs origin
        _ = r.read3BitDouble() // x axis
        _ = r.read3BitDouble() // y axis
        _ = r.readBitDouble() // elevation
        _ = r.readBitShort() // ucs ortho type
        _ = r.read3BitDouble() // min extents
        _ = r.read3BitDouble() // max extents
        let viewportCount = r2004Plus
            ? Int(r.checkedCount(Int64(r.readBitLong()))) : 0
        layout.blockRecordHandle = r.readHandle()
        layout.lastViewportHandle = r.readHandle() // 331
        _ = r.readHandle() // base ucs
        _ = r.readHandle() // named ucs
        if r2004Plus {
            for _ in 0..<viewportCount {
                layout.viewportHandles.append(r.readHandle())
            }
        }
        return layout
    }

    public static func readBlockHeader(
        _ r: DWGMergedReader,
        r2000Plus: Bool, r2004Plus: Bool, r2007Plus: Bool, r13_15Only: Bool
    ) -> DWGBlockHeaderData {
        let name = r.readVariableText()
        _ = readXrefTableFlags(r, r2007Plus: r2007Plus)
        let anonymous = r.readBit()
        let hasAttributes = r.readBit()
        let isXref = r.readBit()
        let isOverlay = r.readBit()
        if r2000Plus { _ = r.readBit() } // loaded
        let ownedCount: Int64? = (r2004Plus && !isXref && !isOverlay)
            ? r.checkedCount(Int64(r.readBitLong())) : nil
        let basePoint = r.read3BitDouble()
        let xrefPath = r.readVariableText()
        var insertCount = 0
        if r2000Plus {
            while true {
                let b = r.readByte()
                if b == 0 { break }
                insertCount += 1
                if insertCount > 4096 { break }
            }
            _ = r.readVariableText() // description
            let previewSize = r.checkedCount(Int64(r.readBitLong()))
            for _ in 0..<previewSize { _ = r.readByte() }
        }
        var units: Int16?
        if r2007Plus {
            units = r.readBitShort()
            _ = r.readBit() // explodable
            _ = r.readByte() // scale uniformly
        }
        _ = r.readHandle() // null handle
        _ = r.readHandle() // block entity handle
        if r13_15Only && !isXref && !isOverlay {
            _ = r.readHandle()
            _ = r.readHandle()
        }
        var entityHandles: [UInt64] = []
        if r2004Plus, let count = ownedCount {
            for _ in 0..<count { entityHandles.append(r.readHandle()) }
        }
        _ = r.readHandle() // endblk
        if r2000Plus {
            for _ in 0..<insertCount { _ = r.readHandle() }
        }
        let layoutHandle: UInt64? = r2000Plus ? r.readHandle() : nil
        return DWGBlockHeaderData(
            name: name, anonymous: anonymous, hasAttributes: hasAttributes,
            isXref: isXref, isXrefOverlay: isOverlay, basePoint: basePoint,
            xrefPath: xrefPath, entityHandles: entityHandles,
            layoutHandle: layoutHandle, units: units)
    }

    /// AcDbDictionary entries: BL count, R2000+ BS duplicate
    /// cloning + RC hard-owner flag, then (TV name, H handle) pairs.
    public static func readDictionary(
        _ r: DWGMergedReader, r2000Plus: Bool
    ) -> [(name: String, handle: UInt64)] {
        let count = Int(r.checkedCount(Int64(r.readBitLong())))
        if r2000Plus {
            _ = r.readBitShort() // duplicate cloning
            _ = r.readByte() // hard owner
        }
        var entries: [(name: String, handle: UInt64)] = []
        entries.reserveCapacity(count)
        for _ in 0..<count {
            let name = r.readVariableText()
            let handle = r.readHandle()
            entries.append((name, handle))
            if r.hasError { break }
        }
        return entries
    }

    /// Extract the concatenated string payload of an AcDbXrecord
    /// (type 79). Body: BL data-byte count, then a byte-oriented
    /// resbuf blob in the main stream: RS group code + value items
    /// (strings are RS char count + UTF-16 bytes on R2007+, raw
    /// code-page bytes before). Unknown item codes stop the walk;
    /// strings collected so far are still returned. Used for the
    /// MTEXT extension-dictionary "ACAD_MTEXT_2008_RT" records,
    /// whose single group-1 string carries the full contents
    /// (including `\p` paragraph codes the legacy MTEXT text
    /// field omits).
    public static func readXrecordText(
        _ r: DWGMergedReader, r2007Plus: Bool
    ) -> String? {
        let numBytes = r.readBitLong()
        guard numBytes > 0, numBytes <= 16_777_216, !r.hasError else { return nil }
        let blob = r.readBytes(Int(numBytes))
        guard !r.hasError, blob.count == Int(numBytes) else { return nil }

        func u16(_ i: Int) -> Int { Int(blob[i]) | (Int(blob[i + 1]) << 8) }
        var parts: [String] = []
        var i = 0
        while i + 1 < blob.count {
            let code = u16(i)
            i += 2
            switch code {
            case 1, 2, 3, 6, 7, 8, 100, 102, 300...309, 999:
                guard i + 1 < blob.count else { return parts.isEmpty ? nil : parts.joined() }
                let length = u16(i)
                i += 2
                if r2007Plus {
                    let byteCount = length * 2
                    guard i + byteCount <= blob.count else { return parts.isEmpty ? nil : parts.joined() }
                    var units: [UInt16] = []
                    units.reserveCapacity(length)
                    var j = i
                    while j + 1 < i + byteCount {
                        units.append(UInt16(blob[j]) | (UInt16(blob[j + 1]) << 8))
                        j += 2
                    }
                    parts.append(String(decoding: units, as: UTF16.self)
                        .replacingOccurrences(of: "\0", with: ""))
                    i += byteCount
                } else {
                    guard i + length <= blob.count else { return parts.isEmpty ? nil : parts.joined() }
                    let slice = [UInt8](blob[i..<(i + length)])
                    parts.append(String(bytes: slice, encoding: .windowsCP1252)
                        ?? String(decoding: slice, as: UTF8.self))
                    i += length
                }
            case 10...19, 210...219: i += 24 // 3 doubles (point/vector)
            case 40...49, 130...149: i += 8 // double
            case 70...79, 170...179, 270...279: i += 2 // short
            case 90...99, 160...169: i += 4 // long
            case 280...299: i += 1 // byte / bool
            case 310...319, 320...389:
                // Binary chunk / handle: RC byte count + bytes.
                guard i < blob.count else { return parts.isEmpty ? nil : parts.joined() }
                i += 1 + Int(blob[i])
            default:
                return parts.isEmpty ? nil : parts.joined()
            }
            if i > blob.count { return parts.isEmpty ? nil : parts.joined() }
        }
        return parts.isEmpty ? nil : parts.joined()
    }
}
