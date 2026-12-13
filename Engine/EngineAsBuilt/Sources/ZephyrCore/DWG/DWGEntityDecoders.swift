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

    public static func readPoint(_ r: DWGMergedReader) -> Vector3 {
        let location = r.read3BitDouble()
        _ = r.readBitThickness()
        _ = r.readBitExtrusion()
        _ = r.readBitDouble()
        return location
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

    public static func readSolid(_ r: DWGMergedReader) -> [Vector3] {
        _ = r.readBitThickness()
        let elevation = r.readBitDouble()
        func corner() -> Vector3 {
            let p = r.read2RawDouble()
            return Vector3(x: p.x, y: p.y, z: elevation)
        }
        let corners = [corner(), corner(), corner(), corner()]
        _ = r.readBitExtrusion()
        return corners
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
}

public struct DWGMTextData: Sendable {
    public var insertionPoint: Vector3
    public var xDirection: Vector3
    public var rectangleWidth: Double
    public var height: Double
    public var attachmentPoint: Int16
    public var value: String
    public var styleHandle: UInt64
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
        if hasNormal { _ = r.read3BitDouble() }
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
            flags: flag, elevation: elevation, constantWidth: constantWidth, vertices: vertices)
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
            _ = r.read3BitDouble() // normal
            _ = r.readBitDouble() // thickness
            _ = r.readBitDouble() // oblique
            let rotation = r.readBitDouble()
            let height = r.readBitDouble()
            _ = r.readBitDouble() // width factor
            let value = r.readVariableText()
            _ = r.readBitShort() // generation
            let alignH = r.readBitShort()
            let alignV = r.readBitShort()
            return DWGTextData(
                insertionPoint: Vector3(x: ix, y: iy, z: elevation),
                alignmentPoint: Vector3(x: ax, y: ay, z: elevation),
                height: height, rotation: rotation, value: value,
                horizontalAlignment: alignH, verticalAlignment: alignV,
                styleHandle: 0)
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
        _ = r.readBitExtrusion()
        _ = r.readBitThickness()
        if flags & 0x04 == 0 { _ = r.readRawDouble() } // oblique
        let rotation = flags & 0x08 == 0 ? r.readRawDouble() : 0.0
        let height = r.readRawDouble()
        if flags & 0x10 == 0 { _ = r.readRawDouble() } // width factor
        let value = r.readVariableText()
        if flags & 0x20 == 0 { _ = r.readBitShort() } // generation
        let alignH: Int16 = flags & 0x40 == 0 ? r.readBitShort() : 0
        let alignV: Int16 = flags & 0x80 == 0 ? r.readBitShort() : 0
        return DWGTextData(
            insertionPoint: Vector3(x: ix, y: iy, z: elevation),
            alignmentPoint: Vector3(x: ax, y: ay, z: elevation),
            height: height, rotation: rotation, value: value,
            horizontalAlignment: alignH, verticalAlignment: alignV,
            styleHandle: 0)
    }

    public static func readText(_ r: DWGMergedReader, r13_14Only: Bool) -> DWGTextData {
        var data = readTextData(r, r13_14Only: r13_14Only)
        data.styleHandle = r.readHandle()
        return data
    }

    /// ATTRIB body: returns (tag, text data). Multiline R2018 attributes
    /// (att_type > 1) are not yet followed into the embedded MTEXT.
    public static func readAttrib(
        _ r: DWGMergedReader, r13_14Only: Bool, r2007Plus: Bool,
        r2010Plus: Bool, r2018Plus: Bool
    ) -> (tag: String, text: DWGTextData) {
        var data = readTextData(r, r13_14Only: r13_14Only)
        data.styleHandle = r.readHandle()
        if r2010Plus { _ = r.readByte() } // att version
        if r2018Plus { _ = r.readByte() } // att type (multiline not yet followed)
        let tag = r.readVariableText()
        _ = r.readBitShort() // field length
        _ = r.readByte() // flags
        if r2007Plus { _ = r.readBit() } // lock position
        return (tag, data)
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
        _ = r.readBitShort() // drawing direction
        _ = r.readBitDouble() // extents height
        _ = r.readBitDouble() // extents width
        let value = r.readVariableText()
        let styleHandle = r.readHandle()
        if r2000Plus {
            _ = r.readBitShort()
            _ = r.readBitDouble()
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
            attachmentPoint: attachment, value: value, styleHandle: styleHandle)
    }

    // MARK: Polylines (header records; vertices are separate records)

    public static func readPolyline2DHeader(
        _ r: DWGMergedReader, r2004Plus: Bool
    ) -> (flags: Int16, elevation: Double, startWidth: Double, endWidth: Double) {
        let flags = r.readBitShort()
        _ = r.readBitShort() // smooth surface
        let startWidth = r.readBitDouble()
        let endWidth = r.readBitDouble()
        _ = r.readBitThickness()
        let elevation = r.readBitDouble()
        _ = r.readBitExtrusion()
        if r2004Plus { _ = r.readBitLong() } // owned count
        return (flags, elevation, startWidth, endWidth)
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
    /// Boundary loops in DWG coordinates (bulges as stored).
    public var loops: [CADPolyline]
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
        return data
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
        _ = r.readBitDouble() // elevation
        _ = r.read3BitDouble() // normal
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
        if !isSolid {
            patternAngle = r.readBitDouble()
            patternScale = r.readBitDouble()
            _ = r.readBit() // double
            let numLines = Int(r.readBitShort())
            for _ in 0..<max(0, numLines) {
                _ = r.readBitDouble()
                _ = r.read2BitDouble()
                _ = r.read2BitDouble()
                let numDashes = Int(r.readBitShort())
                for _ in 0..<max(0, numDashes) { _ = r.readBitDouble() }
            }
        }
        if hasDerived { _ = r.readBitDouble() } // pixel size
        let numSeeds = Int(r.checkedCount(Int64(r.readBitLong())))
        for _ in 0..<numSeeds { _ = r.read2RawDouble() }
        return DWGHatchData(
            patternName: patternName, isSolid: isSolid,
            patternAngle: patternAngle, patternScale: patternScale,
            style: style, loops: loops)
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
}
