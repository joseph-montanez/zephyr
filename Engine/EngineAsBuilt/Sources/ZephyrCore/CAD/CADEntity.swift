import Foundation

// =========================================================================
// MARK: - CADEntity & CADPrimitive
//
// CADEntity: Represents a single entity in the CAD drawing — a line, circle,
// polyline, text, block reference (INSERT), etc. Each entity has a UUID handle,
// a layer assignment, a transform (position/rotation/scale), and an optional
// parent block ID (nil = top-level entity, non-nil = block reference).
//
// CADPrimitive: The low-level geometric primitives that form entity geometry.
// These are the building blocks used by the rendering bridge to produce GPU
// draw calls. Each primitive can optionally carry a ColorRGBA for entity-level
// color overrides (DXF BYOBJECT colors). Includes: point, line, rect, polygon,
// circle, arc, spline, text, ellipse, hatch, ray, and gradient types.

// =========================================================================
// MARK: - CADPrimitive
// =========================================================================


public struct CADHatchSplineData: Hashable, Sendable {
    public var controlPoints: [Vector3]
    public var knots: [Double]
    public var degree: Int
    public var weights: [Double]?
    public var fitPoints: [Vector3]
    public var startTangent: Vector3?
    public var endTangent: Vector3?
    public var closed: Bool
    public var periodic: Bool
    public var rational: Bool

    public init(
        controlPoints: [Vector3],
        knots: [Double],
        degree: Int,
        weights: [Double]? = nil,
        fitPoints: [Vector3] = [],
        startTangent: Vector3? = nil,
        endTangent: Vector3? = nil,
        closed: Bool = false,
        periodic: Bool = false,
        rational: Bool? = nil
    ) {
        self.controlPoints = controlPoints
        self.knots = knots
        self.degree = degree
        self.weights = weights
        self.fitPoints = fitPoints
        self.startTangent = startTangent
        self.endTangent = endTangent
        self.closed = closed
        self.periodic = periodic
        self.rational = rational ?? (weights != nil)
    }
}

public enum CADHatchEdge: Hashable, Sendable {
    case line(start: Vector3, end: Vector3)
    case circularArc(center: Vector3, radius: Double, startAngle: Double, sweep: Double)
    case ellipticalArc(center: Vector3, axisU: Vector3, axisV: Vector3, startParam: Double, sweep: Double)
    case spline(CADHatchSplineData)

    public var startPoint: Vector3? {
        switch self {
        case .line(let start, _):
            return start
        case .circularArc(let center, let radius, let startAngle, _):
            return Vector3(x: center.x + cos(startAngle) * radius,
                           y: center.y + sin(startAngle) * radius,
                           z: center.z)
        case .ellipticalArc(let center, let axisU, let axisV, let startParam, _):
            return center + axisU * cos(startParam) + axisV * sin(startParam)
        case .spline:
            return tessellatedPoints().first
        }
    }

    public var endPoint: Vector3? {
        switch self {
        case .line(_, let end):
            return end
        case .circularArc(let center, let radius, let startAngle, let sweep):
            let angle = startAngle + sweep
            return Vector3(x: center.x + cos(angle) * radius,
                           y: center.y + sin(angle) * radius,
                           z: center.z)
        case .ellipticalArc(let center, let axisU, let axisV, let startParam, let sweep):
            let param = startParam + sweep
            return center + axisU * cos(param) + axisV * sin(param)
        case .spline:
            return tessellatedPoints().last
        }
    }

    public func tessellatedPoints(segmentsPerRadian: Double = 12.0) -> [Vector3] {
        switch self {
        case .line(let start, let end):
            return [start, end]

        case .circularArc(let center, let radius, let startAngle, let sweep):
            guard radius > 1e-12, abs(sweep) > 1e-12 else { return [] }
            let divisions = max(8, Int(ceil(abs(sweep) * segmentsPerRadian)))
            return (0...divisions).map { index in
                let t = Double(index) / Double(divisions)
                let angle = startAngle + sweep * t
                return Vector3(x: center.x + cos(angle) * radius,
                               y: center.y + sin(angle) * radius,
                               z: center.z)
            }

        case .ellipticalArc(let center, let axisU, let axisV, let startParam, let sweep):
            guard axisU.magnitude > 1e-12, axisV.magnitude > 1e-12, abs(sweep) > 1e-12 else { return [] }
            let divisions = max(12, Int(ceil(abs(sweep) * segmentsPerRadian)))
            return (0...divisions).map { index in
                let t = Double(index) / Double(divisions)
                let param = startParam + sweep * t
                return center + axisU * cos(param) + axisV * sin(param)
            }

        case .spline(let data):
            let sourcePoints = data.controlPoints.isEmpty ? data.fitPoints : data.controlPoints
            guard sourcePoints.count >= 2 else { return sourcePoints }
            let safeDegree = max(1, data.degree)
            var cps = sourcePoints
            var ws = data.weights ?? Array(repeating: 1.0, count: cps.count)
            if ws.count != cps.count { ws = Array(repeating: 1.0, count: cps.count) }

            let expectedControlCount = data.knots.count - safeDegree - 1
            if data.periodic, expectedControlCount > cps.count, !cps.isEmpty {
                let baseCPs = cps
                let baseWeights = ws
                for index in 0..<(expectedControlCount - cps.count) {
                    cps.append(baseCPs[index % baseCPs.count])
                    ws.append(baseWeights[index % baseWeights.count])
                }
            }

            guard cps.count > safeDegree, data.knots.count == cps.count + safeDegree + 1 else {
                var fallback = data.fitPoints.isEmpty ? cps : data.fitPoints
                if data.closed || data.periodic,
                   let first = fallback.first,
                   fallback.last != first {
                    fallback.append(first)
                }
                return fallback
            }

            var points = NURBSEvaluator.evaluateAdaptiveByKnotSpans(
                degree: safeDegree,
                knots: data.knots,
                controlPoints: cps,
                weights: ws,
                chordTolerance: 0.01,
                maxDepth: 10,
                maxSegments: 8192)
            if points.count < 2 {
                points = NURBSEvaluator.evaluateByKnotSpans(
                    degree: safeDegree,
                    knots: data.knots,
                    controlPoints: cps,
                    weights: ws,
                    segmentsPerSpan: 16)
            }
            if data.closed || data.periodic,
               let first = points.first,
               let last = points.last,
               first.distance(to: last) > 1e-9 {
                points.append(first)
            }
            return points
        }
    }

    public func reversed() -> CADHatchEdge {
        switch self {
        case .line(let start, let end):
            return .line(start: end, end: start)
        case .circularArc(let center, let radius, let startAngle, let sweep):
            return .circularArc(center: center, radius: radius,
                                startAngle: startAngle + sweep, sweep: -sweep)
        case .ellipticalArc(let center, let axisU, let axisV, let startParam, let sweep):
            return .ellipticalArc(center: center, axisU: axisU, axisV: axisV,
                                  startParam: startParam + sweep, sweep: -sweep)
        case .spline(let data):
            let reversedKnots: [Double]
            if let first = data.knots.first, let last = data.knots.last {
                reversedKnots = data.knots.reversed().map { first + last - $0 }
            } else {
                reversedKnots = data.knots
            }
            return .spline(CADHatchSplineData(
                controlPoints: Array(data.controlPoints.reversed()),
                knots: reversedKnots,
                degree: data.degree,
                weights: data.weights.map { Array($0.reversed()) },
                fitPoints: Array(data.fitPoints.reversed()),
                startTangent: data.endTangent.map { $0 * -1.0 },
                endTangent: data.startTangent.map { $0 * -1.0 },
                closed: data.closed,
                periodic: data.periodic,
                rational: data.rational))
        }
    }

    public func transformed(by transform: Transform3D) -> CADHatchEdge {
        let origin = transform.transformPoint(.zero)
        func point(_ value: Vector3) -> Vector3 { transform.transformPoint(value) }
        func vector(_ value: Vector3) -> Vector3 { transform.transformPoint(value) - origin }

        switch self {
        case .line(let start, let end):
            return .line(start: point(start), end: point(end))
        case .circularArc(let center, let radius, let startAngle, let sweep):
            let worldCenter = point(center)
            let axisU = vector(Vector3(x: radius, y: 0, z: 0))
            let axisV = vector(Vector3(x: 0, y: radius, z: 0))
            let lengthU = axisU.magnitude
            let lengthV = axisV.magnitude
            let denominator = max(lengthU * lengthV, 1e-12)
            if lengthU > 1e-12, lengthV > 1e-12,
               abs(lengthU - lengthV) <= max(lengthU, lengthV) * 1e-6,
               abs(axisU.dot(axisV)) / denominator < 1e-6 {
                let sourceStart = Vector3(
                    x: center.x + cos(startAngle) * radius,
                    y: center.y + sin(startAngle) * radius,
                    z: center.z)
                let worldStart = point(sourceStart)
                let worldStartAngle = atan2(worldStart.y - worldCenter.y, worldStart.x - worldCenter.x)
                let orientation = axisU.cross(axisV).z >= 0 ? 1.0 : -1.0
                return .circularArc(
                    center: worldCenter,
                    radius: (lengthU + lengthV) * 0.5,
                    startAngle: worldStartAngle,
                    sweep: sweep * orientation)
            }
            return .ellipticalArc(
                center: worldCenter,
                axisU: axisU,
                axisV: axisV,
                startParam: startAngle,
                sweep: sweep)
        case .ellipticalArc(let center, let axisU, let axisV, let startParam, let sweep):
            return .ellipticalArc(center: point(center), axisU: vector(axisU), axisV: vector(axisV),
                                  startParam: startParam, sweep: sweep)
        case .spline(let data):
            return .spline(CADHatchSplineData(
                controlPoints: data.controlPoints.map(point),
                knots: data.knots,
                degree: data.degree,
                weights: data.weights,
                fitPoints: data.fitPoints.map(point),
                startTangent: data.startTangent.map(vector),
                endTangent: data.endTangent.map(vector),
                closed: data.closed,
                periodic: data.periodic,
                rational: data.rational))
        }
    }

    public var gripPoints: [Vector3] {
        switch self {
        case .line(let start, let end):
            return [start, end]
        case .circularArc(let center, _, _, _):
            return [startPoint, Optional(center), endPoint].compactMap { $0 }
        case .ellipticalArc(let center, let axisU, let axisV, _, _):
            return [startPoint, Optional(center), Optional(center + axisU), Optional(center + axisV), endPoint].compactMap { $0 }
        case .spline(let data):
            return data.controlPoints.isEmpty ? data.fitPoints : data.controlPoints
        }
    }
}

/// Role of a vertex inside a PEDIT Fit/Spline curve definition.
///
/// Plain polylines use `.normal` everywhere. `PEDIT Fit` keeps the original
/// (frame) vertices and appends `.curveFitGenerated` vertices; `PEDIT Spline`
/// keeps `.splineFrame` control vertices and appends `.splineGenerated`
/// vertices. `Decurve` drops every non-`.normal` vertex. DXF group-70 vertex
/// flags map here: 1 = curve-fit generated, 2 = tangent defined (see
/// `tangent`), 8 = spline-fit generated, 16 = spline control (frame).
public enum CADPolylineVertexKind: UInt8, Hashable, Sendable, CaseIterable {
    case normal = 0
    case curveFitGenerated = 1
    case splineGenerated = 2
    case splineFrame = 3
}

/// Smoothing state of a polyline set by `PEDIT Fit` / `PEDIT Spline` and
/// cleared by `PEDIT Decurve`. DXF legacy-POLYLINE flags map here: bit 2 =
/// curve-fit (`.fit`), bit 4 = spline-fit with group-75 5/6 selecting
/// `.splineQuadratic` / `.splineCubic`.
public enum CADPolylineCurveType: UInt8, Hashable, Sendable, CaseIterable {
    case none = 0
    case fit = 1
    case splineQuadratic = 2
    case splineCubic = 3
}

public struct CADPolylineVertex: Hashable, Sendable {
    public var position: Vector3
    public var bulge: Double
    public var startWidth: Double
    public var endWidth: Double
    public var kind: CADPolylineVertexKind
    /// Tangent direction in radians, set by `PEDIT Tangent` (DXF group 50).
    /// Nil means unset. Directions rotate with the vertex under transforms.
    public var tangent: Double?

    public init(
        position: Vector3,
        bulge: Double = 0,
        startWidth: Double = 0,
        endWidth: Double = 0,
        kind: CADPolylineVertexKind = .normal,
        tangent: Double? = nil
    ) {
        self.position = position
        self.bulge = bulge
        self.startWidth = startWidth
        self.endWidth = endWidth
        self.kind = kind
        self.tangent = tangent
    }
}

public struct CADPolyline: Hashable, Sendable, RandomAccessCollection, MutableCollection {
    public typealias Index = Int
    public typealias Element = Vector3

    public var vertices: [CADPolylineVertex]
    public var isClosed: Bool
    public var lineTypeGenerationEnabled: Bool
    /// Smoothing state set by PEDIT Fit/Spline, cleared by PEDIT Decurve.
    public var curveType: CADPolylineCurveType
    public var hatchEdges: [CADHatchEdge]
    public var isHatchBoundaryCarrier: Bool
    public var hatchLoopType: Int?
    public var hatchSourceBoundaryHandles: [UInt32]

    public init(
        vertices: [CADPolylineVertex],
        isClosed: Bool = false,
        lineTypeGenerationEnabled: Bool = false,
        curveType: CADPolylineCurveType = .none,
        hatchEdges: [CADHatchEdge] = [],
        isHatchBoundaryCarrier: Bool = false,
        hatchLoopType: Int? = nil,
        hatchSourceBoundaryHandles: [UInt32] = []
    ) {
        self.vertices = vertices
        self.isClosed = isClosed
        self.lineTypeGenerationEnabled = lineTypeGenerationEnabled
        self.curveType = curveType
        self.hatchEdges = hatchEdges
        self.isHatchBoundaryCarrier = isHatchBoundaryCarrier
        self.hatchLoopType = hatchLoopType
        self.hatchSourceBoundaryHandles = hatchSourceBoundaryHandles
    }

    public init(
        points: [Vector3],
        isClosed: Bool = false,
        lineTypeGenerationEnabled: Bool = false,
        curveType: CADPolylineCurveType = .none,
        hatchEdges: [CADHatchEdge] = [],
        isHatchBoundaryCarrier: Bool = false,
        hatchLoopType: Int? = nil,
        hatchSourceBoundaryHandles: [UInt32] = []
    ) {
        self.vertices = points.map { CADPolylineVertex(position: $0) }
        self.isClosed = isClosed
        self.lineTypeGenerationEnabled = lineTypeGenerationEnabled
        self.curveType = curveType
        self.hatchEdges = hatchEdges
        self.isHatchBoundaryCarrier = isHatchBoundaryCarrier
        self.hatchLoopType = hatchLoopType
        self.hatchSourceBoundaryHandles = hatchSourceBoundaryHandles
    }

    public var startIndex: Int { vertices.startIndex }
    public var endIndex: Int { vertices.endIndex }

    public func index(after i: Int) -> Int { vertices.index(after: i) }
    public func index(before i: Int) -> Int { vertices.index(before: i) }

    public subscript(position: Int) -> Vector3 {
        get { vertices[position].position }
        set { vertices[position].position = newValue }
    }

    public var points: [Vector3] { vertices.map(\.position) }
    public var hasBulges: Bool { vertices.contains { abs($0.bulge) > 1e-12 } }
    public var segmentCount: Int {
        guard vertices.count >= 2 else { return 0 }
        return isClosed ? vertices.count : vertices.count - 1
    }

    public func endVertexIndex(forSegment index: Int) -> Int {
        (index + 1) % vertices.count
    }

    public func point(onSegment index: Int, t: Double) -> Vector3 {
        guard index >= 0, index < segmentCount else { return .zero }
        let start = vertices[index]
        let end = vertices[endVertexIndex(forSegment: index)]
        let clampedT = Swift.max(0, Swift.min(1, t))
        guard abs(start.bulge) > 1e-12,
              let arc = arcParameters(forSegment: index)
        else {
            return Vector3(
                x: start.position.x + (end.position.x - start.position.x) * clampedT,
                y: start.position.y + (end.position.y - start.position.y) * clampedT,
                z: start.position.z + (end.position.z - start.position.z) * clampedT)
        }
        let angle = arc.startAngle + arc.sweep * clampedT
        return Vector3(
            x: arc.center.x + cos(angle) * arc.radius,
            y: arc.center.y + sin(angle) * arc.radius,
            z: start.position.z + (end.position.z - start.position.z) * clampedT)
    }

    public func segmentMidpoint(_ index: Int) -> Vector3 {
        point(onSegment: index, t: 0.5)
    }

    public func arcParameters(
        forSegment index: Int
    ) -> (center: Vector3, radius: Double, startAngle: Double, sweep: Double)? {
        guard index >= 0, index < segmentCount else { return nil }
        let start = vertices[index]
        let end = vertices[endVertexIndex(forSegment: index)]
        let bulge = start.bulge
        guard abs(bulge) > 1e-12 else { return nil }

        let dx = end.position.x - start.position.x
        let dy = end.position.y - start.position.y
        let chord = hypot(dx, dy)
        guard chord > 1e-12 else { return nil }

        let factor = (1.0 - bulge * bulge) / (4.0 * bulge)
        let center = Vector3(
            x: (start.position.x + end.position.x) * 0.5 - dy * factor,
            y: (start.position.y + end.position.y) * 0.5 + dx * factor,
            z: (start.position.z + end.position.z) * 0.5)
        let radius = chord * (1.0 + bulge * bulge) / (4.0 * abs(bulge))
        let startAngle = atan2(start.position.y - center.y, start.position.x - center.x)
        return (center, radius, startAngle, 4.0 * atan(bulge))
    }

    /// Render-visible vertex list. Spline paths store off-curve control
    /// frames (`.splineFrame`) ahead of the generated samples; display,
    /// measurement, and baking must follow the samples only. Fit paths are
    /// all on-curve and pass through unchanged.
    public var curveDisplayVertices: [CADPolylineVertex] {
        guard curveType == .splineQuadratic || curveType == .splineCubic else {
            return vertices
        }
        return vertices.filter { $0.kind != .splineFrame }
    }

    /// Render-visible path: spline frames stripped (see
    /// `curveDisplayVertices`), curve state reset so downstream tessellation
    /// walks plain segments.
    public var displayPath: CADPolyline {
        guard curveType == .splineQuadratic || curveType == .splineCubic else {
            return self
        }
        var copy = self
        copy.vertices = curveDisplayVertices
        copy.curveType = .none
        return copy
    }

    public func tessellatedPoints(segmentsPerRadian: Double = 12.0) -> [Vector3] {
        // Spline frames are off-curve control points: tessellate the visible
        // samples only, via a plain temporary (no recursion: its curveType
        // is `.none`).
        if curveType == .splineQuadratic || curveType == .splineCubic {
            return displayPath.tessellatedPoints(segmentsPerRadian: segmentsPerRadian)
        }
        if !hatchEdges.isEmpty {
            var result: [Vector3] = []
            for edge in hatchEdges {
                let points = edge.tessellatedPoints(segmentsPerRadian: segmentsPerRadian)
                guard !points.isEmpty else { continue }
                if let last = result.last, last.distance(to: points[0]) <= 1e-9 {
                    result.append(contentsOf: points.dropFirst())
                } else {
                    result.append(contentsOf: points)
                }
            }
            if isClosed, result.count > 1,
               let first = result.first, let last = result.last,
               first.distance(to: last) > 1e-9 {
                result.append(first)
            }
            return result
        }

        guard let first = vertices.first?.position else { return [] }
        guard segmentCount > 0 else { return [first] }

        var result: [Vector3] = [first]
        result.reserveCapacity(vertices.count + segmentCount * 4)
        for segment in 0..<segmentCount {
            if let arc = arcParameters(forSegment: segment) {
                let divisions = Swift.max(
                    4, Int(ceil(abs(arc.sweep) * segmentsPerRadian)))
                for step in 1...divisions {
                    result.append(point(
                        onSegment: segment,
                        t: Double(step) / Double(divisions)))
                }
            } else {
                result.append(vertices[endVertexIndex(forSegment: segment)].position)
            }
        }
        return result
    }

    public func boundingPoints() -> [Vector3] {
        // Curved paths bound the visible curve, not the off-curve frames.
        if curveType != .none {
            return tessellatedPoints()
        }
        if !hatchEdges.isEmpty {
            return hatchEdges.flatMap { $0.tessellatedPoints(segmentsPerRadian: 8.0) }
        }
        var result = points
        let twoPi = 2.0 * Double.pi

        func positiveRemainder(_ angle: Double) -> Double {
            let value = angle.truncatingRemainder(dividingBy: twoPi)
            return value < 0 ? value + twoPi : value
        }

        for segment in 0..<segmentCount {
            guard let arc = arcParameters(forSegment: segment) else { continue }
            for quadrant in 0..<4 {
                let angle = Double(quadrant) * Double.pi / 2.0
                let distance = arc.sweep >= 0
                    ? positiveRemainder(angle - arc.startAngle)
                    : positiveRemainder(arc.startAngle - angle)
                if distance <= abs(arc.sweep) + 1e-12 {
                    result.append(Vector3(
                        x: arc.center.x + cos(angle) * arc.radius,
                        y: arc.center.y + sin(angle) * arc.radius,
                        z: arc.center.z))
                }
            }
        }
        return result
    }

    public var length: Double {
        // Curved paths measure the visible curve, not the frame polygon.
        if curveType != .none {
            let pts = tessellatedPoints()
            guard pts.count >= 2 else { return 0 }
            var total = 0.0
            for i in 0..<(pts.count - 1) {
                total += pts[i].distance(to: pts[i + 1])
            }
            return total
        }
        var total = 0.0
        for segment in 0..<segmentCount {
            if let arc = arcParameters(forSegment: segment) {
                total += arc.radius * abs(arc.sweep)
            } else {
                let a = vertices[segment].position
                let b = vertices[endVertexIndex(forSegment: segment)].position
                total += hypot(b.x - a.x, b.y - a.y)
            }
        }
        return total
    }

    public func transformed(by transform: Transform3D) -> CADPolyline {
        let reversesOrientation = transform.reversesOrientation2D
        let widthScale = (abs(transform.scale.x) + abs(transform.scale.y)) * 0.5
        var result = self
        // Written element-wise rather than through `MutableRef`: that type is macOS 27+, and this is on
        // the transform path used by every block insert and export.
        for index in result.vertices.indices {
            let oldPosition = result.vertices[index].position
            result.vertices[index].position = transform.transformPoint(oldPosition)
            result.vertices[index].startWidth *= widthScale
            result.vertices[index].endWidth *= widthScale
            if reversesOrientation {
                result.vertices[index].bulge = -result.vertices[index].bulge
            }
            // Rotate the PEDIT tangent with the vertex: transform a unit
            // direction vector so mirrors, rotations, and (approximately)
            // non-uniform scales all land on the true mapped direction.
            if let tangent = result.vertices[index].tangent {
                let tip = Vector3(
                    x: oldPosition.x + cos(tangent),
                    y: oldPosition.y + sin(tangent),
                    z: oldPosition.z)
                let mappedTip = transform.transformPoint(tip)
                let mappedBase = result.vertices[index].position
                result.vertices[index].tangent = atan2(
                    mappedTip.y - mappedBase.y, mappedTip.x - mappedBase.x)
            }
        }
        result.hatchEdges = result.hatchEdges.map { $0.transformed(by: transform) }
        return result
    }
}

/// Geometric primitive types that can compose a block definition or local geometry.
/// Maps directly to what the rendering bridge can produce.
public enum CADPrimitive: Hashable, Sendable {
    case point(position: Vector3, color: ColorRGBA? = nil)
    case line(start: Vector3, end: Vector3, color: ColorRGBA? = nil)
    case rect(origin: Vector3, size: Vector3, color: ColorRGBA? = nil)     // width = size.x, height = size.y
    case fillRect(origin: Vector3, size: Vector3, color: ColorRGBA? = nil)
    case polygon(points: [Vector3], color: ColorRGBA? = nil)                // closed polygon outline
    case polyline(path: CADPolyline, color: ColorRGBA? = nil)
    case fillPolygon(points: [Vector3], color: ColorRGBA? = nil)            // closed filled polygon
    case fillComplexPolygon(outer: [Vector3], holes: [[Vector3]], color: ColorRGBA? = nil)
    case gradient(outer: [Vector3], holes: [[Vector3]], gradientName: String, angle: Double, color1: ColorRGBA, color2: ColorRGBA)
    case circle(center: Vector3, radius: Double, color: ColorRGBA? = nil)
    case arc(center: Vector3, radius: Double, startAngle: Double, endAngle: Double, color: ColorRGBA? = nil)
    case spline(controlPoints: [Vector3], knots: [Double], degree: Int, weights: [Double]?, color: ColorRGBA? = nil)
    case penStroke(vertices: [PenStrokeVertex], baseLineWeight: Double, color: ColorRGBA? = nil)
    case text(
        position: Vector3,
        text: String,
        height: Double,
        rotation: Double,
        style: String?,
        alignH: Int,
        alignV: Int,
        mtextWidth: Double?,
        color: ColorRGBA? = nil
    )
    case ellipse(center: Vector3, majorAxis: Vector3, minorRatio: Double, color: ColorRGBA? = nil)
    case hatch(boundary: [Vector3], pattern: String, scale: Double, angle: Double, color: ColorRGBA? = nil, backgroundColor: ColorRGBA? = nil)
    case hatchPath(boundary: CADPolyline, holes: [CADPolyline], pattern: String, scale: Double, angle: Double, color: ColorRGBA? = nil, backgroundColor: ColorRGBA? = nil)
    case ray(start: Vector3, direction: Vector3, color: ColorRGBA? = nil)
    case xline(point: Vector3, direction: Vector3, color: ColorRGBA? = nil)
    case image(
        insertion: Vector3,
        uAxis: Vector3,
        vAxis: Vector3,
        imageName: String,
        clipBoundary: [Vector3]? = nil,
        tint: ColorRGBA? = nil
    )
    case table(
        data: DataTableData,
        origin: Vector3,
        color: ColorRGBA? = nil
    )

    public static func polyline(
        points: [Vector3], color: ColorRGBA? = nil
    ) -> CADPrimitive {
        .polyline(path: CADPolyline(points: points), color: color)
    }
    /// Convenience initializer that creates an `.image` primitive from center, size, and rotation.
    /// The image is placed as a quad centered at `center`, with `width`×`height` in world units,
    /// rotated by `rotation` radians around its center.
    public static func image(
        center: Vector3,
        width: Double,
        height: Double,
        rotation: Double = 0,
        imageName: String,
        clipBoundary: [Vector3]? = nil,
        tint: ColorRGBA? = nil
    ) -> CADPrimitive {
        let halfW = width / 2
        let halfH = height / 2
        let cosR = cos(rotation)
        let sinR = sin(rotation)
        let uAxis = Vector3(x: cosR * width, y: sinR * width, z: 0)
        let vAxis = Vector3(x: -sinR * height, y: cosR * height, z: 0)
        let insertion = Vector3(
            x: center.x - halfW * cosR + halfH * sinR,
            y: center.y - halfW * sinR - halfH * cosR,
            z: center.z
        )
        return .image(
            insertion: insertion,
            uAxis: uAxis,
            vAxis: vAxis,
            imageName: imageName,
            clipBoundary: clipBoundary,
            tint: tint
        )
    }
}

// =========================================================================
// MARK: - Layer
// =========================================================================

/// A drafting layer definition. Stored in the LayerTable.
public struct Layer: Hashable, Sendable {
    public let handle: UUID
    public var name: String
    public var isVisible: Bool
    public var lineWeight: Double          // mm
    public var color: ColorRGBA
    public var lineType: String
    public var isPlottable: Bool
    public var plotStyleHandle: String?
    /// Frozen state (DXF group 70 bit 1). Frozen layers do not draw;
    /// see `isEffectivelyVisible`.
    public var isFrozen: Bool
    /// Freeze in new viewports (DXF group 70 bit 2).
    public var freezeInNewViewports: Bool
    /// Locked state (DXF group 70 bit 4). Locked layers draw but reject
    /// layer-table edits through the transaction service.
    public var isLocked: Bool
    /// Layer description (DXF group 3).
    public var layerDescription: String
    /// Whether the layer has been reconciled (new xref layers arrive
    /// unreconciled). EAB v23+; DXF round-trips via ZEPHYR_LAYER XDATA
    /// (absent means reconciled for older files).
    public var isReconciled: Bool
    /// Transparency percent, 0 (opaque) to 90 (AutoCAD cap). DXF 440.
    public var transparency: Int
    /// How `color` was specified (ACI index / true color / color book).
    public var colorSource: LayerColorSource
    /// Named plot style (e.g. "Normal"). EAB v23+ and DXF ZEPHYR_LAYER XDATA;
    /// DXF group 390 carries the raw handle; XDATA absent means "Normal".
    public var plotStyleName: String

    public init(handle: UUID = UUID(),
                name: String,
                isVisible: Bool = true,
                isFrozen: Bool = false,
                freezeInNewViewports: Bool = false,
                isLocked: Bool = false,
                layerDescription: String = "",
                isReconciled: Bool = true,
                transparency: Int = 0,
                lineWeight: Double = 0.25,
                color: ColorRGBA = .white,
                colorSource: LayerColorSource? = nil,
                lineType: String = "CONTINUOUS",
                isPlottable: Bool = true,
                plotStyleHandle: String? = nil,
                plotStyleName: String = "Normal") {
        self.handle = handle
        self.name = name
        self.isVisible = isVisible
        self.isFrozen = isFrozen
        self.freezeInNewViewports = freezeInNewViewports
        self.isLocked = isLocked
        self.layerDescription = layerDescription
        self.isReconciled = isReconciled
        self.transparency = Layer.clampedTransparency(transparency)
        self.lineWeight = Layer.nearestFixedLineWeight(lineWeight)
        self.color = color
        if let colorSource {
            self.colorSource = colorSource
        } else if DXFColorTable.isACI(color) {
            self.colorSource = .aci(Int(DXFColorTable.rgbaToACI(color)))
        } else {
            self.colorSource = .trueColor
        }
        self.lineType = lineType
        self.isPlottable = isPlottable
        self.plotStyleHandle = plotStyleHandle
        self.plotStyleName = plotStyleName
    }

    // MARK: Backward-compatibility aliases

    /// On/off alias for `isVisible`.
    public var isOn: Bool {
        get { isVisible }
        set { isVisible = newValue }
    }

    /// Convenience negation of `isVisible`.
    public var isOff: Bool { !isVisible }

    /// Layer opacity 0.0 (fully transparent) to 1.0 (fully opaque),
    /// derived from `transparency` (DXF group code 440). Rendered as an
    /// extra multiplier on color.a. Setting clamps onto the canonical
    /// 0...90 percent scale: opacities below 0.1 saturate at 90%
    /// transparent (the AutoCAD cap).
    public var opacity: Double {
        get { 1.0 - Double(transparency) / 100.0 }
        set { transparency = Layer.transparencyForOpacity(newValue) }
    }
}

// =========================================================================
// MARK: - CADPrimitiveStyle
// =========================================================================

/// DXF draw-style metadata retained for primitives inside flattened blocks.
/// Block geometry alone cannot represent per-child layer, line type, or line weight.
public struct CADPrimitiveStyle: Hashable, Sendable {
    public var layerName: String? {
        didSet { cachedEffectiveLayerUppercased = Self.uppercasedEffectiveLayerName(layerName) }
    }
    /// Cached trimmed+uppercased layer key. Derived from `layerName`;
    /// excluded from `==`/`hashValue` so persistence semantics are unchanged.
    public private(set) var cachedEffectiveLayerUppercased: String?
    public var color: ColorRGBA?
    public var isColorByBlock: Bool
    public var lineType: String?
    public var isLineTypeByBlock: Bool
    public var lineWeight: Double?
    public var isLineWeightByBlock: Bool
    public var lineTypeScale: Double?
    public var geomWidth: Double?
    public var opacity: Double?
    public var plotStyleHandle: String?
    public var textBackgroundScale: Double?
    public var textBackgroundColor: ColorRGBA?
    public var textBackgroundUsesViewportColor: Bool

    public init(
        layerName: String? = nil,
        color: ColorRGBA? = nil,
        isColorByBlock: Bool = false,
        lineType: String? = nil,
        isLineTypeByBlock: Bool = false,
        lineWeight: Double? = nil,
        isLineWeightByBlock: Bool = false,
        lineTypeScale: Double? = nil,
        geomWidth: Double? = nil,
        opacity: Double? = nil,
        plotStyleHandle: String? = nil,
        textBackgroundScale: Double? = nil,
        textBackgroundColor: ColorRGBA? = nil,
        textBackgroundUsesViewportColor: Bool = false
    ) {
        self.layerName = layerName
        self.cachedEffectiveLayerUppercased = Self.uppercasedEffectiveLayerName(layerName)
        self.color = color
        self.isColorByBlock = isColorByBlock
        self.lineType = lineType
        self.isLineTypeByBlock = isLineTypeByBlock
        self.lineWeight = lineWeight
        self.isLineWeightByBlock = isLineWeightByBlock
        self.lineTypeScale = lineTypeScale
        self.geomWidth = geomWidth
        self.opacity = opacity
        self.plotStyleHandle = plotStyleHandle
        self.textBackgroundScale = textBackgroundScale
        self.textBackgroundColor = textBackgroundColor
        self.textBackgroundUsesViewportColor = textBackgroundUsesViewportColor
    }

    /// Layer this primitive's style resolves against: the trimmed
    /// `layerName`, or nil when empty or "0" (layer "0" inside a block
    /// inherits the INSERT entity's layer, matching the renderer).
    public static func uppercasedEffectiveLayerName(_ rawName: String?) -> String? {
        guard let raw = rawName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty, raw != "0" else { return nil }
        return raw.uppercased()
    }

    public var effectiveLayerUppercased: String? {
        cachedEffectiveLayerUppercased
    }

    public var effectiveLayerName: String? {
        guard let raw = layerName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty, raw != "0" else { return nil }
        return raw
    }
}

/// Per-primitive layer visibility, shared by rendering, hit-testing,
/// snapping, rectangle selection, bounds, and PDF export. A primitive is
/// hidden only when its style names a layer that exists and is invisible;
/// unknown layer names fall back to the entity's layer (visible here).
public enum CADPrimitiveVisibility {
    public static func layersByUppercasedName<S: Sequence>(_ layers: S) -> [String: Layer]
        where S.Element == Layer {
        Dictionary(layers.map { ($0.name.uppercased(), $0) },
                   uniquingKeysWith: { first, _ in first })
    }

    /// Regeneration membership for one styled primitive: everything except
    /// frozen style layers. Off style layers regenerate (hidden, no output);
    /// unknown style layers fall back to visible, as in `isVisible`.
    public static func isRegenerated(style: CADPrimitiveStyle?, layersByName: [String: Layer]) -> Bool {
        guard let name = style?.effectiveLayerUppercased,
              let layer = layersByName[name] else { return true }
        return LayerAccess.isRegenerated(layer)
    }

    public static func isVisible(style: CADPrimitiveStyle?, layersByName: [String: Layer]) -> Bool {
        guard let name = style?.effectiveLayerUppercased,
              let layer = layersByName[name] else { return true }
        return LayerAccess.isDrawn(layer)
    }

    /// Plottability for one styled primitive: reserved `DEFPOINTS` never
    /// plots even when absent from `layersByName`; other layers honor
    /// `LayerAccess.isPlottable` with unknown layers defaulting to plottable.
    public static func isPlottable(style: CADPrimitiveStyle?, layersByName: [String: Layer]) -> Bool {
        guard let name = style?.effectiveLayerUppercased else { return true }
        if LayerAccess.isDefpointsLayerName(name) { return false }
        guard let layer = layersByName[name] else { return true }
        return LayerAccess.isPlottable(layer)
    }
}

// =========================================================================
// MARK: - CADBlock
// =========================================================================

/// A block definition — shared geometry referenced by entity instances.
public struct CADBlock: Hashable, Sendable {
    public let handle: UUID
    public var name: String
    public var geometry: [CADPrimitive]
    public var primitiveStyles: [Int: CADPrimitiveStyle]
    public var primitiveXData: [Int: [String: XDataValue]]
    public var dxfFlags: Int

    /// Non-nil when this definition is an external reference. Geometry of
    /// an xref block stays empty in the document; loaded content lives in
    /// the runtime store as shadow geometry (see CADXrefDescriptor).
    public var xrefDescriptor: CADXrefDescriptor?

    /// True if this block is an AutoCAD internal table display block (e.g. *T4).
    /// Such blocks are preserved for raw DXF passthrough but never rendered or edited.
    public var isInternalTableDisplayBlock: Bool = false

    /// Attribute definitions (DXF ATTDEF) owned by this block, in authored
    /// order. Inserts carry per-tag values in `CADEntity.attributeValues`.
    public var attributeDefinitions: [CADAttributeDefinition] = []

    /// Computed ONCE when the block is created or its geometry changes.
    /// Entity instances transform 8 corners of this box instead of iterating raw geometry — O(1).
    public internal(set) var localBoundingBox: BoundingBox3D

    public init(handle: UUID = UUID(),
                name: String,
                geometry: [CADPrimitive],
                primitiveStyles: [Int: CADPrimitiveStyle] = [:],
                primitiveXData: [Int: [String: XDataValue]] = [:],
                dxfFlags: Int = 0,
                isInternalTableDisplayBlock: Bool = false,
                xrefDescriptor: CADXrefDescriptor? = nil,
                attributeDefinitions: [CADAttributeDefinition] = [],
                textContext: CADTextBoundsContext? = nil) {
        self.handle = handle
        self.name = name
        self.geometry = geometry
        self.primitiveStyles = primitiveStyles
        self.primitiveXData = primitiveXData
        self.dxfFlags = dxfFlags
        self.isInternalTableDisplayBlock = isInternalTableDisplayBlock
        self.xrefDescriptor = xrefDescriptor
        self.attributeDefinitions = attributeDefinitions
        self.localBoundingBox = CADBlock.computeBoundingBox(
            from: geometry, textContext: textContext)
    }

    /// Recompute the cached bounding box (call after mutating geometry).
    public mutating func updateBoundingBox(textContext: CADTextBoundsContext? = nil) {
        self.localBoundingBox = CADBlock.computeBoundingBox(
            from: geometry, textContext: textContext)
    }

    /// Compute an AABB from block primitives — called once, never per-instance.
    ///
    /// Pass `textContext` (style tables + per-primitive xdata) so SHX text
    /// measures with the same metrics the renderers draw with. Without it,
    /// text falls back to the legacy character-count estimate.
    static func computeBoundingBox(
        from primitives: [CADPrimitive],
        textContext: CADTextBoundsContext? = nil
    ) -> BoundingBox3D {
        computeOptionalBoundingBox(from: primitives, textContext: textContext) ?? BoundingBox3D()
    }

    static func computeOptionalBoundingBox(
        from primitives: [CADPrimitive],
        textContext: CADTextBoundsContext? = nil
    ) -> BoundingBox3D? {
        var points: [Vector3] = []
        for (primitiveIndex, p) in primitives.enumerated() {
            switch p {
            case .point(let pos, _):
                points.append(pos)
            case .line(let start, let end, _):
                points.append(start); points.append(end)
            case .rect(let origin, let size, _), .fillRect(let origin, let size, _):
                points.append(origin)
                points.append(Vector3(x: origin.x + size.x, y: origin.y, z: origin.z))
                points.append(Vector3(x: origin.x + size.x, y: origin.y + size.y, z: origin.z))
                points.append(Vector3(x: origin.x, y: origin.y + size.y, z: origin.z))
            case .polygon(let pts, _), .fillPolygon(let pts, _):
                points.append(contentsOf: pts)
            case .polyline(let path, _):
                points.append(contentsOf: path.boundingPoints())
            case .fillComplexPolygon(let outer, _, _):
                points.append(contentsOf: outer)
            case .gradient(let outer, _, _, _, _, _):
                points.append(contentsOf: outer)
            case .circle(let center, let radius, _):
                // AABB of a circle: center ± radius
                points.append(Vector3(x: center.x - radius, y: center.y - radius, z: center.z))
                points.append(Vector3(x: center.x + radius, y: center.y + radius, z: center.z))
            case .arc(let center, let radius, let startAngle, let endAngle, _):
                guard radius.isFinite, radius > 0,
                      startAngle.isFinite, endAngle.isFinite else { continue }

                let twoPi = 2.0 * Double.pi
                let rawSpan = endAngle - startAngle
                if abs(rawSpan) >= twoPi - 1e-12 {
                    points.append(Vector3(x: center.x - radius, y: center.y - radius, z: center.z))
                    points.append(Vector3(x: center.x + radius, y: center.y + radius, z: center.z))
                } else {
                    var span = rawSpan
                    if span < 0 { span += twoPi }

                    func point(at angle: Double) -> Vector3 {
                        Vector3(
                            x: center.x + cos(angle) * radius,
                            y: center.y + sin(angle) * radius,
                            z: center.z)
                    }

                    points.append(point(at: startAngle))
                    points.append(point(at: startAngle + span))

                    for quadrant in 0..<4 {
                        let angle = Double(quadrant) * Double.pi / 2.0
                        var distance = (angle - startAngle)
                            .truncatingRemainder(dividingBy: twoPi)
                        if distance < 0 { distance += twoPi }
                        if distance <= span + 1e-12 {
                            points.append(point(at: angle))
                        }
                    }
                }
            case .spline(let controlPoints, _, _, _, _):
                // Conservative AABB from control points convex hull
                points.append(contentsOf: controlPoints)
            case .penStroke(let vertices, _, _):
                points.append(contentsOf: vertices.map { $0.position })
            case .text(let pos, let text, let height, _, let style, let alignH, let alignV, let mtextWidth, _):
                if let textContext {
                    let xdata = textContext.xdataByIndex[primitiveIndex] ?? textContext.defaultXData
                    if CADFontManager.isTextSuppressedByMissingBigFont(
                        style: style,
                        textStyles: textContext.textStyles,
                        xdata: xdata) {
                        continue
                    }
                }
                let bounds = CADEntity.estimateTextLocalBounds(
                    text: text,
                    height: height,
                    alignH: alignH,
                    alignV: alignV,
                    mtextWidth: mtextWidth,
                    style: style,
                    context: textContext,
                    primitiveIndex: primitiveIndex
                )
                points.append(Vector3(x: pos.x + bounds.minX, y: pos.y + bounds.minY, z: pos.z))
                points.append(Vector3(x: pos.x + bounds.maxX, y: pos.y + bounds.maxY, z: pos.z))
            case .ellipse(let center, let majorAxis, let minorRatio, _):
                let halfMajor = majorAxis.magnitude
                let halfMinor = halfMajor * minorRatio
                // Correct AABB for rotated ellipse.
                // The extent along each axis is the projection of the ellipse radii
                // onto that axis: sqrt(a²cos²θ + b²sin²θ) for x, sqrt(a²sin²θ + b²cos²θ) for y.
                let angle = atan2(majorAxis.y, majorAxis.x)
                let cosA = cos(angle)
                let sinA = sin(angle)
                let extentX = sqrt(halfMajor * halfMajor * cosA * cosA + halfMinor * halfMinor * sinA * sinA)
                let extentY = sqrt(halfMajor * halfMajor * sinA * sinA + halfMinor * halfMinor * cosA * cosA)
                points.append(Vector3(x: center.x - extentX, y: center.y - extentY, z: center.z))
                points.append(Vector3(x: center.x + extentX, y: center.y + extentY, z: center.z))
            case .hatch(let boundary, _, _, _, _, _):
                points.append(contentsOf: boundary)
            case .hatchPath(let boundary, let holes, _, _, _, _, _):
                points.append(contentsOf: boundary.boundingPoints())
                for hole in holes { points.append(contentsOf: hole.boundingPoints()) }
            case .ray(let start, _, _):
                points.append(start)
            case .xline(let point, _, _):
                points.append(point)
            case .image(let insertion, let uAxis, let vAxis, _, _, _):
                points.append(insertion)
                points.append(Vector3(x: insertion.x + uAxis.x, y: insertion.y + uAxis.y, z: insertion.z + uAxis.z))
                points.append(Vector3(x: insertion.x + uAxis.x + vAxis.x, y: insertion.y + uAxis.y + vAxis.y, z: insertion.z + uAxis.z + vAxis.z))
                points.append(Vector3(x: insertion.x + vAxis.x, y: insertion.y + vAxis.y, z: insertion.z + vAxis.z))
            case .table(let data, let origin, _):
                let size = DataTableTessellator.computeSize(data: data)
                points.append(origin)
                points.append(Vector3(x: origin.x + size.width, y: origin.y + size.height, z: origin.z))
            }
        }
        return points.isEmpty ? nil : BoundingBox3D(from: points)
    }
}

// =========================================================================
// MARK: - CADEntity
// =========================================================================

/// A CAD entity instance. This is a **struct** — snapshots capture independent value copies,
/// guaranteeing undo/redo integrity. Conforms to Entity, Snappable, and AttributeAttachable.
///
/// ## World bounding-box cache
/// `worldBoundingBox` used to recompute `BoundingBox3D(transforming:by:)` on *every* access,
/// which dominated hit-testing and grid rebuilds at 153k entities. It is now cached in
/// `_cachedWorldBB` and refreshed automatically whenever `transform` or `localBoundingBox`
/// changes (via `didSet`). Because the cache is a deterministic function of those two stored
/// properties, value-semantic snapshots (undo/redo) remain correct: a copied entity carries a
/// correct, in-sync cache. Reading `worldBoundingBox` is now a single field load — safe to call
/// from `let`-bound iteration (`for entity in document.entitiesView`).
public struct CADEntity: Entity, Snappable, AttributeAttachable, Hashable, Sendable {
    public let handle: UUID
    public var layerID: UUID
    /// Non-nil = block instance (references BlockTable). Nil + localGeometry = raw loose geometry.
    public var blockID: UUID?
    /// Non-nil = raw loose geometry (used when blockID is nil).
    public var localGeometry: [CADPrimitive]?

    public var dimensionMetadata: CADDimensionMetadataBox?

    /// Native leader or multileader metadata. Geometry is regenerated from this payload.
    public var leaderData: CADLeaderDataBox?

    /// Associative rectangular, polar, or path array parameters.
    public var arrayData: CADArrayData?

    public var transform: Transform3D {
        didSet { refreshWorldBoundingBox() }
    }

    public var xdata: [String: XDataValue]

    /// Per-INSERT block-attribute values (DXF ATTRIB), keyed by uppercased
    /// tag. Only meaningful when `blockID` is non-nil.
    public var attributeValues: [String: CADAttributeValue] = [:]

    /// Draw order for this entity. Lower values are drawn first (back), higher values
    /// are drawn later (front). `Int.max` (default) means "no explicit order" — the
    /// entity sorts after all entities with an explicit order.
    public var drawOrder: Int = Int.max

    // MARK: Spatial proxy (cached in local space, world-space derived via transform)

    /// Cached local-space bounding box — computed once at creation, never per-frame.
    public internal(set) var localBoundingBox: BoundingBox3D? {
        didSet { refreshWorldBoundingBox() }
    }

    /// Cached **world-space** bounding box. Derived from `localBoundingBox` × `transform`,
    /// refreshed by the `didSet` observers above. Never set directly.
    private var _cachedWorldBB: BoundingBox3D?

    /// Cached local-space anchor points.
    public private(set) var anchorPoints: [AnchorPoint]

    /// Estimate local space bounding box of text based on characters and alignment/wrapping.
    ///
    /// When `style` resolves to a loadable SHX face, the box is measured
    /// from the same SHX metrics the renderers draw with (advance sums,
    /// alignment offsets, oblique shear, MTEXT wrapping), so selection,
    /// hit-testing, and property panels match the ink. Pass the document's
    /// style tables via `context` (plus the primitive index for
    /// per-primitive xdata) for exact faces; without them the style name
    /// alone still measures with the best available SHX face. Styles that
    /// do not resolve to SHX (TTF/sprite text) keep the legacy
    /// character-count estimate below.
    public static func estimateTextLocalBounds(
        text: String,
        height: Double,
        alignH: Int,
        alignV: Int,
        mtextWidth: Double?,
        style: String? = nil,
        context: CADTextBoundsContext? = nil,
        primitiveIndex: Int? = nil

    ) -> (minX: Double, maxX: Double, minY: Double, maxY: Double) {
        if text.isEmpty { return (0, 0, 0, 0) }
        // SHX-measurable text uses the same metrics the renderers draw
        // with; anything else keeps the legacy estimate below.
        if let measured = CADTextMeasurement.measuredBounds(
            text: text,
            style: style,
            height: height,
            alignH: alignH,
            alignV: alignV,
            mtextWidth: mtextWidth,
            context: context,
            primitiveIndex: primitiveIndex) {
            return measured
        }
        
        let paragraphs = text.components(separatedBy: "\n")
        var numLines = paragraphs.count
        
        // If mtextWidth is provided, the text might wrap.
        // As a conservative estimate for wrapping, let's assume we might have more lines
        // if the total length exceeds the width.
        let avgCharWidth = height * 0.6
        let estimatedTotalWidth = avgCharWidth * Double(text.count)
        if let maxW = mtextWidth, maxW > 0 {
            let wrappedLines = Int(ceil(estimatedTotalWidth / maxW))
            numLines = max(numLines, wrappedLines)
        }
        
        let localLineSpacing = 1.666 * height
        let blockOffsetY: Double
        if alignH == 4 {
            blockOffsetY = 0.5 * Double(numLines - 1) * localLineSpacing - 0.5 * height
        } else {
            switch alignV {
            case 1: // Bottom
                blockOffsetY = Double(numLines - 1) * localLineSpacing + 0.2 * height
            case 2: // Middle
                blockOffsetY = 0.5 * Double(numLines - 1) * localLineSpacing - 0.4 * height
            case 3: // Top
                blockOffsetY = -height
            default: // Baseline (0)
                blockOffsetY = Double(numLines - 1) * localLineSpacing
            }
        }
        
        let minY = -(blockOffsetY + height)
        let maxY = -(blockOffsetY - Double(numLines - 1) * localLineSpacing)
        



        let W = mtextWidth ?? estimatedTotalWidth
        let minX: Double
        let maxX: Double
        switch alignH {
        case 3, 5: // Aligned/Fit: anchored at the first definition point
            minX = 0
            maxX = W
        case 1, 4: // Center/Middle
            minX = -0.5 * W
            maxX = 0.5 * W
        case 2: // Right
            minX = -W
            maxX = 0
        default: // Left
            minX = 0
            maxX = W
        }
        
        return (minX, maxX, minY, maxY)
    }

    // MARK: Init

    public init(handle: UUID = UUID(),
                layerID: UUID,
                blockID: UUID? = nil,
                localGeometry: [CADPrimitive]? = nil,
                dimensionMetadata: CADDimensionMetadataBox? = nil,
                leaderData: CADLeaderDataBox? = nil,
                arrayData: CADArrayData? = nil,
                transform: Transform3D = .identity,
                xdata: [String: XDataValue] = [:],
                attributeValues: [String: CADAttributeValue] = [:],
                drawOrder: Int = Int.max,
                localBoundingBox: BoundingBox3D? = nil,
                anchorPoints: [AnchorPoint] = []) {
        self.handle = handle
        self.layerID = layerID
        self.blockID = blockID
        self.localGeometry = localGeometry
        self.dimensionMetadata = dimensionMetadata
        self.leaderData = leaderData
        self.arrayData = arrayData
        self.transform = transform
        self.xdata = xdata
        self.attributeValues = attributeValues
        self.drawOrder = drawOrder
        self.localBoundingBox = localBoundingBox ?? CADEntity.computeLocalBoundingBox(
            blockID: blockID, localGeometry: localGeometry)
        self.anchorPoints = anchorPoints

        // didSet does not fire during initialization, so seed the world-box cache explicitly
        // once all stored properties are initialized.
        self._cachedWorldBB = nil
        self._cachedWorldBB = self.localBoundingBox.map {
            BoundingBox3D(transforming: $0, by: self.transform)
        }

        if anchorPoints.isEmpty {
            self.updateAnchorCache()
        }
    }

    /// True for derived model-space copies projected into a sheet view
    /// through a floating viewport (or the synthetic fit fallback). These
    /// are render-only: selection and erase must skip them, and sheet
    /// refresh replaces them wholesale from current model geometry.
    /// Accepts both the in-memory `.bool(true)` tag and the `.int(1)` form
    /// a DXF round-trip can produce.
    public var isViewportProjected: Bool {
        switch xdata["dxf.viewport.projected"] {
        case .bool(let value): return value
        case .int(let value): return value == 1
        default: return false
        }
    }

    public mutating func updateArrayCache(sourceBoundingBox: BoundingBox3D?, pathPoints: [Vector3]? = nil) {
        if let arrayData {
            localBoundingBox = arrayData.localBoundingBox(
                source: sourceBoundingBox,
                pathPoints: pathPoints)
            updateAnchorCacheFromBoundingBox()
        } else {
            localBoundingBox = sourceBoundingBox
        }
    }

    // MARK: World-space derived properties

    /// Recompute and store the world-space bounding box from the current
    /// `localBoundingBox` and `transform`. Cheap now that `transformPoint` is allocation-free.
    @inline(__always)
    private mutating func refreshWorldBoundingBox() {
        _cachedWorldBB = localBoundingBox.map {
            BoundingBox3D(transforming: $0, by: transform)
        }
    }

    /// World-space bounding box. O(1) cached read — transforms are folded in on mutation,
    /// not on access.
    public var worldBoundingBox: BoundingBox3D? { _cachedWorldBB }

    // MARK: Geometry resolution

    /// Effective geometry: resolves block definition or returns local primitives.
    public func resolvedGeometry(in document: CADDocument) -> [CADPrimitive]? {
        if let bid = blockID, let block = document.effectiveBlock(for: bid) {
            return block.geometry
        }
        return localGeometry
    }

    // MARK: Snappable

    public mutating func updateAnchorCache() {
        // Geometry-derived anchors: real endpoints, midpoints, centers, and
        // quadrants that actually lie ON the drawn geometry. The old
        // implementation derived anchors purely from the bounding box, which
        // only worked by coincidence for lines and rectangles (a line's
        // endpoints are two of its bbox corners). For arcs, none of the bbox
        // corners or edge midpoints lie on the curve, so arcs had no usable
        // snap points at all.
        if let geometry = localGeometry, !geometry.isEmpty {
            if geometry.count > 100 {
                updateAnchorCacheFromBoundingBox()
                return
            }
            anchorPoints = CADEntity.computeAnchorPoints(from: geometry)
            return
        }
        updateAnchorCacheFromBoundingBox()
    }

    /// Anchor generation from explicit geometry — used for block instances,
    /// whose geometry lives in the shared block definition (already in the
    /// instance's local space) rather than in `localGeometry`.
    public mutating func updateAnchorCache(from geometry: [CADPrimitive]) {
        guard !geometry.isEmpty else {
            updateAnchorCacheFromBoundingBox()
            return
        }
        if geometry.count > 100 {
            updateAnchorCacheFromBoundingBox()
            return
        }
        anchorPoints = CADEntity.computeAnchorPoints(from: geometry)
    }

    /// Legacy fallback: bounding-box derived anchors (corners, center, edge
    /// midpoints). Only used when no geometry is available.
    private mutating func updateAnchorCacheFromBoundingBox() {
        guard let local = localBoundingBox else {
            anchorPoints = []
            return
        }
        let corners = local.corners
        let c = local.center

        var pts: [AnchorPoint] = []
        // 4 corner vertices
        for i in 0..<4 {
            pts.append(.vertex(localPosition: corners[i], index: i))
        }
        // Center
        pts.append(.center(localPosition: c))
        // 4 edge midpoints (top, right, bottom, left edges in XY plane)
        let topMid = Vector3(x: c.x, y: local.max.y, z: c.z)
        let rightMid = Vector3(x: local.max.x, y: c.y, z: c.z)
        let bottomMid = Vector3(x: c.x, y: local.min.y, z: c.z)
        let leftMid = Vector3(x: local.min.x, y: c.y, z: c.z)
        pts.append(.midpoint(localPosition: topMid, segmentIndex: 0))
        pts.append(.midpoint(localPosition: rightMid, segmentIndex: 1))
        pts.append(.midpoint(localPosition: bottomMid, segmentIndex: 2))
        pts.append(.midpoint(localPosition: leftMid, segmentIndex: 3))
        // Insertion point = origin
        pts.append(.insertionPoint(localPosition: .zero))

        anchorPoints = pts
    }

    /// Compute snap anchors directly from primitive geometry (local space).
    /// Vertex and segment indices run continuously across the whole entity,
    /// matching the global indexing convention used by the grip system.
    internal static func computeAnchorPoints(from geometry: [CADPrimitive]) -> [AnchorPoint] {
        var pts: [AnchorPoint] = []
        var vertexIdx = 0
        var segmentIdx = 0

        func addVertex(_ p: Vector3) {
            pts.append(.vertex(localPosition: p, index: vertexIdx))
            vertexIdx += 1
        }
        func addMidpoint(_ p: Vector3) {
            pts.append(.midpoint(localPosition: p, segmentIndex: segmentIdx))
            segmentIdx += 1
        }
        /// Vertices + segment midpoints for a point chain. Closed chains also
        /// get the closing segment's midpoint.
        func addChain(_ chain: [Vector3], closed: Bool) {
            guard !chain.isEmpty else { return }
            for p in chain { addVertex(p) }
            guard chain.count >= 2 else { return }
            for i in 0..<(chain.count - 1) {
                addMidpoint(Vector3(
                    x: (chain[i].x + chain[i + 1].x) / 2,
                    y: (chain[i].y + chain[i + 1].y) / 2,
                    z: (chain[i].z + chain[i + 1].z) / 2))
            }
            if closed, chain.count >= 3, let first = chain.first, let last = chain.last {
                addMidpoint(Vector3(
                    x: (last.x + first.x) / 2,
                    y: (last.y + first.y) / 2,
                    z: (last.z + first.z) / 2))
            }
        }
        func pointOnCircle(_ center: Vector3, _ radius: Double, _ angle: Double) -> Vector3 {
            Vector3(x: center.x + cos(angle) * radius,
                    y: center.y + sin(angle) * radius,
                    z: center.z)
        }

        for prim in geometry {
            switch prim {
            case .point(let position, _):
                addVertex(position)

            case .line(let start, let end, _):
                addVertex(start)
                addVertex(end)
                addMidpoint(Vector3(x: (start.x + end.x) / 2,
                                    y: (start.y + end.y) / 2,
                                    z: (start.z + end.z) / 2))

            case .rect(let origin, let size, _), .fillRect(let origin, let size, _):
                let corners = [
                    origin,
                    Vector3(x: origin.x + size.x, y: origin.y, z: origin.z),
                    Vector3(x: origin.x + size.x, y: origin.y + size.y, z: origin.z),
                    Vector3(x: origin.x, y: origin.y + size.y, z: origin.z),
                ]
                addChain(corners, closed: true)
                pts.append(.center(localPosition: Vector3(
                    x: origin.x + size.x / 2, y: origin.y + size.y / 2, z: origin.z)))

            case .polyline(let path, _):
                if !path.hatchEdges.isEmpty {
                    for edge in path.hatchEdges {
                        for point in edge.gripPoints { addVertex(point) }
                        let samples = edge.tessellatedPoints(segmentsPerRadian: 4.0)
                        if samples.count >= 2 { addMidpoint(samples[samples.count / 2]) }
                    }
                } else {
                    for vertex in path.vertices { addVertex(vertex.position) }
                    for segment in 0..<path.segmentCount {
                        addMidpoint(path.segmentMidpoint(segment))
                    }
                }

            case .polygon(let points, _), .fillPolygon(let points, _):
                addChain(points, closed: true)

            case .fillComplexPolygon(let outer, let holes, _):
                addChain(outer, closed: true)
                for hole in holes { addChain(hole, closed: true) }

            case .gradient(let outer, let holes, _, _, _, _):
                addChain(outer, closed: true)
                for hole in holes { addChain(hole, closed: true) }

            case .circle(let center, let radius, _):
                pts.append(.center(localPosition: center))
                for q in 0..<4 {
                    pts.append(.quadrant(
                        localPosition: pointOnCircle(center, radius, Double(q) * .pi / 2),
                        index: q))
                }

            case .arc(let center, let radius, let startAngle, let endAngle, _):
                var span = endAngle - startAngle
                if span < 0 { span += 2.0 * .pi }
                addVertex(pointOnCircle(center, radius, startAngle))              // start
                addVertex(pointOnCircle(center, radius, startAngle + span))       // end
                addMidpoint(pointOnCircle(center, radius, startAngle + span / 2)) // arc midpoint
                pts.append(.center(localPosition: center))
                // Quadrant points (0°/90°/180°/270°) that lie on the sweep give
                // additional on-curve snaps, skipping ones that duplicate the
                // start/end anchors.
                for q in 0..<4 {
                    let qa = Double(q) * .pi / 2
                    guard CADGeometryMath.angleIsOnCCWSweep(
                        angle: qa, start: startAngle, end: startAngle + span) else { continue }
                    let twoPi = 2.0 * Double.pi
                    var fromStart = (qa - startAngle).truncatingRemainder(dividingBy: twoPi)
                    if fromStart < 0 { fromStart += twoPi }
                    if fromStart < 1e-6 || abs(fromStart - span) < 1e-6 { continue }
                    pts.append(.quadrant(
                        localPosition: pointOnCircle(center, radius, qa), index: q))
                }

            case .spline(let controlPoints, _, _, _, _):
                // Control points are the grip points; for clamped NURBS the
                // first and last lie on the curve.
                for cp in controlPoints { addVertex(cp) }

            case .penStroke(let vertices, _, _):
                for v in vertices { addVertex(v.position) }

            case .text(let position, _, _, _, _, _, _, _, _):
                pts.append(.insertionPoint(localPosition: position))

            case .ellipse(let center, let majorAxis, let minorRatio, _):
                pts.append(.center(localPosition: center))
                let halfMajor = majorAxis.magnitude
                guard halfMajor > 1e-12 else { break }
                let dir = Vector3(x: majorAxis.x / halfMajor, y: majorAxis.y / halfMajor, z: 0)
                let perp = Vector3(x: -dir.y, y: dir.x, z: 0)
                let halfMinor = halfMajor * minorRatio
                pts.append(.quadrant(localPosition: Vector3(
                    x: center.x + dir.x * halfMajor, y: center.y + dir.y * halfMajor, z: center.z), index: 0))
                pts.append(.quadrant(localPosition: Vector3(
                    x: center.x + perp.x * halfMinor, y: center.y + perp.y * halfMinor, z: center.z), index: 1))
                pts.append(.quadrant(localPosition: Vector3(
                    x: center.x - dir.x * halfMajor, y: center.y - dir.y * halfMajor, z: center.z), index: 2))
                pts.append(.quadrant(localPosition: Vector3(
                    x: center.x - perp.x * halfMinor, y: center.y - perp.y * halfMinor, z: center.z), index: 3))

            case .hatch(let boundary, _, _, _, _, _):
                addChain(boundary, closed: true)

            case .hatchPath(let boundary, let holes, _, _, _, _, _):
                addChain(boundary.points, closed: boundary.isClosed)
                for hole in holes { addChain(hole.points, closed: hole.isClosed) }

            case .ray(let start, _, _):
                addVertex(start)
            case .xline(let point, _, _):
                addVertex(point)
            case .image(let insertion, let uAxis, let vAxis, _, _, _):
                pts.append(.insertionPoint(localPosition: insertion))
                // 4 corners
                let c0 = insertion
                let c1 = Vector3(x: insertion.x + uAxis.x, y: insertion.y + uAxis.y, z: insertion.z + uAxis.z)
                let c2 = Vector3(x: c1.x + vAxis.x, y: c1.y + vAxis.y, z: c1.z + vAxis.z)
                let c3 = Vector3(x: insertion.x + vAxis.x, y: insertion.y + vAxis.y, z: insertion.z + vAxis.z)
                addVertex(c0)
                addVertex(c1)
                addVertex(c2)
                addVertex(c3)
                // Center
                pts.append(.center(localPosition: Vector3(
                    x: (c0.x + c2.x) / 2, y: (c0.y + c2.y) / 2, z: (c0.z + c2.z) / 2)))
                // 4 edge midpoints
                addMidpoint(Vector3(x: (c0.x + c1.x) / 2, y: (c0.y + c1.y) / 2, z: (c0.z + c1.z) / 2))
                addMidpoint(Vector3(x: (c1.x + c2.x) / 2, y: (c1.y + c2.y) / 2, z: (c1.z + c2.z) / 2))
                addMidpoint(Vector3(x: (c2.x + c3.x) / 2, y: (c2.y + c3.y) / 2, z: (c2.z + c3.z) / 2))
                addMidpoint(Vector3(x: (c3.x + c0.x) / 2, y: (c3.y + c0.y) / 2, z: (c3.z + c0.z) / 2))
            case .table(let data, let origin, _):
                pts.append(.insertionPoint(localPosition: origin))
                let size = DataTableTessellator.computeSize(data: data)
                let c0 = origin
                let c1 = Vector3(x: origin.x + size.width, y: origin.y, z: origin.z)
                let c2 = Vector3(x: origin.x + size.width, y: origin.y + size.height, z: origin.z)
                let c3 = Vector3(x: origin.x, y: origin.y + size.height, z: origin.z)
                addVertex(c0)
                addVertex(c1)
                addVertex(c2)
                addVertex(c3)
                pts.append(.center(localPosition: Vector3(
                    x: (c0.x + c2.x) / 2,
                    y: (c0.y + c2.y) / 2,
                    z: origin.z)))
            }
        }

        return pts
    }

    // MARK: Utilities

    /// Recompute local bounding box when geometry changes (call from document mutations).
    /// Assigning `localBoundingBox` triggers the world-box cache refresh automatically.
    public mutating func updateLocalBoundingBox(
        fromBlock block: CADBlock?,
        textContext: CADTextBoundsContext? = nil
    ) {
        if let b = block, blockID == b.handle {
            localBoundingBox = b.localBoundingBox
        } else {
            localBoundingBox = CADEntity.computeLocalBoundingBox(
                blockID: blockID, localGeometry: localGeometry,
                textContext: textContext)
        }
    }

    public static func computeLocalBoundingBox(
        blockID: UUID?, localGeometry: [CADPrimitive]?,
        textContext: CADTextBoundsContext? = nil) -> BoundingBox3D? {
        if let geom = localGeometry, !geom.isEmpty {
            return CADBlock.computeOptionalBoundingBox(from: geom, textContext: textContext)
        }
        // Block geometry is resolved elsewhere; localBoundingBox will be set from the block.
        return nil
    }
}